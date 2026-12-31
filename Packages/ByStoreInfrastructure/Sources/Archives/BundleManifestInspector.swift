import ByStoreDomain
import CoreFoundation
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
        try await inspectArchive(original, policy: policy) { inventory, root, input, check in
            try inventory.metadata(at: root, input: input, policy: policy, inspectPermissions: false, check: check).metadata
        }
    }

    @_spi(PrivateStore)
    public struct TargetPermissionMetadata: Sendable {
        public let path: BundleRelativePath
        public let entitlements: ProvisioningEntitlements
        public let usageKeys: Set<CatalogText>
    }

    /// The metadata and permission keys are observed in the same confined, privately borrowed image.
    @_spi(PrivateStore)
    public func inspectForReview(_ original: OriginalPayloadLease, policy: ArchivePolicy) async throws
        -> (metadata: BundleMetadata, permissions: [TargetPermissionMetadata]) {
        try await inspectArchive(original, policy: policy) { inventory, root, input, check in
            try inventory.metadata(at: root, input: input, policy: policy, inspectPermissions: true, check: check)
        }
    }

    private func inspectArchive<Result: Sendable>(
        _ original: OriginalPayloadLease, policy: ArchivePolicy,
        project: @Sendable (InspectionInventory, URL, ArtifactLease, @Sendable () throws -> Void) throws -> Result
    ) async throws -> Result {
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
        let resultView: Result
        do {
            resultView = try await archives.withStage(stage, authorization: stageScope) { root in
                do {
                    try check()
                    return try project(inventory, root, input, check)
                } catch let failure as Failure { throw failure }
                catch let error as InspectionReadError {
                    throw inspectionFailure(input, error == .changed ? .integrityFailure : .invalidInput)
                } catch SignedOutputError.unsupported {
                    throw inspectionFailure(input, .unavailable)
                } catch { throw inspectionFailure(input, .invalidInput) }
            }
        } catch {
            try? await archives.release(stage, authorization: stageScope)
            throw error
        }
        try await archives.release(stage, authorization: stageScope)
        try check()
        return resultView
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

    func metadata(at root: URL, input: ArtifactLease, policy: ArchivePolicy, inspectPermissions: Bool,
                  check: () throws -> Void) throws
        -> (metadata: BundleMetadata, permissions: [BundleManifestInspector.TargetPermissionMetadata]) {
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
            let fields = try BundleFields(data, location: location.executableParent, inspectPermissions: inspectPermissions)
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
        var permissions: [BundleManifestInspector.TargetPermissionMetadata] = []
        for target in declared.keys.sorted() {
            try check()
            guard let fields = declared[target], let size = regular[fields.executable] else { throw InspectionReadError.malformed }
            let kind: ArtifactTargetKind = target == mainPath.rawValue ? .mainApplication
                : target.hasSuffix(".appex") ? .appExtension : .nestedCode
            let parent = try enclosingTarget(target).map { try BundleRelativePath(rawValue: $0) }
            let related = resources[target, default: []]
            let appBytes = related.reduce(UInt64(size)) { $0 + $1.byteCount }
            let digest = try digestFile(fields.executable, in: descriptor, size: size, policy: policy, check: check)
            if inspectPermissions, kind != .nestedCode {
                let entitlements = try readExecutableEntitlements(fields.executable, in: descriptor,
                    size: size, expected: digest, policy: policy, check: check)
                permissions.append(.init(path: try BundleRelativePath(rawValue: target), entitlements: entitlements,
                                         usageKeys: fields.usageKeys))
            }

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
        return (try BundleMetadata(manifest: manifest, version: fields.version, build: fields.build), permissions)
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
        try withRegularFile(path, in: root, size: size, check: check) { input in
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
        }
    }

    private func readExecutableEntitlements(_ path: String, in root: Int32, size: Int, expected: ByStoreDomain.SHA256Digest,
                                            policy: ArchivePolicy, check: () throws -> Void) throws -> ProvisioningEntitlements {
        try withRegularFile(path, in: root, size: size, check: check) { input in
            guard size > 0, let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, input, 0), mapped != MAP_FAILED else {
                throw InspectionReadError.changed
            }
            defer { _ = munmap(mapped, size) }
            let bytes = Data(bytesNoCopy: mapped, count: size, deallocator: .none)
            var hash = SHA256()
            for start in stride(from: 0, to: size, by: Int(policy.streamingBufferBytes)) {
                try check()
                hash.update(data: bytes[start..<min(start + Int(policy.streamingBufferBytes), size)])
            }
            guard Data(hash.finalize()) == expected.bytes else { throw InspectionReadError.changed }
            let slices = try SignedExecutable.sliceRanges(bytes, check: check)
            var observed: ProvisioningEntitlements?
            for slice in slices {
                try check()
                let declared: ProvisioningEntitlements
                if let signature = try Self.originalSignature(bytes, slice: slice, check: check) {
                    guard signature.count <= Int(policy.streamingBufferBytes) else { throw InspectionReadError.malformed }
                    declared = try Self.declaredEntitlements(Data(bytes[signature]), check: check)
                } else {
                    declared = try ProvisioningEntitlements(entries: [])
                }
                guard observed.map({ $0 == declared }) ?? true else { throw InspectionReadError.malformed }
                observed = declared
            }
            guard let observed else { throw InspectionReadError.malformed }
            return observed
        }
    }

    /// Locates a signature for observation only. The stricter signed-output verifier is
    /// separate. No inferred executable trust or platform authorization is returned here.
    private static func originalSignature(_ file: Data, slice: Range<Int>, check: () throws -> Void) throws -> Range<Int>? {
        let header = try SignatureBytes(file, range: slice)
        let little: Bool
        let headerSize: Int
        switch try header.word(0) {
        case 0xcffa_edfe: little = true; headerSize = 32
        case 0xcefa_edfe: little = true; headerSize = 28
        case 0xfeed_facf: little = false; headerSize = 32
        case 0xfeed_face: little = false; headerSize = 28
        default: throw InspectionReadError.malformed
        }
        let image = try SignatureBytes(file, range: slice, little: little)
        let count = try image.integer(16)
        let size = try image.integer(20)
        guard headerSize <= image.count, size <= image.count - headerSize, count <= size / 8 else {
            throw InspectionReadError.malformed
        }
        let end = headerSize + size
        var position = headerSize
        var signature: Range<Int>?
        for _ in 0..<count {
            try check()
            guard position <= end - 8 else { throw InspectionReadError.malformed }
            let command = try image.word(position)
            let width = try image.integer(position + 4)
            guard width >= 8, width.isMultiple(of: 4), width <= end - position else { throw InspectionReadError.malformed }
            if command == 0x1d {
                guard width == 16, signature == nil else { throw InspectionReadError.malformed }
                let offset = try image.integer(position + 8)
                let length = try image.integer(position + 12)
                guard length >= 12, offset >= end else { throw InspectionReadError.malformed }
                let relative = try image.boundedRange(offset, length)
                signature = (slice.lowerBound + relative.lowerBound)..<(slice.lowerBound + relative.upperBound)
            }
            position += width
        }
        guard position == end else { throw InspectionReadError.malformed }
        return signature
    }

    private static func declaredEntitlements(_ signature: Data, check: () throws -> Void) throws -> ProvisioningEntitlements {
        let data = try SignatureBytes(signature)
        let length = try data.integer(4)
        let count = try data.integer(8)
        guard try data.word(0) == 0xfade0cc0, (12...data.count).contains(length),
              count <= (length - 12) / 8 else { throw InspectionReadError.malformed }
        var xml: Data?
        var der: Data?
        for index in 0..<count {
            try check()
            let slot = try data.integer(12 + index * 8)
            guard slot == 5 || slot == 7 else { continue }
            let offset = try data.integer(16 + index * 8)
            guard offset >= 12 + count * 8, offset <= length - 8 else { throw InspectionReadError.malformed }
            let size = try data.integer(offset + 4)
            let limit = ProvisioningEntitlements.maximumEncodedBytes * (slot == 5 ? 4 : 2)
            guard size > 8, size <= limit, size <= length - offset,
                  try data.word(offset) == (slot == 5 ? 0xfade7171 : 0xfade7172) else {
                throw InspectionReadError.malformed
            }
            let blob = try data.data(offset..<(offset + size))
            if slot == 5 {
                guard xml == nil else { throw InspectionReadError.malformed }
                xml = blob
            } else {
                guard der == nil else { throw InspectionReadError.malformed }
                der = blob
            }
        }
        let decodedDER = try der.map(SignedPolicyAssertions.readDEREntitlements)
        if let xml {
            let decodedXML = try decodedEntitlementPlist(Data(xml.dropFirst(8)))
            guard decodedDER.map({ $0 == decodedXML }) ?? true else { throw InspectionReadError.malformed }
            return decodedXML
        }
        return try decodedDER ?? ProvisioningEntitlements(entries: [])
    }

    private func withRegularFile<Result>(_ path: String, in root: Int32, size: Int, check: () throws -> Void,
                                         read: (Int32) throws -> Result) throws -> Result {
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
        let result = try read(input)
        var final = stat()
        guard fstat(input, &final) == 0, final.st_size == info.st_size,
              final.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              final.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              final.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              final.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
            throw InspectionReadError.changed
        }
        return result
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
    let usageKeys: Set<CatalogText>

    init(_ data: Data, location: String, inspectPermissions: Bool) throws {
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
        let keys = inspectPermissions ? plist.keys.filter { key in
            guard let range = key.range(of: "UsageDescription"), range.lowerBound != key.startIndex else { return false }
            return key[..<range.lowerBound] != "NS"
        } : []
        guard keys.count <= SourceApplication.maximumPermissions else { throw InspectionReadError.malformed }
        usageKeys = Set(try keys.map { try CatalogText($0, maximumUTF8Count: 512) })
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

extension BundleManifestInspector {
    /// An admitted executable decoder can supply the architecture types of a validated image.
    /// Without it, the built-in diagnostic view handles the existing signed layout profile.
    public typealias InspectExecutable = @Sendable (Data, @Sendable () throws -> Void) throws -> [UInt32]
    public typealias AdmitPreview = @Sendable (ManifestResource, BundleDiagnosticBinding) throws -> Bool

    public func inspectDiagnosticResource(
        _ original: OriginalPayloadLease, selection: BundleDiagnosticSelection, policy: ArchivePolicy,
        executable: InspectExecutable? = nil, admitPreview: @escaping AdmitPreview = { _, _ in false }
    ) async throws -> BundleDiagnosticReading {
        try await inspectArchive(original, policy: policy) { inventory, root, input, check in
            let metadata = try inventory.metadata(at: root, input: input, policy: policy,
                                                  inspectPermissions: false, check: check).metadata
            return try inventory.diagnosticResource(selection, metadata: metadata, at: root, input: input,
                policy: policy, executable: executable, admitPreview: admitPreview, check: check)
        }
    }
}

private extension InspectionInventory {
    func diagnosticResource(
        _ selection: BundleDiagnosticSelection, metadata: BundleMetadata, at root: URL, input: ArtifactLease,
        policy: ArchivePolicy, executable: BundleManifestInspector.InspectExecutable?,
        admitPreview: BundleManifestInspector.AdmitPreview, check: @Sendable () throws -> Void
    ) throws -> BundleDiagnosticReading {
        let targetPath = selection.target ?? mainPath
        guard let target = metadata.manifest.targets.first(where: { $0.path == targetPath }) else {
            throw inspectionFailure(input, .unavailable)
        }
        let binding = BundleDiagnosticBinding(lease: input, manifestID: metadata.manifest.id, selection: selection)
        let path: String
        let expected: ByStoreDomain.SHA256Digest
        switch selection.resource {
        case .information:
            guard let propertyList = metadataFiles[target.path.rawValue] else {
                throw inspectionFailure(input, .unavailable)
            }
            path = propertyList.resource
            expected = target.infoPlistDigest
        case .executable, .entitlements:
            path = target.executablePath.rawValue
            expected = target.executableDigest
        case .codeResources:
            path = target.path.rawValue + "/_CodeSignature/CodeResources"
            guard let resource = target.resources.first(where: { $0.path.rawValue == path }) else {
                throw inspectionFailure(input, .unavailable)
            }
            expected = resource.digest
        case .preview(let choice):
            guard let resource = target.resources.first(where: { $0.path == choice }),
                  try admitPreview(resource, binding) else { throw inspectionFailure(input, .userRejected) }
            path = choice.rawValue
            expected = resource.digest
        }
        guard let size = regular[path], size > 0, UInt64(size) <= policy.streamingBufferBytes else {
            throw inspectionFailure(input, .invalidInput)
        }

        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw InspectionReadError.changed }
        defer { _ = close(descriptor) }
        var bytes = Data()
        try readFile(path, in: descriptor, size: size, policy: policy, check: check) { bytes.append($0) }
        guard expected.bytes == Data(SHA256.hash(data: bytes)) else { throw InspectionReadError.changed }
        try check()

        let projection = ResourceProjection(binding: binding)
        switch selection.resource {
        case .information: return try projection.information(bytes)
        case .codeResources: return try projection.codeResources(bytes)
        case .entitlements: return try projection.entitlements(bytes, check: check)
        case .executable:
            let values: [UInt32]
            let key: String
            if let executable {
                values = try executable(bytes, check)
                key = "architectureTypes"
            } else {
                values = try SignedExecutable(bytes, check: check).slices.map(\.fileType)
                key = "signedFileTypes"
            }
            guard (1...64).contains(values.count) else { throw InspectionReadError.malformed }
            return BundleDiagnosticReading(binding: binding, fields: [
                projection.field("sliceCount", .integer(Int64(values.count))),
                projection.field(key, .list(values.enumerated().map {
                    projection.field(String($0.offset), .integer(Int64($0.element)))
                }))
            ])
        case .preview:
            return try projection.preview(bytes)
        }
    }
}

private struct ResourceProjection {
    let binding: BundleDiagnosticBinding

    func field(_ key: String, _ value: BundleDiagnosticField.Value,
               release: BundleDiagnosticField.Release = .publicDiagnostic) -> BundleDiagnosticField {
        .init(binding: binding, key: key, release: release, value: value)
    }

    func information(_ bytes: Data) throws -> BundleDiagnosticReading {
        let plist = try dictionary(bytes)
        var fields: [BundleDiagnosticField] = []
        let versionKeys = ["CFBundleShortVersionString", "CFBundleVersion", "MinimumOSVersion"]
        for key in versionKeys {
            guard let raw = plist[key] else { continue }
            if let value = raw as? String, (1...128).contains(value.utf8.count),
               value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
                fields.append(field(key, .text(value)))
            } else {
                fields.append(field(key, .withheld, release: .unclassified))
            }
        }
        if let platforms = plist["CFBundleSupportedPlatforms"] {
            if let values = platforms as? [String], values.count <= 8,
               values.allSatisfy({ $0 == "iPhoneOS" || $0 == "iPhoneSimulator" }) {
                fields.append(field("CFBundleSupportedPlatforms", .list(values.enumerated().map {
                    field(String($0.offset), .text($0.element))
                })))
            } else {
                fields.append(field("CFBundleSupportedPlatforms", .withheld, release: .unclassified))
            }
        }
        if plist["CFBundleIdentifier"] != nil {
            fields.append(field("CFBundleIdentifier", .withheld, release: .privateValue))
        }
        let known = Set(versionKeys + ["CFBundleSupportedPlatforms", "CFBundleIdentifier", "CFBundleExecutable"])
        if plist.keys.contains(where: { !known.contains($0) }) {
            fields.append(field("otherProperties", .withheld, release: .unclassified))
        }
        return .init(binding: binding, fields: fields)
    }

    func codeResources(_ bytes: Data) throws -> BundleDiagnosticReading {
        let plist = try dictionary(bytes)
        let sections = ["files", "files2", "rules", "rules2"]
        var fields: [BundleDiagnosticField] = []
        for name in sections {
            guard let raw = plist[name] else { continue }
            guard let entries = raw as? [String: Any], entries.count <= ArchivePolicy.maximumEntries else {
                throw InspectionReadError.malformed
            }
            fields.append(field(name + "Count", .integer(Int64(entries.count))))
        }
        if plist.keys.contains(where: { !sections.contains($0) }) {
            fields.append(field("otherResources", .withheld, release: .unclassified))
        }
        return .init(binding: binding, fields: fields)
    }

    func entitlements(_ bytes: Data, check: () throws -> Void) throws -> BundleDiagnosticReading {
        let parsed = try SignedExecutable(bytes, check: check)
        var same: ProvisioningEntitlements?
        for slice in parsed.slices {
            try check()
            let xml = slice.specialBlobs[5]
            let der = slice.specialBlobs[7]
            let entries: [ProvisioningEntitlement]
            if let xml {
                guard xml.count <= ProvisioningEntitlements.maximumEncodedBytes * 4 else {
                    throw InspectionReadError.malformed
                }
                entries = try decodedEntitlementPlist(Data(xml.dropFirst(8))).entries
            } else {
                entries = []
            }
            let expected = try ProvisioningEntitlements(entries: entries)
            guard try SignedPolicyAssertions.verifyEntitlements(xml: xml, der: der, expected: expected),
                  same.map({ $0 == expected }) ?? true else { throw InspectionReadError.malformed }
            same = expected
        }
        let entries = same?.entries ?? []
        var fields = [field("entitlementCount", .integer(Int64(entries.count)))]
        if let debug = entries.first(where: { $0.key == "get-task-allow" }), case .boolean(let allowed) = debug.value {
            fields.append(field("get-task-allow", .flag(allowed)))
        }
        if entries.contains(where: { $0.key != "get-task-allow" }) {
            fields.append(field("otherEntitlements", .withheld, release: .protectedValue))
        }
        return .init(binding: binding, fields: fields)
    }

    func preview(_ bytes: Data) throws -> BundleDiagnosticReading {
        let format: BundleDiagnosticPreview.Format
        if bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            format = .png
        } else if bytes.starts(with: [255, 216, 255]) {
            format = .jpeg
        } else if bytes.starts(with: Data("%PDF-".utf8)) {
            format = .pdf
        } else {
            throw inspectionFailure(binding.lease, .unavailable)
        }
        return .init(binding: binding, fields: [], preview: .init(binding: binding, format: format, bytes: bytes))
    }

    private func dictionary(_ bytes: Data) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
            throw InspectionReadError.malformed
        }
        return plist
    }
}

private func decodedEntitlementPlist(_ data: Data) throws -> ProvisioningEntitlements {
    guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          plist.count <= ProvisioningEntitlements.maximumEntries else { throw InspectionReadError.malformed }
    let entries = try plist.map { key, value in
        try ProvisioningEntitlement(key: key, value: entitlementValue(value))
    }
    return try ProvisioningEntitlements(entries: entries)
}

private func entitlementValue(_ value: Any) throws -> ProvisioningEntitlementValue {
    if let string = value as? String { return .string(string) }
    if let list = value as? [String] { return .strings(list) }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return .boolean(number.boolValue) }
        if !["f", "d"].contains(String(cString: number.objCType)), let integer = number as? Int64 {
            return .integer(integer)
        }
    }
    throw InspectionReadError.malformed
}
