import Foundation

/// A temporary byte image for the authorized signer. Each signature reservation is relative to
/// the entire image. Scope checks, signing and independent verification belong to its caller.
public struct PreparedMachO: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data
    public let signatureSlots: [Range<Int>]
    public let slices: [Range<Int>]

    fileprivate init(bytes: Data, signatureSlots: [Range<Int>], slices: [Range<Int>]) {
        self.bytes = bytes
        self.signatureSlots = signatureSlots
        self.slices = slices
    }

    /// The code signed in each slice ends at its reserved slot. Bytes in the slot start as zeros.
    /// Signature bytes are provided by the caller's signing authority.
    public func assemble(signatures: [Data], checkpoint: () throws -> Void = {}) throws -> Data {
        guard signatureSlots.count == signatures.count,
              zip(signatureSlots, signatures).allSatisfy({ !$1.isEmpty && $1.count <= $0.count }) else {
            throw MachOLayoutError.malformed
        }
        try checkMachO(checkpoint)
        var result = bytes
        for (slot, blob) in zip(signatureSlots, signatures) {
            try checkMachO(checkpoint)
            result.replaceSubrange(slot.lowerBound..<(slot.lowerBound + blob.count), with: blob)
        }
        try checkMachO(checkpoint)
        return result
    }

    public var description: String { "PreparedMachO(<redacted>)" }
    public var debugDescription: String { description }
}

extension MachOValidation {
    /// Prove the layout fits before producing any bytes. The unsigned candidate exists only in
    /// memory. No change is made to the caller's input.
    public func prepareSigning(
        _ input: Data, signatureCapacities: [Int], checkpoint: () throws -> Void = {}
    ) throws -> PreparedMachO {
        let parsed = try inspectImage(input, checkpoint: checkpoint)
        guard signatureCapacities.count == parsed.slices.count else { throw MachOLayoutError.malformed }
        var placements: [SlicePlacement] = []
        for (slice, capacity) in zip(parsed.slices, signatureCapacities) {
            try checkMachO(checkpoint)
            let place = try SlicePlacement(slice: slice, capacity: capacity, input: input)
            guard place.length <= maximumBytes else { throw MachOLayoutError.exceedsBudget }
            placements.append(place)
        }
        let order = placements.indices.sorted { placements[$0].slice.info.bytes.lowerBound < placements[$1].slice.info.bytes.lowerBound }
        var priorEnd = parsed.tableEnd
        var outputEnd = parsed.tableEnd
        for index in order {
            try checkMachO(checkpoint)
            var place = placements[index]
            let source = place.slice.info.bytes
            let gap = source.lowerBound - priorEnd
            place.outputStart = try alignMachO(addMachO(outputEnd, gap), to: place.slice.alignment)
            outputEnd = try addMachO(place.outputStart, place.length)
            if parsed.format == .fat32, place.outputStart > Int(UInt32.max) || place.length > Int(UInt32.max) {
                throw MachOLayoutError.exceedsBudget
            }
            guard outputEnd <= maximumBytes else { throw MachOLayoutError.exceedsBudget }
            priorEnd = source.upperBound
            placements[index] = place
        }
        let outputSize = try addMachO(outputEnd, input.count - priorEnd)
        guard outputSize <= maximumBytes else { throw MachOLayoutError.exceedsBudget }

        var output = Data()
        priorEnd = 0
        for index in order {
            let place = placements[index]
            let original = place.slice.info.bytes
            try appendBytes(input, range: priorEnd..<original.lowerBound, to: &output, checkpoint: checkpoint)
            try appendZeros(place.outputStart - output.count, to: &output, checkpoint: checkpoint)
            try appendBytes(input, range: original.lowerBound..<(original.lowerBound + place.prefixLength),
                            to: &output, checkpoint: checkpoint)
            try appendZeros(place.length - place.prefixLength, to: &output, checkpoint: checkpoint)
            place.writeHeaders(to: &output, format: parsed.format, fatOrder: parsed.order)
            priorEnd = original.upperBound
        }
        try appendBytes(input, range: priorEnd..<input.count, to: &output, checkpoint: checkpoint)
        guard output.count == outputSize else { throw MachOLayoutError.malformed }
        try checkMachO(checkpoint)
        return PreparedMachO(bytes: output, signatureSlots: placements.map(\.signatureSlot),
                             slices: placements.map { $0.outputStart..<($0.outputStart + $0.length) })
    }
}

