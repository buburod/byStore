import Foundation

/// Structural admission and signature layout for the M08 signing adapter.
/// This module has no identity, file mutation, signing or trust authority.
public enum MachOLayoutError: Error, Equatable, Sendable {
    case malformed
    case exceedsBudget
    case unsupported(Shape)

    public enum Shape: Equatable, Sendable {
        case format
        case encrypted
        case fileType
        case loadCommand
        case missingLinkEdit
        case insufficientHeaderSpace
        case linkEditPlacement
    }
}

public struct MachOLayout: Equatable, Sendable {
    public enum Format: Equatable, Sendable {
        case thin, fat32, fat64
    }

    public enum ByteOrder: Equatable, Sendable {
        case littleEndian, bigEndian
    }

    public struct Slice: Equatable, Sendable {
        public let bytes: Range<Int>
        public let cpuType: UInt32
        public let cpuSubtype: UInt32
        public let is64Bit: Bool
        public let byteOrder: ByteOrder
        public let fileType: UInt32
        public let isEncrypted: Bool
        /// Relative to the start of this slice.
        public let signature: Range<Int>?
    }

    public let format: Format
    public let slices: [Slice]
}

/// Byte and record ceilings are supplied by the owning job. Cancel/deadline checks also apply
/// to the pure parser so a large but structurally valid input cannot monopolize its worker.
public struct MachOValidation: Sendable {
    let maximumBytes: Int
    private let maximumRecords: Int

    public init(maximumBytes: Int, maximumRecords: Int) throws {
        guard maximumBytes > 0, maximumRecords > 0 else { throw MachOLayoutError.exceedsBudget }
        self.maximumBytes = maximumBytes
        self.maximumRecords = maximumRecords
    }

    public func inspect(_ image: Data, checkpoint: () throws -> Void = {}) throws -> MachOLayout {
        try inspectImage(image, checkpoint: checkpoint).layout
    }

    func inspectImage(_ image: Data, checkpoint: () throws -> Void) throws -> ParsedImage {
        guard image.count <= maximumBytes else { throw MachOLayoutError.exceedsBudget }
        try checkMachO(checkpoint)
        return try image.withUnsafeBytes { bytes in
            var reader = MachOReader(bytes: bytes, order: .bigEndian)
            let format: MachOLayout.Format
            switch try reader.number(at: 0, width: 4) {
            case 0xcafe_babe: format = .fat32
            case 0xcafe_babf: format = .fat64
            case 0xbeba_feca: format = .fat32; reader.order = .littleEndian
            case 0xbfba_feca: format = .fat64; reader.order = .littleEndian
            default: format = .thin
            }
            var budget = maximumRecords
            if format == .thin {
                let thin = try readThin(reader, origin: 0, budget: &budget, checkpoint: checkpoint)
                return ParsedImage(format: .thin, order: thin.info.byteOrder, tableEnd: 0, slices: [thin])
            }
            let count = try reader.int32(at: 4)
            let stride = format == .fat64 ? 32 : 20
            guard count > 0, bytes.count >= 8, count <= (bytes.count - 8) / stride else {
                throw MachOLayoutError.malformed
            }
            try takeMachORecords(count, budget: &budget)
            let tableEnd = 8 + count * stride
            let fieldSize = format == .fat64 ? 8 : 4
            var parsed: [ParsedSlice] = []
            var architectures: Set<UInt64> = []
            for index in 0..<count {
                try checkMachO(checkpoint)
                let entry = 8 + index * stride
                let cpu = try reader.word(at: entry)
                let subtype = try reader.word(at: entry + 4)
                let offset = try reader.number(at: entry + 8, width: fieldSize)
                let size = try reader.number(at: entry + 8 + fieldSize, width: fieldSize)
                let shift = try reader.int32(at: entry + 8 + 2 * fieldSize)
                if format == .fat64, try reader.word(at: entry + 28) != 0 { throw MachOLayoutError.malformed }
                guard shift < Int.bitWidth - 1, size > 0 else { throw MachOLayoutError.malformed }
                let boundary = 1 << shift
                let range = try reader.fileRange(offset: offset, size: size)
                guard range.lowerBound >= tableEnd, range.lowerBound % boundary == 0,
                      architectures.insert(UInt64(cpu) << 32 | UInt64(subtype)).inserted else {
                    throw MachOLayoutError.malformed
                }
                // Validate physical intervals before reading payloads. Invalid overlap cannot
                // multiply work by telling us to parse the same bytes from multiple entries.
                parsed.append(ParsedSlice.tableEntry(range: range, cpu: cpu, subtype: subtype,
                                                     offset: entry, alignment: boundary))
            }
            try requireDisjoint(parsed.map(\.info.bytes), checkpoint: checkpoint)
            for index in parsed.indices {
                let entry = parsed[index]
                let range = entry.info.bytes
                let thinReader = MachOReader(bytes: UnsafeRawBufferPointer(rebasing: bytes[range]), order: .bigEndian)
                var thin = try readThin(thinReader, origin: range.lowerBound, budget: &budget, checkpoint: checkpoint)
                guard thin.info.cpuType == entry.info.cpuType, thin.info.cpuSubtype == entry.info.cpuSubtype else {
                    throw MachOLayoutError.malformed
                }
                thin.tableOffset = entry.tableOffset
                thin.alignment = entry.alignment
                parsed[index] = thin
            }
            return ParsedImage(format: format, order: reader.order, tableEnd: tableEnd, slices: parsed)
        }
    }

