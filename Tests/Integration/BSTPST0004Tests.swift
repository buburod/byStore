@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTPST0004Tests: XCTestCase {
    func testAdmissionDeduplicatesExactRequestAndPlanAcrossStoreReopen() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        try await fixture.open(firstStore)
        let plan = try fixture.plan(operation: 10, request: 20)
        let initial = try fixture.initial(plan, attempt: 30)
        let journal = OperationJournalStore(store: firstStore, schema: fixture.schema)

        let admitted = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        XCTAssertEqual(admitted.revision.value, 1)
        guard case .admitted(let storedInitial) = admitted.outcome else {
            return XCTFail("The first exact request must be admitted.")
        }
        XCTAssertEqual(storedInitial, initial)

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let duplicate = try await reopenedJournal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        guard case .duplicate(let duplicateSnapshot) = duplicate.outcome else {
            return XCTFail("The same RequestID and exact plan must return the existing snapshot.")
        }
        XCTAssertEqual(duplicateSnapshot, initial)
        XCTAssertEqual(duplicate.revision.value, admitted.revision.value)

        let read = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let snapshot) = read.outcome else {
            return XCTFail("A reopened owner-bound read must return the persisted snapshot.")
        }
        XCTAssertEqual(snapshot, initial)
        XCTAssertEqual(read.description, "JournalReceipt(<redacted>)")
    }

    func testChangedPlanWithSameRequestIDConflictsWithoutCreatingSecondOperation() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let original = try fixture.plan(operation: 11, request: 21)
        _ = try await journal.journal(
            .admit(plan: original, initialSnapshot: fixture.initial(original, attempt: 31)),
            owner: .appManagement
        )
        let changed = try fixture.plan(operation: 12, request: 21, digestByte: 0x43)

        do {
            _ = try await journal.journal(
                .admit(plan: changed, initialSnapshot: fixture.initial(changed, attempt: 32)),
                owner: .appManagement
            )
            XCTFail("A changed plan reusing a RequestID must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        try await assertReadFailure(
            journal,
            operationID: changed.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            owner: .appManagement,
            expectedCode: .invalidInput
        )
    }

    func testReducerAcceptedTransitionPersistsWithCASAndRejectsStaleAlternateEvent() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 13, request: 23)
        let initial = try fixture.initial(plan, attempt: 33)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)

        let queueEvidence = OperationTransitionEvidence.planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        ))
        let queued = try fixture.reduce(initial, .transition(to: .queued, evidence: queueEvidence))
        let acceptedEvent = fixture.event(initial, .transition(to: .queued, evidence: queueEvidence))
        let accepted = try CommittedOperationEvent(before: initial, event: acceptedEvent, committedSnapshot: queued)
        let command = JournalCommand.transition(before: initial, event: accepted.event, committedSnapshot: queued)
        let receipt = try await journal.journal(command, owner: .appManagement)
        guard case .transitioned(let committed) = receipt.outcome else {
            return XCTFail("A reducer-accepted event must be durably transitioned.")
        }
        XCTAssertEqual(committed, accepted)
        XCTAssertEqual(committed.committedRevision, queued.revision)
        XCTAssertEqual(receipt.revision.value, 2)

        let outboxReceipt = try await journal.journal(.publishOutbox(accepted), owner: .appManagement)
        guard case .outboxPublished(let outboxedEvent) = outboxReceipt.outcome else {
            return XCTFail("A committed transition must already have a durable outbox entry.")
        }
        XCTAssertEqual(outboxedEvent, accepted)
        XCTAssertEqual(outboxReceipt.revision.value, receipt.revision.value)

        let exactReplay = try await journal.journal(command, owner: .appManagement)
        guard case .transitioned(let replayed) = exactReplay.outcome else {
            return XCTFail("An exact transition retry must return its accepted event receipt.")
        }
        XCTAssertEqual(replayed, accepted)
        XCTAssertEqual(exactReplay.revision.value, receipt.revision.value)

        let invalidEvidence = OperationTransitionEvidence.invalidPlan(fixture.failure(for: initial, code: .invalidInput))
        let invalidated = try fixture.reduce(initial, .transition(to: .failed, evidence: invalidEvidence))
        do {
            _ = try await journal.journal(
                .transition(
                    before: initial,
                    event: fixture.event(initial, .transition(to: .failed, evidence: invalidEvidence)),
                    committedSnapshot: invalidated
                ),
                owner: .appManagement
            )
            XCTFail("A stale alternate event at the same revision must not replace committed state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let read = try await journal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: initial.revision), owner: .appManagement)
        guard case .snapshot(let snapshot) = read.outcome else { return XCTFail("Expected persisted snapshot.") }
        XCTAssertEqual(snapshot, queued)
    }

    func testWriteAheadIntentAndUnknownSaveRemainRecoverableAfterReopen() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let plan = try fixture.plan(operation: 14, request: 24)
        var snapshot = try fixture.initial(plan, attempt: 34)
        _ = try await firstJournal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .appManagement)
        snapshot = try await fixture.persistTransition(
            snapshot,
            to: .queued,
            evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                requestID: plan.requestID,
                version: plan.version,
                disposition: .accepted,
                at: fixture.clock.now()
            )),
            using: firstJournal,
            owner: .appManagement
        )
        snapshot = try await fixture.persistTransition(
            snapshot,
            to: .running,
            evidence: .readiness(OperationReadinessEvidence(
                dependencies: .satisfied,
                conflictLock: .satisfied,
                preconditions: .satisfied,
                currentGenerations: fixture.generations,
                at: fixture.clock.now()
            )),
            using: firstJournal,
            owner: .appManagement
        )
        let intent = try fixture.effectIntent(for: snapshot, ordinal: 1)
        snapshot = try await fixture.persistPayload(
            snapshot,
            .effectIntended(intent, at: fixture.clock.now()),
            using: firstJournal,
            owner: .appManagement
        )
        let submittedEvent = fixture.event(snapshot, .effectSubmitted(
            effectID: intent.effectID,
            attemptID: snapshot.attemptID,
            at: fixture.clock.now()
        ))
        let submitted = try fixture.reduce(snapshot, submittedEvent.payload)

        let faultedStore = fixture.makeStore(fault: .unknownAfterSave)
        try await fixture.open(faultedStore)
        let faultedJournal = OperationJournalStore(store: faultedStore, schema: fixture.schema)
        let unknown = try await faultedJournal.journal(
            .transition(before: snapshot, event: submittedEvent, committedSnapshot: submitted),
            owner: .appManagement
        )
        guard case .unknown(let failure) = unknown.outcome else {
            return XCTFail("A save that completed before acknowledgement must be reported as unknown.")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let read = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: snapshot.revision), owner: .appManagement)
        guard case .snapshot(let persistedValue) = read.outcome else { return XCTFail("Expected restart reconciliation snapshot.") }
        let persisted = persistedValue
        XCTAssertEqual(persisted, submitted)
        XCTAssertEqual(persisted.effects.first?.status, .submitted)
        XCTAssertEqual(persisted.effectCertainty, .unknown)
    }

    func testPerItemReceiptAndIndependentObservationSurviveReopen() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 83, request: 84)
        var snapshot = try fixture.initial(plan, attempt: 85)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .running, evidence: .readiness(OperationReadinessEvidence(
            dependencies: .satisfied,
            conflictLock: .satisfied,
            preconditions: .satisfied,
            currentGenerations: fixture.generations,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        let intent = try fixture.effectIntent(for: snapshot, ordinal: 4)
        snapshot = try await fixture.persistPayload(snapshot, .effectIntended(intent, at: fixture.clock.now()), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistPayload(snapshot, .effectSubmitted(
            effectID: intent.effectID,
            attemptID: snapshot.attemptID,
            at: fixture.clock.now()
        ), using: journal, owner: .appManagement)
        let receipt = EffectReceipt(
            operationID: plan.operationID,
            effectID: intent.effectID,
            scope: fixture.scope,
            generations: fixture.generations,
            subjectIDs: intent.subjectIDs,
            recordedAt: Date(timeIntervalSince1970: 1_700_000_000),
            certainty: .confirmed,
            evidence: RedactedEvidence(level: .serviceAcknowledged)
        )
        let acknowledgementEvent = fixture.event(snapshot, .effectAcknowledged(receipt, attemptID: snapshot.attemptID))
        let acknowledged = try fixture.reduce(snapshot, acknowledgementEvent.payload)
        let failingStore = fixture.makeStore(fault: .failAfterOutboxWrite)
        try await fixture.open(failingStore)
        let failingJournal = OperationJournalStore(store: failingStore, schema: fixture.schema)
        do {
            _ = try await failingJournal.journal(
                .transition(before: snapshot, event: acknowledgementEvent, committedSnapshot: acknowledged),
                owner: .appManagement
            )
            XCTFail("A receipt write fault must roll back the event, snapshot and outbox together.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        var persistedRead = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let afterFailedReceipt) = persistedRead.outcome,
              let submittedEffect = afterFailedReceipt.effects.first else {
            return XCTFail("Expected the submitted state after receipt rollback.")
        }
        XCTAssertEqual(submittedEffect.status, .submitted)
        XCTAssertNil(submittedEffect.receipt)

        snapshot = try await fixture.persistPayload(
            afterFailedReceipt,
            .effectAcknowledged(receipt, attemptID: snapshot.attemptID),
            using: reopenedJournal,
            owner: .appManagement
        )
        persistedRead = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let afterReceipt) = persistedRead.outcome,
              let acknowledgedEffect = afterReceipt.effects.first else {
            return XCTFail("Expected the per-item acknowledgement to survive reopening.")
        }
        XCTAssertEqual(acknowledgedEffect.status, .acknowledged)
        XCTAssertEqual(acknowledgedEffect.receipt, receipt)
        XCTAssertEqual(acknowledgedEffect.certainty, .confirmed)

        let expectedDigest = try SHA256Digest(bytes: Data(repeating: 0x55, count: 32))
        let observation = Observation(
            id: ObservationID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000086")!),
            operationID: plan.operationID,
            effectID: intent.effectID,
            scope: fixture.scope,
            generations: fixture.generations,
            subjectIDs: intent.subjectIDs,
            observedAt: Date(timeIntervalSince1970: 1_700_000_001),
            evidence: RedactedEvidence(level: .independentlyObserved, expectedDigest: expectedDigest, actualDigest: expectedDigest)
        )
        snapshot = try await fixture.persistPayload(afterReceipt, .effectObserved(observation, attemptID: snapshot.attemptID), using: reopenedJournal, owner: .appManagement)
        persistedRead = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let afterObservation) = persistedRead.outcome else { return XCTFail("Expected persisted observation snapshot.") }
        XCTAssertEqual(afterObservation, snapshot)
        XCTAssertEqual(afterObservation.effects.first?.observation, observation)
        XCTAssertEqual(afterObservation.effects.first?.status, .observed)
    }

    func testDiskFullAndPartialMutationFaultsDoNotPublishAdmissionOrLock() async throws {
        let fixture = try Fixture()
        let diskFaultStore = fixture.makeStore(fault: .diskFullBeforeSave)
        try await fixture.open(diskFaultStore)
        let diskFaultJournal = OperationJournalStore(store: diskFaultStore, schema: fixture.schema)
        let firstPlan = try fixture.plan(operation: 15, request: 25)
        do {
            _ = try await diskFaultJournal.journal(
                .admit(plan: firstPlan, initialSnapshot: fixture.initial(firstPlan, attempt: 35)),
                owner: .appManagement
            )
            XCTFail("Disk-full injection must fail before admission.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let partialFaultStore = fixture.makeStore(fault: .failAfterFirstMutation)
        try await fixture.open(partialFaultStore)
        let partialFaultJournal = OperationJournalStore(store: partialFaultStore, schema: fixture.schema)
        let secondPlan = try fixture.plan(operation: 16, request: 26)
        do {
            _ = try await partialFaultJournal.journal(
                .admit(plan: secondPlan, initialSnapshot: fixture.initial(secondPlan, attempt: 36)),
                owner: .appManagement
            )
            XCTFail("A failure after the lock-row mutation must roll back the whole admission.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let verifier = fixture.makeStore()
        try await fixture.open(verifier)
        let verifierJournal = OperationJournalStore(store: verifier, schema: fixture.schema)
        for plan in [firstPlan, secondPlan] {
            try await assertReadFailure(
                verifierJournal,
                operationID: plan.operationID,
                scope: fixture.scope,
                generations: fixture.generations,
                owner: .appManagement,
                expectedCode: .invalidInput
            )
        }
        let replacement = try fixture.plan(operation: 17, request: 27)
        let admitted = try await verifierJournal.journal(
            .admit(plan: replacement, initialSnapshot: fixture.initial(replacement, attempt: 37)),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else { return XCTFail("A rolled-back lock must not block later admission.") }
    }

    func testTerminalSnapshotInstalledStateAndOutboxCommitAtomicallyAndDeduplicate() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 18, request: 28)
        let initial = try fixture.initial(plan, attempt: 38)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)

        let event = fixture.event(initial, .transition(to: .cancelled, evidence: .cancelledBeforeStart))
        let terminal = try fixture.reduce(initial, event.payload)
        let committed = try CommittedOperationEvent(before: initial, event: event, committedSnapshot: terminal)
        let installedKey = InstalledApplicationKey(
            deviceID: fixture.deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "org.example.synthetic")
        )
        let installedState = try AppInstalledStateSnapshot(
            operationID: plan.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            key: installedKey,
            presence: .unknown,
            currentRecord: nil,
            lastKnownGoodRecord: nil,
            observedAt: Date(timeIntervalSince1970: 1_700_000_002),
            evidence: RedactedEvidence(level: .claim)
        )
        XCTAssertEqual(try JournalInstalledStateArchive(installedState).reconstruct(), installedState)
        let command = JournalCommand.commitOutcome(event: committed, installedState: installedState)
        let receipt = try await journal.journal(command, owner: .appManagement)
        guard case .outcomeCommitted(let outcome, let installed) = receipt.outcome else {
            return XCTFail("Terminal state must be committed through the atomic outcome path.")
        }
        XCTAssertEqual(outcome, committed)
        XCTAssertEqual(installed, installedState)
        XCTAssertEqual(receipt.revision.value, 2)

        let duplicate = try await journal.journal(command, owner: .appManagement)
        guard case .outcomeCommitted(let repeated, let repeatedInstalled) = duplicate.outcome else {
            return XCTFail("An exact terminal outcome retry must be idempotent.")
        }
        XCTAssertEqual(repeated, committed)
        XCTAssertEqual(repeatedInstalled, installedState)
        XCTAssertEqual(duplicate.revision.value, receipt.revision.value)

        let read = try await journal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)), owner: .appManagement)
        guard case .snapshot(let persisted) = read.outcome else { return XCTFail("Expected terminal snapshot.") }
        XCTAssertEqual(persisted, terminal)
    }

    func testBackupChildRequiresPersistedCapabilityAndRetainsParentLockThroughCancellation() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let parentPlan = try fixture.plan(operation: 19, request: 29, kind: .backup)
        let parentInitial = try fixture.initial(parentPlan, attempt: 39)
        _ = try await journal.journal(.admit(plan: parentPlan, initialSnapshot: parentInitial), owner: .backups)
        let parentQueued = try await fixture.persistTransition(
            parentInitial,
            to: .queued,
            evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                requestID: parentPlan.requestID,
                version: parentPlan.version,
                disposition: .accepted,
                at: fixture.clock.now()
            )),
            using: journal,
            owner: .backups
        )
        let parentRunning = try await fixture.persistTransition(
            parentQueued,
            to: .running,
            evidence: .readiness(OperationReadinessEvidence(
                dependencies: .satisfied,
                conflictLock: .satisfied,
                preconditions: .satisfied,
                currentGenerations: fixture.generations,
                at: fixture.clock.now()
            )),
            using: journal,
            owner: .backups
        )

        let childPlan = try fixture.plan(operation: 40, request: 41, parent: parentPlan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 42)
        let parentIdentity = OperationIdentity(
            operationID: parentPlan.operationID,
            attemptID: parentRunning.attemptID,
            requestID: parentPlan.requestID
        )

        let wrongParent = OperationIdentity(
            operationID: OperationID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000071")!),
            attemptID: parentRunning.attemptID
        )
        do {
            _ = try await journal.journal(
                .authorizeBackupChild(parent: wrongParent, childPlan: childPlan, childAttemptID: childInitial.attemptID),
                owner: .backups
            )
            XCTFail("The parent identity must match the child's frozen parent relationship.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        do {
            _ = try await journal.journal(
                .authorizeBackupChild(parent: parentIdentity, childPlan: childPlan, childAttemptID: childInitial.attemptID),
                owner: .appManagement
            )
            XCTFail("Only the Backups owner may request a child capability.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let mismatchedScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000072")!),
            deviceID: fixture.deviceID,
            appID: fixture.scope.appID
        )
        let wrongScopePlan = try fixture.plan(operation: 73, request: 74, parent: parentPlan.operationID, scope: mismatchedScope)
        do {
            _ = try await journal.journal(
                .authorizeBackupChild(parent: parentIdentity, childPlan: wrongScopePlan, childAttemptID: try fixture.initial(wrongScopePlan, attempt: 75).attemptID),
                owner: .backups
            )
            XCTFail("A child capability cannot cross an owner scope.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let mismatchedGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2), device: fixture.generations.device)
        let wrongGenerationPlan = try fixture.plan(
            operation: 76,
            request: 77,
            parent: parentPlan.operationID,
            generations: mismatchedGenerations
        )
        do {
            _ = try await journal.journal(
                .authorizeBackupChild(parent: parentIdentity, childPlan: wrongGenerationPlan, childAttemptID: try fixture.initial(wrongGenerationPlan, attempt: 78).attemptID),
                owner: .backups
            )
            XCTFail("A child capability cannot cross a frozen generation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        do {
            _ = try await journal.journal(.admit(plan: childPlan, initialSnapshot: childInitial), owner: .appManagement)
            XCTFail("A parent ID alone must not authorize lock inheritance.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
            XCTAssertNil(failure.operationID)
            XCTAssertNil(failure.scope)
        }

        let issue = try await journal.journal(
            .authorizeBackupChild(parent: parentIdentity, childPlan: childPlan, childAttemptID: childInitial.attemptID),
            owner: .backups
        )
        guard case .backupChildCapabilityIssued(let capability) = issue.outcome else {
            return XCTFail("M17 must return an opaque capability only after persisting its parent/child binding.")
        }
        XCTAssertEqual(capability.description, "ParentLockCapability(<redacted>)")
        XCTAssertEqual(capability.debugDescription, capability.description)

        let restartedProcessStore = fixture.makeStore(processIncarnation: UUID(uuidString: "00000000-0000-4000-8000-000000000070")!)
        try await fixture.open(restartedProcessStore)
        do {
            _ = try await OperationJournalStore(store: restartedProcessStore, schema: fixture.schema).journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
                owner: .appManagement
            )
            XCTFail("An unconsumed capability must not survive a process-incarnation change.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let wrongChildPlan = try fixture.plan(operation: 49, request: 50, parent: parentPlan.operationID)
        do {
            _ = try await journal.journal(
                .admitBackupChild(plan: wrongChildPlan, initialSnapshot: fixture.initial(wrongChildPlan, attempt: 51), capability: capability),
                owner: .appManagement
            )
            XCTFail("A capability bound to another child plan must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let forged = try ParentLockCapability(proof: Data(repeating: 0xA6, count: 32))
        do {
            _ = try await journal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: forged),
                owner: .appManagement
            )
            XCTFail("A caller-created proof must not match M17's persisted proof digest.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let wrongAttempt = try fixture.initial(childPlan, attempt: 52)
        do {
            _ = try await journal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: wrongAttempt, capability: capability),
                owner: .appManagement
            )
            XCTFail("A capability must be bound to the authorized child attempt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let childReceipt = try await journal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
            owner: .appManagement
        )
        guard case .admitted = childReceipt.outcome else { return XCTFail("An exact, current capability must admit the child under the existing lock.") }
        let duplicateChild = try await journal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
            owner: .appManagement
        )
        guard case .duplicate = duplicateChild.outcome else { return XCTFail("An exact idempotent retry must return the existing child without a second lock acquisition.") }

        let pendingPlan = try fixture.plan(operation: 53, request: 54, parent: parentPlan.operationID)
        let pendingInitial = try fixture.initial(pendingPlan, attempt: 55)
        let pendingIssue = try await journal.journal(
            .authorizeBackupChild(parent: parentIdentity, childPlan: pendingPlan, childAttemptID: pendingInitial.attemptID),
            owner: .backups
        )
        guard case .backupChildCapabilityIssued(let pendingCapability) = pendingIssue.outcome else {
            return XCTFail("An additional exact child may receive a separate capability while the parent remains running.")
        }

        let unrelatedPlan = try fixture.plan(operation: 43, request: 44)
        do {
            _ = try await journal.journal(
                .admit(plan: unrelatedPlan, initialSnapshot: fixture.initial(unrelatedPlan, attempt: 45)),
                owner: .appManagement
            )
            XCTFail("A second operation for the same installed application must not bypass the parent lock.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let parentCancelEvent = fixture.event(parentRunning, .transition(to: .cancelling, evidence: .cancellationRequested))
        let parentCancelling = try fixture.reduce(parentRunning, parentCancelEvent.payload)
        try await fixture.persistEvent(parentRunning, parentCancelling, event: parentCancelEvent, using: journal, owner: .backups)
        let parentFinishEvent = fixture.event(parentCancelling, .transition(to: .cancelled, evidence: .callsDrained))
        let parentCancelled = try fixture.reduce(parentCancelling, parentFinishEvent.payload)
        let parentOutcome = try CommittedOperationEvent(before: parentCancelling, event: parentFinishEvent, committedSnapshot: parentCancelled)
        _ = try await journal.journal(.commitOutcome(event: parentOutcome, installedState: nil), owner: .backups)

        do {
            _ = try await journal.journal(
                .admitBackupChild(plan: pendingPlan, initialSnapshot: pendingInitial, capability: pendingCapability),
                owner: .appManagement
            )
            XCTFail("Parent cancellation must revoke unconsumed child capabilities.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let childFinish = fixture.event(childInitial, .transition(to: .cancelled, evidence: .cancelledBeforeStart))
        let childCancelled = try fixture.reduce(childInitial, childFinish.payload)
        let childOutcome = try CommittedOperationEvent(before: childInitial, event: childFinish, committedSnapshot: childCancelled)
        _ = try await journal.journal(.commitOutcome(event: childOutcome, installedState: nil), owner: .appManagement)

        let afterRelease = try fixture.plan(operation: 46, request: 47)
        let released = try await journal.journal(
            .admit(plan: afterRelease, initialSnapshot: fixture.initial(afterRelease, attempt: 48)),
            owner: .appManagement
        )
        guard case .admitted = released.outcome else { return XCTFail("The parent lock must retire after its final child completes.") }
    }

    func testRepeatedCapabilityAuthorizationPreservesOriginalAcrossStoreReconstruction() async throws {
        let fixture = try Fixture()
        let incarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000401")!
        let firstStore = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: firstJournal,
            operation: 402,
            request: 403,
            attempt: 404
        )
        let childPlan = try fixture.plan(operation: 405, request: 406, parent: parent.plan.operationID)
        let childAttempt = try fixture.initial(childPlan, attempt: 407).attemptID
        let command = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: childPlan,
            childAttemptID: childAttempt
        )

        let issued = try await firstJournal.journal(command, owner: .backups)
        guard case .backupChildCapabilityIssued(let originalCapability) = issued.outcome else {
            return XCTFail("The first exact authorization must issue one capability.")
        }
        let repeated = try await firstJournal.journal(command, owner: .backups)
        guard case .backupChildAuthorizationPending = repeated.outcome else {
            return XCTFail("A repeated authorization must preserve the original pending capability.")
        }
        XCTAssertEqual(repeated.revision, issued.revision)

        let reconstructedStore = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(reconstructedStore)
        let reconstructedJournal = OperationJournalStore(store: reconstructedStore, schema: fixture.schema)
        let reconstructedRepeat = try await reconstructedJournal.journal(command, owner: .backups)
        guard case .backupChildAuthorizationPending = reconstructedRepeat.outcome else {
            return XCTFail("Reopening the store in the same process must not replace a live capability.")
        }
        XCTAssertEqual(reconstructedRepeat.revision, issued.revision)

        let childInitial = try fixture.initial(childPlan, attempt: 407)
        let admitted = try await reconstructedJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: originalCapability),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else {
            return XCTFail("The first capability must remain valid after repeated authorization and store reconstruction.")
        }
        let duplicate = try await firstJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: originalCapability),
            owner: .appManagement
        )
        guard case .duplicate = duplicate.outcome else {
            return XCTFail("An exact consumed admission retry must remain idempotent.")
        }
        let otherAttempt = try fixture.initial(childPlan, attempt: 455)
        do {
            _ = try await firstJournal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: otherAttempt, capability: originalCapability),
                owner: .appManagement
            )
            XCTFail("A consumed capability cannot authorize a different child attempt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        do {
            _ = try await firstJournal.journal(command, owner: .backups)
            XCTFail("A consumed child capability cannot be reissued for the same binding.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
    }

    func testConcurrentCapabilityAuthorizationIssuesOnlyOneCapability() async throws {
        let fixture = try Fixture()
        let incarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000408")!
        let firstStore = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: firstJournal,
            operation: 409,
            request: 410,
            attempt: 411
        )
        let childPlan = try fixture.plan(operation: 412, request: 413, parent: parent.plan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 414)
        let command = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: childPlan,
            childAttemptID: childInitial.attemptID
        )
        let secondStore = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(secondStore)
        let secondJournal = OperationJournalStore(store: secondStore, schema: fixture.schema)
        let barrier = TwoPartyBarrier()

        let left = Task {
            await barrier.wait()
            return try await firstJournal.journal(command, owner: .backups)
        }
        let right = Task {
            await barrier.wait()
            return try await secondJournal.journal(command, owner: .backups)
        }
        let receipts = try await [left.value, right.value]
        let issued = receipts.filter { if case .backupChildCapabilityIssued = $0.outcome { true } else { false } }
        let pending = receipts.filter { if case .backupChildAuthorizationPending = $0.outcome { true } else { false } }
        XCTAssertEqual(issued.count, 1)
        XCTAssertEqual(pending.count, 1)
        guard case .backupChildCapabilityIssued(let capability) = issued.first?.outcome else {
            return XCTFail("Exactly one competing authorization must receive the persisted capability.")
        }

        let admitted = try await secondJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else {
            return XCTFail("The single capability from concurrent issuance must remain usable.")
        }
    }

    func testFailedRepeatedIssuanceAndPartialIssuancePreserveCapabilityState() async throws {
        let fixture = try Fixture()
        let incarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000415")!
        let store = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: journal,
            operation: 416,
            request: 417,
            attempt: 418
        )
        let firstPlan = try fixture.plan(operation: 419, request: 420, parent: parent.plan.operationID)
        let firstInitial = try fixture.initial(firstPlan, attempt: 421)
        let firstCommand = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: firstPlan,
            childAttemptID: firstInitial.attemptID
        )
        let firstIssue = try await journal.journal(firstCommand, owner: .backups)
        guard case .backupChildCapabilityIssued(let firstCapability) = firstIssue.outcome else {
            return XCTFail("The first child binding must receive a capability.")
        }

        let diskFullStore = fixture.makeStore(fault: .diskFullBeforeSave, processIncarnation: incarnation)
        try await fixture.open(diskFullStore)
        do {
            _ = try await OperationJournalStore(store: diskFullStore, schema: fixture.schema)
                .journal(firstCommand, owner: .backups)
            XCTFail("A disk-full repeated request must report a typed pre-save failure.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let partialPlan = try fixture.plan(operation: 422, request: 423, parent: parent.plan.operationID)
        let partialInitial = try fixture.initial(partialPlan, attempt: 424)
        let partialCommand = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: partialPlan,
            childAttemptID: partialInitial.attemptID
        )
        let partialStore = fixture.makeStore(fault: .failAfterFirstMutation, processIncarnation: incarnation)
        try await fixture.open(partialStore)
        do {
            _ = try await OperationJournalStore(store: partialStore, schema: fixture.schema)
                .journal(partialCommand, owner: .backups)
            XCTFail("A partial capability write must roll back atomically.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let recoveredPartialIssue = try await journal.journal(partialCommand, owner: .backups)
        guard case .backupChildCapabilityIssued = recoveredPartialIssue.outcome else {
            return XCTFail("A rolled-back issuance must leave the binding available for one clean issue.")
        }

        let admitted = try await journal.journal(
            .admitBackupChild(plan: firstPlan, initialSnapshot: firstInitial, capability: firstCapability),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else {
            return XCTFail("Failed competing issuance must not invalidate the already delivered capability.")
        }
    }

    func testFailedChildAdmissionRollsBackCapabilityConsumptionForRetry() async throws {
        let fixture = try Fixture()
        let incarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000448")!
        let store = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: journal,
            operation: 449,
            request: 450,
            attempt: 451
        )
        let childPlan = try fixture.plan(operation: 452, request: 453, parent: parent.plan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 454)
        let issue = try await journal.journal(
            .authorizeBackupChild(parent: parent.identity, childPlan: childPlan, childAttemptID: childInitial.attemptID),
            owner: .backups
        )
        guard case .backupChildCapabilityIssued(let capability) = issue.outcome else {
            return XCTFail("The child must be authorized before admission.")
        }

        let failingStore = fixture.makeStore(fault: .failAfterFirstMutation, processIncarnation: incarnation)
        try await fixture.open(failingStore)
        let failingJournal = OperationJournalStore(store: failingStore, schema: fixture.schema)
        do {
            _ = try await failingJournal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
                owner: .appManagement
            )
            XCTFail("Failure after capability consumption must roll back the entire child admission.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let retryStore = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(retryStore)
        let retryJournal = OperationJournalStore(store: retryStore, schema: fixture.schema)
        let retried = try await retryJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
            owner: .appManagement
        )
        guard case .admitted = retried.outcome else {
            return XCTFail("A failed transaction must leave the same capability usable for an exact retry.")
        }
    }

    func testRestartRejectsOldCapabilityAndAllowsBoundReauthorization() async throws {
        let fixture = try Fixture()
        let firstIncarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000425")!
        let firstStore = fixture.makeStore(processIncarnation: firstIncarnation)
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: firstJournal,
            operation: 426,
            request: 427,
            attempt: 428
        )
        let childPlan = try fixture.plan(operation: 429, request: 430, parent: parent.plan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 431)
        let authorize = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: childPlan,
            childAttemptID: childInitial.attemptID
        )
        let firstIssue = try await firstJournal.journal(authorize, owner: .backups)
        guard case .backupChildCapabilityIssued(let staleCapability) = firstIssue.outcome else {
            return XCTFail("The original process must issue a capability.")
        }

        let restartedIncarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000432")!
        let restartedStore = fixture.makeStore(processIncarnation: restartedIncarnation)
        try await fixture.open(restartedStore)
        let restartedJournal = OperationJournalStore(store: restartedStore, schema: fixture.schema)
        do {
            _ = try await restartedJournal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: staleCapability),
                owner: .appManagement
            )
            XCTFail("A capability from a prior process incarnation must fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let reauthorized = try await restartedJournal.journal(authorize, owner: .backups)
        guard case .backupChildCapabilityIssued(let currentCapability) = reauthorized.outcome else {
            return XCTFail("An exact parent-owned request must safely replace only the stale prior-incarnation digest.")
        }
        do {
            _ = try await restartedJournal.journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: staleCapability),
                owner: .appManagement
            )
            XCTFail("Reauthorization must not reactivate the old bearer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let reconstructedStore = fixture.makeStore(processIncarnation: restartedIncarnation)
        try await fixture.open(reconstructedStore)
        let reconstructedJournal = OperationJournalStore(store: reconstructedStore, schema: fixture.schema)
        let admitted = try await reconstructedJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: currentCapability),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else {
            return XCTFail("A reauthorized capability must recover the same parent lock after restart.")
        }
        let duplicate = try await restartedJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: currentCapability),
            owner: .appManagement
        )
        guard case .duplicate = duplicate.outcome else {
            return XCTFail("Committed child admission must remain recoverable as an exact duplicate after restart.")
        }
    }

    func testUnknownCapabilityCommitIsRecoverableByRestartReauthorization() async throws {
        let fixture = try Fixture()
        let firstIncarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000433")!
        let firstStore = fixture.makeStore(processIncarnation: firstIncarnation)
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: firstJournal,
            operation: 434,
            request: 435,
            attempt: 436
        )
        let childPlan = try fixture.plan(operation: 437, request: 438, parent: parent.plan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 439)
        let command = JournalCommand.authorizeBackupChild(
            parent: parent.identity,
            childPlan: childPlan,
            childAttemptID: childInitial.attemptID
        )
        let uncertainStore = fixture.makeStore(fault: .unknownAfterSave, processIncarnation: firstIncarnation)
        try await fixture.open(uncertainStore)
        let uncertain = try await OperationJournalStore(store: uncertainStore, schema: fixture.schema)
            .journal(command, owner: .backups)
        guard case .unknown(let failure) = uncertain.outcome else {
            return XCTFail("A committed capability whose response is lost must remain explicitly unknown.")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        let sameProcessRetry = try await firstJournal.journal(command, owner: .backups)
        guard case .backupChildAuthorizationPending = sameProcessRetry.outcome else {
            return XCTFail("The same incarnation must not mint a second bearer for an uncertain pending issuance.")
        }

        let restartedIncarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000440")!
        let restartedStore = fixture.makeStore(processIncarnation: restartedIncarnation)
        try await fixture.open(restartedStore)
        let restartedJournal = OperationJournalStore(store: restartedStore, schema: fixture.schema)
        let recovered = try await restartedJournal.journal(command, owner: .backups)
        guard case .backupChildCapabilityIssued(let recoveredCapability) = recovered.outcome else {
            return XCTFail("A new process must recover from a committed but undelivered capability by replacing the stale digest.")
        }
        let admitted = try await restartedJournal.journal(
            .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: recoveredCapability),
            owner: .appManagement
        )
        guard case .admitted = admitted.outcome else {
            return XCTFail("The recovered authorization must admit its exact child.")
        }
    }

    func testExpiredCapabilityFailsClosedAndWriterRoleMarkerMustBeBooleanTrue() async throws {
        XCTAssertTrue(PrivateStore.writerRoleIsAuthorized(in: ["ByStorePrivateStoreWriter": true]))
        XCTAssertFalse(PrivateStore.writerRoleIsAuthorized(in: nil))
        XCTAssertFalse(PrivateStore.writerRoleIsAuthorized(in: ["ByStorePrivateStoreWriter": false]))
        XCTAssertFalse(PrivateStore.writerRoleIsAuthorized(in: ["ByStorePrivateStoreWriter": "true"]))
        XCTAssertFalse(PrivateStore.writerRoleIsAuthorized(in: ["ByStorePrivateStoreWriter": NSNumber(value: 1)]))

        let fixture = try Fixture()
        let incarnation = UUID(uuidString: "00000000-0000-4000-8000-000000000441")!
        let store = fixture.makeStore(processIncarnation: incarnation)
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let parent = try await makeRunningBackupParent(
            fixture: fixture,
            journal: journal,
            operation: 442,
            request: 443,
            attempt: 444
        )
        let childPlan = try fixture.plan(operation: 445, request: 446, parent: parent.plan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 447)
        let issue = try await journal.journal(
            .authorizeBackupChild(parent: parent.identity, childPlan: childPlan, childAttemptID: childInitial.attemptID),
            owner: .backups
        )
        guard case .backupChildCapabilityIssued(let capability) = issue.outcome else {
            return XCTFail("The unexpired child binding must issue a capability.")
        }

        let expiredClock = JournalClock(
            instant: MonotonicInstant(uptimeNanoseconds: fixture.clock.deadline),
            deadline: fixture.clock.deadline
        )
        let expiredStore = fixture.makeStore(
            clock: expiredClock,
            processIncarnation: incarnation
        )
        try await fixture.open(expiredStore)
        do {
            _ = try await OperationJournalStore(store: expiredStore, schema: fixture.schema).journal(
                .admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability),
                owner: .appManagement
            )
            XCTFail("An expired capability cannot authorize child admission.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
    }

    func testConcurrentBackupChildAdmissionsConsumeOneCapabilityExactlyOnce() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        try await fixture.open(firstStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let parentPlan = try fixture.plan(operation: 90, request: 91, kind: .backup)
        let parentInitial = try fixture.initial(parentPlan, attempt: 92)
        _ = try await firstJournal.journal(.admit(plan: parentPlan, initialSnapshot: parentInitial), owner: .backups)
        let queued = try await fixture.persistTransition(parentInitial, to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: parentPlan.requestID,
            version: parentPlan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        )), using: firstJournal, owner: .backups)
        let running = try await fixture.persistTransition(queued, to: .running, evidence: .readiness(OperationReadinessEvidence(
            dependencies: .satisfied,
            conflictLock: .satisfied,
            preconditions: .satisfied,
            currentGenerations: fixture.generations,
            at: fixture.clock.now()
        )), using: firstJournal, owner: .backups)
        let childPlan = try fixture.plan(operation: 93, request: 94, parent: parentPlan.operationID)
        let childInitial = try fixture.initial(childPlan, attempt: 95)
        let issued = try await firstJournal.journal(.authorizeBackupChild(
            parent: OperationIdentity(operationID: parentPlan.operationID, attemptID: running.attemptID, requestID: parentPlan.requestID),
            childPlan: childPlan,
            childAttemptID: childInitial.attemptID
        ), owner: .backups)
        guard case .backupChildCapabilityIssued(let capability) = issued.outcome else {
            return XCTFail("The child capability must be durably issued before admission.")
        }

        let secondStore = fixture.makeStore()
        try await fixture.open(secondStore)
        let secondJournal = OperationJournalStore(store: secondStore, schema: fixture.schema)
        let command = JournalCommand.admitBackupChild(plan: childPlan, initialSnapshot: childInitial, capability: capability)
        let left = Task { try await firstJournal.journal(command, owner: .appManagement) }
        let right = Task { try await secondJournal.journal(command, owner: .appManagement) }
        let receipts = try await [left.value, right.value]
        XCTAssertEqual(receipts.filter { if case .admitted = $0.outcome { true } else { false } }.count, 1)
        XCTAssertEqual(receipts.filter { if case .duplicate = $0.outcome { true } else { false } }.count, 1)
    }

    func testExpiredAndWrongOwnerCommandsDoNotPersist() async throws {
        let expiredFixture = try Fixture(deadline: 100)
        let expiredStore = expiredFixture.makeStore()
        try await expiredFixture.open(expiredStore)
        let expiredJournal = OperationJournalStore(store: expiredStore, schema: expiredFixture.schema)
        let expiredPlan = try expiredFixture.plan(operation: 49, request: 50)
        do {
            _ = try await expiredJournal.journal(
                .admit(plan: expiredPlan, initialSnapshot: expiredFixture.initial(expiredPlan, attempt: 51)),
                owner: .appManagement
            )
            XCTFail("An expired frozen plan cannot be admitted.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }

        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 52, request: 53)
        do {
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: fixture.initial(plan, attempt: 54)),
                owner: .backups
            )
            XCTFail("A non-owning module cannot create the operation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await assertReadFailure(
            journal,
            operationID: plan.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            owner: .appManagement,
            expectedCode: .invalidInput
        )
    }

    func testJournalReadsRequireOwnerScopeAndGenerationWithoutEnumeratingOperations() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 56, request: 57)
        let initial = try fixture.initial(plan, attempt: 58)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)

        let authorized = try await journal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)),
            owner: .appManagement
        )
        guard case .snapshot(let originalSnapshot) = authorized.outcome else {
            return XCTFail("An owner with the exact frozen scope and generations can read its operation.")
        }
        let originalRevision = authorized.revision

        try await assertReadFailure(
            journal,
            operationID: plan.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            owner: .backups,
            expectedCode: .userRejected
        )
        let wrongScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000059")!),
            deviceID: fixture.deviceID,
            appID: fixture.scope.appID
        )
        try await assertReadFailure(
            journal,
            operationID: plan.operationID,
            scope: wrongScope,
            generations: fixture.generations,
            owner: .appManagement,
            expectedCode: .staleGeneration
        )
        let wrongGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 2),
            device: fixture.generations.device
        )
        try await assertReadFailure(
            journal,
            operationID: plan.operationID,
            scope: fixture.scope,
            generations: wrongGenerations,
            owner: .appManagement,
            expectedCode: .staleGeneration
        )
        try await assertReadFailure(
            journal,
            operationID: OperationID(rawValue: UUID(uuidString: "00000000-0000-4000-8000-000000000060")!),
            scope: fixture.scope,
            generations: fixture.generations,
            owner: .appManagement,
            expectedCode: .invalidInput
        )

        let stillAuthorized = try await journal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: EventSequence(rawValue: 0)),
            owner: .appManagement
        )
        guard case .snapshot(let currentSnapshot) = stillAuthorized.outcome else {
            return XCTFail("Rejected reads must not mutate or hide the last-good committed snapshot.")
        }
        XCTAssertEqual(currentSnapshot, originalSnapshot)
        XCTAssertEqual(stillAuthorized.revision, originalRevision)
    }

    func testConcurrentExactAdmissionAcrossAdaptersConvergesOnOneOperation() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        let secondStore = fixture.makeStore()
        try await fixture.open(firstStore)
        try await fixture.open(secondStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let secondJournal = OperationJournalStore(store: secondStore, schema: fixture.schema)
        let plan = try fixture.plan(operation: 60, request: 61)
        let initial = try fixture.initial(plan, attempt: 62)
        let command = JournalCommand.admit(plan: plan, initialSnapshot: initial)

        let first = Task { try await firstJournal.journal(command, owner: .appManagement) }
        let second = Task { try await secondJournal.journal(command, owner: .appManagement) }
        let receipts = try await [first.value, second.value]

        XCTAssertEqual(receipts.filter { if case .admitted = $0.outcome { true } else { false } }.count, 1)
        XCTAssertEqual(receipts.filter { if case .duplicate = $0.outcome { true } else { false } }.count, 1)
        XCTAssertEqual(receipts[0].operationID, plan.operationID)
        XCTAssertEqual(receipts[1].operationID, plan.operationID)
        XCTAssertEqual(receipts[0].revision.value, receipts[1].revision.value)
    }

    func testConcurrentIncompatibleAdmissionCannotStealRequestOrConflictLock() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        let secondStore = fixture.makeStore()
        try await fixture.open(firstStore)
        try await fixture.open(secondStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let secondJournal = OperationJournalStore(store: secondStore, schema: fixture.schema)
        let original = try fixture.plan(operation: 63, request: 64)
        let incompatible = try fixture.plan(operation: 65, request: 64, digestByte: 0xA2)
        let first = Task { try await firstJournal.journal(.admit(plan: original, initialSnapshot: fixture.initial(original, attempt: 66)), owner: .appManagement) }
        let second = Task { try await secondJournal.journal(.admit(plan: incompatible, initialSnapshot: fixture.initial(incompatible, attempt: 67)), owner: .appManagement) }

        var admittedOperationIDs: [OperationID] = []
        var rejectedAsConflict = 0
        for task in [first, second] {
            do {
                let receipt = try await task.value
                if case .admitted = receipt.outcome { admittedOperationIDs.append(receipt.operationID) }
                else if case .duplicate = receipt.outcome { admittedOperationIDs.append(receipt.operationID) }
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .userRejected)
                rejectedAsConflict += 1
            }
        }

        XCTAssertEqual(admittedOperationIDs.count, 1)
        XCTAssertEqual(rejectedAsConflict, 1)
        let winner = try XCTUnwrap(admittedOperationIDs.first)
        XCTAssertTrue(winner == original.operationID || winner == incompatible.operationID)
    }

    func testConcurrentTransitionsFromOneRevisionCommitExactlyOneReducerEvent() async throws {
        let fixture = try Fixture()
        let firstStore = fixture.makeStore()
        let secondStore = fixture.makeStore()
        try await fixture.open(firstStore)
        try await fixture.open(secondStore)
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        let secondJournal = OperationJournalStore(store: secondStore, schema: fixture.schema)
        let plan = try fixture.plan(operation: 74, request: 75)
        let initial = try fixture.initial(plan, attempt: 76)
        _ = try await firstJournal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let queuedEvidence = OperationTransitionEvidence.planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        ))
        let queuedEvent = fixture.event(initial, .transition(to: .queued, evidence: queuedEvidence))
        let queued = try fixture.reduce(initial, queuedEvent.payload)
        let invalidFailure = fixture.failure(for: initial, code: .invalidInput)
        let failedEvidence = OperationTransitionEvidence.invalidPlan(invalidFailure)
        let failedEvent = fixture.event(initial, .transition(to: .failed, evidence: failedEvidence))
        let failed = try fixture.reduce(initial, failedEvent.payload)
        let first = Task {
            try await firstJournal.journal(.transition(before: initial, event: queuedEvent, committedSnapshot: queued), owner: .appManagement)
        }
        let second = Task {
            try await secondJournal.journal(.transition(before: initial, event: failedEvent, committedSnapshot: failed), owner: .appManagement)
        }

        var committed: [CommittedOperationEvent] = []
        var staleRejected = 0
        for task in [first, second] {
            do {
                let receipt = try await task.value
                if case .transitioned(let event) = receipt.outcome { committed.append(event) }
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
                staleRejected += 1
            }
        }
        XCTAssertEqual(committed.count, 1)
        XCTAssertEqual(staleRejected, 1)
        let winningEvent = try XCTUnwrap(committed.first)
        let queuedEnvelope = try CommittedOperationEvent(before: initial, event: queuedEvent, committedSnapshot: queued)
        let expectedSnapshot = winningEvent == queuedEnvelope ? queued : failed
        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let read = try await OperationJournalStore(store: reopened, schema: fixture.schema)
            .journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: initial.revision), owner: .appManagement)
        guard case .snapshot(let value) = read.outcome else { return XCTFail("Expected exactly one committed transition.") }
        XCTAssertEqual(value, expectedSnapshot)
        XCTAssertEqual(read.revision.value, 2)
    }

    func testFailedEffectIntentCommitLeavesNoAuthorizedIntentAfterReopen() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 77, request: 78)
        var snapshot = try fixture.initial(plan, attempt: 79)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .running, evidence: .readiness(OperationReadinessEvidence(
            dependencies: .satisfied,
            conflictLock: .satisfied,
            preconditions: .satisfied,
            currentGenerations: fixture.generations,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        let intent = try fixture.effectIntent(for: snapshot, ordinal: 3)
        let event = fixture.event(snapshot, .effectIntended(intent, at: fixture.clock.now()))
        let intended = try fixture.reduce(snapshot, event.payload)
        let failingStore = fixture.makeStore(fault: .diskFullBeforeSave)
        try await fixture.open(failingStore)
        let failingJournal = OperationJournalStore(store: failingStore, schema: fixture.schema)

        do {
            _ = try await failingJournal.journal(.transition(before: snapshot, event: event, committedSnapshot: intended), owner: .appManagement)
            XCTFail("A failed intent commit must not return a durable intent receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let read = try await OperationJournalStore(store: reopened, schema: fixture.schema)
            .journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: snapshot.revision), owner: .appManagement)
        guard case .snapshot(let persisted) = read.outcome else { return XCTFail("Expected pre-intent snapshot.") }
        XCTAssertEqual(persisted, snapshot)
        XCTAssertTrue(persisted.effects.isEmpty)
    }

    func testTransitionSaveFailureKeepsPreviousCommittedSnapshot() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 68, request: 69)
        let initial = try fixture.initial(plan, attempt: 70)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let evidence = OperationTransitionEvidence.planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        ))
        let event = fixture.event(initial, .transition(to: .queued, evidence: evidence))
        let queued = try fixture.reduce(initial, event.payload)
        let failingStore = fixture.makeStore(fault: .failAfterOutboxWrite)
        try await fixture.open(failingStore)
        let failingJournal = OperationJournalStore(store: failingStore, schema: fixture.schema)

        do {
            _ = try await failingJournal.journal(.transition(before: initial, event: event, committedSnapshot: queued), owner: .appManagement)
            XCTFail("A failed CAS save must not publish the event or snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let read = try await reopenedJournal.journal(.read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: initial.revision), owner: .appManagement)
        guard case .snapshot(let persisted) = read.outcome else { return XCTFail("Expected prior committed snapshot.") }
        XCTAssertEqual(persisted, initial)
        XCTAssertEqual(read.revision.value, 1)

        let retry = try await reopenedJournal.journal(.transition(before: initial, event: event, committedSnapshot: queued), owner: .appManagement)
        guard case .transitioned(let accepted) = retry.outcome else {
            return XCTFail("The exact transition should commit after the injected transactional outbox failure is removed.")
        }
        let outbox = try await reopenedJournal.journal(.publishOutbox(accepted), owner: .appManagement)
        guard case .outboxPublished = outbox.outcome else { return XCTFail("The accepted event must have its atomically committed outbox row.") }
    }

    func testSaveFailureBeforeCommitIsDefinitiveAndDoesNotPublishEventOrOutbox() async throws {
        let fixture = try Fixture()
        let originalStore = fixture.makeStore()
        try await fixture.open(originalStore)
        let originalJournal = OperationJournalStore(store: originalStore, schema: fixture.schema)
        let plan = try fixture.plan(operation: 101, request: 102)
        let initial = try fixture.initial(plan, attempt: 103)
        _ = try await originalJournal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let evidence = OperationTransitionEvidence.planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        ))
        let event = fixture.event(initial, .transition(to: .queued, evidence: evidence))
        let queued = try fixture.reduce(initial, event.payload)
        let committedEvent = try CommittedOperationEvent(before: initial, event: event, committedSnapshot: queued)

        let failingStore = fixture.makeStore(fault: .saveFailedBeforeCommit)
        try await fixture.open(failingStore)
        let failingJournal = OperationJournalStore(store: failingStore, schema: fixture.schema)
        do {
            _ = try await failingJournal.journal(
                .transition(before: initial, event: event, committedSnapshot: queued),
                owner: .appManagement
            )
            XCTFail("A known pre-commit save failure must not return an unknown or committed receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        do {
            _ = try await failingJournal.journal(.publishOutbox(committedEvent), owner: .appManagement)
            XCTFail("No outbox event may be published after the failed transition.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let read = try await reopenedJournal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations, after: initial.revision),
            owner: .appManagement
        )
        guard case .snapshot(let persisted) = read.outcome else {
            return XCTFail("A known pre-save failure leaves the last-good snapshot readable.")
        }
        XCTAssertEqual(persisted, initial)
        XCTAssertEqual(read.revision.value, 1)
    }

    func testRecoveryProposalIsOwnerBoundDurableAndIdempotent() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        try await fixture.open(store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try fixture.plan(operation: 71, request: 72)
        var snapshot = try fixture.initial(plan, attempt: 73)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: plan.requestID,
            version: plan.version,
            disposition: .accepted,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .running, evidence: .readiness(OperationReadinessEvidence(
            dependencies: .satisfied,
            conflictLock: .satisfied,
            preconditions: .satisfied,
            currentGenerations: fixture.generations,
            at: fixture.clock.now()
        )), using: journal, owner: .appManagement)
        let intent = try fixture.effectIntent(for: snapshot, ordinal: 2)
        snapshot = try await fixture.persistPayload(snapshot, .effectIntended(intent, at: fixture.clock.now()), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistPayload(snapshot, .effectSubmitted(
            effectID: intent.effectID,
            attemptID: snapshot.attemptID,
            at: fixture.clock.now()
        ), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistPayload(snapshot, .effectMarkedUnknown(
            effectID: intent.effectID,
            attemptID: snapshot.attemptID
        ), using: journal, owner: .appManagement)
        snapshot = try await fixture.persistTransition(snapshot, to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown), using: journal, owner: .appManagement)
        let recovery = try RecoveryPlan(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000074")!,
            snapshot: snapshot,
            currentScope: fixture.scope,
            currentGenerations: fixture.generations,
            action: .reconcileEffects,
            effectIDs: [intent.effectID],
            expiresAt: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: fixture.clock.deadline)),
            issuedAt: fixture.clock.now()
        )
        let command = JournalCommand.saveRecoveryProposal(recovery)
        let failingStore = fixture.makeStore(fault: .failAfterFirstMutation)
        try await fixture.open(failingStore)
        do {
            _ = try await OperationJournalStore(store: failingStore, schema: fixture.schema).journal(command, owner: .appManagement)
            XCTFail("A failed recovery proposal transaction must not report the proposal as stored.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let reopened = fixture.makeStore()
        try await fixture.open(reopened)
        let reopenedJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let first = try await reopenedJournal.journal(command, owner: .appManagement)
        guard case .recoveryStored(let stored) = first.outcome else { return XCTFail("The current recovery proposal should be recorded.") }
        XCTAssertEqual(stored, recovery)

        let duplicate = try await reopenedJournal.journal(command, owner: .appManagement)
        guard case .recoveryStored(let repeated) = duplicate.outcome else { return XCTFail("Exact recovery retry should be idempotent.") }
        XCTAssertEqual(repeated, recovery)
        XCTAssertEqual(duplicate.revision.value, first.revision.value)
    }

    func testUnauthorizedProcessRoleCannotCreateOrOpenThePrivateStore() async throws {
        let fixture = try Fixture()
        let deniedStore = fixture.makeStore(writerAuthorized: false)
        let readiness = try await deniedStore.open(fixture.schema)
        guard case .unavailable(let failure) = readiness else {
            return XCTFail("A process outside the main-app writer boundary must not open the store.")
        }
        XCTAssertEqual(failure.code, .userRejected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.path))
    }

    private func makeRunningBackupParent(
        fixture: Fixture,
        journal: OperationJournalStore,
        operation: Int,
        request: Int,
        attempt: Int
    ) async throws -> (plan: OperationPlan, snapshot: OperationSnapshot, identity: OperationIdentity) {
        let plan = try fixture.plan(operation: operation, request: request, kind: .backup)
        let initial = try fixture.initial(plan, attempt: attempt)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .backups)
        let queued = try await fixture.persistTransition(
            initial,
            to: .queued,
            evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                requestID: plan.requestID,
                version: plan.version,
                disposition: .accepted,
                at: fixture.clock.now()
            )),
            using: journal,
            owner: .backups
        )
        let running = try await fixture.persistTransition(
            queued,
            to: .running,
            evidence: .readiness(OperationReadinessEvidence(
                dependencies: .satisfied,
                conflictLock: .satisfied,
                preconditions: .satisfied,
                currentGenerations: fixture.generations,
                at: fixture.clock.now()
            )),
            using: journal,
            owner: .backups
        )
        return (
            plan,
            running,
            OperationIdentity(operationID: plan.operationID, attemptID: running.attemptID, requestID: plan.requestID)
        )
    }

    private func assertReadFailure(
        _ journal: OperationJournalStore,
        operationID: OperationID,
        scope: Scope,
        generations: ContextGenerations,
        owner: OperationOwner,
        expectedCode: FailureCode
    ) async throws {
        do {
            _ = try await journal.journal(
                .read(operationID, scope: scope, generations: generations, after: EventSequence(rawValue: 0)),
                owner: owner
            )
            XCTFail("An unauthorized or unknown read must fail without returning a snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expectedCode)
            XCTAssertNil(failure.operationID)
            XCTAssertNil(failure.attemptID)
            XCTAssertNil(failure.scope)
        }
    }
}

