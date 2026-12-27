import ByStoreDomain
import CryptoKit
import Darwin
import Foundation

/// Reads only the exact protected original and the corresponding confined extraction.
/// A manifest describes observed bytes, without claiming their executable trust.
public actor BundleManifestInspector {
    private let files: ProtectedFileStore
    private let archives: ConfinedArchiveAdapter
    private let clock: any MonotonicClock

    public init(files: ProtectedFileStore, archives: ConfinedArchiveAdapter, clock: any MonotonicClock) {
        self.files = files
        self.archives = archives
        self.clock = clock
    }

    public func inspect(_ original: OriginalPayloadLease, policy: ArchivePolicy) async throws -> BundleMetadata {
        let input = original.lease
        let clock = self.clock
        let started = clock.now()
        try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: started)
        let duration = min(policy.processingNanoseconds, input.deadline.instant.uptimeNanoseconds - started.uptimeNanoseconds)
        let bound = MonotonicDeadline(instant: .init(uptimeNanoseconds: started.uptimeNanoseconds + duration))
        let check: @Sendable () throws -> Void = {
            let now = clock.now()
            try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: now)
            if bound.isExpired(at: now) { throw inspectionFailure(input, .deadlineExceeded) }
        }
        try check()
        guard case .file(let file) = original.resource.reference else { throw inspectionFailure(input, .staleGeneration) }
        let source = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation, scope: input.scope,
            generations: input.generations, allowedActions: [.read], deadline: bound)
        let stageScope = try FileScope(rootID: file.rootID, owner: .artifacts, operation: input.operation, scope: input.scope,
            generations: input.generations, allowedActions: [.read, .delete], deadline: bound)
        let first = try await read(file, authorization: source)
        let result = InspectionInventoryCapture()
        try await files.withBorrowedFile(first, authorization: source) { bytes in
            do {
                result.store(try InspectionInventory(bytes: bytes, policy: policy, check: check))
            } catch let failure as Failure { throw failure }
            catch { throw inspectionFailure(input, .invalidInput) }
        }
        guard let inventory = result.inventory else { throw inspectionFailure(input, .invariantViolation) }
        try check()
        let second = try await read(file, authorization: source)
        let stage = try await archives.extract(second, for: input, authorization: source, policy: policy,
            linkBoundary: inventory.mainPath)
        let metadata: BundleMetadata
        do {
            metadata = try await archives.withStage(stage, authorization: stageScope) { root in
                do {
                    try check()
                    return try inventory.metadata(at: root, input: input, policy: policy, check: check)
                } catch let failure as Failure { throw failure }
                catch let error as InspectionReadError {
                    throw inspectionFailure(input, error == .changed ? .integrityFailure : .invalidInput)
                } catch { throw inspectionFailure(input, .invalidInput) }
            }
        } catch {
            try? await archives.release(stage, authorization: stageScope)
            throw error
        }
        try await archives.release(stage, authorization: stageScope)
        try check()
        return metadata
    }

    private func read(_ file: ProtectedFileReference, authorization: FileScope) async throws -> ProtectedFileReadLease {
        let result = try await files.files(.read(file, leaseDeadline: authorization.deadline), authorization: authorization)
        switch result.outcome {
        case .readLease(let lease): return lease
        case .partial(let failure), .unknown(let failure): throw failure
        default:
            throw Failure(classification: .init(domain: .persistence, code: .invariantViolation, phase: .inspected,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: authorization.operation.operationID, attemptID: authorization.operation.attemptID,
                scope: authorization.scope)
        }
    }
}

private enum InspectionReadError: Error { case changed, malformed }

private final class InspectionInventoryCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: InspectionInventory?
    var inventory: InspectionInventory? { lock.withLock { value } }
    func store(_ inventory: InspectionInventory) { lock.withLock { value = inventory } }
}

private struct InspectionInventory: Sendable {
    private struct PlistLocation: Sendable {
        let target: String
        let resource: String
        let executableParent: String
    }

    let mainPath: BundleRelativePath
    private let regular: [String: Int]
    private let metadataFiles: [String: PlistLocation]
    private let expanded: UInt64