/// Values in this structure are validated against the original slice and output limits before
/// the writer uses them as addresses. The table index remains independent of physical order.
private struct SlicePlacement {
    let slice: ParsedSlice
    let linkEdit: MachOSegment
    let prefixLength: Int
    let signatureStart: Int
    let length: Int
    let virtualSize: UInt64
    var outputStart: Int = 0

    var signatureSlot: Range<Int> { (outputStart + signatureStart)..<(outputStart + length) }

    init(slice: ParsedSlice, capacity: Int, input: Data) throws {
        self.slice = slice
        guard capacity > 0 else { throw MachOLayoutError.malformed }
        guard !slice.info.isEncrypted else { throw MachOLayoutError.unsupported(.encrypted) }
        guard [2, 6, 8].contains(slice.info.fileType) else { throw MachOLayoutError.unsupported(.fileType) }
        guard !slice.unknownCommand else { throw MachOLayoutError.unsupported(.loadCommand) }
        guard let linkEdit = slice.linkEdit else { throw MachOLayoutError.unsupported(.missingLinkEdit) }
        self.linkEdit = linkEdit
        guard linkEdit.files.lowerBound >= slice.commandEnd, linkEdit.sections.isEmpty,
              slice.segments.allSatisfy({ $0.files.isEmpty || $0.files.upperBound <= linkEdit.files.upperBound }) else {
            throw MachOLayoutError.unsupported(.linkEditPlacement)
        }

        if slice.signatureCommand == nil {
            let headerEnd = try addMachO(slice.commandEnd, 16)
            let headerSize = slice.info.is64Bit ? 32 : 28
            guard let textEnd = slice.textEnd, let firstPayload = slice.firstPayload,
                  headerEnd <= firstPayload, headerEnd <= textEnd, headerEnd <= linkEdit.files.lowerBound,
                  headerEnd - headerSize <= Int(UInt32.max) else {
                throw MachOLayoutError.unsupported(.insufficientHeaderSpace)
            }
            let start = input.startIndex + slice.info.bytes.lowerBound
            guard input[(start + slice.commandEnd)..<(start + headerEnd)].allSatisfy({ $0 == 0 }) else {
                throw MachOLayoutError.unsupported(.insufficientHeaderSpace)
            }
        }
        // Replace a terminal signature. A nonterminal signature is left in the code region so
        // all following bytes keep their offsets and are covered by the new signature.
        let originalSize = slice.info.bytes.count
        if let signature = slice.info.signature, signature.upperBound == originalSize {
            prefixLength = signature.lowerBound
        } else {
            prefixLength = originalSize
        }
        signatureStart = try alignMachO(prefixLength, to: 16)
        length = try addMachO(signatureStart, alignMachO(capacity, to: 16))
        guard signatureStart <= Int(UInt32.max), length - signatureStart <= Int(UInt32.max) else {
            throw MachOLayoutError.exceedsBudget
        }
        let fileSize = length - linkEdit.files.lowerBound
        let page = slice.info.cpuType == 0x0100_000c ? 16_384 : 4_096
        virtualSize = max(linkEdit.virtual.upperBound - linkEdit.virtual.lowerBound, UInt64(try alignMachO(fileSize, to: page)))
        let (virtualEnd, overflow) = linkEdit.virtual.lowerBound.addingReportingOverflow(virtualSize)
        guard !overflow, slice.info.is64Bit || (fileSize <= Int(UInt32.max) && virtualEnd <= UInt64(UInt32.max)) else {
            throw MachOLayoutError.exceedsBudget
        }
        let resized = linkEdit.virtual.lowerBound..<virtualEnd
        guard slice.segments.allSatisfy({ $0.command == linkEdit.command || $0.virtual.isEmpty || !$0.virtual.overlaps(resized) }) else {
            throw MachOLayoutError.unsupported(.linkEditPlacement)
        }
    }

