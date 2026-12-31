import ByStoreDomain
import CryptoKit
import Foundation
import OpenSSLShim

enum SignedOutputError: Error {
    case malformed
    case unsupported
    case changed
}

/// Independent read-only decoder for the exact SHA-256 signature form produced by the
/// selected signing profile. Unrecognized layouts cannot supply verification evidence.
struct SignedExecutable {
    struct Slice {
        let directory: Data
        let code: Data
        let specialBlobs: [Int: Data]
        let cms: Data
        let signingIdentifier: String
        let team: String
        let fileType: UInt32
        private let hashOffset: Int
        private let codeSlots: Int
        private let specialSlots: Int
        private let pageSize: Int

        init(_ file: Data, slice: Range<Int>, check: () throws -> Void) throws {
            let codeReader = try SignatureBytes(file, range: slice)
            let little: Bool
            let headerSize: Int
            switch try codeReader.word(0) {
            case 0xcffa_edfe: little = true; headerSize = 32
            case 0xcefa_edfe: little = true; headerSize = 28
            case 0xfeed_facf: little = false; headerSize = 32
            case 0xfeed_face: little = false; headerSize = 28
            default: throw SignedOutputError.unsupported
            }
            let image = try SignatureBytes(file, range: slice, little: little)
            fileType = try image.word(12)
            guard [2, 6, 8].contains(fileType) else { throw SignedOutputError.unsupported }
            let commands = try image.integer(16)
            let commandSize = try image.integer(20)
            guard headerSize <= image.count, commandSize <= image.count - headerSize,
                  commands <= commandSize / 8 else { throw SignedOutputError.malformed }
            let commandEnd = headerSize + commandSize
            var at = headerSize
            var signature: Range<Int>?
            var linkEditing: Range<Int>?
            var executableText = false
            for _ in 0..<commands {
                try check()
                guard at <= commandEnd - 8 else { throw SignedOutputError.malformed }
                let command = try image.word(at)
                let size = try image.integer(at + 4)
                guard size >= 8, size % 4 == 0, size <= commandEnd - at else { throw SignedOutputError.malformed }
                switch command {
                case 0x1d:
                    guard size == 16, signature == nil else { throw SignedOutputError.malformed }
                    let offset = try image.integer(at + 8)
                    let length = try image.integer(at + 12)
                    guard offset >= commandEnd, length <= Int(ArchivePolicy.maximumStreamingBufferBytes),
                          length >= 12 else { throw SignedOutputError.malformed }
                    signature = try image.boundedRange(offset, length)
                case 0x1, 0x19:
                    let wide = command == 0x19
                    let header = wide ? 72 : 56
                    let sectionBytes = wide ? 80 : 68
                    guard size >= header, wide == (headerSize == 32),
                          try image.integer(at + (wide ? 64 : 48)) == (size - header) / sectionBytes,
                          (size - header) % sectionBytes == 0 else { throw SignedOutputError.malformed }
                    let offset = try image.integer(at + (wide ? 40 : 32), width: wide ? 8 : 4)
                    let length = try image.integer(at + (wide ? 48 : 36), width: wide ? 8 : 4)
                    let range = try image.boundedRange(offset, length)
                    let name = String(decoding: try image.data((at + 8)..<(at + 24)).prefix(while: { $0 != 0 }), as: UTF8.self)
                    if name == "__LINKEDIT" {
                        guard linkEditing == nil else { throw SignedOutputError.malformed }
                        linkEditing = range
                    } else if name == "__TEXT" {
                        guard !executableText, offset == 0, range.upperBound >= commandEnd,
                              try image.word(at + (wide ? 60 : 44)) & 4 != 0 else { throw SignedOutputError.malformed }
                        executableText = true
                    }
                case 0x21, 0x2c:
                    guard size >= 20, try image.word(at + 16) == 0 else { throw SignedOutputError.unsupported }
                default: break
                }
                at += size
            }
            guard at == commandEnd, executableText, let signature, let linkEditing,
                  linkEditing.lowerBound <= signature.lowerBound, linkEditing.upperBound == signature.upperBound,
                  signature.upperBound == image.count else {
                throw SignedOutputError.unsupported
            }
            let envelope = try SignatureBytes(image.data(signature))
            let total = try envelope.integer(4)
            let count = try envelope.integer(8)
            guard try envelope.word(0) == 0xfade0cc0, (12...envelope.count).contains(total),
                  (1...16).contains(count), count <= (total - 12) / 8,
                  try envelope.data(total..<envelope.count).allSatisfy({ $0 == 0 }) else {
                throw SignedOutputError.malformed
            }
            let indexEnd = 12 + count * 8
            var blobs: [Int: Data] = [:]
            var occupied: [Range<Int>] = []
            for index in 0..<count {
                let key = try envelope.integer(12 + index * 8)
                let offset = try envelope.integer(16 + index * 8)
                guard offset >= indexEnd, offset <= total - 8, blobs[key] == nil else {
                    throw SignedOutputError.malformed
                }
                let length = try envelope.integer(offset + 4)
                guard length >= 8, length <= total - offset else { throw SignedOutputError.malformed }
                let range = offset..<(offset + length)
                occupied.append(range)
                blobs[key] = try envelope.data(range)
            }
            let sorted = occupied.sorted { $0.lowerBound < $1.lowerBound }
            guard zip(sorted, sorted.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }),
                  Set(blobs.keys).isSubset(of: [0, 2, 5, 7, 0x10000]),
                  let codeDirectory = blobs.removeValue(forKey: 0) else { throw SignedOutputError.unsupported }
            if let wrapper = blobs.removeValue(forKey: 0x10000) {
                guard try SignatureBytes(wrapper).word(0) == 0xfade0b01 else { throw SignedOutputError.malformed }
                cms = Data(wrapper.dropFirst(8))
            } else {
                cms = Data()
            }

