import ByStoreWidgetShared
import CryptoKit
import Darwin
import Foundation

/// Copies only the roots supplied with an admitted helper lease. Both capture and
/// restore preparation write a new candidate. Publication is an M12 decision.
struct ContainerCopyEngine {
    typealias Transfer = HelperTransferDTO

    enum CopyFailure: Error, Equatable, Sendable {
        case wrongGrant, invalidLayout, changedSource, candidateExists, inputOutput, limit, verification
    }

    struct Limits: Sendable {
        let bytes: UInt64
        let entries: Int

        init(bytes: UInt64 = 32 * 1_024 * 1_024 * 1_024, entries: Int = 500_000) {
            self.bytes = min(bytes, 32 * 1_024 * 1_024 * 1_024)
            self.entries = min(max(entries, 0), 500_000)
        }
    }

    enum Source: Sendable {
        case containers([String: URL])
        case retained(URL, Transfer.ManifestReceipt)
    }

    /// The resolver obtains these locations from the current authorized container
    /// context. Neither the wire message nor a stored manifest supplies locations.
    struct Grant: Sendable {
        let binding: Transfer.Binding
        let roots: [String]
        let source: Source
        let stagingDirectory: URL
    }

    struct Entry: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case directory, file }
        let root: String
        let path: String
        let kind: Kind
        let bytes: UInt64
        let digest: String?
        let mode: UInt16
    }

    struct Omission: Codable, Equatable, Sendable {
        enum Reason: String, Codable, Sendable { case hidden, inbox, unsupportedType, unsafeLink, unreadable }
        let root: String
        let path: String
        let reason: Reason
        let byteCount: UInt64?

        var excludedByPolicy: Bool { reason == .hidden || reason == .inbox }
    }

    struct Manifest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let schemaVersion: UInt16
        let binding: Transfer.Binding
        let backupRecordID: UUID
        let roots: [String]
        var entries: [Entry]
        var omissions: [Omission]
        var totalBytes: UInt64

        var complete: Bool { omissions.allSatisfy(\.excludedByPolicy) }
        var description: String { "ContainerCopyManifest(<redacted>)" }
        var debugDescription: String { description }
    }

    struct Capture: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let manifest: Manifest
        let receipt: Transfer.ManifestReceipt

        var description: String { "ContainerCopyCapture(<redacted>)" }
        var debugDescription: String { description }
    }

    func stage(
        _ admission: HelperRequestRouter.Admission, grant: Grant, limits: Limits = Limits(),
        checkCurrent: () throws -> Void
    ) throws -> Capture {
        let request = admission.request
        guard request.binding == grant.binding else { throw CopyFailure.wrongGrant }
        let roots = try validateRoots(grant.roots, transferGroup: request.binding.transferGroupID)
        try checkCurrent()
        let input: [String: Directory]
        let retained: Manifest?
        switch (request.action, grant.source) {
        case (.backup, .containers(let locations)):
            guard Set(locations.keys) == Set(roots) else { throw CopyFailure.wrongGrant }
            input = try locations.mapValues(Directory.init(location:))
            retained = nil
        case (.restore, .retained(let location, let expected)):
            let root = try Directory(location: location)
            let previous = try verifiedManifest(
                in: root, expected: expected, roots: roots, limits: limits, checkCurrent: checkCurrent
            )
            guard previous.complete, previous.binding.installationID == request.binding.installationID else {
                throw CopyFailure.wrongGrant
            }
            input = try openLayout(in: root, roots: roots, checkCurrent: checkCurrent)
            retained = previous
        default:
            throw CopyFailure.wrongGrant
        }

        let staging = try Directory(location: grant.stagingDirectory)
        let stagedLocation = try staging.physicalPath()
        var seen = Set<String>()
        for directory in input.values {
            let path = try directory.physicalPath()
            guard seen.insert(path).inserted, !contains(stagedLocation, path), !contains(path, stagedLocation) else {
                throw CopyFailure.wrongGrant
            }
        }
        try checkCurrent()
        let candidate = try staging.create("candidate", existing: .candidateExists)
        let destinations = try createLayout(in: candidate, roots: roots)
        var manifest = Manifest(schemaVersion: 1, binding: request.binding, backupRecordID: request.backupRecordID,
                                roots: roots, entries: [], omissions: retained?.omissions ?? [], totalBytes: 0)
        var remaining = Int(Transfer.maximumManifestBytes) - (try encode(manifest)).count
        var visited = manifest.omissions.count
        for name in roots {
            guard let source = input[name], let destination = destinations[name] else { throw CopyFailure.invalidLayout }
            try visit(source, destination: destination, root: name, path: "", depth: 0,
                      requireSafeEntries: retained != nil, limits: limits, visited: &visited,
                      remaining: &remaining, manifest: &manifest, checkCurrent: checkCurrent)
        }
        if let retained, manifest.entries != retained.entries || manifest.totalBytes != retained.totalBytes {
            throw CopyFailure.changedSource
        }
        let bytes = try encode(manifest)
        guard bytes.count <= Transfer.maximumManifestBytes else { throw CopyFailure.limit }
        try checkCurrent()
        let output = try candidate.createFile("manifest.json")
        try output.writeAll(bytes)
        try output.sync()
        try candidate.file.sync()
        let receipt = try Transfer.ManifestReceipt(
            backupRecordID: request.backupRecordID, digest: hex(SHA256.hash(data: bytes)), byteCount: UInt64(bytes.count)
        )
        let readBack = try verifiedManifest(
            in: candidate, expected: receipt, roots: roots, limits: limits, checkCurrent: checkCurrent
        )
        guard readBack == manifest, same(try candidate.file.status(), try staging.status("candidate")) else {
            throw CopyFailure.verification
        }
        return Capture(manifest: readBack, receipt: receipt)
    }

    private func verifiedManifest(
        in directory: Directory, expected: Transfer.ManifestReceipt, roots: [String], limits: Limits,
        checkCurrent: () throws -> Void
    ) throws -> Manifest {
        try checkCurrent()
        let before = try directory.file.status()
        let metadata = try directory.openFile("manifest.json")
        let identity = try metadata.status()
        guard identity.st_nlink == 1, kind(identity) == S_IFREG,
              identity.st_size == expected.byteCount,
              expected.schemaVersion == 1, expected.byteCount > 0,
              expected.byteCount <= Transfer.maximumManifestBytes else { throw CopyFailure.verification }
        let bytes = try metadata.readExactly(Int(expected.byteCount), checkCurrent: checkCurrent)
        guard same(identity, try metadata.status()), same(identity, try directory.status("manifest.json")),
              hex(SHA256.hash(data: bytes)) == expected.digest,
              let expectedTree = try? JSONDecoder().decode(Manifest.self, from: bytes),
              expectedTree.schemaVersion == 1, expectedTree.backupRecordID == expected.backupRecordID,
              expectedTree.roots == roots, try encode(expectedTree) == bytes else {
            throw CopyFailure.verification
        }
        guard expectedTree.omissions.count <= limits.entries,
              expectedTree.entries.count <= limits.entries - expectedTree.omissions.count else { throw CopyFailure.limit }
        let grantedRoots = Set(roots)
        for omission in expectedTree.omissions {
            try checkCurrent()
            guard grantedRoots.contains(omission.root), validPath(omission.path) else { throw CopyFailure.verification }
        }
        let layout = try openLayout(in: directory, roots: roots, checkCurrent: checkCurrent)
        var seen = expectedTree
        seen.entries = []
        seen.totalBytes = 0
        var visited = seen.omissions.count
        var remaining = Int(Transfer.maximumManifestBytes) - (try encode(seen)).count
        for name in roots {
            guard let source = layout[name] else { throw CopyFailure.verification }
            try visit(source, destination: nil, root: name, path: "", depth: 0,
                      requireSafeEntries: true, limits: limits, visited: &visited,
                      remaining: &remaining, manifest: &seen, checkCurrent: checkCurrent)
        }
        try checkCurrent()
        guard seen == expectedTree, same(before, try directory.file.status()),
              same(identity, try metadata.status()), same(identity, try directory.status("manifest.json")) else {
            throw CopyFailure.verification
        }
        return seen
    }

    private func visit(
        _ source: Directory, destination: Directory?, root: String, path: String, depth: Int,
        requireSafeEntries: Bool, limits: Limits, visited: inout Int, remaining: inout Int,
        manifest: inout Manifest, checkCurrent: () throws -> Void
    ) throws {
        try checkCurrent()
        let original = try source.file.status()
        let names = try source.names(maximum: limits.entries - visited, checkCurrent: checkCurrent)
        var unique = Set<String>()
        for name in names {
            try checkCurrent()
            guard visited < limits.entries else { throw CopyFailure.limit }
            visited += 1
            let relative = path.isEmpty ? name : path + "/" + name
            guard depth < 64, validPath(relative), unique.insert(collisionKey(name)).inserted else {
                throw CopyFailure.invalidLayout
            }
            let info = try source.status(name)
            let format = kind(info)
            let omission: Omission.Reason?
            if !requireSafeEntries && name.hasPrefix(".") {
                omission = .hidden
            } else if !requireSafeEntries && root == "App/Documents" && path.isEmpty && name == "Inbox" {
                omission = .inbox
            } else if format == S_IFLNK || (format == S_IFREG && info.st_nlink != 1) {
                omission = .unsafeLink
            } else if format != S_IFREG && format != S_IFDIR {
                omission = .unsupportedType
            } else {
                omission = nil
            }
            if let omission {
                guard !requireSafeEntries else { throw CopyFailure.verification }
                let measuredBytes = format == S_IFREG ? UInt64(exactly: info.st_size) : nil
                let row = Omission(root: root, path: relative, reason: omission, byteCount: measuredBytes)
                try debit(row, first: manifest.omissions.isEmpty, remaining: &remaining)
                manifest.omissions.append(row)
                continue
            }
            let entry: Entry
            if format == S_IFDIR {
                let child = try source.openDirectory(name)
                guard child.device == source.device, same(info, try child.file.status()) else {
                    throw CopyFailure.changedSource
                }
                let output = try destination?.create(name)
                entry = Entry(root: root, path: relative, kind: .directory, bytes: 0, digest: nil,
                              mode: destination == nil ? mode(info) : 0o700)
                try debit(entry, first: manifest.entries.isEmpty, remaining: &remaining)
                manifest.entries.append(entry)
                try visit(child, destination: output, root: root, path: relative, depth: depth+1,
                          requireSafeEntries: requireSafeEntries, limits: limits, visited: &visited,
                          remaining: &remaining, manifest: &manifest, checkCurrent: checkCurrent)
                guard same(info, try source.status(name)) else { throw CopyFailure.changedSource }
                try output?.file.sync()
            } else {
                guard info.st_size >= 0, UInt64(info.st_size) <= 8 * 1_024 * 1_024 * 1_024,
                      UInt64(info.st_size) <= limits.bytes - manifest.totalBytes else { throw CopyFailure.limit }
                let file: Descriptor
                do { file = try source.openFile(name) }
                catch CopyFailure.inputOutput where !requireSafeEntries {
                    let row = Omission(root: root, path: relative, reason: .unreadable, byteCount: UInt64(info.st_size))
                    try debit(row, first: manifest.omissions.isEmpty, remaining: &remaining)
                    manifest.omissions.append(row)
                    continue
                }
                guard info.st_dev == source.device, same(info, try file.status()) else { throw CopyFailure.changedSource }
                let output = try destination?.createFile(name)
                let digest = try file.digest(byteCount: UInt64(info.st_size), copyingTo: output, checkCurrent: checkCurrent)
                guard same(info, try file.status()), same(info, try source.status(name)) else { throw CopyFailure.changedSource }
                try output?.sync()
                entry = Entry(root: root, path: relative, kind: .file, bytes: UInt64(info.st_size),
                              digest: digest, mode: destination == nil ? mode(info) : 0o600)
                try debit(entry, first: manifest.entries.isEmpty, remaining: &remaining)
                manifest.totalBytes += entry.bytes
                manifest.entries.append(entry)
            }
        }
        guard same(original, try source.file.status()) else { throw CopyFailure.changedSource }
    }

    private func validateRoots(_ roots: [String], transferGroup: String) throws -> [String] {
        let ordered = roots.sorted()
        guard Set(roots).count == roots.count, roots.count <= 2 + 128 + 256 * 128,
              roots.contains("App/Documents"), roots.contains("App/Library") else { throw CopyFailure.wrongGrant }
        var groups = Set<String>()
        for root in ordered where root != "App/Documents" && root != "App/Library" {
            let parts = root.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "Groups", validComponent(String(parts[1])),
                  collisionKey(String(parts[1])) != collisionKey(transferGroup),
                  groups.insert(collisionKey(String(parts[1]))).inserted else {
                throw CopyFailure.wrongGrant
            }
        }
        return ordered
    }

    private func createLayout(in root: Directory, roots: [String]) throws -> [String: Directory] {
        let app = try root.create("App")
        let groups = roots.count > 2 ? try root.create("Groups") : nil
        return try roots.reduce(into: [:]) { result, name in
            let pieces = name.split(separator: "/")
            guard let parent = pieces[0] == "App" ? app : groups else { throw CopyFailure.invalidLayout }
            result[name] = try parent.create(String(pieces[1]))
        }
    }

    private func openLayout(
        in root: Directory, roots: [String], checkCurrent: () throws -> Void
    ) throws -> [String: Directory] {
        let groups = roots.filter { $0.hasPrefix("Groups/") }.map { String($0.dropFirst(7)) }
        let names = groups.isEmpty ? ["App","manifest.json"] : ["App","Groups","manifest.json"]
        guard try root.names(maximum: names.count, checkCurrent: checkCurrent) == names else { throw CopyFailure.verification }
        let app = try root.openDirectory("App")
        guard try app.names(maximum: 2, checkCurrent: checkCurrent) == ["Documents","Library"] else { throw CopyFailure.verification }
        var result = ["App/Documents": try app.openDirectory("Documents"), "App/Library": try app.openDirectory("Library")]
        if !groups.isEmpty {
            let directory = try root.openDirectory("Groups")
            guard try directory.names(maximum: groups.count, checkCurrent: checkCurrent) == groups else { throw CopyFailure.verification }
            for name in groups { result["Groups/" + name] = try directory.openDirectory(name) }
        }
        guard result.values.allSatisfy({ $0.device == root.device }) else { throw CopyFailure.verification }
        return result
    }

    private func debit(_ row: some Encodable, first: Bool, remaining: inout Int) throws {
        let cost = try encode(row).count + (first ? 0 : 1)
        guard cost <= remaining else { throw CopyFailure.limit }
        remaining -= cost
    }
}

