import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class T06ContractAcceptanceTests: XCTestCase {
    func testCanonicalBooleanEntitlementAgreesAcrossBothRepresentations() throws {
        let expected = try ProvisioningEntitlements(entries: [.init(key: "get-task-allow", value: .boolean(true))])
        let plist = try PropertyListSerialization.data(fromPropertyList: ["get-task-allow": true], format: .xml, options: 0)
        let xml = framed(0xfade7171, plist)
        let der = framed(0xfade7172, Data([0x70, 0x1a, 0x02, 0x01, 0x01, 0xb0, 0x15, 0x30, 0x13, 0x0c, 0x0e])
            + Data("get-task-allow".utf8) + Data([0x01, 0x01, 0xff]))
        XCTAssertTrue(try SignedPolicyAssertions.verifyEntitlements(xml: xml, der: der, expected: expected))

        let absent = try ProvisioningEntitlements(entries: [])
        XCTAssertFalse(try SignedPolicyAssertions.verifyEntitlements(xml: xml, der: der, expected: absent))
        XCTAssertFalse(try SignedPolicyAssertions.verifyEntitlements(xml: xml, der: nil, expected: expected))
        var nonCanonical = der
        nonCanonical[nonCanonical.count - 1] = 0x01
        XCTAssertThrowsError(try SignedPolicyAssertions.verifyEntitlements(xml: xml, der: nonCanonical, expected: expected)) {
            guard case SignedOutputError.malformed = $0 else { return XCTFail("Expected malformed DER.") }
        }
    }

    private func framed(_ magic: UInt32, _ payload: Data) -> Data {
        var result = Data()
        for value in [magic, UInt32(payload.count + 8)] {
            withUnsafeBytes(of: value.bigEndian) { result.append(contentsOf: $0) }
        }
        result.append(payload)
        return result
    }
}

#if os(macOS)
extension T06ContractAcceptanceTests {
    func testThinAndUniversalContainersUseTheirIndependentlySignedSlices() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        let first = fixture.executable
        let image = try XCTUnwrap(SignedExecutable(first, check: {}).slices.first)
        let secondPages = try bigEndianX86Pages(Data(image.code))
        let second = try FixtureCMS(existing: fixture.root, team: fixture.team).executable(
            identifier: fixture.identifier, info: fixture.info, seal: fixture.seal, withEntitlements: true,
            preparedPages: secondPages).bytes
        for thin in [first, second] {
            let slices = try SignedExecutable(thin, check: {}).slices
            XCTAssertEqual(slices.count, 1)
            try assertVerified(XCTUnwrap(slices.first), fixture: fixture)
        }

