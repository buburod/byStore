import ByStoreDomain
import CoreFoundation
import Darwin
import Foundation
import ZIPFoundation

enum ZIPPreflightError: Error {
    case malformed, exceedsPolicy, invalidPath, checksum
}

enum ArchiveMemberKind: Hashable {
    case file, directory, link
}

struct CheckedZIPMember {
    let path: String
    let kind: ArchiveMemberKind
    let method: UInt16
    let crc: UInt32
    let expanded: Int
    let compressed: Range<Int>
    let localRegion: Range<Int>
}

/// Checks offsets and metadata before the selected engine receives input. Offsets into the
/// borrowed mapping never outlive this synchronous scan.
struct ZIPArchivePreflight {
    private let bytes: UnsafeRawBufferPointer
    private let policy: ArchivePolicy
    private let checkpoint: () throws -> Void

    init(bytes: UnsafeRawBufferPointer, policy: ArchivePolicy, checkpoint: @escaping () throws -> Void) {
        self.bytes = bytes
        self.policy = policy
        self.checkpoint = checkpoint
    }

    func scan() throws -> [CheckedZIPMember] {
        guard bytes.count >= 22 else { throw ZIPPreflightError.malformed }
        guard UInt64(bytes.count) <= policy.compressedInputBytes else { throw ZIPPreflightError.exceedsPolicy }
        let directory = try findDirectory()
        var index = directory.range.lowerBound
        var members: [CheckedZIPMember] = []
        var compressedTotal: UInt64 = 0
        var expandedTotal: UInt64 = 0
        for _ in 0..<directory.count {
            try checkpoint()
            let (member, next) = try member(at: index, directory: directory.range)
            let (compressed, compressedOverflow) = compressedTotal.addingReportingOverflow(UInt64(member.compressed.count))
            let (expanded, expandedOverflow) = expandedTotal.addingReportingOverflow(UInt64(member.expanded))
            guard !compressedOverflow, !expandedOverflow, expanded <= policy.totalExpandedBytes else {
                throw ZIPPreflightError.exceedsPolicy
            }
            compressedTotal = compressed
            expandedTotal = expanded
            members.append(member)
            index = next
        }
        guard index == directory.range.upperBound else { throw ZIPPreflightError.malformed }
        let (maximumExpansion, overflow) = compressedTotal.multipliedReportingOverflow(by: policy.expansionRatio)
        guard !overflow, expandedTotal <= maximumExpansion else { throw ZIPPreflightError.exceedsPolicy }
        var previousEnd = 0
        for region in members.map(\.localRegion).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            try checkpoint()
            guard region.lowerBound >= previousEnd else { throw ZIPPreflightError.malformed }
            previousEnd = region.upperBound
        }
        return members
    }

    private func findDirectory() throws -> (count: Int, range: Range<Int>) {
        let newest = bytes.count - 22
        let oldest = max(0, newest - Int(UInt16.max))
        var end: Int?
        for offset in stride(from: newest, through: oldest, by: -1) {
            if offset & 0xFF == 0 { try checkpoint() }
            if try field(UInt32.self, at: offset) == 0x0605_4B50 {
                // The pinned engine selects the first signature found on this backward scan.
                // Reject an ambiguous trailer instead of letting it select another directory.
                end = offset
                break
            }
        }
        guard let end, try field(UInt16.self, at: end + 4) == 0,
              try field(UInt16.self, at: end + 6) == 0,
              try Int(field(UInt16.self, at: end + 20)) == bytes.count - end - 22 else {
            throw ZIPPreflightError.malformed
        }
        let diskEntries = try field(UInt16.self, at: end + 8)
        let legacyCount = try field(UInt16.self, at: end + 10)
        let legacySize = try field(UInt32.self, at: end + 12)
        let legacyStart = try field(UInt32.self, at: end + 16)
        let usesZIP64 = diskEntries == .max || legacyCount == .max || legacySize == .max || legacyStart == .max
        let locator = end - 20
        let hasLocator = locator >= 0 ? try field(UInt32.self, at: locator) == 0x0706_4B50 : false
        if hasLocator {
            return try checkedZIP64Directory(locator: locator, diskEntries: diskEntries, legacyCount: legacyCount,
                                             legacySize: legacySize, legacyStart: legacyStart)
        }
        guard diskEntries == legacyCount, !usesZIP64 else { throw ZIPPreflightError.malformed }
        return try directory(count: UInt64(legacyCount), start: UInt64(legacyStart), size: UInt64(legacySize), end: end)
    }

    private func checkedZIP64Directory(locator: Int, diskEntries: UInt16, legacyCount: UInt16,
                                       legacySize: UInt32, legacyStart: UInt32) throws -> (count: Int, range: Range<Int>) {
        let record = locator - 56
        guard record >= 0, try field(UInt32.self, at: locator + 4) == 0,
              try field(UInt64.self, at: locator + 8) == UInt64(record),
              try field(UInt32.self, at: locator + 16) == 1,
              try field(UInt32.self, at: record) == 0x0606_4B50,
              try field(UInt64.self, at: record + 4) == 44,
              try field(UInt32.self, at: record + 16) == 0, try field(UInt32.self, at: record + 20) == 0 else {
            throw ZIPPreflightError.malformed
        }
        let count = try field(UInt64.self, at: record + 32)
        let size = try field(UInt64.self, at: record + 40)
        let start = try field(UInt64.self, at: record + 48)
        guard try field(UInt64.self, at: record + 24) == count,
              diskEntries == .max || UInt64(diskEntries) == count,
              legacyCount == .max || UInt64(legacyCount) == count,
              legacySize == .max || UInt64(legacySize) == size,
              legacyStart == .max || UInt64(legacyStart) == start else { throw ZIPPreflightError.malformed }
        return try directory(count: count, start: start, size: size, end: record)
    }

    private func directory(count: UInt64, start: UInt64, size: UInt64, end: Int) throws -> (count: Int, range: Range<Int>) {
        guard count <= policy.entryCount else { throw ZIPPreflightError.exceedsPolicy }
        guard count <= size / 46, start <= UInt64(end), size == UInt64(end) - start else {
            throw ZIPPreflightError.malformed
        }
        return (Int(count), Int(start)..<end)
    }

    private func member(at start: Int, directory: Range<Int>) throws -> (CheckedZIPMember, Int) {
        guard try field(UInt32.self, at: start) == 0x0201_4B50,
              try field(UInt16.self, at: start + 34) == 0 else { throw ZIPPreflightError.malformed }
        let madeBy = try field(UInt16.self, at: start + 4)
        let version = try field(UInt16.self, at: start + 6)
        let flags = try field(UInt16.self, at: start + 8)
        let method = try field(UInt16.self, at: start + 10)
        guard method == 0 || method == 8,
              flags & ~UInt16(0x080E) == 0, method != 0 || flags & 6 == 0 else { throw ZIPPreflightError.malformed }
        let crc = try field(UInt32.self, at: start + 16)
        let compressed32 = try field(UInt32.self, at: start + 20)
        let expanded32 = try field(UInt32.self, at: start + 24)
        let lengths = try (field(UInt16.self, at: start + 28), field(UInt16.self, at: start + 30),
                           field(UInt16.self, at: start + 32))
        let local32 = try field(UInt32.self, at: start + 42)
        let nameStart = start + 46
        let extraStart = nameStart + Int(lengths.0)
        let extraEnd = extraStart + Int(lengths.1)
        let next = extraEnd + Int(lengths.2)
        guard lengths.0 > 0, next <= directory.upperBound else { throw ZIPPreflightError.malformed }
        guard UInt64(lengths.0) <= policy.pathUTF8Bytes else { throw ZIPPreflightError.exceedsPolicy }
        let name = try data(in: nameStart..<extraStart)
        let path = try decode(name, flags: flags)
        let attributes = try field(UInt32.self, at: start + 38)
        let kind = try memberKind(path: path, madeBy: madeBy, attributes: attributes)
        let metadata = try extras(extraStart..<extraEnd, name: name, path: path)
        var zip64Index = 0
        let expanded64 = try expandedSize(expanded32, extra: metadata, index: &zip64Index)
        let compressed64 = try expandedSize(compressed32, extra: metadata, index: &zip64Index)
        let local64 = try expandedSize(local32, extra: metadata, index: &zip64Index)
        guard expanded64 <= policy.singleEntryExpandedBytes,
              compressed64 <= policy.compressedInputBytes else { throw ZIPPreflightError.exceedsPolicy }
        guard let local = Int(exactly: local64), local < directory.lowerBound,
              method != 0 || compressed64 == expanded64,
              method != 8 || compressed64 > 0,
              kind != .directory || (compressed64 == 0 && expanded64 == 0 && crc == 0 && method == 0),
              kind != .link || (expanded64 > 0 && expanded64 <= policy.pathUTF8Bytes) else {
            throw ZIPPreflightError.malformed
        }
        let expanded = Int(expanded64)
        let (compressed, end) = try checkLocal(at: local, name: name, version: version, flags: flags, method: method,
            crc: crc, expanded: expanded, compressed: Int(compressed64), path: path,
            isZIP64: version >= 45 || metadata != nil, upperBound: directory.lowerBound)
        let clean = kind == .directory && path.hasSuffix("/") ? String(path.dropLast()) : path
        try validatePath(clean)
        return (CheckedZIPMember(path: clean, kind: kind, method: method, crc: crc, expanded: expanded,
                                 compressed: compressed, localRegion: local..<end), next)
    }

    private func checkLocal(at start: Int, name: Data, version: UInt16, flags: UInt16, method: UInt16, crc: UInt32,
                            expanded: Int, compressed: Int, path: String, isZIP64: Bool,
                            upperBound: Int) throws -> (Range<Int>, Int) {
        guard try field(UInt32.self, at: start) == 0x0403_4B50, try field(UInt16.self, at: start + 4) == version,
              try field(UInt16.self, at: start + 6) == flags, try field(UInt16.self, at: start + 8) == method,
              try Int(field(UInt16.self, at: start + 26)) == name.count else { throw ZIPPreflightError.malformed }
        let nameAt = start + 30
        let extraAt = nameAt + name.count
        let payload = try extraAt + Int(field(UInt16.self, at: start + 28))
        guard payload <= upperBound, compressed <= upperBound - payload,
              try data(in: nameAt..<extraAt) == name else { throw ZIPPreflightError.malformed }
        let localMetadata = try extras(extraAt..<payload, name: name, path: path)
        let localCRC = try field(UInt32.self, at: start + 14)
        let compressed32 = try field(UInt32.self, at: start + 18)
        let expanded32 = try field(UInt32.self, at: start + 22)
        var zip64Index = 0
        let localExpanded = try expandedSize(expanded32, extra: localMetadata, index: &zip64Index)
        let localCompressed = try expandedSize(compressed32, extra: localMetadata, index: &zip64Index)
        let payloadEnd = payload + compressed
        if flags & 8 == 0 {
            guard localCRC == crc, localExpanded == UInt64(expanded), localCompressed == UInt64(compressed) else {
                throw ZIPPreflightError.malformed
            }
            return (payload..<payloadEnd, payloadEnd)
        }
        guard localCRC == 0 || localCRC == crc,
              localExpanded == 0 || localExpanded == UInt64(expanded),
              localCompressed == 0 || localCompressed == UInt64(compressed) else { throw ZIPPreflightError.malformed }
        var cursor = payloadEnd
        if try field(UInt32.self, at: cursor) == 0x0807_4B50 { cursor += 4 }
        let width = isZIP64 ? 8 : 4
        let end = cursor + 4 + width * 2
        guard end <= upperBound, try field(UInt32.self, at: cursor) == crc else { throw ZIPPreflightError.malformed }
        let descriptorCompressed = try descriptorSize(at: cursor + 4, wide: isZIP64)
        let descriptorExpanded = try descriptorSize(at: cursor + 4 + width, wide: isZIP64)
        guard descriptorCompressed == UInt64(compressed), descriptorExpanded == UInt64(expanded) else {
            throw ZIPPreflightError.malformed
        }
        return (payload..<payloadEnd, end)
    }

    private func descriptorSize(at offset: Int, wide: Bool) throws -> UInt64 {
        if wide { return try field(UInt64.self, at: offset) }
        return try UInt64(field(UInt32.self, at: offset))
    }

    private func expandedSize(_ narrow: UInt32, extra: Range<Int>?, index: inout Int) throws -> UInt64 {
        guard narrow == .max else { return UInt64(narrow) }
        guard let extra, index + 8 <= extra.count else { throw ZIPPreflightError.malformed }
        let value = try field(UInt64.self, at: extra.lowerBound + index)
        index += 8
        return value
    }

    private func extras(_ range: Range<Int>, name: Data, path: String) throws -> Range<Int>? {
        var cursor = range.lowerBound
        var zip64: Range<Int>?
        while cursor < range.upperBound {
            try checkpoint()
            guard range.upperBound - cursor >= 4 else { throw ZIPPreflightError.malformed }
            let id = try field(UInt16.self, at: cursor)
            let length = try Int(field(UInt16.self, at: cursor + 2))
            let content = cursor + 4
            let end = content + length
            guard end <= range.upperBound else { throw ZIPPreflightError.malformed }
            switch id {
            case 0x0001:
                guard zip64 == nil else { throw ZIPPreflightError.malformed }
                zip64 = content..<end
            case 0x000D, 0x756E, 0x9901:
                // These legacy UNIX or encryption extensions can assign other filesystem
                // object kinds or carry independent link targets.
                throw ZIPPreflightError.malformed
            case 0x7075:
                guard length >= 5, length - 5 <= Int(policy.pathUTF8Bytes),
                      try field(UInt8.self, at: content) == 1,
                      try field(UInt32.self, at: content + 1) == name.crc32(checksum: 0),
                      try String(data: data(in: (content + 5)..<end), encoding: .utf8) == path else {
                    throw ZIPPreflightError.invalidPath
                }
            default:
                break
            }
            cursor = end
        }
        return zip64
    }

    private func memberKind(path: String, madeBy: UInt16, attributes: UInt32) throws -> ArchiveMemberKind {
        let host = madeBy >> 8
        if host == 3 || host == 19 {
            switch (attributes >> 16) & 0o170000 {
            case 0: break
            case 0o100000:
                guard !path.hasSuffix("/") else { throw ZIPPreflightError.malformed }
                return .file
            case 0o040000: return .directory
            case 0o120000:
                guard !path.hasSuffix("/") else { throw ZIPPreflightError.malformed }
                return .link
            default: throw ZIPPreflightError.malformed
            }
        }
        return path.hasSuffix("/") || (host == 0 && attributes & 0x10 != 0) ? .directory : .file
    }

    private func decode(_ name: Data, flags: UInt16) throws -> String {
        let cp437 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosLatinUS.rawValue)
        ))
        guard let path = String(data: name, encoding: flags & 0x0800 != 0 ? .utf8 : cp437), !path.isEmpty else {
            throw ZIPPreflightError.invalidPath
        }
        return path
    }

    private func validatePath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= policy.pathDepth, path.utf8.count <= policy.pathUTF8Bytes,
              parts.allSatisfy({ part in
                  !part.isEmpty && part != "." && part != ".." && part.utf8.count <= NAME_MAX
                      && !part.contains("\\") && !part.contains(":")
                      && !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else { throw ZIPPreflightError.invalidPath }
    }

    private func field<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) throws -> T {
        let length = MemoryLayout<T>.size
        guard offset >= 0, offset <= bytes.count - length else { throw ZIPPreflightError.malformed }
        return T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: type))
    }

    private func data(in range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count else { throw ZIPPreflightError.malformed }
        return Data(bytes[range])
    }
}
