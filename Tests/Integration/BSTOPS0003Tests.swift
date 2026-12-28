@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

final class BSTOPS0003Tests: XCTestCase {
    func testOrdinaryJournalCannotResumeAnInterruptedM11Operation() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.interrupted(journal)
        let evidence = OperationResumeEvidence(attemptID: before.attemptID, planVersion: before.plan.version,
            currentGenerations: f.generations, at: f.clock.now(), checkpointDigest: f.digest)
        let event = f.event(before, .transition(to: .queued, evidence: .localCheckpointResumable(evidence)))
        let queued = try OperationReducer().reduce(before, event)
        let revision = try await store.recoveryStoreRevision(schema: f.schema)
        await f.expect(.userRejected) {
            _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: queued),
                                         owner: .appManagement, recovery: f.eventResources)
        }
        let observed = try await f.read(before.operationID, journal: journal)
        let after = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(observed, before)
        XCTAssertEqual(after, revision)
        try await store.close()
    }

    func testCheckedCheckpointResumesSameAttemptAndPersistsOneUse() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.interrupted(journal)
        let flow = try f.workflow(store)
        let proposed = try await f.propose(flow, before)
        XCTAssertEqual(proposed.action, .resumeLocalCheckpoint)
        XCTAssertEqual(proposed.checkpointDigest, f.digest)
        XCTAssertEqual(proposed.committedRevision, before.revision)
        let consent = try await flow.authorize(proposed, interaction: .foreground)
        let handle = try await flow.recover(proposed, authorization: consent)
        XCTAssertEqual(handle.operationID, before.operationID)
        XCTAssertEqual(handle.cursor.rawValue, before.revision.rawValue + 1)
        try await store.close()

        store = try await f.open()
        let rebuilt = OperationJournalStore(store: store, schema: f.schema)
        let read = try await f.read(before.operationID, journal: rebuilt)
        XCTAssertEqual(read.state, .queued)
        XCTAssertEqual(read.attemptID, before.attemptID)
        XCTAssertEqual(read.plan, before.plan)
        XCTAssertEqual(read.revision, handle.cursor)
        let fresh = try f.workflow(store)
        await f.expect(.staleGeneration) { _ = try await fresh.recover(proposed, authorization: consent) }
        try await store.close()
    }

    func testUnissuedAuthorizationAndWrongPlanCannotConsumeAProposal() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.interrupted(journal)
        let flow = try f.workflow(store)
        let first = try await f.propose(flow, before)
        let second = try await f.propose(flow, before)
        let approved = try await flow.authorize(first, interaction: .foreground)
        let unissued = try RecoveryAuthorization(id: UUID(), plan: first, expiresAt: first.expiresAt, authorizedAt: f.clock.now())
        let unchanged = try await store.recoveryStoreRevision(schema: f.schema)
        await f.expect(.userRejected) { _ = try await flow.recover(first, authorization: unissued) }
        await f.expect(.staleGeneration) { _ = try await flow.recover(second, authorization: approved) }
        await f.expect(.userRejected) { _ = try await flow.authorize(first, interaction: .foreground) }
        let checked = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(checked, unchanged)
        for value in [String(describing: first), String(reflecting: first), String(describing: approved),
                      String(reflecting: approved)] {
            XCTAssertFalse(value.contains(f.key.effectiveBundleID.rawValue))
            XCTAssertFalse(value.contains("PRIVATE-RECOVERY-TEAM"))
            XCTAssertFalse(value.contains(f.scope.installationID.rawValue.uuidString))
        }
        try await store.close()
    }

    func testTwoOwnerAdaptersShareOnePhysicalWriterAndCannotConsumeTheSameGrant() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.interrupted(journal)
        let flow = try f.workflow(store)
        let second = try f.workflow(store)
        let plan = try await f.propose(flow, before)
        let approval = try await flow.authorize(plan, interaction: .foreground)
        let start = try await store.recoveryStoreRevision(schema: f.schema)
        async let first = Self.recoveryResult(flow, plan: plan, authorization: approval)
        async let duplicate = Self.recoveryResult(second, plan: plan, authorization: approval)
        let results = await [first, duplicate]
        XCTAssertEqual(results.compactMap { try? $0.get() }.map(\.operationID), [plan.operationID])
        let errors = results.compactMap { result -> FailureCode? in
            guard case .failure(let failure) = result else { return nil }
            return failure.code
        }
        XCTAssertEqual(errors, [.staleGeneration])
        let final = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(final.value, start.value + 1)
        try await store.close()
    }

    func testAcknowledgedRenewalAndInterruptedFullResignCannotDispatchDuringObservation() async throws {
        for kind in [OperationKind.profileRefresh, .fullResign] {
            let f = try ForegroundRecoveryFixture()
            defer { f.persistence.cleanup() }
            let store = try await f.open()
            let journal = OperationJournalStore(store: store, schema: f.schema)
            let before = try await f.uncertain(kind, journal: journal, acknowledged: kind == .profileRefresh)
            let flow = try f.workflow(store)
            let plan = try await f.propose(flow, before)
            let effect = try XCTUnwrap(before.effects.last)
            XCTAssertEqual(plan.action, .reconcileEffects)
            XCTAssertEqual(plan.effectIDs, [effect.intent.effectID])
            XCTAssertEqual(plan.receipts, effect.receipt.map { [$0] } ?? [])
            let approved = try await flow.authorize(plan, interaction: .foreground)
            let result = try await flow.recover(plan, authorization: approved)
            let reading = try await f.read(result.operationID, journal: journal)
            XCTAssertEqual(reading.executionMode, .observationOnly)
            XCTAssertEqual(reading.phase, .observing)
            XCTAssertEqual(reading.attemptID, before.attemptID)
            XCTAssertEqual(reading.effects, before.effects)
            await f.expect(.invalidInput) {
                _ = try await f.advance(reading, .effectIntended(f.intent(reading), at: f.clock.now()), journal: journal)
            }

            let substituted = Observation(id: .init(UUID()), operationID: reading.operationID,
                effectID: effect.intent.effectID, scope: reading.scope, generations: reading.generations,
                serviceGeneration: effect.receipt?.serviceGeneration, subjectIDs: [.installedApplication(f.key)], observedAt: f.date,
                evidence: .init(level: .independentlyObserved, expectedDigest: f.digest, actualDigest: f.digest))
            await f.expect(.invalidInput) {
                _ = try await f.advance(reading, .effectObserved(substituted, attemptID: reading.attemptID), journal: journal)
            }
            let partial = f.observation(effect, actual: f.priorDigest)
            let partiallyObserved = try await f.advance(reading, .effectObserved(partial, attemptID: reading.attemptID), journal: journal)
            XCTAssertEqual(partiallyObserved.effectCertainty, .partial)
            let verified = f.observation(effect, actual: f.digest)
            let observed = try await f.advance(partiallyObserved, .effectObserved(verified, attemptID: reading.attemptID), journal: journal)
            XCTAssertEqual(observed.effectCertainty, .confirmed)
            XCTAssertEqual(observed.effects.last?.observation, verified)
            XCTAssertNil(observed.completion)
            let checked = try await f.read(reading.operationID, journal: journal)
            XCTAssertEqual(checked, observed)
            try await store.close()
        }
    }

    func testObservationRejectsAReadbackFromADifferentServiceGeneration() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.uncertain(.profileRefresh, journal: journal, acknowledged: true)
        let flow = try f.workflow(store)
        let plan = try await f.propose(flow, before)
        let approved = try await flow.authorize(plan, interaction: .foreground)
        _ = try await flow.recover(plan, authorization: approved)
        let reading = try await f.read(plan.operationID, journal: journal)
        let effect = try XCTUnwrap(reading.effects.last)
        let oldService = try XCTUnwrap(effect.receipt?.serviceGeneration)
        let wrongService = ServiceGenerationReference(serviceID: oldService.serviceID, generation: .init(rawValue: 2))
        let remote = Observation(id: .init(UUID()), operationID: reading.operationID, effectID: effect.intent.effectID,
            scope: reading.scope, generations: reading.generations, serviceGeneration: wrongService,
            subjectIDs: effect.intent.subjectIDs, observedAt: f.date,
            evidence: .init(level: .independentlyObserved, expectedDigest: f.digest, actualDigest: f.digest))
        let revision = try await store.recoveryStoreRevision(schema: f.schema)
        await f.expect(.staleGeneration) {
            _ = try await f.advance(reading, .effectObserved(remote, attemptID: reading.attemptID), journal: journal)
        }
        let unchanged = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(unchanged, revision)
        try await store.close()
    }

    func testObservationOnlyCancellationCannotDispatchAnIntendedEffectOrRequeue() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.uncertain(.fullResign, journal: journal, acknowledged: false, includePending: true)
        let flow = try f.workflow(store)
        let plan = try await f.propose(flow, before)
        let approved = try await flow.authorize(plan, interaction: .foreground)
        _ = try await flow.recover(plan, authorization: approved)
        let reading = try await f.read(plan.operationID, journal: journal)
        let uncertain = try XCTUnwrap(reading.effects.first)
        let settled = try await f.advance(reading, .effectObserved(f.observation(uncertain, actual: f.digest),
                                                                 attemptID: reading.attemptID), journal: journal)
        await f.expect(.unknownOutcome) {
            _ = try await f.advance(settled, .transition(to: .waitingPrerequisites, evidence: .safeBoundary(
                prerequisite: .deviceReadiness, currentGenerations: f.generations, at: f.clock.now(), pendingCallCount: 0)),
                journal: journal)
        }
        let cancelling = try await f.advance(settled, .transition(to: .cancelling, evidence: .cancellationRequested),
                                             journal: journal)
        let pending = try XCTUnwrap(cancelling.effects.last)
        XCTAssertEqual(cancelling.executionMode, .observationOnly)
        XCTAssertEqual(pending.status, .intended)
        await f.expect(.staleGeneration) {
            _ = try await f.advance(cancelling, .effectSubmitted(effectID: pending.intent.effectID,
                attemptID: cancelling.attemptID, at: f.clock.now()), journal: journal)
        }
        let retained = try await f.read(plan.operationID, journal: journal)
        XCTAssertEqual(retained, cancelling)
        try await store.close()
    }

    func testACompensatedEffectCanRetryOnFreshAttemptUnderTheSameOperation() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let recovering = try await f.uncertain(.fullResign, journal: journal, acknowledged: true)
        let effect = try XCTUnwrap(recovering.effects.last)
        let prior = f.observation(effect, actual: f.priorDigest, compensating: true)
        let reconciled = try await f.advance(recovering, .effectCompensated(prior, attemptID: recovering.attemptID), journal: journal)
        let flow = try f.workflow(store)
        let plan = try await f.propose(flow, reconciled)
        XCTAssertEqual(plan.action, .startNewAttempt)
        let approved = try await flow.authorize(plan, interaction: .foreground)
        _ = try await flow.recover(plan, authorization: approved)
        let queued = try await f.read(plan.operationID, journal: journal)
        XCTAssertEqual(queued.state, .queued)
        XCTAssertNotEqual(queued.attemptID, recovering.attemptID)
        XCTAssertEqual(queued.plan, recovering.plan)
        XCTAssertEqual(queued.effects.last?.status, .compensated)
        XCTAssertEqual(queued.effects.last?.observation, prior)
        XCTAssertEqual(queued.revision.rawValue, reconciled.revision.rawValue + 1)
        let running = try await f.advance(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: f.generations, at: f.clock.now()))), journal: journal)
        let intent = f.intent(running)
        let intended = try await f.advance(running, .effectIntended(intent, at: f.clock.now()), journal: journal)
        let submitted = try await f.advance(intended, .effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID,
                                                                      at: f.clock.now()), journal: journal)
        let effectOnRetry = try XCTUnwrap(submitted.effects.last)
        let readback = f.observation(effectOnRetry, actual: f.digest)
        let observed = try await f.advance(submitted, .effectObserved(readback, attemptID: running.attemptID), journal: journal)
        let receipt = try OperationCommitReceipt(operationID: running.operationID, attemptID: running.attemptID,
            planVersion: running.plan.version, observedEffectIDs: [intent.effectID], outcomeDigest: f.digest, committedAt: f.date)
        let event = f.event(observed, .transition(to: .succeeded, evidence: .committed(receipt, at: f.clock.now())))
        let terminal = try OperationReducer().reduce(observed, event)
        let installed = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: f.key,
            revision: .init(rawValue: 1), scope: f.scope, mainBundlePath: .init(rawValue: "Payload/Private.app"),
            originalMainBundleID: .init(rawValue: "example.private.original"), extensions: [], profileBindings: [],
            version: "2.0", installedAt: f.date, activity: .active, evidence: .init(level: .independentlyObserved))
        let state = try AppInstalledStateSnapshot(operationID: terminal.operationID, scope: f.scope, generations: f.generations,
            key: f.key, presence: .present, currentRecord: installed, lastKnownGoodRecord: nil, observedAt: f.date,
            evidence: .init(level: .independentlyObserved))
        let owner = try f.owner(store)
        let committed = try CommittedOperationEvent(before: observed, event: event, committedSnapshot: terminal)
        _ = try await owner.commitOutcome(committed, installedState: state, holds: [], recovery: f.eventResources)
        let final = try await f.read(running.operationID, journal: journal)
        XCTAssertEqual(final.state, .succeeded)
        XCTAssertEqual(final.effects.map(\.status), [.compensated, .observed])
        XCTAssertEqual(final.completion, receipt)
        let actual = try await owner.record(installed.installedApplicationID, scope: f.scope, generations: f.generations,
                                            deadline: f.deadline)
        XCTAssertEqual(actual, installed)
        try await store.close()
        let reopened = try await f.open()
        let restored = try await f.read(running.operationID, journal: OperationJournalStore(store: reopened, schema: f.schema))
        XCTAssertEqual(restored, terminal)
        try await reopened.close()
    }

    func testLostAndRolledBackCommitPreserveExactOutboxAndApproval() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = OperationJournalStore(store: store, schema: f.schema)
        let before = try await f.interrupted(journal)
        let flow = try f.workflow(store)
        let plan = try await f.propose(flow, before)
        let approval = try await flow.authorize(plan, interaction: .foreground)
        let revision = try await store.recoveryStoreRevision(schema: f.schema)
        await store.armFaultForTesting(.failAfterOutboxWrite)
        await f.expect(.persistenceFailure) { _ = try await flow.recover(plan, authorization: approval) }
        let rolledBack = try await f.read(plan.operationID, journal: journal)
        let rollbackRevision = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(rolledBack, before)
        XCTAssertEqual(rollbackRevision, revision)

        await store.armFaultForTesting(.unknownAfterSave)
        await f.expect(.unknownOutcome) { _ = try await flow.recover(plan, authorization: approval) }
        let committed = try await f.read(plan.operationID, journal: journal)
        let commitRevision = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(committed.revision.rawValue, before.revision.rawValue + 1)
        XCTAssertEqual(committed.state, .queued)
        XCTAssertEqual(commitRevision.value, revision.value + 1)
        await f.expect(.staleGeneration) { _ = try await flow.recover(plan, authorization: approval) }
        let checked = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(checked, commitRevision)
        try await store.close()
    }

    func testRestartInvalidatesPendingConsentAndAllowsFreshReview() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        var store = try await f.open()
        let before = try await f.interrupted(OperationJournalStore(store: store, schema: f.schema))
        let flow = try f.workflow(store)
        let oldPlan = try await f.propose(flow, before)
        let oldApproval = try await flow.authorize(oldPlan, interaction: .foreground)
        try await store.close()

        store = try await f.open(incarnation: UUID())
        let restarted = try f.workflow(store)
        await f.expect(.staleGeneration) { _ = try await restarted.recover(oldPlan, authorization: oldApproval) }
        let freshPlan = try await f.propose(restarted, before)
        XCTAssertEqual(freshPlan.committedRevision, oldPlan.committedRevision)
        XCTAssertNotEqual(freshPlan.id, oldPlan.id)
        let freshApproval = try await restarted.authorize(freshPlan, interaction: .foreground)
        let accepted = try await restarted.recover(freshPlan, authorization: freshApproval)
        XCTAssertEqual(accepted.cursor.rawValue, before.revision.rawValue + 1)
        try await store.close()
    }

    func testExpiredMutationBoundsAndChangedCheckpointNeedFreshReview() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let before = try await f.interrupted(OperationJournalStore(store: store, schema: f.schema))
        let valid = try f.workflow(store)
        let proposal = try await f.propose(valid, before)
        let approval = try await valid.authorize(proposal, interaction: .foreground)
        let missing = try f.workflow(store, checkpoint: nil)
        let changed = try f.workflow(store, checkpoint: f.priorDigest)
        let expired = try f.workflow(store, checkpoint: f.digest, wallTime: { f.date.addingTimeInterval(60) })
        let report = try await f.propose(missing, before)
        XCTAssertEqual(report.action, .requireUserAction)
        await f.expect(.userRejected) { _ = try await missing.authorize(report, interaction: .foreground) }
        await f.expect(.integrityFailure) { _ = try await changed.recover(proposal, authorization: approval) }
        await f.expect(.deadlineExceeded) { _ = try await expired.recover(proposal, authorization: approval) }

        let short = MonotonicDeadline(instant: f.clock.now())
        await f.expect(.deadlineExceeded) {
            _ = try await valid.reconcile(before.operationID, scope: f.scope, generations: f.generations, deadline: short)
        }
        let value = try await f.read(before.operationID, journal: OperationJournalStore(store: store, schema: f.schema))
        XCTAssertEqual(value, before)
        try await store.close()
    }

    func testConsentRejectsHeadlessDeniedAndStaleScopes() async throws {
        let f = try ForegroundRecoveryFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let before = try await f.interrupted(OperationJournalStore(store: store, schema: f.schema))
        let negative = try f.workflow(store, decisions: ForegroundRecoveryDecision(choice: .reject))
        let proposal = try await f.propose(negative, before)
        let revision = try await store.recoveryStoreRevision(schema: f.schema)
        await f.expect(.userRejected) { _ = try await negative.authorize(proposal, interaction: .backgroundReadOnly) }
        await f.expect(.userRejected) { _ = try await negative.authorize(proposal, interaction: .foreground) }
        let mismatch = try f.workflow(store, decisions: ForegroundRecoveryDecision(choice: .approve, substitutesAttempt: true))
        await f.expect(.staleGeneration) { _ = try await mismatch.authorize(proposal, interaction: .foreground) }

        let foreign = try Scope(installationID: f.scope.installationID, accountID: .init(UUID()),
                                teamID: f.scope.teamID, deviceID: f.scope.deviceID, appID: f.scope.appID)
        try await f.fence.replace(f.generations, for: foreign)
        await f.expect(.staleGeneration) {
            _ = try await negative.reconcile(before.operationID, scope: foreign, generations: f.generations, deadline: f.deadline)
        }
        let after = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(after, revision)
        try await store.close()
    }

    func testCancellationAndGenerationChangeDuringConsentCannotPublishApproval() async throws {
        for cancel in [true, false] {
            let f = try ForegroundRecoveryFixture()
            defer { f.persistence.cleanup() }
            let store = try await f.open()
            let before = try await f.interrupted(OperationJournalStore(store: store, schema: f.schema))
            let decisions = SuspendedRecoveryDecision()
            let flow = try f.workflow(store, decisions: decisions)
            let proposal = try await f.propose(flow, before)
            let revision = try await store.recoveryStoreRevision(schema: f.schema)
            let pending = Task { try await flow.authorize(proposal, interaction: .foreground) }
            await decisions.waitForRequest()
            if cancel {
                pending.cancel()
            } else {
                let newer = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 2))
                try await f.fence.replace(newer, for: f.scope)
            }
            await decisions.approve()
            await f.expect(cancel ? .cancelled : .staleGeneration) { _ = try await pending.value }
            let unchanged = try await store.recoveryStoreRevision(schema: f.schema)
            XCTAssertEqual(unchanged, revision)
            try await store.close()
        }
    }

    private static func recoveryResult(
        _ workflow: ForegroundReconciliation, plan: RecoveryPlan, authorization: RecoveryAuthorization
    ) async -> Result<OperationHandle, Failure> {
        do {
            return .success(try await workflow.recover(plan, authorization: authorization))
        } catch {
            return .failure(Failure.normalized(error, as: .init(domain: .application, code: .invariantViolation,
                phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none)))
        }
    }
}