private typealias CopyFailure = ContainerCopyEngine.CopyFailure

private func validPath(_ value: String) -> Bool {
    guard !value.isEmpty, value.utf8.count <= 4_096 else { return false }
    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
    return parts.count <= 64 && parts.allSatisfy { validComponent(String($0)) }
}

private func validComponent(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 255 && value != "." && value != ".."
        && !value.contains("/") && !value.contains("\\") && !value.contains(":")
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func collisionKey(_ value: String) -> String {
    value.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
}

private func contains(_ parent: String, _ path: String) -> Bool {
    parent == path || path.hasPrefix(parent.hasSuffix("/") ? parent : parent + "/")
}

private func encode(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

private func kind(_ value: stat) -> mode_t { value.st_mode & S_IFMT }
private func mode(_ value: stat) -> UInt16 { UInt16(value.st_mode & 0o777) }

private func same(_ a: stat, _ b: stat) -> Bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink
        && a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
        && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
        && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
}

private final class Descriptor {
    let fd: Int32

    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw CopyFailure.inputOutput }
        self.fd = fd
    }

    deinit { Darwin.close(fd) }

    func status() throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw CopyFailure.inputOutput }
        return value
    }

    func sync() throws {
        guard fsync(fd) == 0 else { throw CopyFailure.inputOutput }
    }

    func readExactly(_ count: Int, checkCurrent: () throws -> Void) throws -> Data {
        var data = Data()
        var remaining = count
        while remaining != 0 {
            try checkCurrent()
            let next = try readChunk(min(remaining, 128 * 1_024))
            guard !next.isEmpty else { throw CopyFailure.changedSource }
            data.append(next)
            remaining -= next.count
        }
        return data
    }

    private func readChunk(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let amount = bytes.withUnsafeMutableBytes { memory in
            var got: Int
            repeat { got = Darwin.read(fd, memory.baseAddress, count) } while got < 0 && errno == EINTR
            return got
        }
        guard amount >= 0 else { throw CopyFailure.inputOutput }
        bytes.count = amount
        return bytes
    }

    func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { memory in
            var offset = 0
            while offset < memory.count {
                let wrote = Darwin.write(fd, memory.baseAddress!.advanced(by: offset), memory.count - offset)
                if wrote < 0 && errno == EINTR { continue }
                guard wrote > 0 else { throw CopyFailure.inputOutput }
                offset += wrote
            }
        }
    }

    func digest(byteCount: UInt64, copyingTo output: Descriptor?, checkCurrent: () throws -> Void) throws -> String {
        var remaining = byteCount
        var hasher = SHA256()
        while remaining > 0 {
            try checkCurrent()
            let bytes = try readChunk(Int(min(remaining, 128 * 1_024)))
            guard !bytes.isEmpty else { throw CopyFailure.changedSource }
            hasher.update(data: bytes)
            try output?.writeAll(bytes)
            remaining -= UInt64(bytes.count)
        }
        return hex(hasher.finalize())
    }
}

