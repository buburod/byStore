@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBAK0015Tests: XCTestCase {
    func testIntakeAcknowledgesTheExactHelperAndWakeReplaysOnlyCommittedProgress() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.app.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let worker = ProgressWorker()
        let workflow = f.workflow(journal, worker: worker)
        let acknowledged = try await workflow.accept(f.response, revalidateIngress: {})
        XCTAssertEqual(acknowledged, f.helper)
        await expect(.staleGeneration, f) {
            _ = try await workflow.accept(f.response, revalidateIngress: {})
        }
        let afterCallback = try await workflow.snapshot(until: f.app.deadline)
        XCTAssertEqual(afterCallback, running)
        let progress = try OperationProgress(completedUnits: 1, totalUnits: 3, sequence: .init(rawValue: 1))
        let updated = try await f.commit(.progressUpdated(progress), from: running, journal)
        let page = try await workflow.progress(after: running.revision, until: f.app.deadline)
        XCTAssertEqual(page.map(\.event.payload), [.progressUpdated(progress)])
        XCTAssertEqual(page.map(\.committedRevision), [updated.revision])
        let accepts = await worker.accepts
        XCTAssertEqual(accepts, 1)
        XCTAssertFalse(String(reflecting: acknowledged).contains(f.app.key.effectiveBundleID.rawValue))
        try await store.close()
    }

    func testWrongNonceChangedGenerationsCancellationAndTimeoutCannotPublishProgress() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.app.open()
        let journal = f.journal(store)
        let current = try await f.start(journal)
        let worker = ProgressWorker()
        let workflow = f.workflow(journal, worker: worker)
        let foreign = HelperResponse(callbackID: f.response.callbackID, operation: f.plan.operation, helperNonce: UUID(),
            backupID: f.response.backupID, scope: f.plan.scope, generations: f.plan.generations, manifestReceipt: f.response.manifestReceipt)
        await expect(.staleGeneration, f) { _ = try await workflow.accept(foreign, revalidateIngress: {}) }
        let now = MonotonicDeadline(instant: f.app.clock.now())
        await expect(.deadlineExceeded, f) { _ = try await workflow.progress(after: current.revision, until: now) }
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await workflow.progress(after: current.revision, until: f.app.deadline)
                return nil as Failure?
            } catch { return error as? Failure }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
        let newGeneration = ContextGenerations(account: f.app.generations.account, team: f.app.generations.team, device: .init(rawValue: 2))
        try await f.app.fence.replace(newGeneration, for: f.plan.scope)
        await expect(.staleGeneration, f) { _ = try await workflow.snapshot(until: f.app.deadline) }
        try await f.app.fence.replace(f.app.generations, for: f.plan.scope)
        let snapshot = try await workflow.snapshot(until: f.app.deadline)
        let accepts = await worker.accepts
        XCTAssertEqual(snapshot, current)
        XCTAssertEqual(accepts, 0)
        try await store.close()
    }

    func testCancellationPersistsBeforeStopAndFinishesOnlyAfterDrain() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.app.open()
        let journal = f.journal(store)
        _ = try await f.start(journal)
        let worker = ProgressWorker()
        let workflow = f.workflow(journal, worker: worker)
        let disposition = try await workflow.cancel(until: f.app.deadline)
        XCTAssertEqual(disposition, .awaitingUninterruptibleCall)
        let states = await worker.stateWhenSignaled
        XCTAssertEqual(states, [.cancelling])
        let after = try await workflow.finishCancellation(until: f.app.deadline)
        XCTAssertEqual(after.state, .cancelled)
        XCTAssertTrue(after.cancellationRequested)
        let repeated = try await workflow.cancel(until: f.app.deadline)
        XCTAssertEqual(repeated, .alreadyTerminal)
        let drains = await worker.drains
        XCTAssertEqual(drains, [f.plan.operation])
        try await store.close()
    }

    func testInterruptedUncertainTransferReopensWithExactRecoveryEvidenceAndNoReplay() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        var store = try await f.app.open()
        var journal = f.journal(store)
        let running = try await f.start(journal)
        let intent = OperationEffectIntent(operationID: running.operationID, effectID: .init(UUID()), attemptID: running.attemptID,
            planVersion: f.plan.planVersion, kind: .backupTransfer, scope: f.plan.scope, generations: f.plan.generations,
            subjectIDs: [.device(f.app.key.deviceID)], deadline: f.plan.deadline, requiresObservation: true)
        let intended = try await f.commit(.effectIntended(intent, at: f.app.clock.now()), from: running, journal)
        _ = try await f.commit(.effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID, at: f.app.clock.now()),
                               from: intended, journal)
        let worker = ProgressWorker()
        var workflow = f.workflow(journal, worker: worker)
        _ = try await workflow.cancel(until: f.app.deadline)
        let uncertain = try await workflow.finishCancellation(until: f.app.deadline)
        XCTAssertEqual(uncertain.state, .recoveryRequired)
        XCTAssertEqual(uncertain.effectCertainty, .unknown)
        try await store.close()

        store = try await f.app.open()
        journal = f.journal(store)
        workflow = f.workflow(journal, worker: worker)
        let recovered = try await workflow.reconcile(until: f.app.deadline)
        XCTAssertEqual(recovered.proposal.action, .reconcileEffects)
        XCTAssertEqual(recovered.proposal.effectIDs, [intent.effectID])
        XCTAssertEqual(recovered.proposal.attemptID, f.plan.operation.attemptID)
        XCTAssertEqual(recovered.readback.helper, f.helper)
        XCTAssertEqual(recovered.readback.manifest, f.manifest)
        XCTAssertEqual(recovered.readback.installed, f.installed)
        let persisted = try await workflow.snapshot(until: f.app.deadline)
        XCTAssertEqual(persisted, uncertain)
        let accepts = await worker.accepts
        XCTAssertEqual(accepts, 0)
        let states = await worker.stateWhenSignaled
        XCTAssertEqual(states, [.cancelling])
        try await store.close()
    }

    func testRecoveryRejectsMismatchedReadbackAndDrainFailureKeepsTheParentPending() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.app.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let worker = ProgressWorker()
        let original = f.workflow(journal, worker: worker, drainFailure: true)
        _ = try await original.cancel(until: f.app.deadline)
        await expect(.persistenceFailure, f) { _ = try await original.finishCancellation(until: f.app.deadline) }
        let cancelling = try await original.snapshot(until: f.app.deadline)
        XCTAssertEqual(cancelling.state, .cancelling)
        XCTAssertEqual(cancelling.revision.rawValue, running.revision.rawValue + 1)
        _ = try await f.commit(.transition(to: .interrupted, evidence: .processRestarted), from: cancelling, journal)
        let invalid = f.workflow(journal, worker: worker, readback: .init(helper: nil, manifest: f.manifest, installed: f.installed))
        await expect(.integrityFailure, f) { _ = try await invalid.reconcile(until: f.app.deadline) }
        let reviewed = try await original.reconcile(until: f.app.deadline)
        XCTAssertEqual(reviewed.proposal.action, .requireUserAction)
        XCTAssertTrue(reviewed.proposal.effectIDs.isEmpty)
        try await store.close()
    }

    func testLostCancellationReceiptReadsTheSameAttemptWithoutASecondCommit() async throws {
        let f = try ProgressFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.app.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let worker = ProgressWorker()
        let workflow = f.workflow(journal, worker: worker)
        await store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome, f) { _ = try await workflow.cancel(until: f.app.deadline) }
        let pending = try await workflow.snapshot(until: f.app.deadline)
        XCTAssertEqual(pending.state, .cancelling)
        XCTAssertEqual(pending.revision, try running.revision.successor())
        let before = await worker.stateWhenSignaled
        XCTAssertTrue(before.isEmpty)
        let dispatch = try await workflow.cancel(until: f.app.deadline)
        XCTAssertEqual(dispatch, .awaitingUninterruptibleCall)
        let current = try await workflow.snapshot(until: f.app.deadline)
        XCTAssertEqual(current, pending)
        try await store.close()
    }

    private func expect(_ code: FailureCode, _ fixture: ProgressFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a scoped progress failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.scope, fixture.plan.scope, file: file, line: line)
            XCTAssertEqual(failure?.attemptID, fixture.plan.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains(fixture.app.key.effectiveBundleID.rawValue), file: file, line: line)
        }
    }
}