private struct ForegroundRecoveryFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let scope: Scope
    let schema: StoreSchema
    let key: InstalledApplicationKey
    let generations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1))
    let fence: ConfigurationGenerationFenceCoordinator
    let digest: SHA256Digest
    let priorDigest: SHA256Digest
    let eventResources: JournalRecoveryMetadata
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var clock: ArtifactRepositoryClock { persistence.clock }
    var deadline: MonotonicDeadline { persistence.deadline }

    init() throws {
        let persistence = try ArtifactRepositoryFixture()
        self.persistence = persistence
        let key = InstalledApplicationKey(deviceID: .init(UUID()),
                                           effectiveBundleID: .init(rawValue: "example.private.recovery"))
        self.key = key
        scope = try Scope(installationID: persistence.installation, accountID: .init(UUID()),
                          teamID: .init("PRIVATE-RECOVERY-TEAM"), deviceID: key.deviceID, appID: .installed(key))
        schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.appManagementWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: persistence.clock)
        digest = try SHA256Digest(bytes: Data(repeating: 0x31, count: 32))
        priorDigest = try SHA256Digest(bytes: Data(repeating: 0x32, count: 32))
        eventResources = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
    }

    func open(incarnation: UUID = PrivateStore.currentJournalProcessIncarnation) async throws -> PrivateStore {
        let store = PrivateStore(rootURL: persistence.root, installationID: persistence.installation, clock: clock,
                                 journalProcessIncarnation: incarnation, journalWallTime: { date })
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func workflow(
        _ store: PrivateStore, decisions: any DecisionPort = ForegroundRecoveryDecision(choice: .approve)
    ) throws -> ForegroundReconciliation {
        try workflow(store, decisions: decisions, checkpoint: digest)
    }

    func workflow(
        _ store: PrivateStore, decisions: any DecisionPort = ForegroundRecoveryDecision(choice: .approve),
        checkpoint: SHA256Digest?, wallTime: (@Sendable () -> Date)? = nil
    ) throws -> ForegroundReconciliation {
        return try ForegroundReconciliation(journal: owner(store), decisions: decisions, clock: clock,
                                        wallTime: wallTime ?? { date }, verifiedCheckpoint: { _, _ in checkpoint })
    }

    func owner(_ store: PrivateStore) throws -> AppManagementRepository {
        try AppManagementRepository(store: store, schema: schema, installationID: persistence.installation,
                                    generations: fence, clock: clock)
    }

    func propose(_ flow: ForegroundReconciliation, _ snapshot: OperationSnapshot) async throws -> RecoveryPlan {
        try await flow.reconcile(snapshot.operationID, scope: scope, generations: generations, deadline: deadline)
    }

    func intent(_ snapshot: OperationSnapshot) -> OperationEffectIntent {
        OperationEffectIntent(operationID: snapshot.operationID, effectID: .init(UUID()), attemptID: snapshot.attemptID,
            planVersion: snapshot.plan.version, kind: snapshot.plan.kind == .profileRefresh ? .profileMutation : .deviceInstall,
            scope: scope, generations: generations, subjectIDs: [.installedApplication(key), .profile(.init(digest: digest))],
            desiredDigest: digest, priorDigest: priorDigest, deadline: deadline, requiresObservation: true)
    }

    func uncertain(_ kind: OperationKind, journal: OperationJournalStore, acknowledged: Bool,
                   includePending: Bool = false) async throws -> OperationSnapshot {
        let running = try await running(kind, journal: journal)
        let intent = intent(running)
        let intended = try await advance(running, .effectIntended(intent, at: clock.now()), journal: journal)
        let sent = try await advance(intended, .effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID,
                                                               at: clock.now()), journal: journal)
        var before: OperationSnapshot
        if acknowledged {
            let service = ServiceGenerationReference(serviceID: .init(rawValue: "synthetic.profile"), generation: .init(rawValue: 1))
            let receipt = EffectReceipt(operationID: sent.operationID, effectID: intent.effectID, scope: scope,
                generations: generations, serviceGeneration: service, subjectIDs: intent.subjectIDs,
                recordedAt: date, certainty: .confirmed,
                evidence: .init(level: .serviceAcknowledged))
            before = try await advance(sent, .effectAcknowledged(receipt, attemptID: sent.attemptID), journal: journal)
        } else {
            before = try await advance(sent, .effectMarkedUnknown(effectID: intent.effectID, attemptID: sent.attemptID),
                                       journal: journal)
        }
        if includePending {
            before = try await advance(before, .effectIntended(self.intent(before), at: clock.now()), journal: journal)
        }
        return try await advance(before, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)),
                                 journal: journal)
    }

    func observation(_ effect: OperationEffect, actual: SHA256Digest, compensating: Bool = false) -> Observation {
        Observation(id: .init(UUID()), operationID: effect.intent.operationID, effectID: effect.intent.effectID,
            scope: scope, generations: generations, serviceGeneration: effect.receipt?.serviceGeneration,
            subjectIDs: effect.intent.subjectIDs, observedAt: date,
            evidence: .init(level: .independentlyObserved, expectedDigest: compensating ? priorDigest : digest, actualDigest: actual))
    }

    func running(_ kind: OperationKind, journal: OperationJournalStore) async throws -> OperationSnapshot {
        let operation = persistence.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: generations,
            deadline: .init(instant: date.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(operation.requestID),
                                    version: .init(revision: 1, digest: digest), deadline: deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                                      recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let queued = try await advance(initial, .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: clock.now()))),
            journal: journal)
        return try await advance(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: generations, at: clock.now()))), journal: journal)
    }

    func interrupted(_ journal: OperationJournalStore) async throws -> OperationSnapshot {
        let snapshot = try await running(.install, journal: journal)
        return try await advance(snapshot, .transition(to: .interrupted, evidence: .processRestarted), journal: journal)
    }

    func read(_ operation: OperationID, journal: OperationJournalStore) async throws -> OperationSnapshot {
        let result = try await journal.journal(.read(operation, scope: scope, generations: generations,
                                                     after: .init(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let snapshot) = result.outcome else { throw CocoaError(.fileReadCorruptFile) }
        return snapshot
    }

    func event(_ before: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                       expectedRevision: before.revision, payload: payload)
    }

    func advance(_ before: OperationSnapshot, _ payload: OperationEventPayload, journal: OperationJournalStore) async throws
        -> OperationSnapshot {
        let event = event(before, payload)
        let after = try OperationReducer().reduce(before, event)
        _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after),
                                      owner: .appManagement, recovery: eventResources)
        return after
    }

    func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            for sentinel in [key.effectiveBundleID.rawValue, "PRIVATE-RECOVERY-TEAM", scope.installationID.rawValue.uuidString] {
                XCTAssertFalse(String(describing: failure).contains(sentinel), file: file, line: line)
                XCTAssertFalse(String(reflecting: failure).contains(sentinel), file: file, line: line)
            }
        } catch {
            XCTFail("Expected typed failure, got \(error)", file: file, line: line)
        }
    }
}

private struct ForegroundRecoveryDecision: DecisionPort {
    let choice: DecisionChoice
    var substitutesAttempt = false

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        answer(request)
    }

    func answer(_ request: DecisionRequest) -> DecisionAnswer {
        DecisionAnswer(requestID: request.id, operationID: request.operationID,
                       attemptID: substitutesAttempt ? .init(UUID()) : request.attemptID,
                       generations: request.generations, choice: choice)
    }
}

private actor SuspendedRecoveryDecision: DecisionPort {
    private var waiting: (DecisionRequest, CheckedContinuation<DecisionAnswer, Never>)?
    private var observed: CheckedContinuation<Void, Never>?

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        await withCheckedContinuation { continuation in
            waiting = (request, continuation)
            observed?.resume()
            observed = nil
        }
    }

    func waitForRequest() async {
        if waiting != nil { return }
        await withCheckedContinuation { observed = $0 }
    }

    func approve() {
        guard let (request, continuation) = waiting else { return }
        waiting = nil
        continuation.resume(returning: ForegroundRecoveryDecision(choice: .approve).answer(request))
    }
}