    private func readThin(
        _ input: MachOReader, origin: Int, budget: inout Int, checkpoint: () throws -> Void
    ) throws -> ParsedSlice {
        var reader = input
        let is64: Bool
        switch try reader.number(at: 0, width: 4) {
        case 0xfeed_face: is64 = false
        case 0xfeed_facf: is64 = true
        case 0xcefa_edfe: is64 = false; reader.order = .littleEndian
        case 0xcffa_edfe: is64 = true; reader.order = .littleEndian
        default: throw MachOLayoutError.unsupported(.format)
        }
        let headerSize = is64 ? 32 : 28
        let cpu = try reader.word(at: 4)
        let subtype = try reader.word(at: 8)
        let type = try reader.word(at: 12)
        let commandCount = try reader.int32(at: 16)
        let commandBytes = try reader.int32(at: 20)
        guard headerSize <= reader.bytes.count, commandBytes <= reader.bytes.count - headerSize,
              commandCount <= commandBytes / 8 else { throw MachOLayoutError.malformed }
        try takeMachORecords(commandCount, budget: &budget)
        let commandEnd = headerSize + commandBytes
        var position = headerSize
        var segments: [MachOSegment] = []
        var payloads: [Range<Int>] = []
        var linkEditPayloads: [Range<Int>] = []
        var encryption: Range<Int>?
        var encrypted = false
        var signature: Range<Int>?
        var signatureCommand: Int?
        var unknownCommand = false

        for _ in 0..<commandCount {
            try checkMachO(checkpoint)
            guard position <= commandEnd - 8 else { throw MachOLayoutError.malformed }
            let command = try reader.word(at: position)
            let size = try reader.int32(at: position + 4)
            guard size >= 8, size % (is64 ? 8 : 4) == 0, size <= commandEnd - position else {
                throw MachOLayoutError.malformed
            }
            let record = MachOReader(bytes: UnsafeRawBufferPointer(rebasing: reader.bytes[position..<(position + size)]),
                                     order: reader.order)
            switch command {
            case 0x1, 0x19: // LC_SEGMENT and LC_SEGMENT_64
                guard (command == 0x19) == is64 else { throw MachOLayoutError.malformed }
                let segment = try readSegment(record, offset: position, image: reader, is64: is64,
                                              budget: &budget, checkpoint: checkpoint)
                segments.append(segment)
                payloads += segment.sections
                linkEditPayloads += segment.relocations
            case 0x1d: // LC_CODE_SIGNATURE
                guard size == 16, signatureCommand == nil else { throw MachOLayoutError.malformed }
                let range = try readFileReference(record, offsetAt: 8, countAt: 12, image: reader)
                guard !range.isEmpty else { throw MachOLayoutError.malformed }
                signature = range
                signatureCommand = position
            case 0x21, 0x2c: // LC_ENCRYPTION_INFO and LC_ENCRYPTION_INFO_64
                guard size == (command == 0x21 ? 20 : 24), encryption == nil else { throw MachOLayoutError.malformed }
                encryption = try readFileReference(record, offsetAt: 8, countAt: 12, image: reader)
                encrypted = try record.word(at: 16) != 0
            case 0x2: // LC_SYMTAB
                guard size == 24 else { throw MachOLayoutError.malformed }
                linkEditPayloads.append(try readFileReference(record, offsetAt: 8, countAt: 12,
                                                               unit: is64 ? 16 : 12, image: reader))
                linkEditPayloads.append(try readFileReference(record, offsetAt: 16, countAt: 20, image: reader))
            case 0xb: // LC_DYSYMTAB
                guard size == 80 else { throw MachOLayoutError.malformed }
                for (offset, unit) in [(32, 8), (40, is64 ? 56 : 52), (48, 4), (56, 4), (64, 8), (72, 8)] {
                    linkEditPayloads.append(try readFileReference(record, offsetAt: offset, countAt: offset + 4,
                                                                   unit: unit, image: reader))
                }
            case 0x22, 0x8000_0022: // LC_DYLD_INFO[_ONLY]
                guard size == 48 else { throw MachOLayoutError.malformed }
                for offset in stride(from: 8, to: 48, by: 8) {
                    linkEditPayloads.append(try readFileReference(record, offsetAt: offset, countAt: offset + 4, image: reader))
                }
            case 0x1e, 0x26, 0x29, 0x2b, 0x2e, 0x8000_0033, 0x8000_0034, 0x36:
                // Known linkedit_data_command payloads.
                guard size == 16 else { throw MachOLayoutError.malformed }
                linkEditPayloads.append(try readFileReference(record, offsetAt: 8, countAt: 12, image: reader))
            case 0x31: // LC_NOTE
                guard size == 40 else { throw MachOLayoutError.malformed }
                let range = try reader.fileRange(offset: record.number(at: 24, width: 8),
                                                 size: record.number(at: 32, width: 8))
                if !range.isEmpty { payloads.append(range) }
            case 0x8000_0028: // LC_MAIN
                guard size == 24 else { throw MachOLayoutError.malformed }
                payloads.append(try reader.fileRange(offset: record.number(at: 8, width: 8), size: 1))
            case 0x32: // LC_BUILD_VERSION
                guard size >= 24, (size - 24) % 8 == 0, try record.int32(at: 20) == (size - 24) / 8 else {
                    throw MachOLayoutError.malformed
                }
            case 0x1b: // LC_UUID
                guard size == 24 else { throw MachOLayoutError.malformed }
            case 0x24, 0x25, 0x2f, 0x30, 0x2a: // Minimum OS or LC_SOURCE_VERSION
                guard size == 16 else { throw MachOLayoutError.malformed }
            case 0xc, 0xd, 0x8000_0018, 0x8000_001f, 0x20, 0x8000_0023: // Dylib name at lc_str.
                try record.checkString(at: 8, header: 24)
            case 0xe, 0xf, 0x8000_001c, 0x27, 0x12, 0x13, 0x14, 0x15:
                try record.checkString(at: 8, header: 12)
            default:
                // The read-only view can report the layout. Header changes require knowing
                // the ranges used by every command, so the writer rejects unknown commands.
                unknownCommand = true
            }
            position += size
        }
        guard position == commandEnd else { throw MachOLayoutError.malformed }
        try requireDisjoint(segments.map(\.files), checkpoint: checkpoint)
        let edits = segments.filter(\.isLinkEdit)
        guard edits.count <= 1 else { throw MachOLayoutError.malformed }
        let linkEdit = edits.first
        if let signature {
            guard let linkEdit, containsMachORange(linkEdit.files, signature),
                  !payloads.contains(where: { $0.overlaps(signature) }),
                  !linkEditPayloads.contains(where: { $0.overlaps(signature) }),
                  encryption?.overlaps(signature) != true else { throw MachOLayoutError.malformed }
        }
        if let linkEdit {
            guard linkEditPayloads.allSatisfy({ $0.isEmpty || containsMachORange(linkEdit.files, $0) }) else {
                throw MachOLayoutError.malformed
            }
        }
        payloads += linkEditPayloads.filter { !$0.isEmpty }
        if let encryption, !encryption.isEmpty { payloads.append(encryption) }
        guard payloads.allSatisfy({ $0.lowerBound >= commandEnd }) else { throw MachOLayoutError.malformed }
        let text = segments.first { $0.isText && $0.files.lowerBound == 0 && !$0.files.isEmpty }
        let info = MachOLayout.Slice(bytes: origin..<(origin + reader.bytes.count), cpuType: cpu, cpuSubtype: subtype,
                                    is64Bit: is64, byteOrder: reader.order, fileType: type,
                                    isEncrypted: encrypted, signature: signature)
        return ParsedSlice(info: info, commandEnd: commandEnd, firstPayload: payloads.map(\.lowerBound).min(),
                           textEnd: text.flatMap { $0.sections.isEmpty ? nil : $0.files.upperBound }, signatureCommand: signatureCommand,
                           linkEdit: linkEdit, segments: segments, unknownCommand: unknownCommand)
    }
}

