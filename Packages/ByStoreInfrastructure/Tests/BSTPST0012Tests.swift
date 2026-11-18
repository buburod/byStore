import CoreData
import CryptoKit
import Foundation
import SQLite3
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPST0012Tests: XCTestCase {
    func testCompletedDiscoveryRetentionIsBoundedAcrossThousandsOfPartitions() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            return XCTFail("The empty private store must open before discovery.")
        }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        var firstQuery: RecoveryInventoryQuery?
        var accepted = 0

        for index in 1...1_000 {
            let partition: RecoveryPartition
            if index.isMultiple(of: 2) {
                partition = try RecoveryPartition(
                    family: .backupState, scope: fixture.scope,
                    storage: .files(rootID: fixture.uuid(index))
                )
            } else {
                let deviceScope = try Scope(
                    installationID: fixture.installationID,
                    deviceID: DeviceID(rawValue: fixture.uuid(index))
                )
                partition = try RecoveryPartition(family: .pairingState, scope: deviceScope, storage: .vault)
            }
            let query = try RecoveryInventoryQuery(view: view, target: .outbox(partition))
            if firstQuery == nil { firstQuery = query }
            let page = try await recovery.outboxEntries(RecoveryInventoryRequest(query: query))
            guard case .complete = page.end else {
                return XCTFail("Completed scans should permit continued discovery with bounded cache eviction; query \(index) ended \(page.end).")
            }
            accepted += 1
        }

        XCTAssertEqual(accepted, 1_000)
        let retained = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(retained, ResourceRecoveryStore.maximumRetainedDiscoverySessionsPerProducer)
        let repeated = try await recovery.outboxEntries(RecoveryInventoryRequest(query: try XCTUnwrap(firstQuery)))
        guard case .complete = repeated.end else {
            return XCTFail("An evicted completed read-only query can be explicitly discovered again at the same revision.")
        }
        try await store.close()
    }

    func testIncompleteDiscoverySessionsAreBoundedAndNeverEvictedIntoRestart() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let counter = P12ReadCounter()
        let store = fixture.makeStore(afterJournalRecoveryRead: { _ in _ = await counter.increment() })
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (plan, initial) = try fixture.operation(690)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        var firstQuery: RecoveryInventoryQuery?

        for index in 1...1_000 {
            let partition = try RecoveryPartition(
                family: .backupState, scope: fixture.scope,
                storage: .files(rootID: fixture.uuid(5_000 + index))
            )
            let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
            if firstQuery == nil { firstQuery = query }
            let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
            if index <= ResourceRecoveryStore.maximumRetainedDiscoverySessionsPerProducer {
                guard case .incomplete(.partial) = page.end else {
                    return XCTFail("Incomplete historical evidence must remain explicit for query \(index).")
                }
            } else {
                guard case .incomplete(.unavailable) = page.end else {
                    return XCTFail("Incomplete scans must not be evicted and silently restarted at query \(index).")
                }
            }
        }

        let retained = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(retained, ResourceRecoveryStore.maximumRetainedDiscoverySessionsPerProducer)
        let readCount = await counter.readCount
        XCTAssertEqual(readCount, ResourceRecoveryStore.maximumRetainedDiscoverySessionsPerProducer)
        let repeated = try await recovery.journalInventory(RecoveryInventoryRequest(query: try XCTUnwrap(firstQuery)))
        guard case .incomplete(.partial) = repeated.end else {
            return XCTFail("An existing incomplete query returns its cached incomplete evidence instead of restarting.")
        }
        let readsAfterRetry = await counter.readCount
        XCTAssertEqual(readsAfterRetry, readCount)
        await recovery.endRecovery(view)
        let afterEnd = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(afterEnd, 0)
        try await store.close()
    }

    func testDiscoveryCapacityPreservesAnAbandonedCursorAndDoesNotResumeWrongQuery() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let firstResources = try (1...128).map { try fixture.resource(800 + $0) }
        let secondResources = try (1...128).map { try fixture.resource(1_000 + $0) }
        for (index, resources) in [firstResources, secondResources].enumerated() {
            let (plan, initial) = try fixture.operation(1_200 + index)
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .replace(resources))
            )
        }

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(try XCTUnwrap(firstResources.first).key.partition))
        let first = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .next(let cursor) = first.end else { return XCTFail("Expected an abandoned continuation cursor.") }

        for index in 1...1_000 {
            let partition = try RecoveryPartition(
                family: .backupState, scope: fixture.scope,
                storage: .files(rootID: fixture.uuid(2_000 + index))
            )
            let otherQuery = try RecoveryInventoryQuery(view: view, target: .journal(partition))
            let empty = try await recovery.journalInventory(RecoveryInventoryRequest(query: otherQuery))
            guard case .complete = empty.end else { return XCTFail("Independent completed partition scans should complete.") }
        }

        let retained = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(retained, ResourceRecoveryStore.maximumRetainedDiscoverySessionsPerProducer)
        let wrongPartition = try RecoveryPartition(
            family: .backupState, scope: fixture.scope, storage: .files(rootID: fixture.uuid(3_002))
        )
        let wrongQuery = try RecoveryInventoryQuery(view: view, target: .journal(wrongPartition))
        do {
            _ = try await recovery.journalInventory(RecoveryInventoryRequest(query: wrongQuery, after: cursor))
            XCTFail("A cursor must never resume under a different partition query.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let second = try await recovery.journalInventory(RecoveryInventoryRequest(query: query, after: cursor))
        guard case .next(let terminalCursor) = second.end else {
            return XCTFail("Capacity pressure cannot invalidate an active source cursor.")
        }
        XCTAssertEqual(second.entries.count, 128)
        let terminalRequest = try RecoveryInventoryRequest(query: query, after: terminalCursor)
        let terminal = try await recovery.journalInventory(terminalRequest)
        guard case .complete = terminal.end else { return XCTFail("Expected terminal completion after all 256 holds.") }
        XCTAssertTrue(terminal.entries.isEmpty)
        let terminalRetry = try await recovery.journalInventory(terminalRequest)
        XCTAssertEqual(terminalRetry, terminal, "Terminal cursor retry must be idempotent while retained.")

        for index in 1...1_000 {
            let partition = try RecoveryPartition(
                family: .backupState, scope: fixture.scope,
                storage: .files(rootID: fixture.uuid(4_000 + index))
            )
            let otherQuery = try RecoveryInventoryQuery(view: view, target: .journal(partition))
            let empty = try await recovery.journalInventory(RecoveryInventoryRequest(query: otherQuery))
            guard case .complete = empty.end else { return XCTFail("Completed replacement scans should remain available.") }
        }
        do {
            _ = try await recovery.journalInventory(terminalRequest)
            XCTFail("An evicted terminal cursor must be stale, never interpreted as a new query.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await recovery.endRecovery(view)
        let afterEnd = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(afterEnd, 0)
        do {
            _ = try await recovery.journalInventory(RecoveryInventoryRequest(query: query, after: cursor))
            XCTFail("A cursor from an ended view must be stale, not restarted.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await store.close()
    }

    func testPerPageScanBudgetContinuesDenseInventoriesWithoutSkippingRows() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let resource = try fixture.resource(710)
        var expected = Set<OperationID>()
        for index in 1...7 {
            let (plan, initial) = try fixture.operation(710 + index)
            expected.insert(plan.operationID)
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
            )
        }

        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock, discoveryRowsPerPage: 2
        )
        XCTAssertEqual(ResourceRecoveryStore.maximumDiscoveryRowsPerPage, 100_000)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        var request = try RecoveryInventoryRequest(query: query)
        var discovered: [RecoveryJournalEntry] = []
        var pageSizes: [Int] = []

        for _ in 1...4 {
            let page = try await recovery.journalInventory(request)
            discovered.append(contentsOf: page.entries)
            pageSizes.append(page.entries.count)
            if case .next(let cursor) = page.end {
                request = try RecoveryInventoryRequest(query: query, after: cursor)
            } else {
                guard case .complete = page.end else { return XCTFail("A dense valid inventory must resume to completion.") }
                break
            }
        }

        let operationIDs = try discovered.map { entry -> OperationID in
            guard case .operationHold(let hold) = entry else { throw P12FixtureFailure.invalid }
            return hold.operation.operationID
        }
        XCTAssertEqual(pageSizes, [2, 2, 2, 1])
        XCTAssertEqual(Set(operationIDs), expected)
        XCTAssertEqual(operationIDs.count, expected.count)
        try await store.close()
    }

    func testSparseScanBudgetBelowAtAndAboveLimitNeverFalselyCompletes() async throws {
        let below = try await sparseDiscovery(rowCount: 1, rowBudget: 2)
        guard case .complete = below.page.end else { return XCTFail("Below-budget empty inventory should attest complete.") }
        XCTAssertEqual(below.readCount, 2, "One exhausted probe follows the single stored row.")

        let exact = try await sparseDiscovery(rowCount: 2, rowBudget: 2)
        guard case .complete = exact.page.end else { return XCTFail("Exactly-at-budget empty inventory should attest complete.") }
        XCTAssertEqual(exact.readCount, 3, "The exhaustion probe distinguishes an exact limit from an incomplete scan.")

        let above = try await sparseDiscovery(rowCount: 3, rowBudget: 2)
        guard case .incomplete(.partial) = above.page.end else {
            return XCTFail("Above-budget sparse history must stay explicitly incomplete.")
        }
        XCTAssertEqual(above.readCount, 3, "The bounded probe sees more data but does not attest or skip it.")
        XCTAssertEqual(ResourceRecoveryStore.maximumDiscoveryRowsPerPage, 100_000)
    }

    func testUnmappedHistoryAtScanBoundaryRemainsIncomplete() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let (mappedPlan, mappedInitial) = try fixture.operation(720)
        _ = try await journal.journal(
            .admit(plan: mappedPlan, initialSnapshot: mappedInitial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (unmappedPlan, unmappedInitial) = try fixture.operation(721)
        _ = try await journal.journal(.admit(plan: unmappedPlan, initialSnapshot: unmappedInitial), owner: .appManagement)

        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock, discoveryRowsPerPage: 1
        )
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(try fixture.resource(722).key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .incomplete(.partial) = page.end else {
            return XCTFail("An unmapped historical row adjacent to the scan budget cannot be treated as complete.")
        }
        try await store.close()
    }

    func testCorruptHistoryAtScanBoundaryCannotProduceAnAttestation() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        for index in 1...3 {
            let (plan, initial) = try fixture.operation(730 + index)
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
            )
        }
        let keys = try fixture.readSQLiteStrings(
            "SELECT ZKEYFINGERPRINT FROM ZOWNERRECORD WHERE ZOWNERCODE = -32768 AND ZRECORDTYPECODE = 114 ORDER BY ZKEYFINGERPRINT"
        )
        XCTAssertEqual(keys.count, 3)
        let corruptKey = try XCTUnwrap(keys.last)
        try fixture.executeSQLite(
            "UPDATE ZOWNERRECORD SET ZOPERATIONDATA = X'00' WHERE ZKEYFINGERPRINT = '\(corruptKey)'"
        )
        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock, discoveryRowsPerPage: 3
        )
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(try fixture.resource(734).key.partition))
        do {
            _ = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
            XCTFail("Corrupt operation identity on the scan boundary must reject discovery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await store.close()
    }

    func testAtomicOperationBindingSurvivesRestartAndDiscoversExactHold() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let resource = try fixture.resource(21)
        let (plan, initial) = try fixture.operation(1)
        let firstStore = fixture.makeStore()
        let journal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )
        try await firstStore.close()

        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schema) else {
            return XCTFail("The private journal must reopen with its recovery mapping intact.")
        }
        let recovery = try ResourceRecoveryStore(store: restarted, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .complete(let attestation) = page.end,
              case .operationHold(let hold) = try XCTUnwrap(page.entries.first) else {
            return XCTFail("The complete inventory must return the persisted operation hold.")
        }
        XCTAssertEqual(attestation.inventoryRevision, view.revision.value)
        XCTAssertEqual(attestation.scannedCount, 1)
        XCTAssertEqual(hold.resource, resource)
        XCTAssertEqual(hold.operation.operationID, plan.operationID)
        XCTAssertEqual(hold.state, .created)
        await recovery.endRecovery(view)
        try await restarted.close()
    }

    func testUnavailableStoreDoesNotProduceCompleteEmptyDiscovery() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)

        do {
            _ = try await recovery.beginRecovery(fixture.recoveryRequest)
            XCTFail("An unavailable private store cannot attest an empty inventory.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        try await store.close()
    }

    func testAdmissionFailureAfterJournalMutationRollsBackBindingAndOperation() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(22)
        let (plan, initial) = try fixture.operation(2)
        let store = fixture.makeStore(fault: .failAfterFirstMutation)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        do {
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
            )
            XCTFail("Injected failure should reject the transaction.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        do {
            _ = try await journal.journal(
                .read(plan.operationID, scope: fixture.scope, generations: fixture.generations,
                      after: EventSequence(rawValue: 0)), owner: .appManagement
            )
            XCTFail("The failed operation must not be visible.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.entries.isEmpty)
        guard case .complete = page.end else { return XCTFail("Rolled-back state is an attested empty result.") }
        try await store.close()
    }

    func testConcurrentDuplicateAdmissionCommitsOneExactBinding() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(221)
        let (plan, initial) = try fixture.operation(221)
        let store = fixture.makeStore()
        let firstJournal = OperationJournalStore(store: store, schema: fixture.schema)
        let secondJournal = OperationJournalStore(store: store, schema: fixture.schema)
        let metadata = try JournalRecoveryMetadata(operationResources: .replace([resource]))
        async let first = firstJournal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement, recovery: metadata
        )
        async let second = secondJournal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement, recovery: metadata
        )
        let receipts = try await [first, second]
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.allSatisfy { $0.operationID == plan.operationID })
        XCTAssertEqual(Set(receipts.map(\.outcome)).count, 2, "One command commits and the retry is idempotent.")

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .complete = page.end else { return XCTFail("Expected complete exact discovery.") }
        XCTAssertEqual(page.entries.count, 1)
        try await store.close()
    }

    func testRejectedCrossEventMappingDoesNotAdvanceJournalOrPublishEvent() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(23)
        let (plan, initial) = try fixture.operation(3)
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let badHold = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement,
            operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID),
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: EventSequence(rawValue: committed.revision.rawValue + 1),
            consumer: .notifications, delivery: .awaitingAcknowledgement
        )
        let metadata = try JournalRecoveryMetadata(
            operationResources: .unchanged, eventResources: .holds([badHold])
        )
        do {
            _ = try await journal.journal(
                .transition(before: initial, event: event, committedSnapshot: committed),
                owner: .appManagement, recovery: metadata
            )
            XCTFail("A mapping bound to another event revision must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let read = try await journal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations,
                  after: EventSequence(rawValue: 0)), owner: .appManagement
        )
        guard case .snapshot(let current) = read.outcome else { return XCTFail("Expected the original snapshot.") }
        XCTAssertEqual(current, initial)
        let replay = CommittedEventOutbox(journal: journal)
        let replayPage = try await replay.replay(fixture.replayRequest(plan.operationID))
        guard case .events(let events) = replayPage else { return XCTFail("No event should be published.") }
        XCTAssertTrue(events.events.isEmpty)
        try await store.close()
    }

    func testEventMappingsRejectWrongOwnerScopeAndIdentity() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(231)
        let (plan, initial) = try fixture.operation(231)
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let operation = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let wrongOwner = try RecoveryOutboxHold(
            resource: resource, owner: .backups, operation: operation,
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .notifications,
            delivery: .awaitingAcknowledgement
        )
        let wrongScope = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation,
            scope: Scope(installationID: fixture.installationID, accountID: AccountID(fixture.uuid(232))),
            generations: fixture.generations, eventRevision: committed.revision,
            consumer: .notifications, delivery: .awaitingAcknowledgement
        )
        for invalidHold in [wrongOwner, wrongScope] {
            do {
                _ = try await journal.journal(
                    .transition(before: initial, event: event, committedSnapshot: committed),
                    owner: .appManagement,
                    recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([invalidHold]))
                )
                XCTFail("An event hold with an incompatible owner or scope must be rejected.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .invalidInput)
            }
        }
        XCTAssertThrowsError(try RecoveryPartition(
            family: .accountCredentials, scope: fixture.scope, storage: .vault
        )) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        let read = try await journal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations,
                  after: EventSequence(rawValue: 0)), owner: .appManagement
        )
        guard case .snapshot(let live) = read.outcome else { return XCTFail("Expected last-good journal state.") }
        XCTAssertEqual(live, initial)
        try await store.close()
    }

    func testEventHoldCommitsAtomicallyAndAcknowledgementDoesNotReleaseIt() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(24)
        let (plan, initial) = try fixture.operation(4)
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let operation = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let hold = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation,
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .notifications,
            delivery: .awaitingAcknowledgement
        )
        let widgetHold = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation,
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .widgetProjection,
            delivery: .awaitingAcknowledgement
        )
        _ = try await journal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([hold, widgetHold]))
        )

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let firstView = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: firstView, target: .outbox(resource.key.partition))
        let first = try await recovery.outboxEntries(RecoveryInventoryRequest(query: query))
        guard case .complete = first.end,
              case .hold(let pending) = try XCTUnwrap(first.entries.first) else {
            return XCTFail("Expected one complete event hold.")
        }
        XCTAssertEqual(pending.delivery, .awaitingAcknowledgement)

        let outbox = CommittedEventOutbox(journal: journal)
        let replayRequest = fixture.replayRequest(plan.operationID)
        guard case .events(let replayed) = try await outbox.replay(replayRequest),
              let delivered = replayed.events.first else {
            return XCTFail("Expected the committed event to be replayable.")
        }
        guard case .acknowledged(let cursor) = try await journal.acknowledgeConsumerEvent(
            delivered, request: replayRequest, consumer: .notifications
        ) else { return XCTFail("Expected a durable acknowledgement.") }
        XCTAssertEqual(cursor, committed.revision)
        let persistedCursor = try await journal.readConsumerAcknowledgement(replayRequest, consumer: .notifications)
        XCTAssertEqual(persistedCursor, cursor)
        guard case .acknowledged = try await journal.acknowledgeConsumerSnapshot(
            committed, request: replayRequest, consumer: .widgetProjection
        ) else { return XCTFail("Expected a durable projection snapshot acknowledgement.") }

        let secondView = try await recovery.beginRecovery(fixture.recoveryRequest)
        let secondQuery = try RecoveryInventoryQuery(view: secondView, target: .outbox(resource.key.partition))
        let second = try await recovery.outboxEntries(RecoveryInventoryRequest(query: secondQuery))
        guard case .complete = second.end else { return XCTFail("Expected complete acknowledgement evidence.") }
        XCTAssertEqual(second.entries.count, 2)
        let acknowledgements = try second.entries.map { entry -> RecoveryOutboxHold in
            guard case .hold(let value) = entry else { throw P12FixtureFailure.invalid }
            return value
        }
        let byConsumer = Dictionary(uniqueKeysWithValues: acknowledgements.map { ($0.consumer, $0) })
        XCTAssertEqual(byConsumer[.notifications]?.resource, resource)
        XCTAssertEqual(byConsumer[.notifications]?.delivery, .eventAcknowledged)
        XCTAssertEqual(byConsumer[.widgetProjection]?.resource, resource)
        XCTAssertEqual(byConsumer[.widgetProjection]?.delivery, .snapshotAcknowledged(through: committed.revision))
        XCTAssertEqual(acknowledgements.count, 2, "Projection acknowledgement does not release its resource hold.")
        try await store.close()
    }

    func testEventObligationsRestoreAfterStoreRestart() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(241)
        let (plan, initial) = try fixture.operation(41)
        let firstStore = fixture.makeStore()
        let firstJournal = OperationJournalStore(store: firstStore, schema: fixture.schema)
        _ = try await firstJournal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        let (event, committed) = try fixture.queueEvent(initial)
        let identity = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let holds = try [CommittedEventConsumerID.notifications, .widgetProjection].map { consumer in
            try RecoveryOutboxHold(
                resource: resource, owner: .appManagement, operation: identity,
                scope: fixture.scope, generations: fixture.generations,
                eventRevision: committed.revision, consumer: consumer,
                delivery: .awaitingAcknowledgement
            )
        }
        _ = try await firstJournal.journal(
            .transition(before: initial, event: event, committedSnapshot: committed),
            owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds(holds))
        )
        try await firstStore.close()

        let restarted = fixture.makeStore()
        guard case .ready = try await restarted.open(fixture.schema) else {
            return XCTFail("The private journal must reopen with event obligations intact.")
        }
        let recovery = try ResourceRecoveryStore(store: restarted, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .outbox(resource.key.partition))
        let page = try await recovery.outboxEntries(RecoveryInventoryRequest(query: query))
        guard case .complete = page.end else { return XCTFail("Expected restored complete event obligations.") }
        let restored = try page.entries.map { entry -> RecoveryOutboxHold in
            guard case .hold(let value) = entry else { throw P12FixtureFailure.invalid }
            return value
        }
        XCTAssertEqual(Set(restored.map(\.consumer)), Set([.notifications, .widgetProjection]))
        XCTAssertTrue(restored.allSatisfy { $0.resource == resource && $0.delivery == .awaitingAcknowledgement })
        await recovery.endRecovery(view)
        try await restarted.close()
    }

    func testOutboxFailureAfterEventWriteRollsBackOperationAndObligations() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let resource = try fixture.resource(240)
        let (plan, initial) = try fixture.operation(40)
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        await store.armFaultForTesting(.failAfterOutboxWrite)
        let (event, committed) = try fixture.queueEvent(initial)
        let hold = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement,
            operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID),
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .notifications,
            delivery: .awaitingAcknowledgement
        )
        do {
            _ = try await journal.journal(
                .transition(before: initial, event: event, committedSnapshot: committed),
                owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([hold]))
            )
            XCTFail("Injected outbox write failure must roll back the complete transition.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let read = try await journal.journal(
            .read(plan.operationID, scope: fixture.scope, generations: fixture.generations,
                  after: EventSequence(rawValue: 0)), owner: .appManagement
        )
        guard case .snapshot(let live) = read.outcome else { return XCTFail("Expected the last-good operation snapshot.") }
        XCTAssertEqual(live, initial)
        let replay = CommittedEventOutbox(journal: journal)
        guard case .events(let replayPage) = try await replay.replay(fixture.replayRequest(plan.operationID)) else {
            return XCTFail("Expected an event replay page.")
        }
        XCTAssertTrue(replayPage.events.isEmpty)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .outbox(resource.key.partition))
        let page = try await recovery.outboxEntries(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.entries.isEmpty)
        guard case .complete = page.end else { return XCTFail("A rolled-back event must not create an obligation.") }
        try await store.close()
    }

    func testKeysetPaginationIsStableAcrossTiedRevisionsAndRejectsStaleView() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let resource = try fixture.resource(25)
        for index in 1...130 {
            let (plan, initial) = try fixture.operation(index + 10)
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
            )
        }

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let first = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .next(let cursor) = first.end else { return XCTFail("Expected a second page.") }
        XCTAssertEqual(first.entries.count, 128)
        let retryRequest = try RecoveryInventoryRequest(query: query, after: cursor)
        let retry = try await recovery.journalInventory(retryRequest)
        let repeatedRetry = try await recovery.journalInventory(retryRequest)
        XCTAssertEqual(retry, repeatedRetry)
        guard case .complete(let attestation) = retry.end else { return XCTFail("Expected the terminal page.") }
        XCTAssertEqual(retry.entries.count, 2)
        XCTAssertEqual(attestation.scannedCount, 130)
        let all = first.entries + retry.entries
        XCTAssertEqual(all.count, 130)
        XCTAssertEqual(Set(all).count, 130)

        let (extraPlan, extraInitial) = try fixture.operation(250)
        _ = try await journal.journal(
            .admit(plan: extraPlan, initialSnapshot: extraInitial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
        )
        do {
            _ = try await recovery.journalInventory(RecoveryInventoryRequest(query: query, after: cursor))
            XCTFail("A cursor from the old store revision must be stale, including an exact retry.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await store.close()
    }

    func testCancellationDuringCoreDataDiscoveryStopsBeforeReturningEvidence() async throws {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let gate = P12ReadGate()
        let store = fixture.makeStore(afterJournalRecoveryRead: { row in
            if row.key != nil { await gate.pauseOnce() }
        })
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let resource = try fixture.resource(26)
        let (plan, initial) = try fixture.operation(26)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(resource.key.partition))
        let task = Task { try await recovery.journalInventory(RecoveryInventoryRequest(query: query)) }
        await gate.waitUntilPaused()
        task.cancel()
        await gate.resume()
        do {
            _ = try await task.value
            XCTFail("Cancelled discovery must not return a page or attestation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let retained = await recovery.retainedDiscoverySessionCountForTesting
        XCTAssertEqual(retained, 0, "A cancelled initial page must not retain a partial session.")
        try await store.close()
    }

    func testLegacyUnmappedAndCorruptRowsNeverLookLikeCompleteEmptyEvidence() async throws {
        let legacyFixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: legacyFixture.rootURL) }
        let (legacyPlan, legacyInitial) = try legacyFixture.operation(31)
        let legacyStore = legacyFixture.makeStore()
        let legacyJournal = OperationJournalStore(store: legacyStore, schema: legacyFixture.schema)
        _ = try await legacyJournal.journal(.admit(plan: legacyPlan, initialSnapshot: legacyInitial), owner: .appManagement)
        let legacyRecovery = try ResourceRecoveryStore(store: legacyStore, schema: legacyFixture.schema, clock: legacyFixture.clock)
        let legacyView = try await legacyRecovery.beginRecovery(legacyFixture.recoveryRequest)
        let legacyPartition = try legacyFixture.resource(27).key.partition
        let legacyQuery = try RecoveryInventoryQuery(view: legacyView, target: .journal(legacyPartition))
        let legacyPage = try await legacyRecovery.journalInventory(RecoveryInventoryRequest(query: legacyQuery))
        XCTAssertEqual(legacyPage.entries.count, 1)
        guard case .unknownLegacy = try XCTUnwrap(legacyPage.entries.first),
              case .incomplete(.partial) = legacyPage.end else {
            return XCTFail("Legacy operation rows are typed blockers, not empty coverage.")
        }
        try await legacyStore.close()

        let corruptFixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: corruptFixture.rootURL) }
        let resource = try corruptFixture.resource(28)
        let (plan, initial) = try corruptFixture.operation(32)
        let writer = corruptFixture.makeStore()
        let writerJournal = OperationJournalStore(store: writer, schema: corruptFixture.schema)
        _ = try await writerJournal.journal(
            .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )
        try await writer.close()
        try corruptFixture.executeSQLite("UPDATE ZOWNERRECORD SET ZPAYLOAD = X'00' WHERE ZRECORDTYPECODE = 114")

        let corrupted = corruptFixture.makeStore()
        guard case .corrupt = try await corrupted.open(corruptFixture.schema) else {
            return XCTFail("Corrupted mapping must make the store explicitly corrupt.")
        }
        try await corrupted.close()
    }

    func testTypedValuesRejectDuplicateHoldsAndRedactDiagnostics() throws {
        let fixture = try P12Fixture()
        let resource = try fixture.resource(29)
        XCTAssertThrowsError(try JournalRecoveryMetadata(operationResources: .replace([resource, resource]))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let (plan, initial) = try fixture.operation(33)
        let (_, committed) = try fixture.queueEvent(initial)
        let hold = try RecoveryOutboxHold(
            resource: resource, owner: .appManagement,
            operation: OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID),
            scope: fixture.scope, generations: fixture.generations,
            eventRevision: committed.revision, consumer: .notifications,
            delivery: .awaitingAcknowledgement
        )
        XCTAssertThrowsError(try JournalRecoveryMetadata(
            operationResources: .unchanged, eventResources: .holds([hold, hold])
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let duplicate = try JournalRecoveryMetadata(operationResources: .unchanged)
        XCTAssertFalse(String(describing: duplicate).contains(plan.operationID.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: duplicate).contains(plan.operationID.rawValue.uuidString))
        requireSendable(JournalRecoveryMetadata.self)
        requireSendable(RecoveryJournalEntry.self)
        requireSendable(RecoveryOutboxEntry.self)
    }

    private func sparseDiscovery(
        rowCount: Int,
        rowBudget: UInt64
    ) async throws -> (page: RecoveryInventoryPage<RecoveryJournalEntry>, readCount: Int) {
        let fixture = try P12Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let counter = P12ReadCounter()
        let store = fixture.makeStore(afterJournalRecoveryRead: { _ in _ = await counter.increment() })
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        for index in 1...rowCount {
            let (plan, initial) = try fixture.operation(800 + index)
            _ = try await journal.journal(
                .admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                recovery: try JournalRecoveryMetadata(operationResources: .resourceFree)
            )
        }
        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock, discoveryRowsPerPage: rowBudget
        )
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(try fixture.resource(801).key.partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        let readCount = await counter.readCount
        try await store.close()
        return (page, readCount)
    }
}

private struct P12Fixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let scope: Scope
    let generations = ContextGenerations()
    let schema: StoreSchema
    let clock = P12Clock()
    let deadline: MonotonicDeadline
    let recoveryRequest: ResourceRecoveryRequest

    init(rootURL: URL? = nil) throws {
        self.rootURL = rootURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0012-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: UUID())
        scope = try Scope(installationID: installationID)
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: 2, minimumReadableVersion: 1)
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

    func makeStore(
        fault: PrivateStoreFault = .none,
        afterJournalRecoveryRead: (@Sendable (PrivateJournalRecoveryRow) async -> Void)? = nil
    ) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, fault: fault,
                     writerAuthorized: true, afterJournalRecoveryRead: afterJournalRecoveryRead)
    }

    func operation(_ id: Int) throws -> (OperationPlan, OperationSnapshot) {
        let operationID = OperationID(rawValue: uuid(id))
        let attemptID = AttemptID(rawValue: uuid(id + 1_000))
        let requestID = RequestID(rawValue: uuid(id + 2_000))
        let context = try FrozenContext(
            operationID: operationID, scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1), generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_900_000_000)),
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

    func resource(_ id: Int) throws -> RecoveryResource {
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let reference = SecretRef(id: uuid(id), owner: .backup, purpose: .backup, scope: scope,
                                  generations: generations, protectionClass: .backupMaterial)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x8c, count: 32))
        return try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
    }

    func replayRequest(_ operationID: OperationID) -> CommittedEventReplayRequest {
        CommittedEventReplayRequest(operationID: operationID, owner: .appManagement, scope: scope,
                                    generations: generations, after: EventSequence(rawValue: 0))
    }

    func executeSQLite(_ sql: String) throws {
        var database: OpaquePointer?
        let path = rootURL.appendingPathComponent(StoreMigrator.storeFileName).path
        let opened = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK, sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw P12FixtureFailure.sqlite
        }
    }

    func readSQLiteStrings(_ sql: String) throws -> [String] {
        var database: OpaquePointer?
        var statement: OpaquePointer?
        let path = rootURL.appendingPathComponent(StoreMigrator.storeFileName).path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw P12FixtureFailure.sqlite
        }
        defer { sqlite3_close(database) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw P12FixtureFailure.sqlite
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let value = sqlite3_column_text(statement, 0) else { throw P12FixtureFailure.sqlite }
            values.append(String(cString: value))
        }
        return values
    }
}

private struct P12Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private actor P12ReadGate {
    private var paused = false
    private var used = false
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseOnce() async {
        guard !used else { return }
        used = true
        await withCheckedContinuation { continuation in
            resumeContinuation = continuation
            paused = true
            let waiters = arrivalWaiters
            arrivalWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
    }

    func waitUntilPaused() async {
        if paused { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func resume() {
        let continuation = resumeContinuation
        resumeContinuation = nil
        continuation?.resume()
    }
}

private actor P12ReadCounter {
    private var count = 0

    func increment() -> Int { count += 1; return count }

    var readCount: Int { count }
}

private struct P12FixtureFailure: Error {
    static let sqlite = Self()
    static let invalid = Self()
}

private func requireSendable<T: Sendable>(_ type: T.Type) { _ = type }
