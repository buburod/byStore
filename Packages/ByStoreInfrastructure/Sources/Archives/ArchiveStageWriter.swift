import Darwin
import Foundation

enum ArchiveStageIOError: Error { case storage, changedObject, insufficientSpace }

public enum ArchiveStageFaultPoint: Sendable { case beforeFileOpen, afterFileClose, beforeDiscard }

/// One private extraction tree. Mutation is synchronous under the input borrow and the
/// adapter's exclusive job reservation. The descriptor identities survive pathname changes.
final class ArchiveStageWriter: @unchecked Sendable {
    let id: UUID
    let url: URL
    private let parent: Int32
    private let root: Int32
    private let identity: stat
    private let fault: (@Sendable (ArchiveStageFaultPoint, URL) -> Bool)?
    private var created: [(path: String, directory: Bool, identity: stat)] = []
    private var directoryIdentities: [String: stat] = [:]

    init(parentURL: URL, id: UUID, requiredBytes: UInt64,
         fault: (@Sendable (ArchiveStageFaultPoint, URL) -> Bool)?) throws {
        let parent = try Self.openAbsoluteDirectory(parentURL)
        let name = id.uuidString
        let url = parentURL.appendingPathComponent(name, isDirectory: true)
        var stats = statvfs()
        guard fstatvfs(parent, &stats) == 0 else {
            _ = close(parent)
            throw ArchiveStageIOError.storage
        }
        let (available, overflow) = UInt64(stats.f_bavail).multipliedReportingOverflow(by: UInt64(stats.f_frsize))
        guard overflow || requiredBytes <= available else {
            _ = close(parent)
            throw ArchiveStageIOError.insufficientSpace
        }
        guard mkdirat(parent, name, 0o700) == 0 else {
            _ = close(parent)
            throw ArchiveStageIOError.storage
        }
        var createdIdentity = stat()
        guard fstatat(parent, name, &createdIdentity, AT_SYMLINK_NOFOLLOW) == 0,
              (createdIdentity.st_mode & S_IFMT) == S_IFDIR else {
            _ = close(parent)
            throw ArchiveStageIOError.changedObject
        }
        let root = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var identity = stat()
        guard root >= 0, fstat(root, &identity) == 0, identity.st_dev == createdIdentity.st_dev,
              identity.st_ino == createdIdentity.st_ino else {
            if root >= 0 { _ = close(root) }
            if (try? Self.namedIdentity(parent, name: name, matches: createdIdentity)) == true {
                _ = unlinkat(parent, name, AT_REMOVEDIR)
            }
            _ = close(parent)
            throw ArchiveStageIOError.changedObject
        }
        self.id = id
        self.url = url
        self.parent = parent
        self.root = root
        self.identity = identity
        self.fault = fault
    }

    deinit {
        _ = close(root)
        _ = close(parent)
    }