    init(bytes: UnsafeRawBufferPointer, policy: ArchivePolicy, check: @escaping () throws -> Void) throws {
        let members = try ZIPArchivePreflight(bytes: bytes, policy: policy, checkpoint: check).scan()
        var roots: Set<String> = []
        var extensionRoots: Set<String> = []
        var files: [String: Int] = [:]
        var total: UInt64 = 0
        for member in members {
            try check()
            total += UInt64(member.expanded)
            let parts = member.path.split(separator: "/")
            guard parts.count >= 2, parts[0] == "Payload", parts[1].hasSuffix(".app") else { continue }
            roots.insert("Payload/" + parts[1])
            for index in parts.indices.dropFirst(2)
                where parts[index].hasSuffix(".appex") && parts[index - 1] == "PlugIns" {
                extensionRoots.insert(parts[...index].joined(separator: "/"))
            }
            guard member.kind == .file else { continue }
            guard files.updateValue(member.expanded, forKey: member.path) == nil else { throw InspectionReadError.malformed }
        }
        guard roots.count == 1, let main = roots.first, files[main + "/Info.plist"] != nil else {
            throw InspectionReadError.malformed
        }
        var plists: [String: PlistLocation] = [:]
        for (resource, size) in files {
            try check()
            guard let plist = Self.plistLocation(resource, main: main) else { continue }
            guard size > 0, UInt64(size) <= ArchivePolicy.maximumStreamingBufferBytes,
                  plists[plist.target] == nil, plists.count < BundleManifest.maximumTargets else {
                throw InspectionReadError.malformed
            }
            plists[plist.target] = plist
        }
        guard extensionRoots.isSubset(of: Set(plists.keys)) else { throw InspectionReadError.malformed }
        mainPath = try BundleRelativePath(rawValue: main)
        metadataFiles = plists
        regular = files
        expanded = total
    }

    private static func plistLocation(_ path: String, main: String) -> PlistLocation? {
        guard path.hasSuffix("/Info.plist") else { return nil }
        let folder = String(path.dropLast("/Info.plist".count))
        if folder == main || folder.hasSuffix(".appex") || folder.hasSuffix(".framework") || folder.hasSuffix(".app") {
            return PlistLocation(target: folder, resource: path, executableParent: folder)
        }
        // A versioned framework uses the regular entry under Versions, rather than its
        // symbolic-link aliases at the framework root.
        let parts = folder.split(separator: "/")
        if parts.count >= 5, parts[parts.count - 4].hasSuffix(".framework"), parts[parts.count - 3] == "Versions",
           parts.last == "Resources" {
            return PlistLocation(target: parts.dropLast(3).joined(separator: "/"), resource: path,
                executableParent: parts.dropLast().joined(separator: "/"))
        }
        return nil
    }

    func metadata(at root: URL, input: ArtifactLease, policy: ArchivePolicy, check: () throws -> Void) throws -> BundleMetadata {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw InspectionReadError.changed }
        defer { _ = close(descriptor) }
        var resources: [String: [ManifestResource]] = [:]
        var declared: [String: BundleFields] = [:]
        var executableFiles: Set<String> = []
        for (target, location) in metadataFiles {
            try check()
            var data = Data()
            let size = regular[location.resource] ?? 0
            try readFile(location.resource, in: descriptor, size: size, policy: policy, check: check) { data.append($0) }
            let fields = try BundleFields(data, location: location.executableParent)
            guard regular[fields.executable].map({ $0 > 0 }) ?? false else { throw InspectionReadError.malformed }
            declared[target] = fields
            guard executableFiles.insert(fields.executable).inserted else { throw InspectionReadError.malformed }
        }

