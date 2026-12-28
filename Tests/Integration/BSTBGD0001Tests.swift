@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTBGD0001Tests: XCTestCase {
    func testDurableChildCorrelationSurvivesReopenWithoutSystemTokens() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let first = try await f.storage.open()
        let lifecycle = f.lifecycle(in: first)
        let intent = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        XCTAssertEqual(intent.outcome, .admitted(f.initial))
        let repeated = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        XCTAssertEqual(repeated.outcome, .duplicate(f.initial))
        XCTAssertEqual(repeated.revision, intent.revision)
        try await first.close()

        let store = try await f.storage.open()
        let next = f.lifecycle(in: store)
        guard case .deferred(let trigger, let snapshot) = try await next.recover(f.child) else {
            return XCTFail("An admitted child must reopen as deferred work")
        }
        XCTAssertEqual(trigger, f.request.trigger.id)
        XCTAssertEqual(snapshot, f.initial)
        XCTAssertEqual(snapshot.scope, f.child.scope)
        let encoded = try JSONEncoder().encode(snapshot.plan.context)
        let buffer = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        let token = try XCTUnwrap(f.request.trigger.completionToken)
        XCTAssertFalse(buffer.contains(token.id.uuidString))
        XCTAssertFalse(buffer.contains("completionToken"))
        XCTAssertFalse(buffer.contains("cancellationSignal"))
        try await store.close()
    }

    func testWrongTriggerAndStalePolicyCannotCreateChildIntent() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let start = try await store.revision(for: f.child.scope, generations: f.child.generations)
        let lifecycle = f.lifecycle(in: store)
        await expect(.staleGeneration) {
            _ = try await lifecycle.persistIntent(f.snapshot(triggerID: .init(UUID())), authorizedBy: f.request,
                                                  resources: f.resources)
        }
        let changed = try f.policy(revision: 3)
        await expect(.staleGeneration) {
            _ = try await f.lifecycle(in: store, policy: { _ in changed }).persistIntent(f.initial, authorizedBy: f.request,
                                                                                       resources: f.resources)
        }
        let disabled = try f.policy(enabled: false)
        await expect(.userRejected) {
            _ = try await f.lifecycle(in: store, policy: { _ in disabled }).persistIntent(f.initial, authorizedBy: f.request,
                                                                                        resources: f.resources)
        }
        let after = try await store.revision(for: f.child.scope, generations: f.child.generations)
        XCTAssertEqual(after, start)
        try await store.close()
    }

    func testLostJournalAcknowledgementReopensExactIntentAndLeavesBudgetEphemeral() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open(fault: .unknownAfterSave)
        let life = f.lifecycle(in: store)
        let reply = try await life.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        guard case .unknown(let failure) = reply.outcome else { return XCTFail("Expected lost local acknowledgement") }
        XCTAssertEqual(failure.effectCertainty, .unknown)
        try await store.close()
        let reopened = try await f.storage.open()
        let reader = f.lifecycle(in: reopened)
        guard case .deferred(let restoredTrigger, let child) = try await reader.recover(f.child) else {
            return XCTFail("Restoration must read the authoritative original")
        }
        XCTAssertEqual(restoredTrigger, f.request.trigger.id)
        XCTAssertEqual(child, f.initial)
        try await reopened.close()
    }

    func testSubmittedChildReturnsUncertainEvidenceAfterRestart() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let lifecycle = f.lifecycle(in: store)
        _ = try await lifecycle.persistIntent(f.initial, authorizedBy: f.request, resources: f.resources)
        let requested = OperationPlanAdmissionEvidence(requestID: f.initial.plan.requestID, version: f.initial.plan.version,
            disposition: .accepted, at: f.storage.clock.now())
        let queued = try await f.advance(.transition(to: .queued, evidence: .planAdmitted(requested)), from: f.initial, in: store)
        let ready = OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied,
            preconditions: .satisfied, currentGenerations: queued.generations, at: f.storage.clock.now())
        let running = try await f.advance(.transition(to: .running, evidence: .readiness(ready)), from: queued, in: store)
        let effect = OperationEffectIntent(operationID: running.operationID, effectID: .init(UUID()), attemptID: running.attemptID,
            planVersion: running.plan.version, kind: .profileMutation, scope: running.scope, generations: running.generations,
            subjectIDs: [.operation(running.operationID)], deadline: running.plan.deadline, requiresObservation: true)
        let intended = try await f.advance(.effectIntended(effect, at: f.storage.clock.now()), from: running, in: store)
        let sent = try await f.advance(.effectSubmitted(effectID: effect.effectID, attemptID: running.attemptID,
            at: f.storage.clock.now()), from: intended, in: store)
        try await store.close()
        let reopened = try await f.storage.open()
        guard case .requiresReconciliation(let trigger, let child) = try await f.lifecycle(in: reopened).recover(f.child) else {
            return XCTFail("An observed submission must not become deferred work eligible for replay")
        }
        XCTAssertEqual(child, sent)
        XCTAssertTrue(child.hasUnresolvedEffects)
        XCTAssertEqual(trigger, f.request.trigger.id)
        try await reopened.close()
    }

    func testLegacyUncorrelatedJournalRowCannotGrantRestoredIntent() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let legacy = try f.snapshot(triggerID: nil)
        let codec = OperationJournalStore(store: store, schema: f.storage.schema)
        _ = try await codec.journal(.admit(plan: legacy.plan, initialSnapshot: legacy), owner: .appManagement)
        let json = try JSONEncoder().encode(legacy.plan.context)
        XCTAssertNil(try JSONDecoder().decode(FrozenContext.self, from: json).backgroundTriggerID)
        await expect(.unavailable) { _ = try await f.lifecycle(in: store).recover(f.child) }
        try await store.close()
    }

    func testBudgetReleaseAndExpiryAreOneShotAndSeparateFromJournal() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let first = try await store.revision(for: f.child.scope, generations: f.child.generations)
        let lifecycle = f.lifecycle(in: store)
        let assertion = AssertionProbe()
        let lease = try await lifecycle.acquire(f.request) { _ in
            BackgroundTriggerLifecycle.SystemAssertion(deadline: f.storage.deadline, end: { await assertion.end() })
        }
        await expect(.duplicateIdentity) {
            _ = try await lifecycle.acquire(f.request) { _ in
                XCTFail("A duplicate must not acquire another assertion")
                return BackgroundTriggerLifecycle.SystemAssertion(deadline: f.storage.deadline, end: { await assertion.end() })
            }
        }
        await lifecycle.end(lease.id, interruption: .expired)
        await lifecycle.end(lease.id, interruption: .loggedOut)
        var iterator = lease.cancellationSignal.makeAsyncIterator()
        let expired = await iterator.next()
        let finished = await iterator.next()
        XCTAssertEqual(expired, .expired)
        XCTAssertNil(finished)
        let ends = await assertion.ends
        XCTAssertEqual(ends, 1)
        let after = try await store.revision(for: f.child.scope, generations: f.child.generations)
        XCTAssertEqual(after, first)
        try await store.close()
    }

    func testPolicyChangeWhileAcquiringReleasesUnpublishedAssertion() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let assertion = AssertionProbe()
        let policy = PolicyState(initial: f.witness, replacement: try f.policy(revision: 4))
        let lifecycle = f.lifecycle(in: store) { _ in await policy.current }
        await expect(.staleGeneration) {
            _ = try await lifecycle.acquire(f.request) { _ in
                await policy.update()
                return BackgroundTriggerLifecycle.SystemAssertion(deadline: f.storage.deadline, end: { await assertion.end() })
            }
        }
        let ends = await assertion.ends
        XCTAssertEqual(ends, 1)
        try await store.close()
    }

    func testCancelledOwnerStillReleasesTheExactSystemAssertion() async throws {
        let f = try BackgroundLifecycleFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let life = f.lifecycle(in: store)
        let assertion = AssertionProbe()
        let lease = try await life.acquire(f.request) { _ in
            BackgroundTriggerLifecycle.SystemAssertion(deadline: f.storage.deadline) {
                guard !Task.isCancelled else { return }
                await assertion.end()
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await life.end(lease.id, interruption: .ownerCancelled)
        }
        await cancelled.value
        let releases = await assertion.ends
        XCTAssertEqual(releases, 1)
        try await store.close()
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected typed background failure") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            if let identity = failure.operationID {
                XCTAssertFalse(String(describing: failure).contains(identity.rawValue.uuidString))
            }
        } catch { XCTFail("Unexpected error type \(type(of: error))") }
    }
}

