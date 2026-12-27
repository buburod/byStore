import Foundation
import XCTest
import ByStoreSigningPrimitives

final class BSTART0003Tests: XCTestCase {
    func testThinEndianVariantsAndExistingSignatureLength() throws {
        for wide in [false, true] {
            for big in [false, true] {
                let input = thin(wide: wide, big: big)
                let policy = try validator()
                let layout = try policy.inspect(input)
                let original = try XCTUnwrap(layout.slices.first)
                XCTAssertEqual(layout.format, .thin)
                XCTAssertEqual(original.is64Bit, wide)
                XCTAssertEqual(original.byteOrder, big ? .bigEndian : .littleEndian)
                XCTAssertNil(original.signature)

                let prepared = try policy.prepareSigning(input, signatureCapacities: [29])
                XCTAssertEqual(prepared.signatureSlots, [1_056..<1_088])
                XCTAssertEqual(prepared.bytes[384..<1_053], input[384..<1_053])
                let candidate = try policy.inspect(prepared.bytes)
                XCTAssertEqual(candidate.slices.first?.signature, prepared.signatureSlots[0])
                #if os(macOS)
                try withDirectory { directory in
                    let file = directory.appendingPathComponent("thin")
                    try prepared.bytes.write(to: file)
                    let header = try run("otool", ["-h", file.path])
                    XCTAssertTrue(header.contains("MH_MAGIC") || header.contains("0xfeed"))
                    let commands = try run("otool", ["-l", file.path])
                    XCTAssertTrue(commands.contains("LC_CODE_SIGNATURE"), commands)
                    XCTAssertTrue(commands.contains("dataoff 1056"))
                }
                #endif
            }
        }
    }

    func testFat32AndFat64PreserveEachSliceAndOutsideBytes() throws {
        let arm = thin(wide: true, big: false, arm: true)
        let x86 = thin(wide: true, big: false)
        for wide in [false, true] {
            for big in [false, true] {
                let input = fat(arm: arm, x86: x86, wide: wide, big: big)
                let validator = try validator()
                let initial = try validator.inspect(input)
                XCTAssertEqual(initial.slices.map(\.bytes.lowerBound), [16_384, 4_096])
                let prepared = try validator.prepareSigning(input, signatureCapacities: [250, 62])
                let result = try validator.inspect(prepared.bytes)
                XCTAssertEqual(result.format, wide ? .fat64 : .fat32)
                XCTAssertEqual(initial.slices.map(\.cpuType), result.slices.map(\.cpuType))
                XCTAssertEqual(result.slices.map(\.bytes), prepared.slices)
                for (prior, current) in zip(initial.slices, result.slices) {
                    let before = prior.bytes.lowerBound
                    let after = current.bytes.lowerBound
                    XCTAssertEqual(input[(before + 384)..<(before + 1_053)], prepared.bytes[(after + 384)..<(after + 1_053)])
                    let signature = try XCTUnwrap(current.signature)
                    XCTAssertEqual(signature.upperBound, current.bytes.count)
                }
                XCTAssertEqual(prepared.bytes.suffix(4), input.suffix(4))
                XCTAssertTrue(prepared.bytes.contains(0xee)) // Original nonzero inter-slice padding.
                #if os(macOS)
                if big {
                    try withDirectory { directory in
                        let file = directory.appendingPathComponent("universal")
                        try prepared.bytes.write(to: file)
                        let independent = try run("lipo", ["-archs", file.path])
                        XCTAssertEqual(Set(independent.split(whereSeparator: \.isWhitespace)), ["arm64", "x86_64"])
                        let commands = try run("otool", ["-arch", "all", "-l", file.path])
                        XCTAssertEqual(commands.components(separatedBy: "LC_CODE_SIGNATURE").count, 3)
                    }
                }
                #endif
            }
        }
    }

