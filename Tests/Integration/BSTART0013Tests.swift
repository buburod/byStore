@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTART0013Tests: XCTestCase {
    func testProtectedCopyAndOwnerCleanupKeepTheOriginalAndExistingHolds() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let workflow = rig.workflow()
        let staged = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        let job = try ready(staged)
        let inspected = try await rig.current()
        XCTAssertEqual(inspected.phase, .inspected)
        XCTAssertEqual(job.lease.id, rig.running.attemptID.rawValue)
        XCTAssertNotEqual(job.staged.key, rig.original.key)
        try await assertBytes(rig, job.staged)
        let holds = try await rig.holds()
        XCTAssertEqual(holds, Set(rig.held + [job.staged]))
        let lease = try await workflow.withStage(job, before: inspected) { $0.lease }
        XCTAssertEqual(lease, job.lease)
        let cleaning = try await rig.cleaning(inspected)
        await assertFailure(.userRejected) {
            _ = try await workflow.withStage(job, before: cleaning) { _ in
                XCTFail("The owner already entered cleanup")
                return false
            }
        }
        let cleanup = try await workflow.retire(job, before: cleaning, retaining: rig.held, deadline: rig.fixture.deadline)
        XCTAssertEqual(cleanup.outcome, .cleaned(try rig.file(job.staged)))
        let remaining = try await rig.holds()
        XCTAssertEqual(remaining, Set(rig.held))
        try await assertBytes(rig, rig.original)
        await assertFailure(.staleGeneration) { _ = try await rig.bytes(job.staged) }
        let retired = try await rig.current()
        await assertFailure(.staleGeneration) {
            _ = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                         before: retired, retaining: rig.held)
        }
        let stillRetired = try await rig.current()
        XCTAssertEqual(stillRetired, retired)
        try await rig.store.close()
    }

    func testCannotRemoveAnUnrelatedArtifactHoldDuringAdmissionOrRetirement() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let workflow = rig.workflow()
        await assertFailure(.staleGeneration) {
            _ = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                         before: rig.running, retaining: [rig.original])
        }
        let existing = try await rig.holds()
        XCTAssertEqual(existing, Set(rig.held))
        let result = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        let job = try ready(result)
        let cleaning = try await rig.cleaning(rig.current())
        await assertFailure(.staleGeneration) {
            _ = try await workflow.retire(job, before: cleaning, retaining: [rig.original], deadline: rig.fixture.deadline)
        }
        let retained = try await rig.holds()
        XCTAssertEqual(retained, Set(rig.held + [job.staged]))
        try await assertBytes(rig, job.staged)
        try await rig.store.close()
    }

    func testBorrowerDrainsBeforeCancellationCleanupAndStaleResultsAreWithheld() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let workflow = rig.workflow()
        let result = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        let job = try ready(result)
        let inspected = try await rig.current()
        await assertFailure(.staleGeneration) {
            _ = try await workflow.withStage(job, before: inspected) { active in
                let cleaning = try await rig.cleaning(inspected, cancel: true)
                do {
                    _ = try await workflow.retire(active, before: cleaning, retaining: rig.held, deadline: rig.fixture.deadline)
                    XCTFail("An active borrower permitted cleanup")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, .userRejected)
                }
                return active.lease
            }
        }
        let cleaned = try await workflow.retire(job, before: rig.current(), retaining: rig.held, deadline: rig.fixture.deadline)
        XCTAssertEqual(cleaned.outcome, .cleaned(try rig.file(job.staged)))
        try await assertBytes(rig, rig.original)
        try await rig.store.close()
    }

    func testInjectedDiskFullKeepsExactStageMappingAndLastGoodBytes() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let workflow = rig.workflow(files: { command, authorization in
            let staged = try await rig.fixture.files.files(command, authorization: authorization)
            XCTAssertEqual(staged.certainty, .confirmed)
            let error = rig.failure(.persistenceFailure, certainty: .partial, operation: command.operation)
            return try FileReceipt(command: command, authorization: authorization, outcome: .partial(error), at: rig.fixture.clock.now())
        })
        let result = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        guard case .quarantined(let job, let failure) = result else { return XCTFail("Expected disk-full quarantine") }
        XCTAssertEqual(failure.code, .persistenceFailure)
        XCTAssertEqual(failure.effectCertainty, .partial)
        try await assertBytes(rig, job.staged)
        try await assertBytes(rig, rig.original)
        let retained = try await rig.holds()
        XCTAssertTrue(retained.contains(job.staged))
        XCTAssertFalse(String(reflecting: result).contains(job.lease.id.uuidString))
        try await rig.store.close()
    }

    func testUnknownJournalSaveNeverStartsCopyAndRestartCannotRedispatch() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let copy = StageDispatchCounter()
        let workflow = rig.workflow(files: { command, authorization in
            await copy.mark()
            return try await rig.fixture.files.files(command, authorization: authorization)
        }, journal: { command, owner, metadata in
            let receipt = try await rig.write(command, owner: owner, metadata: metadata)
            if case .transition(let before, _, _) = command {
                let operation = OperationIdentity(operationID: before.operationID, attemptID: before.attemptID)
                let failure = rig.failure(.unknownOutcome, certainty: .unknown, operation: operation)
                return try JournalReceipt(command: command, owner: owner, revision: receipt.revision, outcome: .unknown(failure))
            }
            return receipt
        })
        let result = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        guard case .quarantined(let job, let failure) = result else { return XCTFail("Expected unknown admission") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        let copies = await copy.count
        XCTAssertEqual(copies, 0)
        let beforeRestart = try await rig.holds()
        XCTAssertTrue(beforeRestart.contains(job.staged))
        await assertFailure(.staleGeneration) { _ = try await rig.bytes(job.staged) }
        try await rig.store.close()
        let reopened = try await rig.fixture.open()
        let reader = try rig.reopening(reopened)
        let restart = reader.workflow()
        await assertFailure(.unknownOutcome) {
            _ = try await restart.stage(source: reader.source, original: reader.original, manifest: reader.manifest,
                                         before: reader.current(), retaining: reader.held)
        }
        await assertFailure(.staleGeneration) { _ = try await reader.bytes(job.staged) }
        try await assertBytes(reader, reader.original)
        try await reopened.close()
    }

    func testWrongScopeExpiredLeaseAndPreDispatchCancellationDoNotBindAStage() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let workflow = rig.workflow()
        let scope = try Scope(installationID: InstallationID(UUID()))
        let wrong = try ArtifactLease(id: UUID(), artifact: rig.source.artifact, operation: rig.source.operation,
            scope: scope, generations: ContextGenerations(), deadline: rig.fixture.deadline, issuedAt: rig.fixture.clock.now())
        await assertFailure(.staleGeneration) {
            _ = try await workflow.stage(source: wrong, original: rig.original, manifest: rig.manifest,
                                         before: rig.running, retaining: rig.held)
        }
        let near = try ArtifactLease(id: UUID(), artifact: rig.source.artifact, operation: rig.source.operation,
            scope: rig.fixture.scope, generations: rig.fixture.generations, deadline: .init(instant: .init(uptimeNanoseconds: 10)),
            issuedAt: .init(uptimeNanoseconds: 9))
        await assertFailure(.deadlineExceeded) {
            _ = try await workflow.stage(source: near, original: rig.original, manifest: rig.manifest,
                                         before: rig.running, retaining: rig.held)
        }
        await assertFailure(.cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                                before: rig.running, retaining: rig.held)
            }.value
        }
        let scopes = try await rig.holds()
        XCTAssertEqual(scopes, Set(rig.held))
        try await rig.store.close()
    }

    func testUnknownCleanupKeepsTheOldMappingAndIsNeverRedispatched() async throws {
        let rig = try await JobStageFixture()
        defer { rig.fixture.cleanup() }
        let cleanups = StageDispatchCounter()
        let workflow = rig.workflow(files: { command, authorization in
            let result = try await rig.fixture.files.files(command, authorization: authorization)
            guard case .cleanupStage = command else { return result }
            await cleanups.mark()
            let failure = rig.failure(.unknownOutcome, certainty: .unknown, operation: command.operation)
            return try FileReceipt(command: command, authorization: authorization, outcome: .unknown(failure), at: rig.fixture.clock.now())
        })
        let result = try await workflow.stage(source: rig.source, original: rig.original, manifest: rig.manifest,
                                              before: rig.running, retaining: rig.held)
        let job = try ready(result)
        let cleaning = try await rig.cleaning(rig.current())
        await assertFailure(.unknownOutcome) {
            _ = try await workflow.retire(job, before: cleaning, retaining: rig.held, deadline: rig.fixture.deadline)
        }
        await assertFailure(.userRejected) {
            _ = try await workflow.retire(job, before: rig.current(), retaining: rig.held, deadline: rig.fixture.deadline)
        }
        let dispatched = await cleanups.count
        XCTAssertEqual(dispatched, 1)
        let pending = try await rig.holds()
        XCTAssertEqual(pending, Set(rig.held + [job.staged]))
        await assertFailure(.staleGeneration) { _ = try await rig.bytes(job.staged) }
        try await assertBytes(rig, rig.original)
        try await rig.store.close()
    }

    private func assertBytes(_ rig: JobStageFixture, _ reference: RecoveryResource,
                             file: StaticString = #filePath, line: UInt = #line) async throws {
        let bytes = try await rig.bytes(reference)
        XCTAssertEqual(bytes, rig.payload, file: file, line: line)
    }

    private func ready(_ result: JobArtifactStagingResult) throws -> JobArtifactStage {
        switch result {
        case .ready(let stage): stage
        case .quarantined(_, let failure): throw failure
        }
    }

    private func assertFailure(_ expected: FailureCode, _ action: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await action()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, expected, file: file, line: line)
        }
    }
}