private func readFileReference(
    _ record: MachOReader, offsetAt: Int, countAt: Int, unit: Int = 1, image: MachOReader
) throws -> Range<Int> {
    let count = try record.number(at: countAt, width: 4)
    if count == 0 { return 0..<0 }
    let (size, overflow) = count.multipliedReportingOverflow(by: UInt64(unit))
    guard !overflow else { throw MachOLayoutError.malformed }
    return try image.fileRange(offset: record.number(at: offsetAt, width: 4), size: size)
}

private func readSegment(
    _ record: MachOReader, offset: Int, image: MachOReader, is64: Bool,
    budget: inout Int, checkpoint: () throws -> Void
) throws -> MachOSegment {
    let start = is64 ? 72 : 56
    let stride = is64 ? 80 : 68
    let width = is64 ? 8 : 4
    let count = try record.int32(at: is64 ? 64 : 48)
    guard record.bytes.count >= start, (record.bytes.count - start) % stride == 0,
          count == (record.bytes.count - start) / stride else { throw MachOLayoutError.malformed }
    try takeMachORecords(count, budget: &budget)
    let vmAddress = try record.number(at: 24, width: width)
    let vmSize = try record.number(at: 24 + width, width: width)
    let (vmEnd, overflow) = vmAddress.addingReportingOverflow(vmSize)
    guard !overflow else { throw MachOLayoutError.malformed }
    let files = try image.fileRange(offset: record.number(at: 24 + 2 * width, width: width),
                                    size: record.number(at: 24 + 3 * width, width: width))
    let name = record.name(at: 8)
    var sections: [Range<Int>] = []
    var relocations: [Range<Int>] = []
    for index in 0..<count {
        try checkMachO(checkpoint)
        let entry = start + stride * index
        let type = try record.word(at: entry + (is64 ? 64 : 56)) & 0xff
        let size = try record.number(at: entry + 32 + width, width: width)
        if size > 0, type != 0x1, type != 0xc, type != 0x12 { // The three zero-fill section kinds.
            let section = try image.fileRange(offset: record.number(at: entry + 32 + 2 * width, width: 4), size: size)
            guard containsMachORange(files, section) else { throw MachOLayoutError.malformed }
            sections.append(section)
        }
        let relocationOffset = entry + (is64 ? 56 : 48)
        relocations.append(try readFileReference(record, offsetAt: relocationOffset, countAt: relocationOffset + 4,
                                                 unit: 8, image: image))
    }
    try requireDisjoint(sections, checkpoint: checkpoint)
    return MachOSegment(command: offset, files: files, virtual: vmAddress..<vmEnd, isText: name == "__TEXT",
                        isLinkEdit: name == "__LINKEDIT", sections: sections, relocations: relocations)
}