        for wide in [false, true] {
            for bigEndian in [false, true] {
                let bytes = try universal(arm: first, x86: second, wide: wide, bigEndian: bigEndian)
                let slices = try SignedExecutable(bytes, check: {}).slices
                XCTAssertEqual(slices.count, 2)
                XCTAssertEqual(slices.map { Data($0.code.prefix(4)) }, [Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xfe, 0xed, 0xfa, 0xcf])])
                XCTAssertEqual(slices.map { Data($0.code) }, [Data(image.code), secondPages])
                for slice in slices { try assertVerified(slice, fixture: fixture) }
            }
        }
    }

    func testEachProtectedCodeByteRejectsAOneBitChange() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        let original = try XCTUnwrap(SignedExecutable(fixture.executable, check: {}).slices.first)
        XCTAssertTrue(try original.verifyPages(check: {}))
        XCTAssertEqual(original.code.count, 8_192)
        try assertRejectedChanges(in: 0..<original.code.count, bytes: fixture.executable) { candidate in
            let parsed = try SignedExecutable(candidate, check: {})
            let slice = try XCTUnwrap(parsed.slices.first)
            return try slice.verifyPages(check: {})
        }
        try assertVerified(original, fixture: fixture)
    }

    func testEachCodeDirectoryByteAndEachSpecialSlotInputByteIsBound() throws {
        let fixture = try SignedVerificationFixture()
        defer { fixture.remove() }
        let original = try XCTUnwrap(SignedExecutable(fixture.executable, check: {}).slices.first)
        try assertVerified(original, fixture: fixture)
        let directory = try XCTUnwrap(fixture.blobs[0])
        try assertRejectedChanges(in: directory, bytes: fixture.executable) { candidate in
            let parsed = try SignedExecutable(candidate, check: {})
            let slice = try XCTUnwrap(parsed.slices.first)
            return slice.verifyCMS(certificate: fixture.certificate)
        }
        let cms = try XCTUnwrap(fixture.blobs[0x10000])
        // The independently generated single-signer fixture's final octets are its RSA signature.
        let signatureLength = 256
        XCTAssertGreaterThan(cms.count, signatureLength)
        try assertRejectedChanges(in: (cms.upperBound - signatureLength)..<cms.upperBound, bytes: fixture.executable) { candidate in
            let parsed = try SignedExecutable(candidate, check: {})
            let slice = try XCTUnwrap(parsed.slices.first)
            return slice.verifyCMS(certificate: fixture.certificate)
        }

        for slot in [2, 5, 7] {
            try assertRejectedChanges(in: XCTUnwrap(fixture.blobs[slot]), bytes: fixture.executable) { candidate in
                let parsed = try SignedExecutable(candidate, check: {})
                let slice = try XCTUnwrap(parsed.slices.first)
                return try slice.verifySpecialSlots(info: fixture.info, resources: fixture.seal)
            }
        }
        try assertRejectedChanges(in: fixture.info.indices, bytes: fixture.info) {
            try original.verifySpecialSlots(info: $0, resources: fixture.seal)
        }
        try assertRejectedChanges(in: fixture.seal.indices, bytes: fixture.seal) {
            try original.verifySpecialSlots(info: fixture.info, resources: $0)
        }
        try assertVerified(original, fixture: fixture)
    }

    private func assertVerified(_ slice: SignedExecutable.Slice, fixture: SignedVerificationFixture) throws {
        XCTAssertEqual(slice.signingIdentifier, fixture.identifier)
        XCTAssertEqual(slice.team, fixture.team)
        XCTAssertTrue(try slice.verifyPages(check: {}))
        XCTAssertTrue(try slice.verifySpecialSlots(info: fixture.info, resources: fixture.seal))
        XCTAssertTrue(slice.verifyCMS(certificate: fixture.certificate))
        XCTAssertTrue(try SignedPolicyAssertions.verifyRequirement(slice.specialBlobs[2],
            identifier: fixture.identifier, team: fixture.team))
        XCTAssertTrue(try SignedPolicyAssertions.verifyEntitlements(xml: slice.specialBlobs[5],
            der: slice.specialBlobs[7], expected: fixture.entitlements))
    }

    private func assertRejectedChanges(in positions: Range<Int>, bytes: Data, isValid: (Data) throws -> Bool)
        throws {
        XCTAssertFalse(positions.isEmpty)
        for offset in positions {
            var changed = bytes
            changed[offset] ^= 1
            do {
                if try isValid(changed) {
                    XCTFail("A changed protected byte was accepted at offset \(offset).")
                    return
                }
            } catch is SignedOutputError {
                // Refusing a malformed signed structure also rejects the candidate.
            }
        }
    }

    private func bigEndianX86Pages(_ input: Data) throws -> Data {
        guard input.count == 8_192 else { throw CocoaError(.fileReadCorruptFile) }
        var result = input
        result.replaceSubrange(4..<12, with: [7, 0, 0, 1, 3, 0, 0, 0])
        // Reverse the numeric fields in the fixture's Mach-O header, two LC_SEGMENT_64
        // records, and final LC_CODE_SIGNATURE. Segment names and the code bytes are unchanged.
        let headerWords = stride(from: 0, to: 32, by: 4).map { $0..<($0 + 4) }
        let segmentNumbers = [0..<4, 4..<8, 24..<32, 32..<40, 40..<48, 48..<56, 56..<60, 60..<64, 64..<68, 68..<72]
        let segments = [32, 104].flatMap { base in
            segmentNumbers.map { (base + $0.lowerBound)..<(base + $0.upperBound) }
        }
        let signature = stride(from: 176, to: 192, by: 4).map { $0..<($0 + 4) }
        for field in headerWords + segments + signature {
            result.replaceSubrange(field, with: Array(result[field].reversed()))
        }
        return result
    }

    private func universal(arm: Data, x86: Data, wide: Bool, bigEndian: Bool) throws -> Data {
        let firstOffset = 16_384
        let nextOffset = 32_768
        let slices: [(UInt32, UInt32, Int, Data)] = [(0x0100000c, 0, firstOffset, arm), (0x01000007, 3, nextOffset, x86)]
        var result = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) { result.append(contentsOf: $0) }
        }
        append(UInt32(wide ? 0xcafebabf : 0xcafebabe))
        append(UInt32(slices.count))
        for (cpu, subtype, offset, bytes) in slices {
            append(cpu)
            append(subtype)
            if wide {
                append(UInt64(offset))
                append(UInt64(bytes.count))
                append(UInt32(14))
                append(UInt32(0))
            } else {
                append(UInt32(offset))
                append(UInt32(bytes.count))
                append(UInt32(14))
            }
        }
        for (_, _, offset, bytes) in slices {
            guard result.count <= offset else { throw CocoaError(.fileWriteOutOfSpace) }
            result.append(Data(count: offset - result.count))
            result.append(bytes)
        }
        return result
    }
}
#endif