private actor StageDispatchCounter {
    private(set) var count = 0
    func mark() { count += 1 }
}

private struct JobStageFixture: Sendable {
    let fixture: ArtifactRepositoryFixture
    let store: PrivateStore
    let journal: OperationJournalStore
    let discovery: ResourceRecoveryStore
    let running: OperationSnapshot
    let source: ArtifactLease
    let manifest: BundleManifest
    let original: RecoveryResource
    let held: [RecoveryResource]
    let payload: Data

    init() async throws {
        let fixture = try ArtifactRepositoryFixture(teamScoped: true)
        let store = try await fixture.open()
        let payload = Data("private-exact-original-stage-fixture".utf8)
        let (artifact, input) = try await fixture.place(payload, operation: fixture.newOperation())
        let (_, other) = try await fixture.place(Data("private-other-attachment".utf8), operation: fixture.newOperation())
        let partition = try RecoveryPartition(family: .artifactFiles, scope: fixture.scope, storage: .files(rootID: fixture.rootID))
        let original = try RecoveryResource(partition: partition, reference: .file(input))
        let held = try [original, RecoveryResource(partition: partition, reference: .file(other))]
        let operation = fixture.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: fixture.scope,
            configurationRevision: .init(rawValue: 1), generations: fixture.generations,
            deadline: .init(instant: Date().addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .signExport, context: context, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: input.digest), deadline: fixture.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .artifacts,
            recovery: JournalRecoveryMetadata(operationResources: .replace(held)))
        let now = fixture.clock.now()
        let admitted = OperationPlanAdmissionEvidence(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: now)
        let queued = try await Self.transition(initial, .transition(to: .queued, evidence: .planAdmitted(admitted)), journal: journal)
        let ready = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                                              currentGenerations: fixture.generations, at: now)
        let running = try await Self.transition(queued, .transition(to: .running, evidence: .readiness(ready)), journal: journal)
        let bundleID = OriginalBundleID("example.private-stage")
        let target = try ManifestTarget(path: .init(rawValue: "Payload/Private.app"), kind: .mainApplication,
            originalBundleID: bundleID, executablePath: .init(rawValue: "Payload/Private.app/Private"),
            executableDigest: input.digest, infoPlistDigest: input.digest, resources: [], byteCount: input.byteCount)
        let manifest = try BundleManifest(id: .init(digest: input.digest), artifactID: artifact.id,
            revision: 1, originalMainBundleID: bundleID, targets: [target], platform: .init("ios"), expandedByteCount: input.byteCount)
        let source = try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: fixture.scope,
                                       generations: fixture.generations, deadline: fixture.deadline, issuedAt: now)
        try self.init(fixture: fixture, store: store, running: running, source: source, manifest: manifest,
                      original: original, held: held, payload: payload)
    }

    private init(fixture: ArtifactRepositoryFixture, store: PrivateStore, running: OperationSnapshot, source: ArtifactLease,
                 manifest: BundleManifest, original: RecoveryResource, held: [RecoveryResource], payload: Data) throws {
        self.fixture = fixture
        self.store = store
        self.running = running
        self.source = source
        self.manifest = manifest
        self.original = original
        self.held = held
        self.payload = payload
        journal = OperationJournalStore(store: store, schema: fixture.schema)
        discovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock,
                                              protectedFiles: fixture.files)
    }

    func reopening(_ reopened: PrivateStore) throws -> Self {
        try Self(fixture: fixture, store: reopened, running: running, source: source, manifest: manifest,
                 original: original, held: held, payload: payload)
    }

    func workflow(files: PerJobStagingAndCleanup.FileCommand? = nil,
                  journal: PerJobStagingAndCleanup.Journal? = nil) -> PerJobStagingAndCleanup {
        PerJobStagingAndCleanup(rootID: fixture.rootID, files: files ?? { command, authorization in
            try await fixture.files.files(command, authorization: authorization)
        }, journal: journal ?? { command, owner, metadata in
            try await write(command, owner: owner, metadata: metadata)
        }, makeDiscovery: {
            try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        }, clock: fixture.clock)
    }

    func write(_ command: JournalCommand, owner: OperationOwner, metadata: JournalRecoveryMetadata?) async throws -> JournalReceipt {
        if let metadata { return try await journal.journal(command, owner: owner, recovery: metadata) }
        return try await journal.journal(command, owner: owner)
    }

    func current() async throws -> OperationSnapshot {
        let current = try await journal.journal(.read(running.operationID, scope: fixture.scope,
            generations: fixture.generations, after: .init(rawValue: 0)), owner: .artifacts)
        guard case .snapshot(let snapshot) = current.outcome else { throw CocoaError(.fileReadUnknown) }
        return snapshot
    }

    func cleaning(_ before: OperationSnapshot, cancel: Bool = false) async throws -> OperationSnapshot {
        let start = cancel
            ? try await Self.transition(before, .transition(to: .cancelling, evidence: .cancellationRequested), journal: journal)
            : before
        return try await Self.transition(start, .phaseUpdated(.cleaning), journal: journal)
    }

    private static func transition(_ before: OperationSnapshot, _ payload: OperationEventPayload,
                                   journal: OperationJournalStore) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: payload)
        let after = try OperationReducer().reduce(before, event)
        _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after), owner: .artifacts,
            recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree))
        return after
    }

    func file(_ resource: RecoveryResource) throws -> ProtectedFileReference {
        guard case .file(let file) = resource.reference else { throw CocoaError(.fileReadUnknown) }
        return file
    }

    func bytes(_ resource: RecoveryResource) async throws -> Data {
        let file = try file(resource)
        let scope = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation, scope: file.scope,
                                  generations: file.generations, allowedActions: [.read], deadline: fixture.deadline)
        let receipt = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: scope)
        guard case .readLease(let lease) = receipt.outcome else { throw CocoaError(.fileReadUnknown) }
        let bytes = StageTestBytes()
        let read: @Sendable (UnsafeRawBufferPointer) -> Void = { bytes.set(Data($0)) }
        try await fixture.files.withBorrowedFile(lease, authorization: scope, using: read)
        return bytes.get()
    }

    func holds() async throws -> Set<RecoveryResource> {
        let view = try await discovery.beginRecovery(ResourceRecoveryRequest(installationID: fixture.installation,
                                                                            deadline: fixture.deadline))
        do {
            let query = try RecoveryInventoryQuery(view: view, target: .journal(original.key.partition))
            let page = try await discovery.journalInventory(RecoveryInventoryRequest(query: query))
            guard case .complete = page.end else { throw CocoaError(.fileReadUnknown) }
            await discovery.endRecovery(view)
            return Set(page.entries.compactMap { entry in
                guard case .operationHold(let hold) = entry, hold.operation.operationID == running.operationID else { return nil }
                return hold.resource
            })
        } catch {
            await discovery.endRecovery(view)
            throw error
        }
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty, operation: OperationIdentity) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: .afterReconciliation, effectCertainty: certainty, recoveryAction: .reconcileEffect),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: fixture.scope)
    }
}

private final class StageTestBytes: @unchecked Sendable {
    private var bytes = Data()
    private let lock = NSLock()
    func set(_ bytes: Data) { lock.withLock { self.bytes = bytes } }
    func get() -> Data { lock.withLock { bytes } }
}