            let cd = try SignatureBytes(codeDirectory)
            let version = try cd.word(8)
            guard try cd.word(0) == 0xfade0c02, try cd.integer(4) == cd.count,
                  version >= 0x20200, version <= 0x20400, try cd.word(12) & 2 == 0,
                  try cd.byte(36) == 32, try cd.byte(37) == 2, try cd.word(44) == 0 else {
                throw SignedOutputError.unsupported
            }
            let minimumHeader = version >= 0x20400 ? 88 : version >= 0x20300 ? 64 : 52
            let codeLimit = try cd.integer(32)
            guard codeLimit == signature.lowerBound, codeLimit > 0 else { throw SignedOutputError.malformed }
            let shift = Int(try cd.byte(39))
            guard shift == 0 || (12...16).contains(shift) else { throw SignedOutputError.unsupported }
            pageSize = shift == 0 ? codeLimit : 1 << shift
            hashOffset = try cd.integer(16)
            codeSlots = try cd.integer(28)
            specialSlots = try cd.integer(24)
            guard hashOffset >= minimumHeader, hashOffset <= cd.count, specialSlots <= 7,
                  specialSlots <= (hashOffset - minimumHeader) / 32,
                  codeSlots == (codeLimit - 1) / pageSize + 1,
                  codeSlots <= (cd.count - hashOffset) / 32,
                  codeSlots * 32 == cd.count - hashOffset else { throw SignedOutputError.malformed }
            let identEnd = hashOffset - specialSlots * 32
            signingIdentifier = try cd.cString(at: cd.integer(20), within: minimumHeader..<identEnd)
            team = try cd.cString(at: cd.integer(48), within: minimumHeader..<identEnd)
            self.directory = codeDirectory
            let sliceStart = file.startIndex + slice.lowerBound
            code = file[sliceStart..<(sliceStart + codeLimit)]
            specialBlobs = blobs
        }

        func verifyPages(check: () throws -> Void) throws -> Bool {
            let cd = try SignatureBytes(directory)
            var cursor = code.startIndex
            for index in 0..<codeSlots {
                try check()
                let end = cursor + min(pageSize, code.endIndex - cursor)
                let position = hashOffset + 32 * index
                guard Data(SHA256.hash(data: code[cursor..<end])) == (try cd.data(position..<(position + 32))) else {
                    return false
                }
                cursor = end
            }
            return cursor == code.endIndex
        }