    func writeHeaders(to output: inout Data, format: MachOLayout.Format, fatOrder: MachOLayout.ByteOrder) {
        let order = slice.info.byteOrder
        let command = outputStart + (slice.signatureCommand ?? slice.commandEnd)
        if slice.signatureCommand == nil {
            let commandCount = readOutputWord(output, offset: outputStart + 16, order: order)
            let commandBytes = readOutputWord(output, offset: outputStart + 20, order: order)
            putMachO(commandCount + 1, in: &output, offset: outputStart + 16, width: 4, order: order)
            putMachO(commandBytes + 16, in: &output, offset: outputStart + 20, width: 4, order: order)
            putMachO(0x1d, in: &output, offset: command, width: 4, order: order)
            putMachO(16, in: &output, offset: command + 4, width: 4, order: order)
        }
        putMachO(UInt64(signatureStart), in: &output, offset: command + 8, width: 4, order: order)
        putMachO(UInt64(length - signatureStart), in: &output, offset: command + 12, width: 4, order: order)
        let segment = outputStart + linkEdit.command
        let field = slice.info.is64Bit ? 8 : 4
        putMachO(virtualSize, in: &output, offset: segment + 24 + field, width: field, order: order)
        putMachO(UInt64(length - linkEdit.files.lowerBound), in: &output, offset: segment + 24 + 3 * field,
                 width: field, order: order)

        if format != .thin {
            let tableField = format == .fat64 ? 8 : 4
            putMachO(UInt64(outputStart), in: &output, offset: slice.tableOffset + 8, width: tableField, order: fatOrder)
            putMachO(UInt64(length), in: &output, offset: slice.tableOffset + 8 + tableField, width: tableField, order: fatOrder)
        }
    }
}

private func addMachO(_ left: Int, _ right: Int) throws -> Int {
    let (result, overflow) = left.addingReportingOverflow(right)
    guard right >= 0, !overflow else { throw MachOLayoutError.exceedsBudget }
    return result
}

private func alignMachO(_ offset: Int, to alignment: Int) throws -> Int {
    try addMachO(offset, alignment - 1) & ~(alignment - 1)
}

private func readOutputWord(_ data: Data, offset: Int, order: MachOLayout.ByteOrder) -> UInt64 {
    var value: UInt64 = 0
    for index in 0..<4 {
        value = (value << 8) | UInt64(data[order == .bigEndian ? offset + index : offset + 3 - index])
    }
    return value
}

private func putMachO(_ value: UInt64, in data: inout Data, offset: Int, width: Int, order: MachOLayout.ByteOrder) {
    for index in 0..<width {
        let shift = (order == .littleEndian ? index : width - 1 - index) * 8
        data[offset + index] = UInt8(truncatingIfNeeded: value >> shift)
    }
}

private func appendBytes(
    _ input: Data, range: Range<Int>, to output: inout Data, checkpoint: () throws -> Void
) throws {
    for start in stride(from: range.lowerBound, to: range.upperBound, by: 65_536) {
        try checkMachO(checkpoint)
        let length = min(65_536, range.upperBound - start)
        let first = input.startIndex + start
        output.append(contentsOf: input[first..<(first + length)])
    }
}

private func appendZeros(_ count: Int, to output: inout Data, checkpoint: () throws -> Void) throws {
    var remaining = count
    while remaining > 0 {
        try checkMachO(checkpoint)
        let length = min(65_536, remaining)
        output.append(Data(count: length))
        remaining -= length
    }
}
