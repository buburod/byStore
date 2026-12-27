import ByStoreDomain
import CryptoKit
import Darwin
import Foundation

/// A confined extraction is borrowed exclusively by M08 for the duration of this
/// read. Link aliases are observed and checked as links, never followed.
final class SignedBundleFiles {
    enum Item {
        case regular(size: Int, device: dev_t, inode: ino_t)
        case link(String)
    }

    private let descriptor: Int32
    let items: [String: Item]

    init(root: URL, check: () throws -> Void) throws {
        let handle = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw SignedOutputError.changed }
        do {
            var entries: [String: Item] = [:]
            var remaining = ArchivePolicy.maximumEntries
            try Self.enumerate(handle, prefix: "", depth: 0, remaining: &remaining, entries: &entries, check: check)
            items = entries
            descriptor = handle
        } catch {
            _ = close(handle)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func read(_ path: String, limit: UInt64) throws -> Data {
        guard case .regular(let size, _, _)? = items[path], UInt64(size) <= limit else { throw SignedOutputError.changed }
        return try withFile(path) { file in
            var data = Data(count: size)
            try data.withUnsafeMutableBytes { destination in
                var offset = 0
                while offset < size {
                    let result = pread(file, destination.baseAddress?.advanced(by: offset), size - offset, off_t(offset))
                    if result < 0 && errno == EINTR { continue }
                    guard result > 0 else { throw SignedOutputError.changed }
                    offset += result
                }
            }
            return data
        }
    }

    func mapExecutable(_ path: String) throws -> Data {
        guard case .regular(let size, _, _)? = items[path], size >= 4,
              UInt64(size) <= ArchivePolicy.maximumEntryExpandedBytes else { throw SignedOutputError.changed }
        return try withFile(path) { file in
            guard let pointer = mmap(nil, size, PROT_READ, MAP_PRIVATE, file, 0), pointer != MAP_FAILED else {
                throw SignedOutputError.changed
            }
            return Data(bytesNoCopy: pointer, count: size, deallocator: .custom { pointer, count in
                _ = munmap(pointer, count)
            })
        }
    }

    func digest(_ path: String, check: () throws -> Void) throws -> Data {
        try withFile(path) { file in
            var hash = SHA256()
            var buffer = Data(count: 256 * 1_024)
            while true {
                try check()
                let result = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
                if result < 0 && errno == EINTR { continue }
                guard result >= 0 else { throw SignedOutputError.changed }
                if result == 0 { return Data(hash.finalize()) }
                hash.update(data: buffer.prefix(result))
            }
        }
    }

    private func withFile<T>(_ path: String, _ body: (Int32) throws -> T) throws -> T {
        guard case .regular(let size, let device, let inode)? = items[path] else { throw SignedOutputError.changed }
        let parts = path.split(separator: "/")
        guard let name = parts.last else { throw SignedOutputError.malformed }
        var parent = dup(descriptor)
        guard parent >= 0 else { throw SignedOutputError.changed }
        defer { _ = close(parent) }
        for directory in parts.dropLast() {
            let child = openat(parent, String(directory), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw SignedOutputError.changed }
            _ = close(parent)
            parent = child
        }
        let file = openat(parent, String(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw SignedOutputError.changed }
        defer { _ = close(file) }
        var before = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_dev == device, before.st_ino == inode, before.st_size == size, before.st_nlink == 1 else {
            throw SignedOutputError.changed
        }
        let result = try body(file)
        var after = stat()
        guard fstat(file, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec else { throw SignedOutputError.changed }
        return result
    }

    private static func enumerate(
        _ handle: Int32, prefix: String, depth: UInt64, remaining: inout UInt64,
        entries: inout [String: Item], check: () throws -> Void
    ) throws {
        guard depth <= ArchivePolicy.maximumPathDepth else { throw SignedOutputError.malformed }
        let copy = dup(handle)
        guard copy >= 0 else { throw SignedOutputError.changed }
        guard let stream = fdopendir(copy) else {
            _ = close(copy)
            throw SignedOutputError.changed
        }
        defer { closedir(stream) }
        while true {
            try check()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw SignedOutputError.changed }
                return
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix(length), encoding: .utf8)
            }
            guard let name else { throw SignedOutputError.malformed }
            if name == "." || name == ".." { continue }
            guard remaining > 0 else { throw SignedOutputError.malformed }
            remaining -= 1
            let path = prefix + name
            _ = try BundleRelativePath(rawValue: path)
            var identity = stat()
            guard fstatat(handle, name, &identity, AT_SYMLINK_NOFOLLOW) == 0 else { throw SignedOutputError.changed }
            switch identity.st_mode & S_IFMT {
            case S_IFDIR:
                let directory = openat(handle, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard directory >= 0 else { throw SignedOutputError.changed }
                defer { _ = close(directory) }
                try enumerate(directory, prefix: path + "/", depth: depth + 1, remaining: &remaining,
                              entries: &entries, check: check)
            case S_IFREG:
                guard identity.st_nlink == 1, let size = Int(exactly: identity.st_size), size >= 0 else {
                    throw SignedOutputError.changed
                }
                entries[path] = .regular(size: size, device: identity.st_dev, inode: identity.st_ino)
            case S_IFLNK:
                var bytes = [UInt8](repeating: 0, count: 4_096)
                let length = bytes.withUnsafeMutableBytes {
                    readlinkat(handle, name, $0.baseAddress?.assumingMemoryBound(to: CChar.self), $0.count)
                }
                guard length > 0, length < bytes.count,
                      let target = String(bytes: bytes.prefix(length), encoding: .utf8) else { throw SignedOutputError.changed }
                entries[path] = .link(target)
            default: throw SignedOutputError.changed
            }
        }
    }
}