        for path in regular.keys.sorted() {
            try check()
            guard let size = regular[path], size > 0, !executableFiles.contains(path),
                  let target = enclosingTarget(path) else { continue }
            guard resources[target, default: []].count < ManifestTarget.maximumResources else {
                throw InspectionReadError.malformed
            }
            let pathValue = try BundleRelativePath(rawValue: path)
            let digest = try digestFile(path, in: descriptor, size: size, policy: policy, check: check)
            resources[target, default: []].append(try ManifestResource(path: pathValue, digest: digest, byteCount: UInt64(size)))
        }
        var targets: [ManifestTarget] = []
        for target in declared.keys.sorted() {
            try check()
            guard let fields = declared[target], let size = regular[fields.executable] else { throw InspectionReadError.malformed }
            let kind: ArtifactTargetKind = target == mainPath.rawValue ? .mainApplication
                : target.hasSuffix(".appex") ? .appExtension : .nestedCode
            let parent = try enclosingTarget(target).map { try BundleRelativePath(rawValue: $0) }
            let related = resources[target, default: []]
            let appBytes = related.reduce(UInt64(size)) { $0 + $1.byteCount }
            let digest = try digestFile(fields.executable, in: descriptor, size: size, policy: policy, check: check)
            targets.append(try ManifestTarget(path: .init(rawValue: target), kind: kind, parentPath: parent,
                originalBundleID: fields.id, executablePath: .init(rawValue: fields.executable), executableDigest: digest,
                infoPlistDigest: fields.digest, resources: related, byteCount: appBytes))
        }
        guard let fields = declared[mainPath.rawValue] else { throw InspectionReadError.malformed }
        let platform = try fields.platform()
        let id = try artifactManifestID(kind: input.artifact.id.kind.rawValue, digest: input.artifact.id.digest.digest)
        let manifest = try BundleManifest(id: id, artifactID: input.artifact.id, revision: 1,
            originalMainBundleID: fields.id, targets: targets, platform: platform,
            minimumOSVersion: fields.minimumOSVersion, expandedByteCount: expanded)
        return try BundleMetadata(manifest: manifest, version: fields.version, build: fields.build)
    }

    private func enclosingTarget(_ path: String) -> String? {
        var prefix = path[...]
        while let separator = prefix.lastIndex(of: "/") {
            prefix = prefix[..<separator]
            if metadataFiles[String(prefix)] != nil { return String(prefix) }
        }
        return nil
    }

    private func digestFile(_ path: String, in root: Int32, size: Int, policy: ArchivePolicy,
                            check: () throws -> Void) throws -> ByStoreDomain.SHA256Digest {
        var hash = SHA256()
        try readFile(path, in: root, size: size, policy: policy, check: check) { hash.update(data: $0) }
        return try ByStoreDomain.SHA256Digest(bytes: Data(hash.finalize()))
    }

    private func readFile(_ path: String, in root: Int32, size: Int, policy: ArchivePolicy,
                          check: () throws -> Void, consume: (Data) throws -> Void) throws {
        let components = path.split(separator: "/")
        var parent = dup(root)
        guard parent >= 0, let name = components.last else { throw InspectionReadError.changed }
        defer { _ = close(parent) }
        for directory in components.dropLast() {
            try check()
            let child = openat(parent, String(directory), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw InspectionReadError.changed }
            _ = close(parent)
            parent = child
        }
        let input = openat(parent, String(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw InspectionReadError.changed }
        defer { _ = close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == size, info.st_nlink == 1 else {
            throw InspectionReadError.changed
        }
        var position = 0
        while position < size {
            try check()
            var chunk = Data(count: min(size - position, Int(policy.streamingBufferBytes)))
            let count = chunk.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                Darwin.read(input, bytes.baseAddress, bytes.count)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw InspectionReadError.changed }
            try consume(chunk.prefix(count))
            position += count
        }
        var final = stat()
        guard fstat(input, &final) == 0, final.st_size == info.st_size,
              final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
            throw InspectionReadError.changed
        }
    }
}

private struct BundleFields {
    let id: OriginalBundleID
    let digest: ByStoreDomain.SHA256Digest
    let executable: String
    let version: ReleaseVersion
    let build: ReleaseBuild
    let minimumOSVersion: String?
    private let platforms: [String]

    init(_ data: Data, location: String) throws {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = plist["CFBundleIdentifier"] as? String, let filename = plist["CFBundleExecutable"] as? String,
              !filename.contains("/") else { throw InspectionReadError.malformed }
        func string(_ key: String) throws -> String? {
            guard let value = plist[key] else { return nil }
            guard let string = value as? String, (1...128).contains(string.utf8.count),
                  !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw InspectionReadError.malformed
            }
            return string
        }
        id = .init(identifier)
        digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: data)))
        executable = try BundleRelativePath(rawValue: location + "/" + filename).rawValue
        version = try .init(string("CFBundleShortVersionString") ?? "1.0")
        build = try .init(string("CFBundleVersion") ?? "1")
        minimumOSVersion = try string("MinimumOSVersion") ?? string("LSMinimumSystemVersion")
        if let value = plist["CFBundleSupportedPlatforms"] {
            guard let values = value as? [String], !values.isEmpty, values.count <= 16 else { throw InspectionReadError.malformed }
            platforms = values
        } else {
            platforms = try [string("DTPlatformName") ?? "iPhoneOS"]
        }
    }

    func platform() throws -> ReleasePlatformID {
        let mapped = try platforms.map { name -> String in
            switch name.lowercased() {
            case "iphoneos", "iphonesimulator": "ios"
            case "appletvos", "appletvsimulator": "tvos"
            case "macosx": "macos"
            case "watchos", "watchsimulator": "watchos"
            case "xros", "xrsimulator": "visionos"
            default: throw InspectionReadError.malformed
            }
        }
        guard Set(mapped).count == 1, let value = mapped.first else { throw InspectionReadError.malformed }
        return .init(value)
    }
}

private func inspectionFailure(_ input: ArtifactLease, _ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: code == .integrityFailure ? .security : code == .deadlineExceeded ? .cancellation : .artifact, code: code, phase: .inspected,
        retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
        operationID: input.operation.operationID, attemptID: input.operation.attemptID, scope: input.scope)
}


func artifactManifestID(kind: String, digest: ByStoreDomain.SHA256Digest) throws -> ManifestID {
    try ManifestID(digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data:
        Data(("byStore bundle manifest v1\n" + kind + "\n").utf8) + digest.bytes))))
}
