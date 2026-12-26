@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTART0012Tests: XCTestCase {
    func testExactBytesAreDeduplicatedAndReopenAsTheSameOriginal() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let (original, file) = try await remember(fixture, owner: owner, store: store)

        let nextOperation = fixture.newOperation()
        let (candidate, duplicate) = try await fixture.place(Self.payload, operation: nextOperation)
        XCTAssertNotEqual(candidate.storageReferenceID, original.storageReferenceID)
        XCTAssertEqual(candidate.id, original.id)
        let revision = try await fixture.revision(store)
        let chosen = try await owner.rememberOriginal(candidate, file: duplicate,
            request: request(fixture, artifact: candidate, operation: nextOperation), expected: revision, batchID: UUID())
        XCTAssertEqual(chosen, original)
        let after = try await fixture.revision(store)
        XCTAssertEqual(after, revision)
        try await store.close()

        let reopened = try await fixture.open()
        let cache = OriginalPayloadCache(owner: fixture.owner(reopened), clock: fixture.clock)
        let job = fixture.newOperation()
        let delivered = try await cache.withOriginal(request(fixture, artifact: original, operation: job)) { use in
            XCTAssertEqual(use.lease.operation, job)
            XCTAssertEqual(use.resource.reference, .file(file))
            XCTAssertEqual(use.resource.key.partition.family, .artifactFiles)
            return use.lease.artifact
        }
        XCTAssertEqual(delivered, original)
        try await reopened.close()
    }

    func testTwoActiveJobsAndTheirExactReleaseControlEviction() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let (artifact, file) = try await remember(fixture, owner: owner, store: store)
        let first = try await owner.retainOriginal(request(fixture, artifact: artifact))
        let second = try await owner.retainOriginal(request(fixture, artifact: artifact))
        let a = try XCTUnwrap(first)
        let b = try XCTUnwrap(second)
        XCTAssertNotEqual(a.lease.id, b.lease.id)
        XCTAssertNotEqual(a.lease.operation, b.lease.operation)
        let sameID = try ArtifactLease(id: b.lease.id, artifact: artifact, operation: a.lease.operation,
            scope: b.lease.scope, generations: b.lease.generations, deadline: b.lease.deadline, issuedAt: fixture.clock.now())
        await owner.releaseOriginal(try OriginalPayloadLease(lease: sameID, file: file))
        await owner.releaseOriginal(a)
        await owner.releaseOriginal(a)

        let eviction = try request(fixture, artifact: artifact)
        let expected = try await fixture.revision(store)
        await assertFailure(.userRejected) {
            _ = try await owner.retireOriginal(eviction, expected: expected, batchID: UUID())
        }
        let unchanged = try await fixture.revision(store)
        XCTAssertEqual(unchanged, expected)
        await owner.releaseOriginal(b)
        let receipt = try await owner.retireOriginal(eviction, expected: expected, batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        let cache = OriginalPayloadCache(owner: owner, clock: fixture.clock)
        let missed = try await cache.withOriginal(eviction) { _ in
            XCTFail("A retired original went to a new borrower")
            return false
        }
        XCTAssertNil(missed)
        // The metadata retirement leaves M17's protected bytes for guarded recovery.
        let fileScope = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: fixture.deadline)
        let result = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: fileScope)
        guard case .readLease(let fileLease) = result.outcome else { return XCTFail("Original bytes were removed") }
        let payload = Self.payload
        let verify: @Sendable (UnsafeRawBufferPointer) -> Void = { bytes in
            XCTAssertEqual(Data(bytes), payload)
        }
        try await fixture.files.withBorrowedFile(fileLease, authorization: fileScope, using: verify)
        try await store.close()
    }

    func testScopeGenerationByteCountAndArtifactKindRemainIndependent() async throws {
        let fixture = try ArtifactRepositoryFixture(teamScoped: true)
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let (artifact, _) = try await remember(fixture, owner: owner, store: store)
        let fallback = try Scope(installationID: fixture.installation)
        let wrongKind = ArtifactID(digest: artifact.id.digest, kind: ArtifactKindID("private-ambiguous-kind"))
        for checked in [
            try request(fixture, artifact: artifact, scope: fallback),
            try request(fixture, artifact: artifact, generations: ContextGenerations()),
            try request(fixture, artifact: artifact, artifactID: wrongKind),
        ] {
            let missed = try await owner.retainOriginal(checked)
            XCTAssertNil(missed)
        }
        let mismatch = try request(fixture, artifact: artifact, byteCount: artifact.byteCount + 1)
        await assertFailure(.conflictingIdentity, redacting: [
            artifact.storageReferenceID.uuidString, "FIXTUREM08", "private-ambiguous-kind",
        ]) {
            _ = try await owner.retainOriginal(mismatch)
        }
        let actual = try await owner.retainOriginal(request(fixture, artifact: artifact))
        let lease = try XCTUnwrap(actual)
        XCTAssertEqual(lease.lease.artifact, artifact)
        XCTAssertFalse(String(describing: lease).contains(artifact.storageReferenceID.uuidString))
        XCTAssertFalse(String(reflecting: lease).contains("FIXTUREM08"))
        await owner.releaseOriginal(lease)
        try await store.close()
    }

    func testJournalHoldSurvivesProcessLeaseAndStoreReopening() async throws {
        let fixture = try ArtifactRepositoryFixture(teamScoped: true)
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let (artifact, file) = try await remember(fixture, owner: owner, store: store)
        let request = try request(fixture, artifact: artifact)
        let cache = OriginalPayloadCache(owner: owner, clock: fixture.clock)
        let identifier = try await cache.withOriginal(request) { original in
            let operation = original.lease.operation
            let frozen = try FrozenContext(operationID: operation.operationID, scope: fixture.scope,
                configurationRevision: .init(rawValue: 1), generations: fixture.generations,
                deadline: .init(instant: Date().addingTimeInterval(60)), interactionPolicy: .foreground)
            let plan = try OperationPlan(kind: .install, context: frozen, requestID: XCTUnwrap(operation.requestID),
                version: .init(revision: 1, digest: file.digest), deadline: fixture.deadline)
            let snapshot = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
            let journal = OperationJournalStore(store: store, schema: fixture.schema)
            _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .appManagement,
                recovery: JournalRecoveryMetadata(operationResources: .replace([original.resource])))
            return operation.operationID
        }
        XCTAssertEqual(identifier, request.operation.operationID)
        try await store.close()
        let reopened = try await fixture.open()
        let reader = fixture.owner(reopened)
        await assertFailure(.userRejected) {
            _ = try await reader.retireOriginal(request, expected: fixture.revision(reopened), batchID: UUID())
        }
        let unchanged = try await reader.retainOriginal(request)
        XCTAssertEqual(unchanged?.lease.artifact, artifact)
        if let unchanged { await reader.releaseOriginal(unchanged) }
        try await reopened.close()
    }

    func testStaleAndRolledBackWritesCannotPublishAnOriginal() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open(fault: .failAfterFirstMutation)
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Self.payload, operation: operation)
        let request = try request(fixture, artifact: artifact, operation: operation)
        let revision = try await fixture.revision(store)
        await assertFailure(.persistenceFailure) {
            _ = try await owner.rememberOriginal(artifact, file: file, request: request, expected: revision, batchID: UUID())
        }
        let missing = try await owner.retainOriginal(request)
        XCTAssertNil(missing)
        let expected = try await fixture.revision(store)
        XCTAssertEqual(expected, revision)
        let saved = try await owner.rememberOriginal(artifact, file: file, request: request, expected: expected, batchID: UUID())
        XCTAssertEqual(saved, artifact)
        await assertFailure(.staleGeneration) {
            _ = try await owner.retireOriginal(request, expected: revision, batchID: UUID())
        }
        let original = try await owner.retainOriginal(request)
        XCTAssertEqual(original?.lease.artifact, artifact)
        if let original { await owner.releaseOriginal(original) }
        try await store.close()
    }

    func testCancellationReleasesItsLeaseAndForeignReplyKeepsTheOtherLease() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Self.payload, operation: operation)
        let good = try request(fixture, artifact: artifact)
        let lease = try ArtifactLease(id: UUID(), artifact: artifact, operation: good.operation, scope: good.scope,
            generations: good.generations, deadline: good.deadline, issuedAt: fixture.clock.now())
        let response = try OriginalPayloadLease(lease: lease, file: file)
        let delayed = DelayedOriginalOwner(response)
        let cache = OriginalPayloadCache(owner: delayed, clock: fixture.clock)

        await assertFailure(.cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await cache.withOriginal(good) { _ in XCTFail("Cancelled before read"); return false }
            }.value
        }
        let initialReads = await delayed.readCount
        XCTAssertEqual(initialReads, 0)
        let pending = Task {
            try await cache.withOriginal(good) { _ in XCTFail("Cancelled after read"); return false }
        }
        await delayed.waitForRead()
        pending.cancel()
        await delayed.completeRead()
        await assertFailure(.cancelled) { _ = try await pending.value }
        let cancelledReleases = await delayed.releases
        XCTAssertEqual(cancelledReleases, [response])

        let differentJob = try request(fixture, artifact: artifact)
        let foreign = DelayedOriginalOwner(response)
        await foreign.completeRead()
        let foreignCache = OriginalPayloadCache(owner: foreign, clock: fixture.clock)
        await assertFailure(.staleGeneration) {
            _ = try await foreignCache.withOriginal(differentJob) { _ in XCTFail("Foreign job"); return false }
        }
        let foreignReleases = await foreign.releases
        XCTAssertTrue(foreignReleases.isEmpty)
    }

    func testDeadlineAndFailedBorrowerDoNotRetainLiveClaims() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let (artifact, _) = try await remember(fixture, owner: owner, store: store)
        let cache = OriginalPayloadCache(owner: owner, clock: fixture.clock)
        let expired = try request(fixture, artifact: artifact,
            deadline: .init(instant: fixture.clock.now()))
        await assertFailure(.deadlineExceeded) { _ = try await owner.retainOriginal(expired) }
        let current = try request(fixture, artifact: artifact)
        do {
            _ = try await cache.withOriginal(current) { _ -> Bool in throw BorrowFailure.interrupted }
            XCTFail("Expected borrower failure")
        } catch BorrowFailure.interrupted {}
        let receipt = try await owner.retireOriginal(current, expected: fixture.revision(store), batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        try await store.close()
    }

    func testExpiredBorrowerKeepsOriginalUntilTheBorrowerDrains() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let clock = OriginalPayloadTestClock()
        let owner = ArtifactsRepository(store: store, schema: fixture.schema, files: fixture.files,
                                       rootID: fixture.rootID, clock: clock)
        let (artifact, _) = try await remember(fixture, owner: owner, store: store)
        let cache = OriginalPayloadCache(owner: owner, clock: clock)
        let short = try request(fixture, artifact: artifact, deadline: .init(instant: .init(uptimeNanoseconds: 20)))
        let maintenance = try request(fixture, artifact: artifact)
        let expected = try await fixture.revision(store)
        let attempt = try await cache.withOriginal(short) { original -> FailureCode? in
            clock.advance(to: original.lease.deadline.instant)
            do {
                _ = try await owner.retireOriginal(maintenance, expected: expected, batchID: UUID())
                return nil
            } catch let failure as Failure {
                return failure.code
            }
        }
        XCTAssertEqual(attempt, .some(.userRejected))
        let receipt = try await owner.retireOriginal(maintenance, expected: expected, batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        try await store.close()
    }

    private enum BorrowFailure: Error { case interrupted }
    private static let payload = Data("private-original-cache-fixture".utf8)

    private func request(_ fixture: ArtifactRepositoryFixture, artifact: ArtifactRef, operation: OperationIdentity? = nil,
                         scope: Scope? = nil, generations: ContextGenerations? = nil, artifactID: ArtifactID? = nil,
                         byteCount: UInt64? = nil, deadline: MonotonicDeadline? = nil) throws -> OriginalPayloadRequest {
        try OriginalPayloadRequest(artifactID: artifactID ?? artifact.id, byteCount: byteCount ?? artifact.byteCount,
            operation: operation ?? fixture.newOperation(), scope: scope ?? fixture.scope,
            generations: generations ?? fixture.generations, deadline: deadline ?? fixture.deadline)
    }

    private func remember(_ fixture: ArtifactRepositoryFixture, owner: ArtifactsRepository,
                          store: PrivateStore) async throws -> (ArtifactRef, ProtectedFileReference) {
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Self.payload, operation: operation)
        _ = try await owner.rememberOriginal(artifact, file: file, request: request(fixture, artifact: artifact, operation: operation),
            expected: fixture.revision(store), batchID: UUID())
        return (artifact, file)
    }

    private func assertFailure(_ expected: FailureCode, redacting: [String] = [], _ action: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await action()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, expected, file: file, line: line)
            for value in redacting {
                XCTAssertFalse(String(describing: error).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(value), file: file, line: line)
            }
        }
    }
}

private final class OriginalPayloadTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private actor DelayedOriginalOwner: OriginalPayloadOwnerPort {
    let response: OriginalPayloadLease
    private(set) var readCount = 0
    private(set) var releases: [OriginalPayloadLease] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var releasedRead = false

    init(_ response: OriginalPayloadLease) {
        self.response = response
    }

    func retainOriginal(_ request: OriginalPayloadRequest) async -> OriginalPayloadLease? {
        readCount += 1
        if !releasedRead {
            await withCheckedContinuation { continuation in
                waiting = continuation
                observer?.resume()
                observer = nil
            }
        }
        return response
    }

    func releaseOriginal(_ original: OriginalPayloadLease) {
        releases.append(original)
    }

    func waitForRead() async {
        if waiting != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func completeRead() {
        releasedRead = true
        waiting?.resume()
        waiting = nil
    }
}