private struct Fixture {
    let root: URL
    let installationID: InstallationID
    let accountID: AccountID
    let deviceID: DeviceID
    let scope: Scope
    let generations: ContextGenerations
    let schema: StoreSchema
    let clock: JournalClock

    init(deadline: UInt64 = 10_000) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPST0004-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: Self.uuid(1))
        accountID = AccountID(rawValue: Self.uuid(2))
        deviceID = DeviceID(rawValue: Self.uuid(3))
        generations = ContextGenerations(account: AccountGeneration(rawValue: 1), device: DeviceGeneration(rawValue: 1))
        let key = InstalledApplicationKey(deviceID: deviceID, effectiveBundleID: EffectiveBundleID(rawValue: "org.example.synthetic"))
        scope = try Scope(installationID: installationID, accountID: accountID, deviceID: deviceID, appID: .installed(key))
        schema = try StoreSchema(id: StoreSchemaID(rawValue: Self.uuid(4)), version: 1, minimumReadableVersion: 1)
        clock = JournalClock(instant: MonotonicInstant(uptimeNanoseconds: 100), deadline: deadline)
    }

    func makeStore(
        fault: PrivateStoreFault = .none,
        writerAuthorized: Bool = true,
        clock: JournalClock? = nil,
        processIncarnation: UUID = PrivateStore.currentJournalProcessIncarnation
    ) -> PrivateStore {
        PrivateStore(
            rootURL: root,
            installationID: installationID,
            clock: clock ?? self.clock,
            fault: fault,
            writerAuthorized: writerAuthorized,
            journalProcessIncarnation: processIncarnation
        )
    }

    func open(_ store: PrivateStore) async throws {
        let readiness = try await store.open(schema)
        guard case .ready = readiness else { throw JournalTestError.storeNotReady }
    }

    func plan(
        operation: Int,
        request: Int,
        parent: OperationID? = nil,
        kind: OperationKind = .install,
        digestByte: UInt8 = 0x31,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil
    ) throws -> OperationPlan {
        let operationID = OperationID(rawValue: Self.uuid(operation))
        let selectedScope = scope ?? self.scope
        let selectedGenerations = generations ?? self.generations
        let context = try FrozenContext(
            operationID: operationID,
            scope: selectedScope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: selectedGenerations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 10_000)),
            interactionPolicy: .foreground
        )
        let version = OperationPlanVersion(
            revision: 1,
            digest: try SHA256Digest(bytes: Data(repeating: digestByte, count: 32))
        )
        return try OperationPlan(
            kind: kind,
            context: context,
            requestID: RequestID(rawValue: Self.uuid(request)),
            parentOperationID: parent,
            version: version,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: clock.deadline))
        )
    }

    func initial(_ plan: OperationPlan, attempt: Int) throws -> OperationSnapshot {
        try OperationSnapshot(plan: plan, attemptID: AttemptID(rawValue: Self.uuid(attempt)))
    }

    func event(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID, expectedRevision: snapshot.revision, payload: payload)
    }

    func reduce(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) throws -> OperationSnapshot {
        try OperationReducer().reduce(snapshot, event(snapshot, payload))
    }

    func failure(for snapshot: OperationSnapshot, code: FailureCode) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .application,
                code: code,
                phase: .committing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            scope: snapshot.scope
        )
    }

    func effectIntent(for snapshot: OperationSnapshot, ordinal: Int) throws -> OperationEffectIntent {
        OperationEffectIntent(
            operationID: snapshot.operationID,
            effectID: EffectID(rawValue: Self.uuid(100 + ordinal)),
            attemptID: snapshot.attemptID,
            planVersion: snapshot.plan.version,
            kind: .deviceInstall,
            scope: snapshot.scope,
            generations: snapshot.generations,
            subjectIDs: [.device(deviceID)],
            desiredDigest: try SHA256Digest(bytes: Data(repeating: 0x55, count: 32)),
            deadline: snapshot.plan.deadline,
            requiresObservation: true
        )
    }

    func persistTransition(
        _ before: OperationSnapshot,
        to state: OperationState,
        evidence: OperationTransitionEvidence,
        using journal: OperationJournalStore,
        owner: OperationOwner
    ) async throws -> OperationSnapshot {
        let event = self.event(before, .transition(to: state, evidence: evidence))
        let after = try reduce(before, event.payload)
        try await persistEvent(before, after, event: event, using: journal, owner: owner)
        return after
    }

    func persistPayload(
        _ before: OperationSnapshot,
        _ payload: OperationEventPayload,
        using journal: OperationJournalStore,
        owner: OperationOwner
    ) async throws -> OperationSnapshot {
        let event = self.event(before, payload)
        let after = try reduce(before, payload)
        try await persistEvent(before, after, event: event, using: journal, owner: owner)
        return after
    }

    func persistEvent(
        _ before: OperationSnapshot,
        _ after: OperationSnapshot,
        event: OperationEvent,
        using journal: OperationJournalStore,
        owner: OperationOwner
    ) async throws {
        let receipt = try await journal.journal(
            .transition(before: before, event: event, committedSnapshot: after),
            owner: owner
        )
        guard case .transitioned = receipt.outcome else { throw JournalTestError.unexpectedReceipt }
    }

    private static func uuid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012X", value))!
    }
}

private struct JournalClock: MonotonicClock, Sendable {
    let instant: MonotonicInstant
    let deadline: UInt64
    func now() -> MonotonicInstant { instant }
}

private actor TwoPartyBarrier {
    private var arrived = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrived += 1
        if arrived == 2 {
            let pending = waiters
            waiters.removeAll(keepingCapacity: false)
            pending.forEach { $0.resume() }
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private enum JournalTestError: Error {
    case storeNotReady
    case unexpectedReceipt
}