    func protect() throws {
        guard try Self.namedIdentity(parent, name: id.uuidString, matches: identity), fchmod(root, 0o700) == 0 else {
            throw ArchiveStageIOError.changedObject
        }
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        var directory = url
        try directory.setResourceValues(resource)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: url.path)
        #endif
        guard try Self.namedIdentity(parent, name: id.uuidString, matches: identity) else {
            throw ArchiveStageIOError.changedObject
        }
    }

    func verifyRoot() throws {
        guard try Self.namedIdentity(parent, name: id.uuidString, matches: identity) else {
            throw ArchiveStageIOError.changedObject
        }
    }

    func directory(_ path: String) throws {
        try withParent(of: path) { descriptor, name in
            guard mkdirat(descriptor, name, 0o700) == 0 else { throw ArchiveStageIOError.storage }
            try record(path, descriptor: descriptor, name: name, directory: true)
        }
    }

    func file(_ path: String, executable: Bool, write: (Int32) throws -> Void) throws {
        if fault?(.beforeFileOpen, url) == true { throw ArchiveStageIOError.storage }
        try withParent(of: path) { descriptor, name in
            let file = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw ArchiveStageIOError.storage }
            do {
                var identity = stat()
                guard fstat(file, &identity) == 0, identity.st_nlink == 1 else { throw ArchiveStageIOError.changedObject }
                created.append((path, false, identity))
                try write(file)
                guard fchmod(file, executable ? 0o700 : 0o600) == 0, fsync(file) == 0 else {
                    throw ArchiveStageIOError.storage
                }
            } catch {
                _ = close(file)
                throw error
            }
            guard close(file) == 0, fault?(.afterFileClose, url) != true else { throw ArchiveStageIOError.storage }
        }
    }

    func link(_ path: String, target: String) throws {
        try withParent(of: path) { descriptor, name in
            guard symlinkat(target, descriptor, name) == 0 else { throw ArchiveStageIOError.storage }
            try record(path, descriptor: descriptor, name: name, directory: false)
        }
    }

    func seal(checkpoint: () throws -> Void) throws {
        for item in created.reversed() {
            try checkpoint()
            try withParent(of: item.path) { descriptor, name in
                guard try Self.namedIdentity(descriptor, name: name, matches: item.identity) else {
                    throw ArchiveStageIOError.changedObject
                }
                guard item.directory else { return }
                let directory = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directory >= 0 else { throw ArchiveStageIOError.changedObject }
                let synced = fsync(directory)
                let closed = close(directory)
                guard synced == 0, closed == 0 else { throw ArchiveStageIOError.storage }
            }
        }
        guard try Self.namedIdentity(parent, name: id.uuidString, matches: identity),
              fsync(root) == 0, fsync(parent) == 0 else { throw ArchiveStageIOError.changedObject }
    }

    /// Removes only the exact objects created by this invocation, in leaf-to-root order.
    /// Unrelated or substituted objects leave the stage quarantined for owner review.
    func discard() throws {
        guard fault?(.beforeDiscard, url) != true,
              try Self.namedIdentity(parent, name: id.uuidString, matches: identity) else {
            throw ArchiveStageIOError.changedObject
        }
        while let item = created.last {
            try withParent(of: item.path) { descriptor, name in
                guard try Self.namedIdentity(descriptor, name: name, matches: item.identity),
                      unlinkat(descriptor, name, item.directory ? AT_REMOVEDIR : 0) == 0 else {
                    throw ArchiveStageIOError.changedObject
                }
            }
            created.removeLast()
            if item.directory { directoryIdentities.removeValue(forKey: item.path) }
        }
        guard unlinkat(parent, id.uuidString, AT_REMOVEDIR) == 0, fsync(parent) == 0 else {
            throw ArchiveStageIOError.storage
        }
    }

    static func writeAll(_ data: Data, to descriptor: Int32, checkpoint: () throws -> Void) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try checkpoint()
                let count = Darwin.write(descriptor, base + offset, bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ArchiveStageIOError.storage }
                offset += count
            }
        }
    }

    private func record(_ path: String, descriptor: Int32, name: String, directory: Bool) throws {
        var identity = stat()
        guard fstatat(descriptor, name, &identity, AT_SYMLINK_NOFOLLOW) == 0,
              (identity.st_mode & S_IFMT) == (directory ? S_IFDIR : S_IFLNK) else {
            throw ArchiveStageIOError.changedObject
        }
        created.append((path, directory, identity))
        if directory { directoryIdentities[path] = identity }
    }

    private func withParent<Result>(of path: String, use: (Int32, String) throws -> Result) throws -> Result {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last else { throw ArchiveStageIOError.changedObject }
        var descriptor = root
        var prefix = ""
        defer { if descriptor != root { _ = close(descriptor) } }
        for component in components.dropLast() {
            if !prefix.isEmpty { prefix += "/" }
            prefix += component
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw ArchiveStageIOError.changedObject }
            var actual = stat()
            guard let registered = directoryIdentities[prefix], fstat(next, &actual) == 0,
                  actual.st_dev == registered.st_dev, actual.st_ino == registered.st_ino else {
                _ = close(next)
                throw ArchiveStageIOError.changedObject
            }
            if descriptor != root { _ = close(descriptor) }
            descriptor = next
        }
        return try use(descriptor, name)
    }

    private static func namedIdentity(_ directory: Int32, name: String, matches expected: stat) throws -> Bool {
        var current = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ArchiveStageIOError.changedObject
        }
        return current.st_dev == expected.st_dev && current.st_ino == expected.st_ino
    }

    private static func openAbsoluteDirectory(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw ArchiveStageIOError.changedObject }
        var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw ArchiveStageIOError.storage }
        for component in url.path.split(separator: "/") {
            guard component != ".", component != ".." else {
                _ = close(descriptor)
                throw ArchiveStageIOError.changedObject
            }
            let next = openat(descriptor, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            _ = close(descriptor)
            guard next >= 0 else { throw ArchiveStageIOError.changedObject }
            descriptor = next
        }
        return descriptor
    }
}
