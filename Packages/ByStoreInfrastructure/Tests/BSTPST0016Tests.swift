import Foundation
import CryptoKit
import SQLite3
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPST0016Tests: XCTestCase {
    func testClassificationReceiptReconcilesOnlyTheOriginalExpectedRevision() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(18)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let originalRequest = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID),
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(918)
        )
        let originalReceipt = try await recovery.classifyHistoricalRecord(originalRequest)
        XCTAssertFalse(originalReceipt.alreadyCommitted)
        let unchangedRetry = try await recovery.classifyHistoricalRecord(originalRequest)
        XCTAssertTrue(unchangedRetry.alreadyCommitted)

        let changedScope = try Scope(
            installationID: fixture.installationID, accountID: AccountID(fixture.uuid(919))
        )
        let changedScopeRevision = try StoreRevision(
            schemaID: originalRequest.expectedStoreRevision.schemaID,
            schemaVersion: originalRequest.expectedStoreRevision.schemaVersion,
            scope: changedScope, generations: fixture.generations,
            value: originalRequest.expectedStoreRevision.value
        )
        let changedScopeRequest = try HistoricalClassificationRequest(
            subject: originalRequest.subject, expectedStoreRevision: changedScopeRevision,
            attemptID: originalRequest.attemptID
        )
        do {
            _ = try await recovery.classifyHistoricalRecord(changedScopeRequest)
            XCTFail("A request scoped outside the private installation revision must not inherit its receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let (unrelatedPlan, unrelatedSnapshot) = try fixture.operation(19)
        _ = try await journal.journal(
            .admit(plan: unrelatedPlan, initialSnapshot: unrelatedSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let revisionAfterUnrelatedWrite = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertNotEqual(revisionAfterUnrelatedWrite, originalRequest.expectedStoreRevision)
        let conflictingRequest = try HistoricalClassificationRequest(
            subject: originalRequest.subject,
            expectedStoreRevision: revisionAfterUnrelatedWrite,
            attemptID: originalRequest.attemptID
        )
        let beforeRejectedRetry = try await store.recoveryStoreRevision(schema: fixture.schema)
        let exactPeer = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let conflictingPeer = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let concurrentOutcomes = await withTaskGroup(of: String.self, returning: Set<String>.self) { group in
            group.addTask {
                do {
                    let receipt = try await exactPeer.classifyHistoricalRecord(originalRequest)
                    return receipt.alreadyCommitted ? "exact-reconciled" : "unexpected-new-commit"
                } catch {
                    return "exact-rejected"
                }
            }
            group.addTask {
                do {
                    _ = try await conflictingPeer.classifyHistoricalRecord(conflictingRequest)
                    return "conflicting-accepted"
                } catch let failure as Failure {
                    return failure.code == .userRejected ? "conflicting-rejected" : "wrong-failure"
                } catch {
                    return "wrong-failure"
                }
            }
            var outcomes = Set<String>()
            for await outcome in group { outcomes.insert(outcome) }
            return outcomes
        }
        XCTAssertEqual(concurrentOutcomes, ["exact-reconciled", "conflicting-rejected"],
                       "Concurrent exact and conflicting requests must have distinct durable outcomes.")
        let revisionAfterRejectedRetry = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(revisionAfterRejectedRetry, beforeRejectedRetry,
                       "Rejecting a conflicting retry must not change durable state.")

        let reconciled = try await recovery.classifyHistoricalRecord(originalRequest)
        XCTAssertTrue(reconciled.alreadyCommitted)
        XCTAssertEqual(reconciled.record, originalReceipt.record,
                       "An exact retry must recover the original receipt after unrelated revisions advance.")
        try await store.close()

        let reopened = fixture.makeStore()
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("Store must reopen") }
        let restartedRecovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let restartedReceipt = try await restartedRecovery.classifyHistoricalRecord(originalRequest)
        XCTAssertTrue(restartedReceipt.alreadyCommitted)
        XCTAssertEqual(restartedReceipt.record, originalReceipt.record)
        try await reopened.close()
    }

    func testExplicitResourceFreeOperationClassificationIsVersionedAndIdempotent() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(1)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let before = try fixture.operationSourceFingerprint(plan.operationID, store: fixture)
        let request = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID),
            expectedStoreRevision: await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(80)
        )

        let competingRecovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        async let firstResult = recovery.classifyHistoricalRecord(request)
        async let retryResult = competingRecovery.classifyHistoricalRecord(request)
        let first = try await firstResult
        let concurrentRetry = try await retryResult
        XCTAssertEqual(first.record.version, HistoricalClassificationRecord.currentVersion)
        XCTAssertEqual(first.record.disposition, .explicitlyResourceFree)
        XCTAssertEqual(first.record.subject, request.subject)
        XCTAssertEqual(first.record.owner, OperationOwner.appManagement.rawValue)

        XCTAssertEqual(Set([first.alreadyCommitted, concurrentRetry.alreadyCommitted]).count, 2,
                       "Concurrent exact attempts produce one commit and one reconciliation.")
        XCTAssertEqual(concurrentRetry.record, first.record)
        XCTAssertEqual(try fixture.operationSourceFingerprint(plan.operationID, store: fixture), before,
                       "Classification must not rewrite the source operation row.")

        try await store.close()
        let reopened = fixture.makeStore()
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("Store must reopen") }
        let restoredRecovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let restoredRecord = try await restoredRecovery.historicalClassification(for: request.subject)
        XCTAssertEqual(restoredRecord, first.record)
        try await reopened.close()
    }

    func testMappedOperationPreservesExactResourceIdentityAndReservation() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(2)
        let resource = try fixture.resource(22)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )

        let physical = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(resource))
        let beforeReservation = try await store.recoveryStoreRevision(schema: fixture.schema)
        _ = try await store.reserveRecoveryResource(
            physical, id: fixture.uuid(83),
            operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID),
            expectedStoreRevision: beforeReservation, recoverySessionID: fixture.uuid(84), schema: fixture.schema
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let request = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID),
            expectedStoreRevision: await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(85)
        )
        let receipt = try await recovery.classifyHistoricalRecord(request)
        guard case .explicitlyMapped(let resources, let resolutions) = receipt.record.disposition else {
            return XCTFail("The exact durable operation mapping must remain mapped.")
        }
        XCTAssertEqual(resources, [JournalRecoveryResourceArchive(resource)])
        XCTAssertTrue(resolutions.isEmpty)
        let reservationRows = try fixture.readSQLiteStrings(
            "SELECT COUNT(*) FROM ZOWNERRECORD WHERE ZRECORDTYPECODE = 113"
        )
        XCTAssertEqual(reservationRows, ["1"], "Historical classification must not consume or replace reservations.")
        try await store.close()
    }

    func testOwnerVerifiedClassificationProjectsOnlyRegisteredPST0015Receipt() async throws {
        let fixture = try P15Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let prepared = try await fixture.historicalClassificationFixture()
        let recovery = prepared.recovery
        let request = try HistoricalClassificationRequest(
            subject: prepared.subject, expectedStoreRevision: prepared.revision,
            attemptID: fixture.uuid(902)
        )

        let receipt = try await recovery.classifyHistoricalRecord(request)
        guard case .ownerVerifiedResolution(let evidence) = receipt.record.disposition else {
            return XCTFail("Only a persisted registered owner resolution can be classified as resolved.")
        }
        XCTAssertEqual(evidence.count, 1)
        XCTAssertEqual(receipt.record.authorityRegistrationID, evidence[0].authorityRegistrationID)
        XCTAssertEqual(receipt.record.authorityRegistrationInstanceID, evidence[0].authorityInstanceID)
        XCTAssertEqual(receipt.record.authorityRegistrationRevision, evidence[0].authorityRegistrationRevision)
        XCTAssertEqual(receipt.record.authorityRevision, prepared.revision.value)
        try await prepared.store.close()
    }

    func testEventClassificationPreservesReplayPayloadAndConsumerAcknowledgement() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(3)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        _ = try await journal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        )
        let outbox = CommittedEventOutbox(journal: journal)
        let replayRequest = fixture.replayRequest(plan.operationID)
        guard case .events(let originalReplay) = try await outbox.replay(replayRequest) else {
            return XCTFail("Committed event should replay")
        }
        let eventPayload = try fixture.eventSourceFingerprint(plan.operationID, sequence: committed.revision)
        let delivered = try XCTUnwrap(originalReplay.events.first)
        guard case .acknowledged(let acknowledged) = try await journal.acknowledgeConsumerEvent(
            delivered, request: replayRequest, consumer: .notifications
        ) else { return XCTFail("Consumer acknowledgement should persist") }

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let request = try HistoricalClassificationRequest(
            subject: .event(plan.operationID, committed.revision),
            expectedStoreRevision: await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(86)
        )
        let receipt = try await recovery.classifyHistoricalRecord(request)
        XCTAssertEqual(receipt.record.disposition, .explicitlyResourceFree)

        guard case .events(let replayAfter) = try await outbox.replay(replayRequest) else {
            return XCTFail("Classification must not rewrite the outbox history")
        }
        XCTAssertEqual(replayAfter.events, originalReplay.events)
        XCTAssertEqual(replayAfter.cursor, originalReplay.cursor)
        let restoredAcknowledgement = try await journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(restoredAcknowledgement, acknowledged)
        XCTAssertEqual(try fixture.eventSourceFingerprint(plan.operationID, sequence: committed.revision), eventPayload)
        try await store.close()
    }

    func testMixedGenerationReplayKeepsLegacyHistoryUnknownAfterUpgrade() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let v1Store = fixture.makeStore()
        guard case .ready = try await v1Store.open(fixture.schemaV1) else {
            return XCTFail("Legacy V1 store must initialize")
        }
        let v1Journal = OperationJournalStore(store: v1Store, schema: fixture.schemaV1)
        let (plan, initial) = try fixture.operation(13)
        _ = try await v1Journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let (event, committed) = try fixture.queueEvent(initial)
        _ = try await v1Journal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed), owner: .appManagement
        )
        let replayRequest = fixture.replayRequest(plan.operationID)
        let v1Outbox = CommittedEventOutbox(journal: v1Journal)
        guard case .events(let v1Page) = try await v1Outbox.replay(replayRequest),
              let delivered = v1Page.events.first else {
            return XCTFail("V1 event must be replayable before migration")
        }
        guard case .acknowledged(let cursor) = try await v1Journal.acknowledgeConsumerEvent(
            delivered, request: replayRequest, consumer: .notifications
        ) else { return XCTFail("V1 consumer acknowledgement must persist") }
        try await v1Store.close()

        let v2Store = fixture.makeStore()
        guard case .ready = try await v2Store.open(fixture.schema) else {
            return XCTFail("The accepted V1-to-V2 writer transition must preserve the store")
        }
        let v2Journal = OperationJournalStore(store: v2Store, schema: fixture.schema)
        let v2Outbox = CommittedEventOutbox(journal: v2Journal)
        guard case .events(let migratedPage) = try await v2Outbox.replay(replayRequest) else {
            return XCTFail("Migrated V1 history must remain replayable")
        }
        XCTAssertEqual(migratedPage, v1Page)
        let migratedCursor = try await v2Journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(migratedCursor, cursor)

        let recovery = try ResourceRecoveryStore(store: v2Store, schema: fixture.schema, clock: fixture.clock)
        let classificationRequest = try HistoricalClassificationRequest(
            subject: .event(plan.operationID, committed.revision),
            expectedStoreRevision: try await v2Store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(97)
        )
        let classification = try await recovery.classifyHistoricalRecord(classificationRequest)
        XCTAssertEqual(classification.record.disposition, .legacyUnknown,
                       "Migration must not invent an owner mapping or resource-free conclusion.")
        guard case .events(let replayAfterClassification) = try await v2Outbox.replay(replayRequest) else {
            return XCTFail("Classification must not change replay visibility")
        }
        XCTAssertEqual(replayAfterClassification, v1Page)
        let cursorAfterClassification = try await v2Journal.readConsumerAcknowledgement(
            replayRequest, consumer: .notifications
        )
        XCTAssertEqual(cursorAfterClassification, cursor)
        try await v2Store.close()
    }

    func testLegacyUnknownMissingEvidenceAndMissingOriginalStayConservative() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(4)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let request = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID),
            expectedStoreRevision: await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(87)
        )
        let receipt = try await recovery.classifyHistoricalRecord(request)
        XCTAssertEqual(receipt.record.disposition, .legacyUnknown)
        XCTAssertNotEqual(receipt.record.disposition, .explicitlyResourceFree)

        let absent = try HistoricalClassificationRequest(
            subject: .operation(OperationID(rawValue: fixture.uuid(404))),
            expectedStoreRevision: await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(88)
        )
        do {
            _ = try await recovery.classifyHistoricalRecord(absent)
            XCTFail("A missing original row cannot be classified as resource-free.")
        } catch let failure as HistoricalClassificationFailure {
            XCTAssertEqual(failure, .missingOriginalRecord)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let absentRecord = try await recovery.historicalClassification(for: absent.subject)
        XCTAssertNil(absentRecord)
        try await store.close()
    }

    func testStaleRevisionConflictingAttemptRollbackAndUnknownCommitRecovery() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(5)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let stale = try await store.recoveryStoreRevision(schema: fixture.schema)
        let (otherPlan, otherInitial) = try fixture.operation(6)
        _ = try await journal.journal(
            .admit(plan: otherPlan, initialSnapshot: otherInitial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let staleRequest = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID), expectedStoreRevision: stale, attemptID: fixture.uuid(89)
        )
        do {
            _ = try await recovery.classifyHistoricalRecord(staleRequest)
            XCTFail("Stale classifications must be rejected before persistence.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let staleRecord = try await recovery.historicalClassification(for: staleRequest.subject)
        XCTAssertNil(staleRecord)

        let current = try await store.recoveryStoreRevision(schema: fixture.schema)
        let interrupted = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID), expectedStoreRevision: current, attemptID: fixture.uuid(90)
        )
        await store.armFaultForTesting(.failAfterFirstMutation)
        do {
            _ = try await recovery.classifyHistoricalRecord(interrupted)
            XCTFail("A failure after the staged metadata write must roll the entire transaction back.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let afterRollbackRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(afterRollbackRevision, current)
        let rolledBackRecord = try await recovery.historicalClassification(for: interrupted.subject)
        XCTAssertNil(rolledBackRecord)

        await store.armFaultForTesting(.unknownAfterSave)
        do {
            _ = try await recovery.classifyHistoricalRecord(interrupted)
            XCTFail("The injected post-save uncertainty must be reported as unknown.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
        }
        let reconciled = try await recovery.classifyHistoricalRecord(interrupted)
        XCTAssertTrue(reconciled.alreadyCommitted)

        let conflicting = try HistoricalClassificationRequest(
            subject: interrupted.subject,
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(91)
        )
        do {
            _ = try await recovery.classifyHistoricalRecord(conflicting)
            XCTFail("A second attempt must not overwrite a durable classification.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await store.close()

        let reopened = fixture.makeStore()
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("Store must reopen") }
        let restored = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let restoredRecord = try await restored.historicalClassification(for: interrupted.subject)
        XCTAssertEqual(restoredRecord, reconciled.record,
                       "Exact retry and process restart must preserve one durable classification.")
        try await reopened.close()
    }

    func testUnsupportedAndCorruptOriginalRowsRemainDistinctFromResourceFree() async throws {
        let unsupportedFixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: unsupportedFixture.rootURL) }
        let unsupportedWriter = unsupportedFixture.makeStore()
        guard case .ready = try await unsupportedWriter.open(unsupportedFixture.schema) else {
            return XCTFail("Store must open")
        }
        let unsupportedJournal = OperationJournalStore(store: unsupportedWriter, schema: unsupportedFixture.schema)
        let (unsupportedPlan, unsupportedSnapshot) = try unsupportedFixture.operation(8)
        _ = try await unsupportedJournal.journal(
            .admit(plan: unsupportedPlan, initialSnapshot: unsupportedSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        try await unsupportedWriter.close()
        try unsupportedFixture.executeSQLite(
            "UPDATE ZOWNERRECORD SET ZCODECVERSION = 77 WHERE ZRECORDTYPECODE = 101"
        )
        let unsupportedStore = unsupportedFixture.makeStore()
        guard case .ready = try await unsupportedStore.open(unsupportedFixture.schema) else {
            return XCTFail("A source record with an unsupported row codec must remain available for conservative classification")
        }
        let unsupportedRecovery = try ResourceRecoveryStore(
            store: unsupportedStore, schema: unsupportedFixture.schema, clock: unsupportedFixture.clock
        )
        let unsupportedRequest = try HistoricalClassificationRequest(
            subject: .operation(unsupportedPlan.operationID),
            expectedStoreRevision: try await unsupportedStore.recoveryStoreRevision(schema: unsupportedFixture.schema),
            attemptID: unsupportedFixture.uuid(92)
        )
        let unsupported = try await unsupportedRecovery.classifyHistoricalRecord(unsupportedRequest)
        XCTAssertEqual(unsupported.record.disposition, .unsupported(schemaVersion: 77))
        try await unsupportedStore.close()

        let corruptFixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: corruptFixture.rootURL) }
        let corruptWriter = corruptFixture.makeStore()
        guard case .ready = try await corruptWriter.open(corruptFixture.schema) else {
            return XCTFail("Store must open")
        }
        let corruptJournal = OperationJournalStore(store: corruptWriter, schema: corruptFixture.schema)
        let (corruptPlan, corruptSnapshot) = try corruptFixture.operation(9)
        _ = try await corruptJournal.journal(
            .admit(plan: corruptPlan, initialSnapshot: corruptSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        try await corruptWriter.close()
        try corruptFixture.executeSQLite("UPDATE ZOWNERRECORD SET ZPAYLOAD = X'00' WHERE ZRECORDTYPECODE = 101")
        let corruptStore = corruptFixture.makeStore()
        guard case .ready = try await corruptStore.open(corruptFixture.schema) else {
            return XCTFail("A corrupt original payload must remain classifiable as corrupt history")
        }
        let corruptRecovery = try ResourceRecoveryStore(
            store: corruptStore, schema: corruptFixture.schema, clock: corruptFixture.clock
        )
        let corruptRequest = try HistoricalClassificationRequest(
            subject: .operation(corruptPlan.operationID),
            expectedStoreRevision: try await corruptStore.recoveryStoreRevision(schema: corruptFixture.schema),
            attemptID: corruptFixture.uuid(93)
        )
        let corrupt = try await corruptRecovery.classifyHistoricalRecord(corruptRequest)
        XCTAssertEqual(corrupt.record.disposition, .corrupt)
        try await corruptStore.close()
    }

    func testStaleSourceAndIncompatibleClassificationVersionAreTyped() async throws {
        let staleFixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: staleFixture.rootURL) }
        let staleStore = staleFixture.makeStore()
        guard case .ready = try await staleStore.open(staleFixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: staleStore, schema: staleFixture.schema)
        let (plan, initial) = try staleFixture.operation(10)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let recovery = try ResourceRecoveryStore(store: staleStore, schema: staleFixture.schema, clock: staleFixture.clock)
        let request = try HistoricalClassificationRequest(
            subject: .operation(plan.operationID),
            expectedStoreRevision: try await staleStore.recoveryStoreRevision(schema: staleFixture.schema),
            attemptID: staleFixture.uuid(94)
        )
        _ = try await recovery.classifyHistoricalRecord(request)
        try staleFixture.executeSQLite("UPDATE ZOWNERRECORD SET ZPAYLOAD = X'00' WHERE ZRECORDTYPECODE = 101")
        do {
            _ = try await recovery.historicalClassification(for: request.subject)
            XCTFail("A classification bound to changed original bytes must be reported stale.")
        } catch let failure as HistoricalClassificationFailure {
            XCTAssertEqual(failure, .staleClassification)
        }
        let revisionBeforeConflictingRetry = try await staleStore.recoveryStoreRevision(schema: staleFixture.schema)
        do {
            _ = try await recovery.classifyHistoricalRecord(request)
            XCTFail("A retry whose original-record evidence changed must not inherit the durable receipt.")
        } catch let failure as HistoricalClassificationFailure {
            XCTAssertEqual(failure, .staleClassification)
        }
        let revisionAfterConflictingRetry = try await staleStore.recoveryStoreRevision(schema: staleFixture.schema)
        XCTAssertEqual(revisionAfterConflictingRetry, revisionBeforeConflictingRetry)
        try await staleStore.close()

        let versionFixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: versionFixture.rootURL) }
        let versionStore = versionFixture.makeStore()
        guard case .ready = try await versionStore.open(versionFixture.schema) else { return XCTFail("Store must open") }
        let versionJournal = OperationJournalStore(store: versionStore, schema: versionFixture.schema)
        let (versionPlan, versionSnapshot) = try versionFixture.operation(11)
        _ = try await versionJournal.journal(
            .admit(plan: versionPlan, initialSnapshot: versionSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let versionRecovery = try ResourceRecoveryStore(store: versionStore, schema: versionFixture.schema,
                                                       clock: versionFixture.clock)
        let versionRequest = try HistoricalClassificationRequest(
            subject: .operation(versionPlan.operationID),
            expectedStoreRevision: try await versionStore.recoveryStoreRevision(schema: versionFixture.schema),
            attemptID: versionFixture.uuid(95)
        )
        _ = try await versionRecovery.classifyHistoricalRecord(versionRequest)

        let identity = "\(versionFixture.installationID.rawValue.uuidString.lowercased()):\(versionRequest.subject.stableIdentity)"
        let key = RecoveryRecordCodec.key(kind: .historicalClassification, identity: identity)
        let storedPayloadHex = try XCTUnwrap(versionFixture.readSQLiteStrings(
            "SELECT hex(ZPAYLOAD) FROM ZOWNERRECORD WHERE ZKEYFINGERPRINT = '\(key)'"
        ).first)
        let storedPayload = try Data(p16Hex: storedPayloadHex)
        let originalRecord = try RecoveryRecordCodec.decode(
            HistoricalClassificationRecord.self, from: storedPayload,
            kind: .historicalClassification, key: key
        )
        let incompatible = HistoricalClassificationRecord(
            version: HistoricalClassificationRecord.currentVersion + 1,
            subject: originalRecord.subject, sourceOperation: originalRecord.sourceOperation,
            originalRecordRevision: originalRecord.originalRecordRevision,
            originalJournalRevision: originalRecord.originalJournalRevision, owner: originalRecord.owner,
            scope: originalRecord.scope, generations: originalRecord.generations,
            authorityRevision: originalRecord.authorityRevision,
            authorityRegistrationID: originalRecord.authorityRegistrationID,
            authorityRegistrationInstanceID: originalRecord.authorityRegistrationInstanceID,
            authorityRegistrationRevision: originalRecord.authorityRegistrationRevision,
            classificationAttemptID: originalRecord.classificationAttemptID,
            sourceDigest: originalRecord.sourceDigest, evidenceDigest: originalRecord.evidenceDigest,
            disposition: originalRecord.disposition, appliedStoreRevision: originalRecord.appliedStoreRevision
        )
        let incompatiblePayload = try RecoveryRecordCodec.encode(
            incompatible, kind: .historicalClassification, key: key
        )
        try versionFixture.executeSQLite(
            "UPDATE ZOWNERRECORD SET ZPAYLOAD = X'\(incompatiblePayload.map { String(format: "%02x", $0) }.joined())' " +
                "WHERE ZKEYFINGERPRINT = '\(key)'"
        )
        do {
            _ = try await versionRecovery.historicalClassification(for: versionRequest.subject)
            XCTFail("Unknown classification versions must not be interpreted as current classifications")
        } catch let failure as HistoricalClassificationFailure {
            XCTAssertEqual(failure, .incompatibleClassificationVersion(HistoricalClassificationRecord.currentVersion + 1))
        }
        try await versionStore.close()
    }

    func testMappedEventClassificationLeavesConsumerObligationsUnchanged() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(12)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let resource = try fixture.resource(120)
        let operation = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let notifications = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation,
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .notifications, delivery: .awaitingAcknowledgement
        )
        let widget = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation,
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .widgetProjection, delivery: .awaitingAcknowledgement
        )
        _ = try await journal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([notifications, widget]))
        )
        let replayRequest = fixture.replayRequest(plan.operationID)
        let outbox = CommittedEventOutbox(journal: journal)
        guard case .events(let page) = try await outbox.replay(replayRequest), let deliveredEvent = page.events.first else {
            return XCTFail("Expected the committed event")
        }
        _ = try await journal.acknowledgeConsumerEvent(deliveredEvent, request: replayRequest, consumer: .notifications)
        let obligationsBefore = try fixture.eventObligationFingerprint()

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let request = try HistoricalClassificationRequest(
            subject: .event(plan.operationID, committed.revision),
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(96)
        )
        let classification = try await recovery.classifyHistoricalRecord(request)
        guard case .explicitlyMapped(let resources, let resolutions) = classification.record.disposition else {
            return XCTFail("The event's exact persisted resource mapping must stay mapped.")
        }
        XCTAssertEqual(resources, [JournalRecoveryResourceArchive(resource)])
        XCTAssertTrue(resolutions.isEmpty, "Consumer acknowledgement is not owner retirement evidence.")
        XCTAssertEqual(try fixture.eventObligationFingerprint(), obligationsBefore)
        let discovery = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: discovery, target: .outbox(resource.key.partition))
        let holds = try await recovery.outboxEntries(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(holds.entries.count, 2, "Classification must not release either consumer obligation.")
        await recovery.endRecovery(discovery)
        try await store.close()
    }

    func testHistoricalClassificationDoesNotClearLaterJournalOrOutboxObligations() async throws {
        let fixture = try P16Fixture(accountScoped: true)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (originalPlan, originalSnapshot) = try fixture.operation(20)
        let resource = try fixture.resource(121)
        _ = try await journal.journal(
            .admit(plan: originalPlan, initialSnapshot: originalSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let originalRequest = try HistoricalClassificationRequest(
            subject: .operation(originalPlan.operationID),
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(920)
        )
        let historicalReceipt = try await recovery.classifyHistoricalRecord(originalRequest)
        guard case .explicitlyMapped(let originalResources, let resolutions) = historicalReceipt.record.disposition else {
            return XCTFail("The classification must preserve its exact historical mapping.")
        }
        XCTAssertEqual(originalResources, [JournalRecoveryResourceArchive(resource)])
        XCTAssertTrue(resolutions.isEmpty)

        let laterGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let laterResource = try fixture.resource(121, generations: laterGenerations)
        XCTAssertEqual(laterResource.key, resource.key, "The physical key remains stable across generations.")
        XCTAssertNotEqual(laterResource.generations, resource.generations)
        let (laterPlan, laterSnapshot) = try fixture.operation(21, generations: laterGenerations)
        _ = try await journal.journal(
            .admit(plan: laterPlan, initialSnapshot: laterSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([laterResource]))
        )
        let (event, committed) = try fixture.queueEvent(laterSnapshot)
        let laterOperation = OperationIdentity(operationID: laterPlan.operationID, attemptID: laterSnapshot.attemptID)
        let consumerHold = try RecoveryOutboxHold(
            resource: laterResource, owner: .appManagement, operation: laterOperation,
            scope: fixture.scope, generations: laterGenerations,
            eventRevision: committed.revision, consumer: .notifications, delivery: .awaitingAcknowledgement
        )
        _ = try await journal.journal(
            .transition(before: laterSnapshot, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([consumerHold]))
        )

        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let journalQuery = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let journalPage = try await recovery.journalInventory(RecoveryInventoryRequest(query: journalQuery))
        guard case .complete = journalPage.end else { return XCTFail("The current journal inventory must be complete.") }
        let currentJournalHolds = journalPage.entries.compactMap { entry -> RecoveryJournalHold? in
            guard case .operationHold(let hold) = entry else { return nil }
            return hold
        }
        XCTAssertEqual(Set(currentJournalHolds.map(\.operation)), Set([
            OperationIdentity(operationID: originalPlan.operationID, attemptID: originalSnapshot.attemptID),
            laterOperation
        ]), "The current inventory must include both the pre-existing and newly created operation obligations.")
        XCTAssertEqual(Set(currentJournalHolds.map(\.resource.generations)), Set([fixture.generations, laterGenerations]),
                       "The current binding inventory must retain the changed resource generation separately.")

        let outboxQuery = try RecoveryInventoryQuery(view: view, target: .outbox(resource.key.partition))
        let outboxPage = try await recovery.outboxEntries(RecoveryInventoryRequest(query: outboxQuery))
        guard case .complete = outboxPage.end else { return XCTFail("The current outbox inventory must be complete.") }
        XCTAssertEqual(outboxPage.entries.compactMap { entry -> RecoveryOutboxHold? in
            guard case .hold(let hold) = entry else { return nil }
            return hold
        }, [consumerHold], "The new consumer obligation must remain active independently of history classification.")
        await recovery.endRecovery(view)

        let physicalIdentity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(resource))
        let operationIdentity = OperationIdentity(operationID: originalPlan.operationID, attemptID: originalSnapshot.attemptID)
        _ = try await store.reserveRecoveryResource(
            physicalIdentity, id: fixture.uuid(922), operation: operationIdentity,
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            recoverySessionID: fixture.uuid(923), schema: fixture.schema
        )

        let currentClassification = try await recovery.historicalClassification(for: originalRequest.subject)
        XCTAssertEqual(currentClassification, historicalReceipt.record)
        let exactRetry = try await recovery.classifyHistoricalRecord(originalRequest)
        XCTAssertTrue(exactRetry.alreadyCommitted)
        XCTAssertEqual(exactRetry.record, historicalReceipt.record)
        let changedRequest = try HistoricalClassificationRequest(
            subject: originalRequest.subject,
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: originalRequest.attemptID
        )
        do {
            _ = try await recovery.classifyHistoricalRecord(changedRequest)
            XCTFail("A changed current obligation revision cannot inherit the historical receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        XCTAssertEqual(try fixture.readSQLiteStrings(
            "SELECT COUNT(*) FROM ZOWNERRECORD WHERE ZRECORDTYPECODE = 113"
        ), ["1"], "The independently created reservation remains durable after classification.")
        try await store.close()
    }

    func testHistoricalClassificationDoesNotHideSharedPhysicalHoldsAcrossPartitions() async throws {
        let fixture = try P16Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Store must open") }
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let rootID = fixture.uuid(1_240)
        let physicalResourceID = fixture.uuid(1_241)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x42, count: 32))

        let (firstPlan, firstSnapshot) = try fixture.operation(22)
        let firstIdentity = OperationIdentity(operationID: firstPlan.operationID, attemptID: firstSnapshot.attemptID)
        let firstPartition = try RecoveryPartition(
            family: .artifactFiles, scope: fixture.scope, storage: .files(rootID: rootID)
        )
        let firstFile = try ProtectedFileReference(
            id: physicalResourceID, rootID: rootID, owner: .artifacts, operation: firstIdentity,
            scope: fixture.scope, generations: fixture.generations, digest: digest, byteCount: 1, revision: 1
        )
        let firstResource = try RecoveryResource(partition: firstPartition, reference: .file(firstFile))
        _ = try await journal.journal(
            .admit(plan: firstPlan, initialSnapshot: firstSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([firstResource]))
        )

        let classificationRequest = try HistoricalClassificationRequest(
            subject: .operation(firstPlan.operationID),
            expectedStoreRevision: try await store.recoveryStoreRevision(schema: fixture.schema),
            attemptID: fixture.uuid(1_242)
        )
        let classification = try await recovery.classifyHistoricalRecord(classificationRequest)
        guard case .explicitlyMapped(let mapped, _) = classification.record.disposition else {
            return XCTFail("The first partition must retain its exact historical file mapping.")
        }
        XCTAssertEqual(mapped, [JournalRecoveryResourceArchive(firstResource)])

        let (secondPlan, secondSnapshot) = try fixture.operation(23)
        let secondIdentity = OperationIdentity(operationID: secondPlan.operationID, attemptID: secondSnapshot.attemptID)
        let secondPartition = try RecoveryPartition(
            family: .backupState, scope: fixture.scope, storage: .files(rootID: rootID)
        )
        let secondFile = try ProtectedFileReference(
            id: physicalResourceID, rootID: rootID, owner: .backup, operation: secondIdentity,
            scope: fixture.scope, generations: fixture.generations, digest: digest, byteCount: 1, revision: 1
        )
        let secondResource = try RecoveryResource(partition: secondPartition, reference: .file(secondFile))
        _ = try await journal.journal(
            .admit(plan: secondPlan, initialSnapshot: secondSnapshot), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([secondResource]))
        )

        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        for partition in [firstPartition, secondPartition] {
            let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
            let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
            guard case .complete = page.end else { return XCTFail("Both current partitions must be enumerable.") }
            let holds = page.entries.compactMap { entry -> RecoveryJournalHold? in
                guard case .operationHold(let hold) = entry else { return nil }
                return hold
            }
            XCTAssertEqual(holds.count, 1)
            XCTAssertEqual(holds.first?.resource.key.partition, partition)
            XCTAssertEqual(holds.first?.resource.key.id, physicalResourceID)
        }
        await recovery.endRecovery(view)

        let persistedClassification = try await recovery.historicalClassification(for: classificationRequest.subject)
        XCTAssertEqual(persistedClassification, classification.record,
                       "The historical mapping remains identifiable without substituting for either current hold.")
        try await store.close()
    }

    func testHistoricalClassificationValuesAreSendableAndRedacted() throws {
        let fixture = try P16Fixture()
        let (plan, _) = try fixture.operation(7)
        let subject = HistoricalRecordSubject.operation(plan.operationID)
        XCTAssertFalse(String(describing: subject).contains(plan.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: subject).contains(plan.operationID.rawValue.uuidString))
        requireP16Sendable(HistoricalRecordSubject.self)
        requireP16Sendable(HistoricalClassificationRequest.self)
        requireP16Sendable(HistoricalClassificationRecord.self)
        requireP16Sendable(HistoricalClassificationReceipt.self)
    }
}

