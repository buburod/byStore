import ByStoreDomain
import Darwin
import Foundation
import ZIPFoundation

/// Reads only the granted object and descriptor-relative children of a selected app.
/// Directory inputs use one private, stored IPA representation for the existing M17
/// immutable-file contract. Symbolic links are captured as text for archive validation.
enum LocalArtifactCapture {
    static func capture(_ url: URL, in writer: ArchiveStageWriter, limit: UInt64,
                        policy: ArchivePolicy, check: () throws -> Void) throws -> String {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ArchiveStageIOError.changedObject }
        defer { _ = close(descriptor) }
        let info = try status(descriptor)
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            guard info.st_size > 0, UInt64(info.st_size) <= limit else { throw ZIPPreflightError.exceedsPolicy }
            try writer.file("input", executable: false) { output in
                var offset: Int64 = 0
                while offset < info.st_size {
                    try check()
                    let count = min(Int(info.st_size - offset), Int(policy.streamingBufferBytes))
                    let chunk = try read(descriptor, count: count, offset: offset)
                    try ArchiveStageWriter.writeAll(chunk, to: output, checkpoint: check)
                    offset += Int64(count)
                }
                try unchanged(info, descriptor: descriptor)
            }
            return "ipa"
        case S_IFDIR:
            let name = url.lastPathComponent
            guard name.hasSuffix(".app"), name.count > 4 else { throw ZIPPreflightError.invalidPath }
            guard let emptyArchive = try Archive(accessMode: .create).data else { throw ArchiveStageIOError.storage }
            try writer.file("input", executable: false) { output in
                try ArchiveStageWriter.writeAll(emptyArchive, to: output, checkpoint: check)
            }
            let output = writer.url.appendingPathComponent("input")
            let archive = try Archive(url: output, accessMode: .update)
            var capture = DirectoryArchive(archive: archive, output: output, limit: limit, policy: policy)
            let path = "Payload/" + name
            try capture.add(path: path + "/", type: .directory, info: info, count: 0, check: check) { _, _ in Data() }
            try capture.appendDirectory(descriptor, info: info, at: path, check: check)
            try unchanged(info, descriptor: descriptor)
            return "app-directory"
        default:
            throw ZIPPreflightError.invalidPath
        }
    }

    private struct DirectoryArchive {
        let archive: Archive
        let output: URL
        let limit: UInt64
        let policy: ArchivePolicy
        var entries: UInt64 = 0
        var expanded: UInt64 = 0
        var centralDirectoryBound: UInt64 = 0

        mutating func appendDirectory(_ descriptor: Int32, info: stat, at path: String, check: () throws -> Void) throws {
            let names = try directoryNames(descriptor, limit: policy.entryCount - entries, check: check)
            for name in names {
                try check()
                let entry = path + "/" + name
                var identified = stat()
                guard fstatat(descriptor, name, &identified, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw ArchiveStageIOError.changedObject
                }
                switch identified.st_mode & S_IFMT {
                case S_IFDIR, S_IFREG:
                    let isDirectory = identified.st_mode & S_IFMT == S_IFDIR
                    let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (isDirectory ? O_DIRECTORY : 0)
                    let child = openat(descriptor, name, flags)
                    guard child >= 0 else { throw ArchiveStageIOError.changedObject }
                    defer { _ = close(child) }
                    try unchanged(identified, descriptor: child)
                    if isDirectory {
                        try add(path: entry + "/", type: .directory, info: identified, count: 0, check: check) { _, _ in Data() }
                        try appendDirectory(child, info: identified, at: entry, check: check)
                    } else {
                        guard identified.st_nlink == 1 else { throw ZIPPreflightError.invalidPath }
                        try add(path: entry, type: .file, info: identified, count: identified.st_size, check: check) { offset, count in
                            try read(child, count: count, offset: offset)
                        }
                    }
                    try unchanged(identified, descriptor: child)
                case S_IFLNK:
                    var buffer = [UInt8](repeating: 0, count: Int(policy.pathUTF8Bytes) + 1)
                    let count = buffer.withUnsafeMutableBytes { raw in
                        readlinkat(descriptor, name, raw.baseAddress!.assumingMemoryBound(to: CChar.self), raw.count)
                    }
                    guard count > 0, count < buffer.count else { throw ZIPPreflightError.invalidPath }
                    let data = Data(buffer.prefix(count))
                    var after = stat()
                    guard fstatat(descriptor, name, &after, AT_SYMLINK_NOFOLLOW) == 0, same(identified, after) else {
                        throw ArchiveStageIOError.changedObject
                    }
                    try add(path: entry, type: .symlink, info: identified, count: Int64(count), check: check) { offset, size in
                        guard offset == 0, size == count else { throw ArchiveStageIOError.changedObject }
                        return data
                    }
                default:
                    throw ZIPPreflightError.invalidPath
                }
            }
            try unchanged(info, descriptor: descriptor)
        }

        mutating func add(path: String, type: Entry.EntryType, info: stat, count: Int64, check: () throws -> Void,
                          provide: (Int64, Int) throws -> Data) throws {
            try check()
            let normalized = type == .directory ? String(path.dropLast()) : path
            let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
            guard UInt64(path.utf8.count) <= policy.pathUTF8Bytes,
                  UInt64(components.count) <= policy.pathDepth,
                  components.allSatisfy({ part in
                      !part.isEmpty && part != "." && part != ".." && part.utf8.count <= NAME_MAX
                          && !part.contains("\\") && !part.contains(":")
                          && !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                  }),
                  entries < policy.entryCount, count >= 0,
                  UInt64(count) <= policy.singleEntryExpandedBytes,
                  UInt64(count) <= policy.totalExpandedBytes - expanded else {
                throw ZIPPreflightError.exceedsPolicy
            }
            // The engine loads the existing central directory during each append.
            // Bound that allocation by the accepted maximum streaming buffer. Include
            // the maximum ZIP64 extra data used by the engine's central header.
            let centralHeader = 46 + UInt64(path.utf8.count) + 32
            guard centralHeader <= ArchivePolicy.maximumStreamingBufferBytes - centralDirectoryBound else {
                throw ZIPPreflightError.exceedsPolicy
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
            guard let size = (attributes[.size] as? NSNumber)?.uint64Value, size <= limit else {
                throw ZIPPreflightError.exceedsPolicy
            }
            // Stored local/central headers require 76 bytes plus each path twice.
            // These are lower bounds; ZIP64 extra fields are also checked on the actual output.
            let overhead = 76 + 2 * UInt64(path.utf8.count)
            guard overhead <= limit - size, UInt64(count) <= limit - size - overhead else {
                throw ZIPPreflightError.exceedsPolicy
            }
            let executable = info.st_mode & 0o111 != 0
            let permissions: UInt16 = type == .directory || executable ? 0o700 : 0o600
            try archive.addEntry(with: path, type: type, uncompressedSize: count,
                modificationDate: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)),
                permissions: permissions, compressionMethod: .none, bufferSize: Int(policy.streamingBufferBytes)) { offset, amount in
                    try check()
                    return try provide(offset, amount)
                }
            centralDirectoryBound += centralHeader
            entries += 1
            expanded += UInt64(count)
        }
    }

    private static func directoryNames(_ descriptor: Int32, limit: UInt64, check: () throws -> Void) throws -> [String] {
        let duplicate = dup(descriptor)
        guard duplicate >= 0 else { throw ArchiveStageIOError.storage }
        guard let directory = fdopendir(duplicate) else {
            _ = close(duplicate)
            throw ArchiveStageIOError.storage
        }
        defer { _ = closedir(directory) }
        var names: [String] = []
        while true {
            try check()
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw ArchiveStageIOError.storage }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name, !name.isEmpty else { throw ZIPPreflightError.invalidPath }
            if name == "." || name == ".." { continue }
            guard names.count < limit else { throw ZIPPreflightError.exceedsPolicy }
            names.append(name)
        }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private static func status(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw ArchiveStageIOError.storage }
        return info
    }

    private static func same(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private static func unchanged(_ expected: stat, descriptor: Int32) throws {
        guard same(expected, try status(descriptor)) else { throw ArchiveStageIOError.changedObject }
    }

    private static func read(_ descriptor: Int32, count: Int, offset: Int64) throws -> Data {
        guard count >= 0, offset >= 0 else { throw ArchiveStageIOError.changedObject }
        if count == 0 { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var copied = 0
            while copied < bytes.count {
                let read = pread(descriptor, bytes.baseAddress!.advanced(by: copied), bytes.count - copied, offset + Int64(copied))
                if read < 0, errno == EINTR { continue }
                guard read > 0 else { throw ArchiveStageIOError.changedObject }
                copied += read
            }
        }
        return data
    }
}
