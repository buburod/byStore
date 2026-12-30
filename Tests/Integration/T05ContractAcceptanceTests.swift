@_spi(PrivateStore) import ByStoreDomain
import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor
final class T05ContractAcceptanceTests: XCTestCase {
    func testWideDescriptorArchiveRemainsReadableAcrossChecksumAndEOFFailures() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let member = TestZIPMember.deflated("Payload/Demo.app/private-t05-resource")
        let bytes = TestZIP.make([member], zip64: true, descriptor: true)
        let source = try await rig.protect(bytes)
        let retained = try await rig.adapter.extract(source.lease, for: source.job, authorization: source.authorization,
            policy: ArchivePolicy(streamingBufferBytes: 4))
        let stageNames = try rig.stageNames()

        let stored = TestZIPMember("private-t05-resource", text: "fixed archive input")
        let altered = TestZIPMember(stored.path, plain: stored.plain,
            compressed: Data("Fixed archive input".utf8), mode: stored.mode, method: 0)
        let invalid = [TestZIP.make([altered], zip64: true), Data(bytes.dropLast())]
        for rejected in invalid {
            let input = try await rig.protect(rejected)
            await expect(.integrityFailure) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                    policy: ArchivePolicy())
            }
            XCTAssertEqual(try rig.stageNames(), stageNames)
        }
        try await rig.adapter.withStage(retained, authorization: source.stageAuthorization) { directory in
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(member.path)), member.plain)
        }
        let reopened = try await rig.read(source.lease.file, authorization: source.authorization)
        let confirmBytes: @Sendable (UnsafeRawBufferPointer) -> Void = {
            XCTAssertTrue(Data($0).elementsEqual(bytes))
        }
        try await rig.fixture.files.withBorrowedFile(reopened, authorization: source.authorization, using: confirmBytes)
        try await rig.adapter.release(retained, authorization: source.stageAuthorization)
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    func testCloseFailureAndCancellationDiscardOnlyTheirOwnStages() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let original = TestZIPMember("payload", text: "last good")
        let valid = try await rig.protect(TestZIP.make([original]))
        let old = try await rig.adapter.extract(valid.lease, for: valid.job, authorization: valid.authorization,
            policy: ArchivePolicy())
        let stageNames = try rig.stageNames()

        let failing = rig.instrument { point, _ in
            if case .afterFileClose = point { return true }
            return false
        }
        let rejected = try await rig.protect(TestZIP.make([TestZIPMember("payload", text: "close-refused")]))
        await expect(.persistenceFailure) {
            _ = try await failing.extract(rejected.lease, for: rejected.job, authorization: rejected.authorization,
                policy: ArchivePolicy())
        }
        XCTAssertEqual(try rig.stageNames(), stageNames)

        let interrupted = rig.instrument { point, _ in
            if case .afterFileClose = point { withUnsafeCurrentTask { $0?.cancel() } }
            return false
        }
        let cancelInput = try await rig.protect(TestZIP.make([TestZIPMember("payload", text: "cancelled")]))
        let worker = Task {
            try await interrupted.extract(cancelInput.lease, for: cancelInput.job, authorization: cancelInput.authorization,
                policy: ArchivePolicy())
        }
        await expect(.cancelled, certainty: .cancelled) { _ = try await worker.value }
        XCTAssertEqual(try rig.stageNames(), stageNames)
        try await rig.adapter.withStage(old, authorization: valid.stageAuthorization) {
            XCTAssertEqual(try Data(contentsOf: $0.appendingPathComponent(original.path)), original.plain)
        }
        try await rig.adapter.release(old, authorization: valid.stageAuthorization)
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    func testZIPWidthsShareTheExactQuotaBoundaryAndCanRetryWithoutReplacingInput() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let first = TestZIPMember("one", text: "123")
        let second = TestZIPMember("two", text: "456")
        for wide in [false, true] {
            let bytes = TestZIP.make([first, second], zip64: wide)
            let input = try await rig.protect(bytes)
            await expect(.invalidInput) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                    policy: ArchivePolicy(singleEntryExpandedBytes: 3, totalExpandedBytes: 5, entryCount: 2))
            }
            XCTAssertTrue(try rig.stageNames().isEmpty)
            let file = try await rig.read(input.lease.file, authorization: input.authorization)
            let exact = try ArchivePolicy(compressedInputBytes: UInt64(bytes.count), singleEntryExpandedBytes: 3,
                totalExpandedBytes: 6, entryCount: 2, pathUTF8Bytes: 3, pathDepth: 1, expansionRatio: 1, streamingBufferBytes: 1)
            let stage = try await rig.adapter.extract(file, for: input.job, authorization: input.authorization, policy: exact)
            XCTAssertEqual(stage.entryCount, 2)
            XCTAssertEqual(stage.expandedBytes, 6)
            try await rig.adapter.withStage(stage, authorization: input.stageAuthorization) { directory in
                for member in [first, second] {
                    XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(member.path)), member.plain)
                }
            }
            try await rig.adapter.release(stage, authorization: input.stageAuthorization)
        }
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected typed archive refusal", line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-t05-resource"), line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-t05-resource"), line: line)
        } catch { XCTFail("Expected Failure, got \(type(of: error))", line: line) }
    }
}