    func testReplacementPreservesNonterminalSignatureTail() throws {
        let policy = try validator()
        let input = try policy.prepareSigning(thin(wide: true, big: false), signatureCapacities: [32])
        let first = try input.assemble(signatures: [Data(repeating: 0x7d, count: 32)])
        let terminal = try policy.prepareSigning(first, signatureCapacities: [80])
        XCTAssertEqual(terminal.signatureSlots.first?.lowerBound, input.signatureSlots.first?.lowerBound)
        var withTail = first
        withTail.append(contentsOf: [0xd4, 0x17, 0x6a])
        let replacement = try policy.prepareSigning(withTail, signatureCapacities: [80])
        XCTAssertEqual(replacement.bytes[first.count..<withTail.count], withTail[first.count..<withTail.count])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(replacement.signatureSlots.first).lowerBound, withTail.count)
    }

    func testMalformedRangesAndUnsupportedInputsLeaveOriginalIntact() throws {
        let policy = try validator()
        let input = thin(wide: true, big: false)
        var invalidCommand = input
        write(0, to: &invalidCommand, at: 36)
        XCTAssertThrowsError(try policy.prepareSigning(invalidCommand, signatureCapacities: [16])) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
        var invalidFileSize = input
        write(UInt64.max, to: &invalidFileSize, at: 32 + 48, width: 8)
        XCTAssertThrowsError(try policy.inspect(invalidFileSize)) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
        let noSpace = thin(wide: true, big: false, payload: 256)
        XCTAssertThrowsError(try policy.prepareSigning(noSpace, signatureCapacities: [16])) {
            XCTAssertEqual($0 as? MachOLayoutError, .unsupported(.insufficientHeaderSpace))
        }
        var occupiedPadding = input
        occupiedPadding[256] = 0xff
        let saved = occupiedPadding
        XCTAssertThrowsError(try policy.prepareSigning(occupiedPadding, signatureCapacities: [16])) {
            XCTAssertEqual($0 as? MachOLayoutError, .unsupported(.insufficientHeaderSpace))
        }
        XCTAssertEqual(saved, occupiedPadding)
        let encrypted = thin(wide: true, big: false, encrypted: true)
        XCTAssertTrue(try XCTUnwrap(policy.inspect(encrypted).slices.first).isEncrypted)
        XCTAssertThrowsError(try policy.prepareSigning(encrypted, signatureCapacities: [16])) {
            XCTAssertEqual($0 as? MachOLayoutError, .unsupported(.encrypted))
        }
        XCTAssertThrowsError(try policy.inspect(Data(input.prefix(36)))) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
    }

    func testFat64BoundsRecordBudgetsAndCancellation() throws {
        let policy = try validator()
        let original = fat(arm: thin(wide: true, big: false, arm: true),
                           x86: thin(wide: true, big: false), wide: true, big: true)
        var tooFar = original
        write(UInt64.max, to: &tooFar, at: 16, width: 8, big: true)
        XCTAssertThrowsError(try policy.inspect(tooFar)) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
        var wrongArchitecture = original
        write(7, to: &wrongArchitecture, at: 8, big: true)
        XCTAssertThrowsError(try policy.inspect(wrongArchitecture)) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
        var overlapping = original
        write(16_384, to: &overlapping, at: 48, width: 8, big: true)
        XCTAssertThrowsError(try policy.inspect(overlapping)) {
            XCTAssertEqual($0 as? MachOLayoutError, .malformed)
        }
        XCTAssertThrowsError(try MachOValidation(maximumBytes: original.count, maximumRecords: 2).inspect(original)) {
            XCTAssertEqual($0 as? MachOLayoutError, .exceedsBudget)
        }
        XCTAssertThrowsError(try MachOValidation(maximumBytes: original.count, maximumRecords: 100)
            .prepareSigning(original, signatureCapacities: [64, 64])) {
            XCTAssertEqual($0 as? MachOLayoutError, .exceedsBudget)
        }
        XCTAssertThrowsError(try policy.prepareSigning(original, signatureCapacities: [.max, 16])) {
            XCTAssertEqual($0 as? MachOLayoutError, .exceedsBudget)
        }
        var checkpoints = 0
        XCTAssertThrowsError(try policy.prepareSigning(original, signatureCapacities: [16, 16]) {
            checkpoints += 1
            if checkpoints == 6 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checkpoints, 6)
        XCTAssertEqual(try policy.inspect(original).slices.count, 2)
    }

    #if os(macOS)
    func testAppleToolchainCanSignAndVerifyAnIndependentCompiledFixture() throws {
        try withDirectory { directory in
            let source = directory.appendingPathComponent("example.c")
            let input = directory.appendingPathComponent("unsigned")
            let candidate = directory.appendingPathComponent("candidate")
            try Data("int main(void) { return 0; }\n".utf8).write(to: source)
            _ = try run("clang", ["-target", "arm64-apple-macos14.0", "-Wl,-headerpad,0x100",
                                 "-Wl,-no_adhoc_codesign", source.path, "-o", input.path])
            let bytes = try Data(contentsOf: input)
            let policy = try validator()
            XCTAssertNil(try policy.inspect(bytes).slices[0].signature)
            let layout = try policy.prepareSigning(bytes, signatureCapacities: [4_096])
            try layout.bytes.write(to: candidate)
            XCTAssertTrue(try run("otool", ["-l", candidate.path]).contains("LC_CODE_SIGNATURE"))
            // Establish the oracle independently from the pristine compiler output.
            // A zero-filled reservation is working state and codesign rejects it.
            let oracle = directory.appendingPathComponent("oracle")
            try FileManager.default.copyItem(at: input, to: oracle)
            _ = try execute("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", oracle.path])
            _ = try execute("/usr/bin/codesign", ["--verify", "--strict", oracle.path])
            let signed = try Data(contentsOf: oracle)
            let signatureRange = try XCTUnwrap(policy.inspect(signed).slices[0].signature)
            let reopened = try policy.prepareSigning(signed, signatureCapacities: [signatureRange.count])
            XCTAssertEqual(reopened.signatureSlots, [signatureRange])
            XCTAssertEqual(reopened.bytes.prefix(signatureRange.lowerBound), signed.prefix(signatureRange.lowerBound))
            let restored = try reopened.assemble(signatures: [Data(signed[signatureRange])])
            XCTAssertEqual(restored, signed)
            try restored.write(to: candidate)
            _ = try execute("/usr/bin/codesign", ["--verify", "--strict", candidate.path])
            XCTAssertEqual(try Data(contentsOf: input), bytes)
            XCTAssertEqual(String(reflecting: layout), "PreparedMachO(<redacted>)")
        }
    }
    #endif

    private func validator() throws -> MachOValidation {
        try MachOValidation(maximumBytes: 16_777_216, maximumRecords: 1_000)
    }

    private func thin(wide: Bool, big: Bool, arm: Bool = false, payload: Int = 384, encrypted: Bool = false) -> Data {
        let headerSize = wide ? 32 : 28
        let segmentSize = wide ? 72 : 56
        let sectionSize = wide ? 80 : 68
        let width = wide ? 8 : 4
        let codeSegment = headerSize
        let trailingSegment = codeSegment + segmentSize + sectionSize
        var bytes = Data(repeating: 0, count: 1_053)
        write(wide ? 0xfeed_facf : 0xfeed_face, to: &bytes, at: 0, big: big)
        let cpu: UInt64 = wide ? (arm ? 0x0100_000c : 0x0100_0007) : 18
        write(cpu, to: &bytes, at: 4, big: big)
        write(arm ? 0 : (wide ? 3 : 0), to: &bytes, at: 8, big: big)
        write(2, to: &bytes, at: 12, big: big)
        write(encrypted ? 3 : 2, to: &bytes, at: 16, big: big)
        write(UInt64(segmentSize * 2 + sectionSize + (encrypted ? 24 : 0)), to: &bytes, at: 20, big: big)
        for (start, name, file, size, vm, sections) in [
            (codeSegment, "__TEXT", 0, 1_024, 4_096, 1),
            (trailingSegment, "__LINKEDIT", 1_024, 29, 8_192, 0)
        ] {
            write(wide ? 0x19 : 1, to: &bytes, at: start, big: big)
            write(UInt64(segmentSize + sections * sectionSize), to: &bytes, at: start + 4, big: big)
            bytes.replaceSubrange((start + 8)..<(start + 8 + name.utf8.count), with: name.utf8)
            for (index, value) in [vm, 4_096, file, size].enumerated() {
                write(UInt64(value), to: &bytes, at: start + 24 + width * index, width: width, big: big)
            }
            write(UInt64(sections), to: &bytes, at: start + (wide ? 64 : 48), big: big)
        }
        let section = codeSegment + segmentSize
        bytes.replaceSubrange((section)..<(section + 6), with: "__text".utf8)
        bytes.replaceSubrange((section + 16)..<(section + 22), with: "__TEXT".utf8)
        write(UInt64(4_096 + payload), to: &bytes, at: section + 32, width: width, big: big)
        write(8, to: &bytes, at: section + 32 + width, width: width, big: big)
        write(UInt64(payload), to: &bytes, at: section + 32 + 2 * width, big: big)
        bytes.replaceSubrange(payload..<(payload + 8), with: [1, 2, 3, 4, 5, 6, 7, 8])
        if encrypted {
            let at = trailingSegment + segmentSize
            write(0x2c, to: &bytes, at: at, big: big)
            write(24, to: &bytes, at: at + 4, big: big)
            write(UInt64(payload), to: &bytes, at: at + 8, big: big)
            write(8, to: &bytes, at: at + 12, big: big)
            write(1, to: &bytes, at: at + 16, big: big)
        }
        return bytes
    }

    private func fat(arm: Data, x86: Data, wide: Bool, big: Bool) -> Data {
        let entries = [arm, x86]
        let offsets = [16_384, 4_096]
        let alignment = [14, 12]
        let stride = wide ? 32 : 20
        let field = wide ? 8 : 4
        var bytes = Data(repeating: 0, count: offsets[0] + arm.count)
        write(wide ? 0xcafe_babf : 0xcafe_babe, to: &bytes, at: 0, big: big)
        write(2, to: &bytes, at: 4, big: big)
        for index in entries.indices {
            let base = 8 + stride * index
            let data = entries[index]
            write(index == 0 ? 0x0100_000c : 0x0100_0007, to: &bytes, at: base, big: big)
            write(index == 0 ? 0 : 3, to: &bytes, at: base + 4, big: big)
            write(UInt64(offsets[index]), to: &bytes, at: base + 8, width: field, big: big)
            write(UInt64(data.count), to: &bytes, at: base + 8 + field, width: field, big: big)
            write(UInt64(alignment[index]), to: &bytes, at: base + 8 + field * 2, big: big)
            bytes.replaceSubrange(offsets[index]..<(offsets[index] + data.count), with: data)
        }
        bytes[8_192] = 0xee
        bytes.append(contentsOf: [0x79, 0x84, 0x5d, 0x14])
        return bytes
    }

    private func write(_ value: UInt64, to data: inout Data, at start: Int, width: Int = 4, big: Bool = false) {
        for i in 0..<width {
            data[start + i] = UInt8(truncatingIfNeeded: value >> ((big ? width - 1 - i : i) * 8))
        }
    }

    #if os(macOS)
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let parent = ProcessInfo.processInfo.environment["BYSTORE_MACHO_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let directory = parent.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory)
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> String {
        try execute("/usr/bin/xcrun", [tool] + arguments)
    }

    private func execute(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, output)
        XCTAssertFalse(output.localizedCaseInsensitiveContains("malformed"), output)
        return output
    }
    #endif
}
