@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0004Tests: XCTestCase {
    func testRedactedFailedRefreshReopensAndReplayDoesNotDuplicate() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let attempt = try await f.finish(.profileRefresh, in: source.journal)
        try await source.history.collectCompleted(attempt, deadline: f.storage.deadline)
        let first = try await f.read(source.history)
        XCTAssertEqual(first.history.errors.count, 1)
        XCTAssertEqual(first.history.refreshAttempts, first.history.errors)
        let entry = try XCTUnwrap(first.history.errors.first)
        XCTAssertEqual(entry.kind, .profileRefresh)
        XCTAssertEqual(entry.state, .failed)
        XCTAssertEqual(entry.failure?.code, .backendFailure)
        XCTAssertFalse(String(reflecting: entry).contains("private-backend-value"))
        XCTAssertFalse(String(reflecting: first).contains(attempt.operationID.rawValue.uuidString))
        try await source.store.close()

        let reopened = try await f.open()
        try await reopened.history.collectCompleted(attempt, deadline: f.storage.deadline)
        let replayed = try await f.read(reopened.history)
        XCTAssertEqual(replayed, first)
        let cursor = try await reopened.outbox.diagnosticsCursor(for: attempt)
        XCTAssertEqual(cursor, entry.id.eventRevision)
        try await reopened.store.close()
    }

    func testMonthPruningIncludesLocalMidnightAndLeavesRefreshAndP18Intact() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let cutoff = try XCTUnwrap(f.calendar.date(byAdding: .month, value: -1, to: f.now))
        let midnight = f.calendar.startOfDay(for: cutoff)
        let older = try await f.finish(.profileRefresh, in: source.journal)
        let recent = try await f.finish(.install, in: source.journal)
        try await f.history(source, at: midnight).collectCompleted(older, deadline: f.storage.deadline)
        try await f.history(source, at: midnight.addingTimeInterval(1)).collectCompleted(recent, deadline: f.storage.deadline)
        let (context, operation) = try f.context()
        let change = try await f.workflow(source.history).pruneMonthOldErrors(context: context, operation: operation,
            deadline: f.storage.deadline)
        XCTAssertEqual(change?.certainty, .confirmed)
        let current = try await f.read(source.history)
        XCTAssertEqual(current.history.errors.map(\.id.operation.operationID), [recent.operationID])
        XCTAssertEqual(current.history.refreshAttempts.map(\.id.operation.operationID), [older.operationID])
        guard case .events(let p18) = try await source.outbox.replay(older) else { return XCTFail("P18 was not retained") }
        XCTAssertEqual(p18.currentSnapshot.state, .failed)
        try await source.store.close()
    }

    func testClearBindsConsentToExactRevisionAndDoesNotResurrectAnAcknowledgedError() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let first = try await f.finish(.profileRefresh, in: source.journal)
        try await source.history.collectCompleted(first, deadline: f.storage.deadline)
        let reviewed = try await f.read(source.history)
        let (context, operation) = try f.context()
        let flow = f.workflow(source.history)
        await expect(.userRejected) {
            _ = try await flow.clear(.errors, reviewed: reviewed, context: context, operation: operation,
                deadline: f.storage.deadline) { selection, request, decision in
                    XCTAssertEqual(selection, .errors)
                    XCTAssertEqual(request.expectedRevision.rawValue, reviewed.revision.value)
                    return f.answer(to: decision, choice: .reject)
                }
        }
        let unchanged = try await f.read(source.history)
        XCTAssertEqual(unchanged, reviewed)
        let receipt = try await flow.clear(.all, reviewed: reviewed, context: context, operation: operation,
            deadline: f.storage.deadline) { _, _, decision in f.answer(to: decision) }
        XCTAssertEqual(receipt?.certainty, .confirmed)
        await expect(.staleGeneration) {
            _ = try await flow.clear(.all, reviewed: reviewed, context: context, operation: operation,
                deadline: f.storage.deadline) { _, _, decision in f.answer(to: decision) }
        }
        try await source.store.close()
        let reopened = try await f.open()
        try await reopened.history.collectCompleted(first, deadline: f.storage.deadline)
        let cleared = try await f.read(reopened.history)
        XCTAssertTrue(cleared.history.errors.isEmpty)
        XCTAssertTrue(cleared.history.refreshAttempts.isEmpty)
        XCTAssertEqual(cleared.revision, receipt?.resultingRevision)
        try await reopened.store.close()
    }

    func testCancelledRefreshIsDistinctFromErrorAndOpenOperationIsUnavailable() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let cancelled = try await f.finish(.profileRefresh, cancelled: true, in: source.journal)
        try await source.history.collectCompleted(cancelled, deadline: f.storage.deadline)
        let initial = try await f.read(source.history)
        XCTAssertEqual(initial.history.refreshAttempts.map(\.state), [.cancelled])
        XCTAssertTrue(initial.history.errors.isEmpty)
        let running = try await f.admit(.profileRefresh, in: source.journal)
        await expect(.unavailable) {
            try await source.history.collectCompleted(f.replay(running), deadline: f.storage.deadline)
        }
        let current = try await f.read(source.history)
        XCTAssertEqual(current.history, initial.history)
        try await source.store.close()
    }

    func testUnknownBeforeSaveNeverAcknowledgesTerminalEventAndRetryRecovers() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let attempt = try await f.finish(.profileRefresh, in: source.journal)
        try await source.store.close()
        let uncertain = try await f.open(fault: .unknownBeforeSave)
        await expect(.unknownOutcome, certainty: .unknown) {
            try await uncertain.history.collectCompleted(attempt, deadline: f.storage.deadline)
        }
        let cursor = try await uncertain.outbox.diagnosticsCursor(for: attempt)
        XCTAssertNil(cursor)
        let unchanged = try await f.read(uncertain.history)
        XCTAssertTrue(unchanged.history.errors.isEmpty)
        try await uncertain.store.close()
        let healthy = try await f.open()
        try await healthy.history.collectCompleted(attempt, deadline: f.storage.deadline)
        let retained = try await f.read(healthy.history)
        XCTAssertEqual(retained.history.errors.count, 1)
        try await healthy.store.close()
    }

    func testExpiredCancelledAndForeignRequestsDoNotAdvanceCursor() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let source = try await f.open()
        let attempt = try await f.finish(.install, in: source.journal)
        await expect(.deadlineExceeded) {
            try await source.history.collectCompleted(attempt, deadline: .init(instant: f.storage.clock.now()))
        }
        await expect(.cancelled, certainty: .cancelled) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try await source.history.collectCompleted(attempt, deadline: f.storage.deadline)
            }.value
        }
        let foreign = try Scope(installationID: .init(UUID()))
        let request = CommittedEventReplayRequest(operationID: attempt.operationID, owner: .appManagement,
            scope: foreign, generations: .init(), after: .init(rawValue: 0))
        await expect(.staleGeneration) {
            try await source.history.collectCompleted(request, deadline: f.storage.deadline)
        }
        let cursor = try await source.outbox.diagnosticsCursor(for: attempt)
        XCTAssertNil(cursor)
        try await source.store.close()
    }

    func testOldWriterEventsRemainReadableAfterUpgrade() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let previous = try await f.open(version: PrivateStore.diagnosticsLogWriterSchemaVersion)
        let request = try await f.finish(.profileRefresh, in: previous.journal)
        try await previous.store.close()
        let current = try await f.open()
        try await current.history.collectCompleted(request, deadline: f.storage.deadline)
        let history = try await f.read(current.history)
        XCTAssertEqual(history.history.errors.first?.id.operation.operationID, request.operationID)
        try await current.store.close()
    }

    func testConsentForOneSelectionCannotClearAnotherSelection() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let stack = try await f.open()
        let attempt = try await f.finish(.fullResign, in: stack.journal)
        try await stack.history.collectCompleted(attempt, deadline: f.storage.deadline)
        let prior = try await f.read(stack.history)
        let (context, operation) = try f.context()
        let errors = try XCTUnwrap(DiagnosticHistoryClearReview(selection: .errors, snapshot: prior, context: context,
            operation: operation, deadline: f.storage.deadline))
        let all = try XCTUnwrap(DiagnosticHistoryClearReview(selection: .all, snapshot: prior, context: context,
            operation: operation, deadline: f.storage.deadline))
        let approved = f.answer(to: errors.decision)
        await expect(.invalidInput) {
            _ = try await stack.history.maintainHistory(.clear(all, approved), from: prior, context: context,
                operation: operation, deadline: f.storage.deadline)
        }
        let unchanged = try await f.read(stack.history)
        XCTAssertEqual(unchanged, prior)
        _ = try await stack.history.maintainHistory(.clear(errors, approved), from: prior, context: context,
            operation: operation, deadline: f.storage.deadline)
        let cleared = try await f.read(stack.history)
        XCTAssertTrue(cleared.history.errors.isEmpty)
        XCTAssertEqual(cleared.history.refreshAttempts, prior.history.refreshAttempts)
    }

    func testFailedClearPreservesAcknowledgedHistory() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let original = try await f.open()
        let attempt = try await f.finish(.install, in: original.journal)
        try await original.history.collectCompleted(attempt, deadline: f.storage.deadline)
        let prior = try await f.read(original.history)
        try await original.store.close()
        let failed = try await f.open(fault: .diskFullBeforeSave)
        let (context, operation) = try f.context()
        await expect(.persistenceFailure) {
            _ = try await f.workflow(failed.history).clear(.errors, reviewed: prior, context: context, operation: operation,
                deadline: f.storage.deadline) { _, _, decision in f.answer(to: decision) }
        }
        let unchanged = try await f.read(failed.history)
        XCTAssertEqual(unchanged, prior)
        guard case .events(let p18) = try await failed.outbox.replay(attempt) else { return XCTFail("Missing P18") }
        XCTAssertEqual(p18.currentSnapshot.state, .failed)
    }

    func testConfirmedLegacyRefreshSurvivesUpgradeAsSuccessWithoutAnError() async throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        // The pre-installed-slot writer admitted this profile refresh without a slot projection.
        let old = try await f.open(version: PrivateStore.catalogWriterSchemaVersion)
        let before = try await f.admit(.profileRefresh, in: old.journal)
        let at = f.storage.clock.now()
        let queued = try await f.advance(before, to: .queued, evidence: .planAdmitted(.init(
            requestID: before.plan.requestID, version: before.plan.version, disposition: .accepted, at: at)), journal: old.journal)
        let running = try await f.advance(queued, to: .running, evidence: .readiness(.init(
            dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied, currentGenerations: .init(), at: at)),
            journal: old.journal)
        let completion = OperationCommitReceipt(operationID: running.operationID, attemptID: running.attemptID,
            planVersion: running.plan.version, observedEffectIDs: [], outcomeDigest: running.plan.version.digest, committedAt: f.now)
        let event = OperationEvent(operationID: running.operationID, attemptID: running.attemptID, expectedRevision: running.revision,
            payload: .transition(to: .succeeded, evidence: .committed(completion, at: at)))
        let terminal = try OperationReducer().reduce(running, event)
        let committed = try CommittedOperationEvent(before: running, event: event, committedSnapshot: terminal)
        _ = try await old.journal.journal(.commitOutcome(event: committed, installedState: nil), owner: .appManagement)
        try await old.store.close()

        let current = try await f.open()
        try await current.history.collectCompleted(f.replay(terminal), deadline: f.storage.deadline)
        let history = try await f.read(current.history)
        XCTAssertTrue(history.history.errors.isEmpty)
        XCTAssertEqual(history.history.refreshAttempts.map(\.state), [.succeeded])
        XCTAssertEqual(history.history.refreshAttempts.first?.effectCertainty, .confirmed)
        XCTAssertNil(history.history.refreshAttempts.first?.failure)
    }

    func testBoundedProjectionRejectsDuplicateAndNonterminalRecords() throws {
        let f = try HistoryFixture()
        defer { f.storage.cleanup() }
        let classification = FailureClassification(domain: .application, code: .backendFailure, phase: .committing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none)
        let entries = try (1...(DiagnosticHistory.capacity + 1)).map { offset in
            try DiagnosticHistoryEntry(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
                eventRevision: .init(rawValue: 1), kind: .fullResign, state: .failed,
                effectCertainty: .unavailable, failure: classification, observedAt: f.now.addingTimeInterval(Double(offset)))
        }
        var state = try DiagnosticHistory()
        for entry in entries { state = try state.applying(.append(entry)) }
        XCTAssertEqual(state.errors, Array(entries.dropFirst().reversed()))
        XCTAssertEqual(state.refreshAttempts, state.errors)
        XCTAssertThrowsError(try DiagnosticHistory(errors: [entries[0], entries[0]]))
        XCTAssertThrowsError(try DiagnosticHistoryEntry(operation: entries[0].id.operation, eventRevision: .init(rawValue: 1),
            kind: .profileRefresh, state: .recoveryRequired, effectCertainty: .unknown, failure: nil, observedAt: f.now))
        XCTAssertThrowsError(try DiagnosticHistory(errors: entries))
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed diagnostic failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.effectCertainty, certainty)
        } catch {
            XCTFail("Unexpected error type")
        }
    }
}