private struct P16Fixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let scope: Scope
    let generations: ContextGenerations
    let schemaV1: StoreSchema
    let schema: StoreSchema
    let clock = P16Clock()
    let deadline: MonotonicDeadline
    let recoveryRequest: ResourceRecoveryRequest

    init(accountScoped: Bool = false) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPST0016-\(UUID().uuidString)")
        installationID = InstallationID(rawValue: UUID())
        let accountID = accountScoped ? AccountID(UUID()) : nil
        scope = try Scope(installationID: installationID, accountID: accountID)
        generations = accountScoped ? ContextGenerations(account: AccountGeneration(rawValue: 1)) : ContextGenerations()
        let schemaID = StoreSchemaID(rawValue: UUID())
        schemaV1 = try StoreSchema(id: schemaID, version: 1, minimumReadableVersion: 1)
        schema = try StoreSchema(id: schemaID, version: 2, minimumReadableVersion: 1)
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        recoveryRequest = ResourceRecoveryRequest(installationID: installationID, deadline: deadline)
    }

    func uuid(_ value: Int) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[12] = UInt8((value >> 24) & 0xff)
        bytes[13] = UInt8((value >> 16) & 0xff)
        bytes[14] = UInt8((value >> 8) & 0xff)
        bytes[15] = UInt8(value & 0xff)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func makeStore(fault: PrivateStoreFault = .none) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock,
                     fault: fault, writerAuthorized: true)
    }

    func operation(
        _ id: Int,
        generations operationGenerations: ContextGenerations? = nil
    ) throws -> (OperationPlan, OperationSnapshot) {
        let operationID = OperationID(rawValue: uuid(id))
        let attemptID = AttemptID(rawValue: uuid(id + 1_000))
        let requestID = RequestID(rawValue: uuid(id + 2_000))
        let context = try FrozenContext(
            operationID: operationID, scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: operationGenerations ?? generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground
        )
        let version = OperationPlanVersion(
            revision: 1, digest: try SHA256Digest(bytes: Data(repeating: UInt8(id & 0xff), count: 32))
        )
        let plan = try OperationPlan(kind: .install, context: context, requestID: requestID,
                                     version: version, deadline: deadline)
        return (plan, try OperationSnapshot(plan: plan, attemptID: attemptID))
    }

    func queueEvent(_ initial: OperationSnapshot) throws -> (OperationEvent, OperationSnapshot) {
        let admission = OperationPlanAdmissionEvidence(
            requestID: initial.plan.requestID, version: initial.plan.version,
            disposition: .accepted, at: clock.now()
        )
        let event = OperationEvent(
            operationID: initial.operationID, attemptID: initial.attemptID,
            expectedRevision: initial.revision,
            payload: .transition(to: .queued, evidence: .planAdmitted(admission))
        )
        return (event, try OperationReducer().reduce(initial, event))
    }

    func resource(_ id: Int, generations resourceGenerations: ContextGenerations? = nil) throws -> RecoveryResource {
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let reference = SecretRef(id: uuid(id), owner: .backup, purpose: .backup, scope: scope,
                                  generations: resourceGenerations ?? generations, protectionClass: .backupMaterial)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x16, count: 32))
        return try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
    }

    func replayRequest(_ operationID: OperationID) -> CommittedEventReplayRequest {
        CommittedEventReplayRequest(operationID: operationID, owner: .appManagement, scope: scope,
                                    generations: generations, after: EventSequence(rawValue: 0))
    }

    func operationSourceFingerprint(_ operationID: OperationID, store: P16Fixture) throws -> [String] {
        try readSQLiteStrings("SELECT hex(ZPAYLOAD)||':'||ZRECORDREVISION FROM ZOWNERRECORD WHERE ZRECORDTYPECODE = 101")
    }

    func eventSourceFingerprint(_ operationID: OperationID, sequence: EventSequence) throws -> [String] {
        try readSQLiteStrings("SELECT hex(ZPAYLOAD)||':'||ZRECORDREVISION FROM ZOWNERRECORD WHERE ZRECORDTYPECODE = 104")
    }

    func eventObligationFingerprint() throws -> [String] {
        try readSQLiteStrings("SELECT hex(ZPAYLOAD)||':'||ZRECORDREVISION FROM ZOWNERRECORD WHERE ZRECORDTYPECODE = 115")
    }

    func readSQLiteStrings(_ sql: String) throws -> [String] {
        var database: OpaquePointer?
        var statement: OpaquePointer?
        let path = rootURL.appendingPathComponent(StoreMigrator.storeFileName).path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw P16FixtureError.sqlite
        }
        defer { sqlite3_close(database) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw P16FixtureError.sqlite
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let value = sqlite3_column_text(statement, 0) else { throw P16FixtureError.sqlite }
            values.append(String(cString: value))
        }
        return values
    }

    func executeSQLite(_ sql: String) throws {
        var database: OpaquePointer?
        let path = rootURL.appendingPathComponent(StoreMigrator.storeFileName).path
        let opened = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw P16FixtureError.sqlite
        }
    }
}

private struct P16Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private enum P16FixtureError: Error { case sqlite }
private func requireP16Sendable<T: Sendable>(_ type: T.Type) { _ = type }

private extension Data {
    init(p16Hex value: String) throws {
        guard value.count.isMultiple(of: 2) else { throw P16FixtureError.sqlite }
        var bytes = [UInt8]()
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { throw P16FixtureError.sqlite }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
