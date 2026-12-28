@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor
final class BSTNTF0001Tests: XCTestCase {
    func testCreateUpdateTombstoneAndRemoveExactDesiredRecord() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let first = try f.projection(revision: 1)
        let created = try await write(first, repo: repo, store: store, fixture: f)
        XCTAssertEqual(created.certainty, .confirmed)
        let firstRead = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        let retained = try XCTUnwrap(firstRead)
        XCTAssertEqual(retained.requests, first.requests)
        XCTAssertFalse(retained.isTombstone)
        let second = try f.projection(revision: 2)
        _ = try await write(second, replacing: first.revision, repo: repo, store: store, fixture: f)
        let liveRead = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        let active = try XCTUnwrap(liveRead)
        let revision = try await store.revision(for: f.context.scope, generations: f.context.generations)
        await expect(.userRejected) {
            _ = try await repo.remove(active, expected: revision, operation: f.storage.newOperation(), batchID: UUID(),
                                      deadline: f.storage.deadline)
        }
        let third = try f.projection(revision: 3, empty: true)
        let retired = try await write(third, replacing: second.revision, repo: repo, store: store, fixture: f)
        let tombstoneRead = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        let tombstone = try XCTUnwrap(tombstoneRead)
        XCTAssertTrue(tombstone.isTombstone)
        let operation = f.storage.newOperation()
        let batch = UUID()
        let expected = try XCTUnwrap(retired.resultingRevision)
        let removed = try await repo.remove(tombstone, expected: expected, operation: operation, batchID: batch,
                                            deadline: f.storage.deadline)
        XCTAssertEqual(removed.certainty, .confirmed)
        let retry = try await repo.remove(tombstone, expected: expected, operation: operation, batchID: batch,
                                          deadline: f.storage.deadline)
        XCTAssertEqual(retry, removed)
        let after = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        XCTAssertNil(after)
        try await store.close()
    }

    func testStaleAndForeignWritesPreserveLastGoodProjection() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let before = try await store.revision(for: f.context.scope, generations: f.context.generations)
        let first = try f.projection(revision: 1)
        let committed = try await write(first, repo: repo, store: store, fixture: f)
        let candidate = try f.projection(revision: 2)
        await expect(.staleGeneration) {
            _ = try await repo.write(candidate, replacing: first.revision, expected: before,
                                     operation: f.storage.newOperation(), batchID: UUID())
        }
        let foreign = try f.context(device: .init(UUID()))
        let otherRevision = try await store.revision(for: foreign.scope, generations: foreign.generations)
        let conflicting = try f.projection(revision: 1, context: foreign)
        do {
            _ = try await repo.write(conflicting, replacing: nil, expected: otherRevision,
                                     operation: f.storage.newOperation(), batchID: UUID())
            XCTFail("Reusing the same key across scopes must fail")
        } catch let failure as Failure {
            XCTAssertTrue([.staleGeneration, .integrityFailure].contains(failure.code))
        }
        let separate = try f.projection(revision: 1, context: foreign, key: .init(UUID()))
        let distinct = try await repo.write(separate, replacing: nil, expected: otherRevision,
                                             operation: f.storage.newOperation(), batchID: UUID())
        XCTAssertEqual(distinct.certainty, .confirmed)
        let lastGood = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        XCTAssertEqual(lastGood?.requests, first.requests)
        let unchanged = try await store.revision(for: f.context.scope, generations: f.context.generations)
        XCTAssertEqual(unchanged, committed.resultingRevision)
        try await store.close()
    }

    func testReopenedProjectionIsRetainedWithoutAnAuthorizationGrant() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let first = try await f.storage.open()
        let recorded = try f.projection(revision: 1)
        _ = try await write(recorded, repo: f.repository(first), store: first, fixture: f)
        try await first.close()
        let reopened = try await f.storage.open()
        let next = try f.context(device: XCTUnwrap(f.context.scope.deviceID), generation: 2)
        let repo = try f.repository(reopened, current: { _ in next })
        let prior = try await repo.retained(f.key, context: next, deadline: f.storage.deadline)
        XCTAssertEqual(prior?.context, f.context)
        XCTAssertEqual(prior?.requests, recorded.requests)
        XCTAssertFalse(String(reflecting: prior).contains(recorded.authorization.requestID.rawValue.uuidString))
        let stale = try f.projection(revision: 2)
        await expect(.staleGeneration) {
            _ = try await write(stale, replacing: recorded.revision, repo: repo, store: reopened, fixture: f)
        }
        let refreshed = try f.projection(revision: 2, context: next)
        let expected = try await reopened.revision(for: next.scope, generations: next.generations)
        let receipt = try await repo.write(refreshed, replacing: recorded.revision, expected: expected,
                                          operation: f.storage.newOperation(), batchID: UUID())
        XCTAssertEqual(receipt.certainty, .confirmed)
        try await reopened.close()
    }

    func testUncertainSaveReadsBackAndRetriesTheOriginalBatch() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open(fault: .unknownAfterSave)
        let repo = try f.repository(store)
        let desired = try f.projection(revision: 1)
        let expected = try await store.revision(for: f.context.scope, generations: f.context.generations)
        let operation = f.storage.newOperation()
        let batch = UUID()
        let first = try await repo.write(desired, replacing: nil, expected: expected, operation: operation, batchID: batch)
        XCTAssertEqual(first.certainty, .unknown)
        let restored = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
        XCTAssertEqual(restored?.requests, desired.requests)
        let repeated = try await repo.write(desired, replacing: nil, expected: expected, operation: operation, batchID: batch)
        XCTAssertEqual(repeated.certainty, .confirmed)
        XCTAssertEqual(repeated.resultingRevision, try expected.successor())
        try await store.close()
    }

    func testActionConsentExpiredReadsAndCancellationDoNotWrite() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let repo = try f.repository(store)
        let expected = try await store.revision(for: f.context.scope, generations: f.context.generations)
        let pending = try f.projection(revision: 1, mode: .requestAfterUserAction(.init(UUID())))
        await expect(.invalidInput) { _ = try await write(pending, repo: repo, store: store, fixture: f) }
        await expect(.deadlineExceeded) {
            _ = try await repo.retained(f.key, context: f.context, deadline: .init(instant: f.storage.clock.now()))
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await expect(.cancelled) {
                _ = try await repo.retained(f.key, context: f.context, deadline: f.storage.deadline)
            }
        }
        await task.value
        let actual = try await store.revision(for: f.context.scope, generations: f.context.generations)
        XCTAssertEqual(actual, expected)
        try await store.close()
    }

    func testWrittenReplayHoldSurvivesReopenAndAcknowledgement() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let first = try await f.storage.open()
        let fixture = try f.seedEvent(in: first, legacy: false)
        _ = try await fixture.publish()
        try await first.close()
        let store = try await f.storage.open()
        let journal = OperationJournalStore(store: store, schema: f.storage.schema)
        let recovery = try f.recovery(store)
        let repo = try f.repository(store, discovery: recovery)
        let replay = fixture.replay
        let before = try await journal.readConsumerAcknowledgement(replay, consumer: .notifications)
        let initialView = try await recovery.beginRecovery(f.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: initialView, target: .outbox(fixture.resource.key.partition))
        let page = try await repo.eventObligations(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(page.obligations, [fixture.hold])
        XCTAssertTrue(page.unknownLegacy.isEmpty)
        guard case .complete(let terminal) = page.end else { return XCTFail("Missing terminal scan coverage") }
        XCTAssertEqual(terminal.query, query)
        XCTAssertEqual(terminal.scannedCount, 2, "The original scan also covers the other consumer")
        await recovery.endRecovery(initialView)
        let unchangedCursor = try await journal.readConsumerAcknowledgement(replay, consumer: .notifications)
        XCTAssertEqual(unchangedCursor, before)

        let outbox = CommittedEventOutbox(journal: journal)
        guard case .events(let replayed) = try await outbox.replay(replay),
              let event = replayed.events.first else { return XCTFail("Expected original replay event") }
        _ = try await journal.acknowledgeConsumerEvent(event, request: replay, consumer: .notifications)
        let cursor = try await journal.readConsumerAcknowledgement(replay, consumer: .notifications)
        XCTAssertEqual(cursor, fixture.hold.eventRevision)
        let laterView = try await recovery.beginRecovery(f.recoveryRequest)
        let laterQuery = try RecoveryInventoryQuery(view: laterView, target: .outbox(fixture.resource.key.partition))
        let later = try await repo.eventObligations(RecoveryInventoryRequest(query: laterQuery))
        let hold = try XCTUnwrap(later.obligations.first)
        XCTAssertEqual(hold.resource, fixture.hold.resource)
        XCTAssertEqual(hold.operation, fixture.hold.operation)
        XCTAssertEqual(hold.eventRevision, fixture.hold.eventRevision)
        XCTAssertEqual(hold.delivery, .eventAcknowledged)
        let unauthorized = try RecoveryHoldResolutionRequest(owner: .backup, resource: hold.resource,
            subject: .event(operation: hold.operation, revision: hold.eventRevision, consumer: hold.consumer),
            expectedStoreRevision: laterView.revision, resolutionAttemptID: UUID())
        await expect(.unavailable) {
            _ = try await recovery.resolveHold(RecoveryHoldResolutionApproval(request: unauthorized, approvingOwner: .backup))
        }
        let samePage = try await repo.eventObligations(RecoveryInventoryRequest(query: laterQuery))
        XCTAssertEqual(samePage.obligations, later.obligations)
        let after = try await journal.readConsumerAcknowledgement(replay, consumer: .notifications)
        XCTAssertEqual(after, cursor)
        await recovery.endRecovery(laterView)
        try await store.close()
    }

    func testLegacyEventIsVisibleWithoutClaimingNoReplayObligation() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let fixture = try f.seedEvent(in: store, legacy: true)
        _ = try await fixture.publish()
        let recovery = try f.recovery(store)
        let repo = try f.repository(store, discovery: recovery)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .outbox(fixture.resource.key.partition))
        let page = try await repo.eventObligations(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.obligations.isEmpty)
        XCTAssertEqual(page.unknownLegacy.count, 1)
        XCTAssertEqual(page.unknownLegacy.first?.eventRevision, fixture.hold.eventRevision)
        await recovery.endRecovery(view)
        try await store.close()
    }

    func testFilteringOtherConsumerKeepsTheOriginalNextCursorAndTerminalEvidence() async throws {
        let f = try NotificationRepositoryFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open()
        let fixture = try f.seedEvent(in: store, legacy: false)
        let recovery = try f.recovery(store)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .outbox(fixture.resource.key.partition))
        let firstRequest = try RecoveryInventoryRequest(query: query)
        let next = try RecoveryInventoryCursor(id: UUID(), query: query, scannedCount: 1)
        let secondRequest = try RecoveryInventoryRequest(query: query, after: next)
        let terminal = RecoveryInventoryAttestation(id: UUID(), query: query, inventoryRevision: view.revision.value, scannedCount: 2)
        let first = try RecoveryInventoryPage(request: firstRequest, entries: [RecoveryOutboxEntry.hold(fixture.other)],
                                               end: .next(next))
        let second = try RecoveryInventoryPage(request: secondRequest, entries: [RecoveryOutboxEntry.hold(fixture.hold)],
                                                end: .complete(terminal))
        let repo = try f.repository(store, discovery: NotificationFixturePages(first: first, second: second))
        let page = try await repo.eventObligations(firstRequest)
        XCTAssertTrue(page.obligations.isEmpty)
        XCTAssertEqual(page.end, .next(next))
        let continuation = try await repo.eventObligations(secondRequest)
        XCTAssertEqual(continuation.obligations, [fixture.hold])
        XCTAssertEqual(continuation.end, .complete(terminal))
        await recovery.endRecovery(view)
        try await store.close()
    }

    private func write(_ value: NotificationProjection, replacing: ProjectionRevision? = nil,
                       repo: NotificationsRepository, store: PrivateStore, fixture: NotificationRepositoryFixture)
        async throws -> CommitReceipt {
        let expected = try await store.revision(for: value.context.scope, generations: value.context.generations)
        return try await repo.write(value, replacing: replacing, expected: expected,
                                    operation: fixture.storage.newOperation(), batchID: UUID())
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected a typed notification repository failure") }
        catch let failure as Failure { XCTAssertEqual(failure.code, code) }
        catch { XCTFail("Unexpected error type") }
    }
}