struct MachOReader {
    let bytes: UnsafeRawBufferPointer
    var order: MachOLayout.ByteOrder

    func number(at offset: Int, width: Int) throws -> UInt64 {
        guard offset >= 0, offset <= bytes.count - width else { throw MachOLayoutError.malformed }
        var value: UInt64 = 0
        for index in 0..<width {
            let at = order == .bigEndian ? offset + index : offset + width - 1 - index
            value = (value << 8) | UInt64(bytes[at])
        }
        return value
    }

    func word(at offset: Int) throws -> UInt32 { UInt32(try number(at: offset, width: 4)) }
    func int32(at offset: Int) throws -> Int { Int(try word(at: offset)) }

    func fileRange(offset: UInt64, size: UInt64) throws -> Range<Int> {
        guard offset <= UInt64(bytes.count), size <= UInt64(bytes.count) - offset else {
            throw MachOLayoutError.malformed
        }
        return Int(offset)..<Int(offset + size)
    }

    func name(at offset: Int) -> String {
        String(decoding: bytes[offset..<(offset + 16)].prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    func checkString(at field: Int, header: Int) throws {
        let start = try int32(at: field)
        guard bytes.count >= header, start >= header, start < bytes.count,
              bytes[start] != 0, bytes[start...].contains(0) else { throw MachOLayoutError.malformed }
    }
}

struct MachOSegment {
    let command: Int
    let files: Range<Int>
    let virtual: Range<UInt64>
    let isText: Bool
    let isLinkEdit: Bool
    let sections: [Range<Int>]
    let relocations: [Range<Int>]
}

struct ParsedSlice {
    let info: MachOLayout.Slice
    var tableOffset: Int = 0
    var alignment: Int = 1
    let commandEnd: Int
    let firstPayload: Int?
    let textEnd: Int?
    let signatureCommand: Int?
    let linkEdit: MachOSegment?
    let segments: [MachOSegment]
    let unknownCommand: Bool

    static func tableEntry(range: Range<Int>, cpu: UInt32, subtype: UInt32, offset: Int, alignment: Int) -> Self {
        Self(info: .init(bytes: range, cpuType: cpu, cpuSubtype: subtype, is64Bit: false, byteOrder: .bigEndian,
                         fileType: 0, isEncrypted: false, signature: nil), tableOffset: offset, alignment: alignment,
             commandEnd: 0, firstPayload: nil, textEnd: nil, signatureCommand: nil, linkEdit: nil,
             segments: [], unknownCommand: false)
    }
}

struct ParsedImage {
    let format: MachOLayout.Format
    let order: MachOLayout.ByteOrder
    let tableEnd: Int
    let slices: [ParsedSlice]

    var layout: MachOLayout { MachOLayout(format: format, slices: slices.map(\.info)) }
}

func checkMachO(_ checkpoint: () throws -> Void) throws {
    try Task.checkCancellation()
    try checkpoint()
}

private func takeMachORecords(_ count: Int, budget: inout Int) throws {
    guard count <= budget else { throw MachOLayoutError.exceedsBudget }
    budget -= count
}

private func containsMachORange(_ outer: Range<Int>, _ inner: Range<Int>) -> Bool {
    inner.lowerBound >= outer.lowerBound && inner.upperBound <= outer.upperBound
}

private func requireDisjoint(_ ranges: [Range<Int>], checkpoint: () throws -> Void) throws {
    var end = 0
    for range in ranges.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
        try checkMachO(checkpoint)
        guard range.lowerBound >= end else { throw MachOLayoutError.malformed }
        end = range.upperBound
    }
}
