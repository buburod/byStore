@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import Darwin
import Foundation
import XCTest

@MainActor
final class BSTVAL0015Tests: XCTestCase {
    func testShortDownloadAndCompressedQuotaPreserveTheCommittedOriginal() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let original = try ArtifactDownloadFixture.archive()
        let next = try ArtifactDownloadFixture.archive(executable: "a different inert fixture")
        let goodURL = FixtureHTTP.response(original)
        let shortURL = FixtureHTTP.response(next, interrupt: true)
        let excessURL = FixtureHTTP.response(next, includeLength: false)
        defer { for url in [goodURL, shortURL, excessURL] { FixtureHTTP.remove(url) } }

        let workflow = rig.workflow()
        let admitted = try await workflow.acquire(rig.input(.remote(goodURL), bytes: original),
            policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: rig.revision())
        let lastGood = try await rig.revision()
        let short = try rig.input(.remote(shortURL), bytes: next)
        await expect(.transportFailure, input: short) {
            _ = try await workflow.acquire(short, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: lastGood)
        }
        XCTAssertEqual(FixtureHTTP.requests(shortURL), 1)
        let excess = try rig.input(.remote(excessURL))
        await expect(.invalidInput, input: excess) {
            _ = try await workflow.acquire(excess, policy: AcquisitionPolicy(maximumCompressedBytes: UInt64(next.count - 1)),
                archive: ArchivePolicy(), expected: lastGood)
        }
        let current = try await rig.revision()
        let recovered = try await rig.original(admitted)
        XCTAssertEqual(recovered, original)
        XCTAssertEqual(current, lastGood)
        try rig.checkTransientStagesAreEmpty()
    }

    func testDiskFullPreservesTheCurrentRevisionUntilAnExplicitFreshAttempt() async throws {
        let disk = ArchiveDiskFault()
        let rig = try await ArtifactDownloadFixture.make(fileFault: { disk.error(at: $0) })
        defer { rig.cleanup() }
        let workflow = rig.workflow()
        let original = try ArtifactDownloadFixture.archive()
        let candidate = try ArtifactDownloadFixture.archive(executable: "next inert fixture")
        let selection = AcquisitionSource.localSelection(rig.selectionID)
        try original.write(to: rig.selection)
        let first = try await workflow.acquire(rig.input(selection, bytes: original), policy: AcquisitionPolicy(),
            archive: ArchivePolicy(), expected: rig.revision())
        let revision = try await rig.revision()

        try candidate.write(to: rig.selection)
        let blocked = try rig.input(selection, bytes: candidate)
        disk.set(true)
        await expect(.backendFailure, input: blocked, domain: .persistence, backendCode: Int(ENOSPC)) {
            _ = try await workflow.acquire(blocked, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        disk.set(false)
        let afterFailure = try await rig.revision()
        let retained = try await rig.original(first)
        XCTAssertEqual(afterFailure, revision)
        XCTAssertEqual(retained, original)
        try rig.checkTransientStagesAreEmpty()

        let retry = try rig.input(selection, bytes: candidate)
        XCTAssertNotEqual(retry.operation, blocked.operation)
        let committed = try await workflow.acquire(retry, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        let updated = try await rig.original(committed)
        XCTAssertEqual(updated, candidate)
        XCTAssertNotEqual(committed.artifact, first.artifact)
        try rig.checkTransientStagesAreEmpty()
    }

    func testCancelledSelectionAndExpiredAdmissionLeaveLastGoodUnchanged() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let original = try ArtifactDownloadFixture.archive()
        let selection = AcquisitionSource.localSelection(rig.selectionID)
        try original.write(to: rig.selection)
        let first = try await rig.workflow().acquire(rig.input(selection, bytes: original), policy: AcquisitionPolicy(),
            archive: ArchivePolicy(), expected: rig.revision())
        let revision = try await rig.revision()

        let cancelled = try rig.input(selection)
        let workflow = rig.workflow(resolve: { _, _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return rig.selection
        })
        let task = Task {
            try await workflow.acquire(cancelled, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        await expect(.cancelled, input: cancelled) { _ = try await task.value }
        let expired = try rig.input(selection, deadline: .init(instant: rig.clock.now()))
        await expect(.deadlineExceeded, input: expired) {
            _ = try await rig.workflow().acquire(expired, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        let current = try await rig.revision()
        let retained = try await rig.original(first)
        XCTAssertEqual(current, revision)
        XCTAssertEqual(retained, original)
        try rig.checkTransientStagesAreEmpty()
    }

    private func expect(_ code: FailureCode, input: AcquisitionSpec, domain: FailureDomain? = nil,
                        backendCode: Int? = nil, line: UInt = #line, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("Expected typed acquisition refusal", line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, line: line)
            if let domain { XCTAssertEqual(failure.domain, domain, line: line) }
            if let backendCode { XCTAssertEqual(failure.backendCode, backendCode, line: line) }
            XCTAssertEqual(failure.operationID, input.operation.operationID, line: line)
            XCTAssertEqual(failure.attemptID, input.operation.attemptID, line: line)
            XCTAssertEqual(failure.scope, input.scope, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), line: line)
        } catch { XCTFail("Expected Failure, got \(type(of: error))", line: line) }
    }
}

private final class ArchiveDiskFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func set(_ value: Bool) { lock.withLock { armed = value } }
    func error(at point: ProtectedFileFaultPoint) -> Int32? { lock.withLock { armed && point == .write ? ENOSPC : nil } }
}