        func verifySpecialSlots(info: Data?, resources: Data?) throws -> Bool {
            let cd = try SignatureBytes(directory)
            var slots = specialBlobs
            slots[1] = info
            slots[3] = resources
            guard slots.keys.allSatisfy({ $0 > 0 && $0 <= specialSlots }) else { return false }
            for slot in 0..<specialSlots {
                let index = slot + 1
                let base = hashOffset - 32 * index
                let expected = slots[index].map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32)
                guard expected == (try cd.data(base..<(base + 32))) else { return false }
            }
            return true
        }

        func verifyCMS(certificate: CertificateID) -> Bool {
            let teamBytes = Data(team.utf8)
            return cms.withUnsafeBytes { signed in
                directory.withUnsafeBytes { detached in
                    certificate.digest.bytes.withUnsafeBytes { expected in
                        teamBytes.withUnsafeBytes { team in
                            bystore_verify_code_signature_cms(
                                signed.bindMemory(to: UInt8.self).baseAddress, signed.count,
                                detached.bindMemory(to: UInt8.self).baseAddress, detached.count,
                                expected.bindMemory(to: UInt8.self).baseAddress, expected.count,
                                team.bindMemory(to: UInt8.self).baseAddress, team.count) == 1
                        }
                    }
                }
            }
        }

        var cdHash: Data { Data(SHA256.hash(data: directory).prefix(20)) }
    }

    let slices: [Slice]

    init(_ bytes: Data, check: () throws -> Void) throws {
        slices = try Self.sliceRanges(bytes, check: check).map { try Slice(bytes, slice: $0, check: check) }
    }

    /// The bounded architecture table is also used to locate original entitlement metadata.
    static func sliceRanges(_ bytes: Data, check: () throws -> Void) throws -> [Range<Int>] {
        let file = try SignatureBytes(bytes)
        let magic = try file.word(0)
        if [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(magic) {
            let big = magic == 0xcafebabf || magic == 0xbfbafeca
            let little = magic == 0xbebafeca || magic == 0xbfbafeca
            let fat = try SignatureBytes(bytes, little: little)
            let count = try fat.integer(4)
            let width = big ? 32 : 20
            guard (1...64).contains(count), count <= (fat.count - 8) / width else { throw SignedOutputError.malformed }
            let first = 8 + count * width
            var ranges: [Range<Int>] = []
            var architectures: Set<UInt64> = []
            for i in 0..<count {
                try check()
                let base = 8 + width * i
                let cpu = try fat.word(base)
                let subtype = try fat.word(base + 4)
                let offset = try fat.integer(base + 8, width: big ? 8 : 4)
                let size = try fat.integer(base + (big ? 16 : 12), width: big ? 8 : 4)
                let alignment = try fat.integer(base + (big ? 24 : 16))
                guard offset >= first, size >= 32, alignment < Int.bitWidth - 1, offset % (1 << alignment) == 0,
                      architectures.insert(UInt64(cpu) << 32 | UInt64(subtype)).inserted,
                      try (!big || fat.word(base + 28) == 0) else { throw SignedOutputError.malformed }
                ranges.append(try fat.boundedRange(offset, size))
                let header = try SignatureBytes(bytes, range: ranges[i])
                let thinMagic = try header.word(0)
                let thin = try SignatureBytes(bytes, range: ranges[i],
                    little: thinMagic == 0xcefaedfe || thinMagic == 0xcffaedfe)
                guard try thin.word(4) == cpu, try thin.word(8) == subtype else { throw SignedOutputError.malformed }
            }
            let ordered = ranges.sorted { $0.lowerBound < $1.lowerBound }
            guard zip(ordered, ordered.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else {
                throw SignedOutputError.malformed
            }
            return ranges
        }
        return [0..<file.count]
    }
}

/// Checked big- or little-endian reads. Every offset is relative to this bounded view.
struct SignatureBytes {
    let count: Int
    private let bytes: Data
    private let start: Int
    private let little: Bool

    init(_ data: Data, range: Range<Int>? = nil, little: Bool = false) throws {
        let selected = range ?? (0..<data.count)
        guard selected.lowerBound >= 0, selected.upperBound <= data.count else { throw SignedOutputError.malformed }
        bytes = data
        start = data.startIndex + selected.lowerBound
        count = selected.count
        self.little = little
    }

    func boundedRange(_ position: Int, _ length: Int) throws -> Range<Int> {
        guard position >= 0, position <= count, length >= 0, length <= count - position else {
            throw SignedOutputError.malformed
        }
        return position..<(position + length)
    }

    func data(_ range: Range<Int>) throws -> Data {
        _ = try boundedRange(range.lowerBound, range.count)
        return Data(bytes[(start + range.lowerBound)..<(start + range.upperBound)])
    }

    func byte(_ position: Int) throws -> UInt8 {
        _ = try boundedRange(position, 1)
        return bytes[start + position]
    }

    private func number(_ offset: Int, width: Int) throws -> UInt64 {
        let range = try boundedRange(offset, width)
        var value: UInt64 = 0
        if little {
            for index in range.reversed() { value = (value << 8) | UInt64(bytes[start + index]) }
        } else {
            for index in range { value = (value << 8) | UInt64(bytes[start + index]) }
        }
        return value
    }

    func word(_ offset: Int) throws -> UInt32 { UInt32(try number(offset, width: 4)) }

    func integer(_ offset: Int, width: Int = 4) throws -> Int {
        guard let value = Int(exactly: try number(offset, width: width)) else { throw SignedOutputError.malformed }
        return value
    }

    func cString(at offset: Int, within range: Range<Int>) throws -> String {
        guard range.contains(offset) else { throw SignedOutputError.malformed }
        let window = try data(offset..<min(range.upperBound, offset + 256))
        guard let end = window.firstIndex(of: 0), end > 0, let value = String(data: window[..<end], encoding: .utf8) else {
            throw SignedOutputError.malformed
        }
        return value
    }
}