private struct ProgressFixture: Sendable {
    let app: InstalledRepositoryFixture
    let plan: BackupPlan
    let operationPlan: OperationPlan
    let response: HelperResponse
    let helper: HelperReceipt
    let manifest: BackupManifest
    let installed: AppInstalledStateSnapshot

    init() throws {
        let app = try InstalledRepositoryFixture()
        self.app = app
        let record = try app.record(1)
        let digest = try app.digest(21)
        let payload = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")), byteCount: 1, storageReferenceID: UUID())
        let identity = try BackupHelperIdentity(effectiveBundleID: .init("example.fixture.helper"), version: "1.0", artifact: payload)
        let request = try BackupRequest(kind: .manual, target: record, originalPayload: payload, helper: identity, roots: [.documents, .library])
        let operation = app.persistence.newOperation()
        let selection = try SelectionContext(scope: app.scope, selectedApplications: [.installed(id: app.installedID, key: app.key,
            revision: record.revision)], configurationRevision: .init(rawValue: 1), generations: app.generations,
            interactionPolicy: .foreground, deadline: app.deadline)
        let version = OperationPlanVersion(revision: 1, digest: digest)
        let plan = try BackupPlan(request: request, selection: selection, operation: operation, planVersion: version,
            reservedBackupRecordID: .init(UUID()), helperNonce: UUID(), expectedTransferRootID: UUID(), issuedAt: app.clock.now())
        self.plan = plan
        let context = try FrozenContext(operationID: operation.operationID, scope: plan.scope,
            configurationRevision: selection.configurationRevision, generations: plan.generations,
            deadline: .init(instant: app.date.addingTimeInterval(60)), interactionPolicy: selection.interactionPolicy)
        operationPlan = try OperationPlan(kind: .backup, context: context, requestID: XCTUnwrap(operation.requestID),
                                           version: version, deadline: plan.deadline)
        let manifestReceipt = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("backup-manifest")),
                                              byteCount: 1, storageReferenceID: UUID())
        response = HelperResponse(callbackID: UUID(), operation: operation, helperNonce: plan.helperNonce,
            backupID: .init(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: digest)),
            scope: plan.scope, generations: plan.generations, manifestReceipt: manifestReceipt)
        helper = try plan.accept(response, at: app.clock.now())
        manifest = try BackupManifest(plan: plan, receipt: helper, capturedAt: app.date, operatingSystemVersion: "18.0",
            profileMappingRevision: 1, groupMappingRevision: 1, capturedRoots: request.roots, entries: [], completeness: .complete,
            integrityEvidence: .init(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest))
        installed = try AppInstalledStateSnapshot(operationID: operation.operationID, scope: plan.scope, generations: plan.generations,
            key: app.key, presence: .present, currentRecord: record, lastKnownGoodRecord: record, observedAt: app.date,
            evidence: .init(level: .independentlyObserved))
    }

    func journal(_ store: PrivateStore) -> OperationJournalStore { .init(store: store, schema: app.schema) }

    func start(_ journal: OperationJournalStore) async throws -> OperationSnapshot {
        let initial = try OperationSnapshot(plan: operationPlan, attemptID: plan.operation.attemptID)
        _ = try await journal.journal(.admit(plan: operationPlan, initialSnapshot: initial), owner: .backups)
        let queued = try await commit(.transition(to: .queued, evidence: .planAdmitted(.init(
            requestID: operationPlan.requestID, version: operationPlan.version, disposition: .accepted, at: app.clock.now()))),
            from: initial, journal)
        return try await commit(.transition(to: .running, evidence: .readiness(.init(
            dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
            currentGenerations: plan.generations, at: app.clock.now()))), from: queued, journal)
    }

    func commit(_ payload: OperationEventPayload, from before: OperationSnapshot, _ journal: OperationJournalStore) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision, payload: payload)
        let after = try OperationReducer().reduce(before, event)
        let receipt = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after), owner: .backups)
        guard case .transitioned = receipt.outcome else { throw failure(.persistenceFailure) }
        return after
    }

    func workflow(_ journal: OperationJournalStore, worker: ProgressWorker, drainFailure: Bool = false,
                  readback: HelperCallbackAndProgress.RecoveryReadback? = nil) -> HelperCallbackAndProgress {
        let authority: @Sendable (BackupPlan, MonotonicDeadline) async throws -> Void = { plan, _ in
            guard try await app.fence.currentGenerations(for: plan.scope) == plan.generations else {
                throw failure(.staleGeneration)
            }
        }
        let callback = BackupResultCallback(plan: plan, clock: app.clock, revalidate: { try await authority($0, $0.deadline) },
            acceptHelper: { input in
                await worker.accepted()
                return try plan.accept(input, at: app.clock.now())
            })
        let outbox = CommittedEventOutbox(journal: journal)
        return .init(callback: callback, clock: app.clock, validateOwner: authority,
            journal: { command, _ in try await journal.journal(command, owner: .backups) },
            replay: { plan, cursor, _ in
                let request = CommittedEventReplayRequest(operationID: plan.operation.operationID, owner: .backups,
                    scope: plan.scope, generations: plan.generations, after: cursor)
                switch try await outbox.replay(request) {
                case .events(let page): return page.events
                case .resynchronize(let result): throw result.failure
                }
            },
            signalCancellation: { attempt in
                let receipt = try? await journal.journal(.read(attempt.operationID, scope: plan.scope, generations: plan.generations,
                                                               after: .init(rawValue: 0)), owner: .backups)
                if case .snapshot(let current)? = receipt?.outcome { await worker.signal(current.state) }
            },
            drain: { attempt, _ in
                if drainFailure { throw failure(.persistenceFailure) }
                await worker.drained(attempt)
            },
            readRecovery: { _, _ in readback ?? .init(helper: helper, manifest: manifest, installed: installed) })
    }

    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: plan.operation.operationID,
            attemptID: plan.operation.attemptID, scope: plan.scope)
    }
}

private actor ProgressWorker {
    private(set) var accepts = 0
    private(set) var stateWhenSignaled: [OperationState] = []
    private(set) var drains: [OperationIdentity] = []

    func accepted() { accepts += 1 }
    func signal(_ state: OperationState) { stateWhenSignaled.append(state) }
    func drained(_ attempt: OperationIdentity) { drains.append(attempt) }
}