private struct HistoryFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let now = Date(timeIntervalSince1970: 1_800_063_829)
    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3600)!
        return calendar
    }

    struct Stack: Sendable {
        let store: PrivateStore
        let diagnostics: DiagnosticsRepository
        let journal: OperationJournalStore
        let outbox: CommittedEventOutbox
        let history: DiagnosticHistoryRepository
    }

    init() throws { storage = try ArtifactRepositoryFixture() }

    func open(version: UInt32 = PrivateStore.diagnosticsHistoryWriterSchemaVersion,
              fault: PrivateStoreFault = .none) async throws -> Stack {
        let schema = try StoreSchema(id: storage.schemaID, version: version, minimumReadableVersion: 1)
        let store = try await storage.open(version: version, fault: fault)
        let journal = OperationJournalStore(store: store, schema: schema)
        let outbox = CommittedEventOutbox(journal: journal)
        let diagnostics = try DiagnosticsRepository(installationID: storage.installation, schema: schema,
            store: store, files: storage.files, generations: ConfigurationGenerationFenceCoordinator(initial: [storage.scope: .init()],
                clock: storage.clock), discovery: ResourceRecoveryStore(store: store, schema: schema, clock: storage.clock, protectedFiles: storage.files),
            clock: storage.clock, wallClock: { now })
        return .init(store: store, diagnostics: diagnostics, journal: journal, outbox: outbox,
            history: .init(diagnostics: diagnostics, outbox: outbox, clock: storage.clock, wallClock: { now }, calendar: calendar))
    }

    func history(_ stack: Stack, at observation: Date) -> DiagnosticHistoryRepository {
        .init(diagnostics: stack.diagnostics, outbox: stack.outbox, clock: storage.clock, wallClock: { observation }, calendar: calendar)
    }

    func workflow(_ repository: DiagnosticHistoryRepository) -> ErrorHistoryAndRefreshAttempts {
        .init(store: repository, clock: storage.clock, wallClock: { now })
    }

    func read(_ repository: DiagnosticHistoryRepository) async throws -> DiagnosticHistorySnapshot {
        try await repository.history(scope: storage.scope, generations: .init(), deadline: storage.deadline)
    }

    func context() throws -> (FrozenContext, OperationIdentity) {
        let operation = storage.newOperation()
        return (try FrozenContext(operationID: operation.operationID, scope: storage.scope,
            configurationRevision: .init(rawValue: 1), generations: .init(), deadline: .init(instant: now.addingTimeInterval(60)),
            interactionPolicy: .foreground), operation)
    }

    func admit(_ kind: OperationKind, in journal: OperationJournalStore) async throws -> OperationSnapshot {
        let (context, identity) = try self.context()
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(identity.requestID),
            version: .init(revision: 1, digest: SHA256Digest(bytes: Data(repeating: 3, count: 32))), deadline: storage.deadline)
        let before = try OperationSnapshot(plan: plan, attemptID: identity.attemptID)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: before), owner: .appManagement)
        return before
    }

    func advance(_ before: OperationSnapshot, to state: OperationState, evidence: OperationTransitionEvidence,
                 journal: OperationJournalStore) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision,
            payload: .transition(to: state, evidence: evidence))
        let after = try OperationReducer().reduce(before, event)
        _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after), owner: .appManagement)
        return after
    }

    func replay(_ snapshot: OperationSnapshot) -> CommittedEventReplayRequest {
        .init(operationID: snapshot.operationID, owner: .appManagement, scope: storage.scope, generations: .init(), after: .init(rawValue: 0))
    }

    func finish(_ kind: OperationKind, cancelled: Bool = false, in journal: OperationJournalStore) async throws -> CommittedEventReplayRequest {
        let before = try await admit(kind, in: journal)
        let classification = FailureClassification(domain: .application, code: .backendFailure, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none)
        let failure = Failure.normalized(NSError(domain: "private-backend-value", code: 75_321,
            userInfo: [NSLocalizedDescriptionKey: "private-backend-value"]), as: classification)
        let evidence: OperationTransitionEvidence = cancelled ? .cancelledBeforeStart : .invalidPlan(failure)
        let transition = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision,
            payload: .transition(to: cancelled ? .cancelled : .failed, evidence: evidence))
        let after = try OperationReducer().reduce(before, transition)
        let committed = try CommittedOperationEvent(before: before, event: transition, committedSnapshot: after)
        _ = try await journal.journal(.commitOutcome(event: committed, installedState: nil), owner: .appManagement)
        return replay(after)
    }

    func answer(to request: DecisionRequest, choice: DecisionChoice = .approve) -> DecisionAnswer {
        .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: choice)
    }
}
