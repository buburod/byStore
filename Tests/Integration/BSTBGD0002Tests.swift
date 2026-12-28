@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBGD0002Tests: XCTestCase {
    func testSuspensionStopsExactLeaseAndObservesTheOriginalDeferredChild() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        let actions = InterruptionActions()
        let lease = try await acquire(f, lifecycle, actions)
        _ = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        let revision = try await store.revision(for: f.child.scope, generations: f.child.generations)
        let owner = try coordinator(f, lifecycle, actions, lease: lease)
        let result = try await owner.interrupt(.suspended)
        guard case .deferred(let snapshot)? = result.checkpoints.first else { return XCTFail("Expected original deferred child") }
        XCTAssertEqual(snapshot, f.initial)
        XCTAssertNil(result.housekeepingFailure)
        var cancellation = lease.cancellationSignal.makeAsyncIterator()
        let signal = await cancellation.next()
        let finished = await cancellation.next()
        XCTAssertEqual(signal, .systemRevoked)
        XCTAssertNil(finished)
        await expect(.duplicateIdentity) { _ = try await owner.interrupt(.terminating) }
        let counts = await actions.counts
        XCTAssertEqual(counts, [1, 1, 0])
        let after = try await store.revision(for: f.child.scope, generations: f.child.generations)
        XCTAssertEqual(after, revision)
        try await store.close()
    }

    func testTerminationStopsOwnedCaptureWithoutAnActiveChildLease() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let actions = InterruptionActions()
        let owner = try coordinator(f, f.lifecycle(in: store), actions)
        let result = try await owner.interrupt(.terminating)
        XCTAssertTrue(result.checkpoints.isEmpty)
        XCTAssertNil(result.housekeepingFailure)
        await expect(.duplicateIdentity) { _ = try await owner.interrupt(.terminating) }
        let counts = await actions.counts
        XCTAssertEqual(counts, [0, 0, 1])
        try await store.close()
    }

    func testProcessRestartKeepsSubmittedWorkUncertainWithoutRestoringLease() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        _ = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        let admission = OperationPlanAdmissionEvidence(requestID: f.initial.plan.requestID, version: f.initial.plan.version,
            disposition: .accepted, at: f.storage.clock.now())
        let queued = try await f.advance(.transition(to: .queued, evidence: .planAdmitted(admission)), from: f.initial, in: store)
        let readiness = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied,
            preconditions: .satisfied, currentGenerations: queued.generations, at: f.storage.clock.now())
        let running = try await f.advance(.transition(to: .running, evidence: .readiness(readiness)), from: queued, in: store)
        let effect = OperationEffectIntent(operationID: running.operationID, effectID: .init(UUID()), attemptID: running.attemptID,
            planVersion: running.plan.version, kind: .profileMutation, scope: running.scope, generations: running.generations,
            subjectIDs: [.operation(running.operationID)], deadline: running.plan.deadline, requiresObservation: true)
        let intended = try await f.advance(.effectIntended(effect, at: f.storage.clock.now()), from: running, in: store)
        let submitted = try await f.advance(.effectSubmitted(effectID: effect.effectID, attemptID: running.attemptID,
            at: f.storage.clock.now()), from: intended, in: store)
        try await store.close()

        let reopened = try await f.storage.open()
        let reader = f.lifecycle(in: reopened)
        let revision = try await reopened.revision(for: f.child.scope, generations: f.child.generations)
        let checkpoint = try await SuspensionAndTermination.readCheckpoint(f.child, triggerID: f.request.trigger.id, lifecycle: reader)
        guard case .requiresReconciliation(let original) = checkpoint else { return XCTFail("Expected unresolved dispatch") }
        XCTAssertEqual(original, submitted)
        XCTAssertEqual(original.effects.first?.intent.effectID, effect.effectID)
        XCTAssertFalse(String(reflecting: checkpoint).contains(f.child.operationID.rawValue.uuidString))
        await expect(.staleGeneration) {
            _ = try await SuspensionAndTermination.readCheckpoint(f.child, triggerID: .init(UUID()), lifecycle: reader)
        }
        let after = try await reopened.revision(for: f.child.scope, generations: f.child.generations)
        XCTAssertEqual(after, revision)
        try await reopened.close()
    }

    func testWrongScopeCannotBindTheLeaseAndStaleGenerationCannotRunRetention() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        let actions = InterruptionActions()
        let lease = try await acquire(f, lifecycle, actions)
        let foreign = try Scope(installationID: .init(UUID()))
        XCTAssertThrowsError(try SuspensionAndTermination(scope: foreign, generations: f.child.generations,
            deadline: f.storage.deadline, lease: lease, lifecycle: lifecycle, clock: f.storage.clock,
            current: { f.witness }, applyDiagnosticRetention: { _, _, _ in XCTFail("Unbound retention") },
            stopCapture: { _, _ in XCTFail("Unbound cleanup") })) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let changed = try BackgroundLifecycleFixture.policy(scope: f.child.scope,
            generations: .init(device: .init(rawValue: 4), pairing: f.child.generations.pairing), enabled: true, revision: 2)
        let owner = try coordinator(f, lifecycle, actions, lease: lease, current: { changed })
        await expect(.staleGeneration) { _ = try await owner.interrupt(.suspended) }
        let counts = await actions.counts
        XCTAssertEqual(counts, [1, 0, 0])
        try await store.close()
    }

    func testExpiredSuspensionSuppressesRetentionAndCancellationStillStopsCapture() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        let actions = InterruptionActions()
        let expired = try coordinator(f, lifecycle, actions, deadline: .init(instant: f.storage.clock.now()))
        await expect(.deadlineExceeded) { _ = try await expired.interrupt(.suspended) }
        let cancelled = try coordinator(f, lifecycle, actions)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await expect(.cancelled) { _ = try await cancelled.interrupt(.terminating) }
        }
        await task.value
        let counts = await actions.counts
        XCTAssertEqual(counts, [0, 0, 1])
        try await store.close()
    }

    func testStorageAndRetentionFailuresStayDistinctAndRedacted() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let journal = OperationJournalStore(store: store, schema: f.storage.schema)
        let lifecycle = BackgroundTriggerLifecycle(journal: { command, owner, recovery in
            if case .read = command {
                throw NSError(domain: InterruptionActions.sentinel, code: 3)
            }
            return try await journal.journal(command, owner: owner, recovery: recovery)
        }, currentPolicy: { _ in f.witness }, clock: f.storage.clock)
        let actions = InterruptionActions(rejectRetention: true)
        let lease = try await acquire(f, lifecycle, actions)
        _ = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)

        let owner = try coordinator(f, lifecycle, actions, lease: lease)
        let result = try await owner.interrupt(.suspended)
        guard case .unavailable(let readFailure)? = result.checkpoints.first else {
            return XCTFail("Storage failure cannot become a completed checkpoint")
        }
        XCTAssertEqual(readFailure.code, .persistenceFailure)
        XCTAssertEqual(readFailure.effectCertainty, .unknown)
        XCTAssertEqual(result.housekeepingFailure?.code, .unavailable)
        XCTAssertFalse(String(reflecting: result).contains(InterruptionActions.sentinel))
        let counts = await actions.counts
        XCTAssertEqual(counts, [1, 1, 0])
        try await store.close()
    }

    func testPolicyChangeAfterReadPreventsPublicationAndRetention() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        let actions = InterruptionActions()
        let lease = try await acquire(f, lifecycle, actions)
        _ = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        let replacement = try f.policy(revision: 3)
        let owner = try coordinator(f, lifecycle, actions, lease: lease,
            current: { await actions.policy(initial: f.witness, replacement: replacement) })
        await expect(.staleGeneration) { _ = try await owner.interrupt(.suspended) }
        let counts = await actions.counts
        XCTAssertEqual(counts, [1, 0, 0])
        try await store.close()
    }

    func testTerminationRetainsTypedCaptureFailureAndDoesNotRetry() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let actions = InterruptionActions(rejectCapture: true)
        let owner = try coordinator(f, f.lifecycle(in: store), actions)
        let report = try await owner.interrupt(.terminating)
        XCTAssertEqual(report.housekeepingFailure?.code, .unavailable)
        XCTAssertFalse(String(describing: report).contains(InterruptionActions.sentinel))
        await expect(.duplicateIdentity) { _ = try await owner.interrupt(.terminating) }
        let counts = await actions.counts
        XCTAssertEqual(counts, [0, 0, 1])
        try await store.close()
    }

    private func acquire(_ f: BackgroundLifecycleFixture, _ life: BackgroundTriggerLifecycle, _ actions: InterruptionActions)
        async throws -> BudgetLease {
        try await life.acquire(f.request) { _ in
            .init(deadline: f.storage.deadline, end: { await actions.endAssertion() })
        }
    }

    private func coordinator(_ f: BackgroundLifecycleFixture, _ life: BackgroundTriggerLifecycle,
        _ actions: InterruptionActions, lease: BudgetLease? = nil, deadline: MonotonicDeadline? = nil,
        current: SuspensionAndTermination.CurrentPolicy? = nil) throws -> SuspensionAndTermination {
        try SuspensionAndTermination(scope: f.child.scope, generations: f.child.generations,
            deadline: deadline ?? f.storage.deadline, lease: lease, lifecycle: life, clock: f.storage.clock,
            current: current ?? { f.witness },
            applyDiagnosticRetention: { _, _, _ in try await actions.retain() },
            stopCapture: { _, _ in try await actions.stopCapture() })
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected a typed lifecycle failure") }
        catch let failure as Failure { XCTAssertEqual(failure.code, code) }
        catch { XCTFail("Unexpected failure type") }
    }
}

private actor InterruptionActions {
    static let sentinel = "synthetic-private-log-line"
    private let rejectRetention: Bool
    private let rejectCapture: Bool
    private var policyReads = 0
    private var assertions = 0
    private var retention = 0
    private var captures = 0
    var counts: [Int] { [assertions, retention, captures] }

    init(rejectRetention: Bool = false, rejectCapture: Bool = false) {
        self.rejectRetention = rejectRetention
        self.rejectCapture = rejectCapture
    }

    func policy(initial: BackgroundTriggerLifecycle.PolicyWitness, replacement: BackgroundTriggerLifecycle.PolicyWitness)
        -> BackgroundTriggerLifecycle.PolicyWitness {
        policyReads += 1
        return policyReads == 1 ? initial : replacement
    }

    func endAssertion() { assertions += 1 }
    func stopCapture() throws {
        guard !Task.isCancelled else { return }
        captures += 1
        if rejectCapture { throw NSError(domain: Self.sentinel, code: 2) }
    }
    func retain() throws {
        retention += 1
        if rejectRetention { throw NSError(domain: Self.sentinel, code: 1) }
    }
}