private struct NotificationRepositoryFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let context: NotificationContext
    let key = RequestID(UUID())
    let wallTime = Date(timeIntervalSince1970: 1_900_000_000)

    init() throws {
        storage = try ArtifactRepositoryFixture()
        context = try NotificationContext(scope: Scope(installationID: storage.installation, deviceID: .init(UUID())),
            generations: .init(device: .init(rawValue: 1)), notificationGeneration: .init(rawValue: 1))
    }

    func context(device: DeviceID, generation: UInt64 = 1) throws -> NotificationContext {
        try NotificationContext(scope: Scope(installationID: storage.installation, deviceID: device),
            generations: context.generations, notificationGeneration: .init(rawValue: generation))
    }

    func projection(revision: UInt64, empty: Bool = false, context: NotificationContext? = nil, key: RequestID? = nil,
                    mode: AuthorizationRequestMode = .observeCurrent) throws -> NotificationProjection {
        let selected = context ?? self.context
        let subject = NotificationSubjectReference.device(try XCTUnwrap(selected.scope.deviceID))
        let kind = NotificationKind.backgroundRefreshTip
        let authorization = try AuthorizationRequest(requestID: .init(UUID()), context: selected,
            deadline: storage.deadline, mode: mode)
        let observed = try AuthorizationObservation(requestID: authorization.requestID, context: selected,
            status: .authorized, permissions: [.alert], observedAt: storage.clock.now(), evidence: .init(level: .independentlyObserved))
        let item = try NotificationRequest(id: .init(installationID: storage.installation, subjectID: subject.identifier,
            kind: kind.identifier, eventGeneration: selected.notificationGeneration), idempotencyKey: .init(UUID()),
            context: selected, subject: subject, kind: kind, copy: .backgroundRefreshTip, routingIntent: .notificationSettings,
            schedule: .init(fireAt: wallTime, expiresAt: wallTime.addingTimeInterval(60)), deadline: storage.deadline)
        return try NotificationProjection(idempotencyKey: key ?? self.key, context: selected, revision: .init(rawValue: revision),
            authorizationRequest: authorization, authorization: observed, requests: empty ? [] : [item], deadline: storage.deadline)
    }

    func recovery(_ store: PrivateStore) throws -> ResourceRecoveryStore {
        try ResourceRecoveryStore(store: store, schema: storage.schema, clock: storage.clock)
    }

    var recoveryRequest: ResourceRecoveryRequest {
        .init(installationID: storage.installation, deadline: storage.deadline)
    }

    func repository(_ store: PrivateStore, discovery: (any RecoveryOutboxDiscoveryPort)? = nil,
                    current: NotificationsRepository.CurrentContext? = nil) throws -> NotificationsRepository {
        let selectedDiscovery = try discovery ?? recovery(store)
        return NotificationsRepository(store: store, schema: storage.schema, installationID: storage.installation,
            discovery: selectedDiscovery, clock: storage.clock, wallClock: { wallTime }, current: current ?? { $0 })
    }

    func seedEvent(in store: PrivateStore, legacy: Bool) throws -> NotificationReplayFixture {
        let scope = storage.scope
        let operation = storage.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: storage.generations, deadline: .init(instant: wallTime), interactionPolicy: .foreground)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 73, count: 32))
        let plan = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: storage.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        let admission = OperationPlanAdmissionEvidence(requestID: plan.requestID, version: plan.version,
            disposition: .accepted, at: storage.clock.now())
        let event = OperationEvent(operationID: operation.operationID, attemptID: operation.attemptID,
            expectedRevision: initial.revision, payload: .transition(to: .queued, evidence: .planAdmitted(admission)))
        let queued = try OperationReducer().reduce(initial, event)
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let ref = SecretRef(id: UUID(), owner: .backup, purpose: .backup, scope: scope,
                            generations: storage.generations, protectionClass: .backupMaterial)
        let resource = try RecoveryResource(partition: partition, reference: .vault(ref, namespaceDigest: digest))
        let committed = try CommittedOperationEvent(before: initial, event: event, committedSnapshot: queued)
        let hold = try XCTUnwrap(NotificationsRepository.replayHolds(for: committed, scope: scope, resources: [resource]).first)
        let other = try RecoveryOutboxHold(resource: resource, owner: .appManagement, operation: operation,
            scope: scope, generations: storage.generations, eventRevision: queued.revision,
            consumer: .widgetProjection, delivery: .awaitingAcknowledgement)
        return NotificationReplayFixture(journal: OperationJournalStore(store: store, schema: storage.schema),
            plan: plan, initial: initial, event: event, queued: queued, hold: hold, other: other, legacy: legacy)
    }
}