struct BackgroundLifecycleFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let child: BackgroundWorkReference
    let request: BudgetRequest
    let initial: OperationSnapshot
    let resources: JournalRecoveryMetadata
    let witness: BackgroundTriggerLifecycle.PolicyWitness

    init() throws {
        storage = try ArtifactRepositoryFixture()
        let id = storage.newOperation()
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.synthetic.refresh"))
        let scope = try Scope(installationID: storage.installation, deviceID: device, appID: .installed(app))
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 5))
        child = try BackgroundWorkReference(identity: id, kind: .profileRefresh, scope: scope, generations: generations)
        let trigger = try BackgroundTrigger(id: .init(UUID()), source: .fetch, scope: scope, generations: generations,
                                            deadline: storage.deadline, completionToken: BackgroundCompletionToken())
        let grant = try BackgroundExecutionAuthorization(triggerID: trigger.id, scope: scope, generations: generations,
            deadline: storage.deadline, permission: .userEnabledBackgroundRefresh(.init(rawValue: 2)), authorizedWork: [child])
        request = try BudgetRequest(requestID: .init(UUID()), trigger: trigger, work: [child],
            minimumDurationNanoseconds: 20, authorization: grant)
        initial = try Self.snapshot(child: child, deadline: storage.deadline, triggerID: trigger.id)
        resources = try JournalRecoveryMetadata(operationResources: .resourceFree)
        witness = try Self.policy(scope: scope, generations: generations, enabled: true, revision: 2)
    }

    func policy(enabled: Bool = true, revision: UInt64 = 2) throws -> BackgroundTriggerLifecycle.PolicyWitness {
        try Self.policy(scope: child.scope, generations: child.generations, enabled: enabled, revision: revision)
    }

    static func policy(scope: Scope, generations: ContextGenerations, enabled: Bool, revision: UInt64) throws
        -> BackgroundTriggerLifecycle.PolicyWitness {
        let settingsScope = try SettingScope(identity: Scope(installationID: scope.installationID))
        let setting = ConfigurationSetting(identity: SettingIdentity(id: try SettingID(M14Settings.backgroundRefreshEnabledSettingID),
            scope: settingsScope), value: SettingValue(boolean: enabled), businessOwner: .background)
        let snap = try ConfigSnapshot(id: ConfigSnapshotID(scope: settingsScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: revision)), scope: settingsScope, settings: [setting])
        let configuration = try M14BackgroundConfiguration(snapshot: snap, expectedScope: settingsScope)
        return BackgroundTriggerLifecycle.PolicyWitness(configuration: configuration, scope: scope, generations: generations)
    }

    func snapshot(triggerID: TriggerID?) throws -> OperationSnapshot {
        try Self.snapshot(child: child, deadline: storage.deadline, triggerID: triggerID)
    }

    private static func snapshot(
        child: BackgroundWorkReference, deadline: MonotonicDeadline, triggerID: TriggerID?
    ) throws -> OperationSnapshot {
        let context = try FrozenContext(operationID: child.operationID, scope: child.scope, configurationRevision: .init(rawValue: 2),
            generations: child.generations, deadline: .init(instant: Date(timeIntervalSince1970: 1_900_000_000)),
            interactionPolicy: .backgroundReadOnly, backgroundTriggerID: triggerID)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 81, count: 32))
        let plan = try OperationPlan(kind: .profileRefresh, context: context, requestID: child.requestID,
            version: .init(revision: 1, digest: digest), deadline: deadline)
        return try OperationSnapshot(plan: plan, attemptID: child.attemptID)
    }

    func lifecycle(in store: PrivateStore, policy: BackgroundTriggerLifecycle.CurrentPolicy? = nil) -> BackgroundTriggerLifecycle {
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        let current: BackgroundTriggerLifecycle.CurrentPolicy = policy ?? { _ in self.witness }
        return BackgroundTriggerLifecycle(journal: journal.journal, currentPolicy: current, clock: storage.clock)
    }

    func advance(_ payload: OperationEventPayload, from prior: OperationSnapshot, in store: PrivateStore) async throws
        -> OperationSnapshot {
        let event = OperationEvent(operationID: prior.operationID, attemptID: prior.attemptID,
            expectedRevision: prior.revision, payload: payload)
        let committed = try OperationReducer().reduce(prior, event)
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        _ = try await journal.journal(.transition(before: prior, event: event, committedSnapshot: committed), owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree))
        return committed
    }
}

private actor AssertionProbe {
    private(set) var ends = 0
    func end() { ends += 1 }
}

private actor PolicyState {
    private(set) var current: BackgroundTriggerLifecycle.PolicyWitness
    let replacement: BackgroundTriggerLifecycle.PolicyWitness
    init(initial: BackgroundTriggerLifecycle.PolicyWitness, replacement: BackgroundTriggerLifecycle.PolicyWitness) {
        current = initial
        self.replacement = replacement
    }
    func update() { current = replacement }
}