private struct Directory {
    let file: Descriptor
    let device: dev_t
    private static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    init(location: URL) throws {
        guard location.isFileURL, location.host?.isEmpty ?? true else { throw CopyFailure.wrongGrant }
        try self.init(Descriptor(open(location.path, Self.flags)))
    }

    init(_ file: Descriptor) throws {
        self.file = file
        let info = try file.status()
        guard kind(info) == S_IFDIR else { throw CopyFailure.invalidLayout }
        self.device = info.st_dev
    }

    func physicalPath() throws -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file.fd, F_GETPATH, &path) == 0 else { throw CopyFailure.inputOutput }
        return path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    func openDirectory(_ name: String) throws -> Directory {
        try Directory(Descriptor(openat(file.fd, name, Self.flags)))
    }

    func create(_ name: String, existing: CopyFailure = .invalidLayout) throws -> Directory {
        guard mkdirat(file.fd, name, 0o700) == 0 else {
            throw errno == EEXIST ? existing : CopyFailure.inputOutput
        }
        let result = try openDirectory(name)
        guard result.device == device else { throw CopyFailure.changedSource }
        try file.sync()
        return result
    }

    func openFile(_ name: String) throws -> Descriptor {
        try Descriptor(openat(file.fd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK))
    }

    func createFile(_ name: String) throws -> Descriptor {
        try Descriptor(openat(file.fd, name, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600))
    }

    func status(_ name: String) throws -> stat {
        var value = stat()
        guard fstatat(file.fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { throw CopyFailure.changedSource }
        return value
    }

    func names(maximum: Int, checkCurrent: () throws -> Void) throws -> [String] {
        let fd = openat(file.fd, ".", Self.flags)
        guard fd >= 0 else { throw CopyFailure.inputOutput }
        guard let directory = fdopendir(fd) else {
            Darwin.close(fd)
            throw CopyFailure.inputOutput
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            try checkCurrent()
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw CopyFailure.inputOutput }
                return names.sorted()
            }
            let length = Int(entry.pointee.d_namlen)
            let decoded = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name = decoded else { throw CopyFailure.invalidLayout }
            if name == "." || name == ".." { continue }
            guard names.count < maximum else { throw CopyFailure.limit }
            names.append(name)
        }
    }
}