private struct NotificationReplayFixture: Sendable {
    let journal: OperationJournalStore
    let plan: OperationPlan
    let initial: OperationSnapshot
    let event: OperationEvent
    let queued: OperationSnapshot
    let hold: RecoveryOutboxHold
    let other: RecoveryOutboxHold
    let legacy: Bool

    var resource: RecoveryResource { hold.resource }
    var replay: CommittedEventReplayRequest {
        .init(operationID: hold.operation.operationID, owner: .appManagement, scope: hold.scope,
              generations: hold.generations, after: .init(rawValue: 0))
    }

    func publish() async throws -> JournalReceipt {
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
                                      recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let command = JournalCommand.transition(before: initial, event: event, committedSnapshot: queued)
        if legacy { return try await journal.journal(command, owner: .appManagement) }
        return try await journal.journal(command, owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([hold, other])))
    }
}

private struct NotificationFixturePages: RecoveryOutboxDiscoveryPort {
    let first: RecoveryInventoryPage<RecoveryOutboxEntry>
    let second: RecoveryInventoryPage<RecoveryOutboxEntry>

    func outboxEntries(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxEntry> {
        if request == first.request { return first }
        if request == second.request { return second }
        throw CocoaError(.fileReadNoSuchFile)
    }

    func outboxInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxHold> {
        throw CocoaError(.fileReadNoSuchFile)
    }
}
