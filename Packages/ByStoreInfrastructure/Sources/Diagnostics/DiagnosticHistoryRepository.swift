@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Projects the existing P18 outbox into M18's P19 history. The cursor is advanced by the
/// outbox only after a confirmed write or an exact idempotent readback.
@_spi(PrivateStore)
public struct DiagnosticHistoryRepository: DiagnosticHistoryPort {
    private let diagnostics: DiagnosticsRepository
    private let outbox: CommittedEventOutbox
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let calendar: Calendar

    public init(diagnostics: DiagnosticsRepository, outbox: CommittedEventOutbox, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date = Date.init, calendar: Calendar = .current) {
        self.diagnostics = diagnostics
        self.outbox = outbox
        self.clock = clock
        self.wallClock = wallClock
        self.calendar = calendar
    }

    public func history(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> DiagnosticHistorySnapshot {
        try await diagnostics.history(scope: scope, generations: generations, deadline: deadline)
    }

    /// The original owner calls after completion. Open operations stay in P18 and are never
    /// presented as completed refresh attempts. A pruned outbox gap cannot be skipped.
    public func collectCompleted(_ request: CommittedEventReplayRequest, deadline: MonotonicDeadline) async throws {
        _ = try await diagnostics.revision(scope: request.scope, generations: request.generations, deadline: deadline)
        let cursor = try await outbox.diagnosticsCursor(for: request) ?? .init(rawValue: 0)
        let replay = CommittedEventReplayRequest(operationID: request.operationID, owner: request.owner,
            scope: request.scope, generations: request.generations, after: cursor)
        switch try await outbox.replay(replay) {
        case .resynchronize(let missing): throw missing.failure
        case .events(let page):
            guard page.currentSnapshot.state.isTerminal else { throw DiagnosticHistoryEntry.failure(.unavailable, scope: request.scope) }
        }
        do {
            try await outbox.deliver(for: replay, to: .diagnostics) { event in
                _ = try await diagnostics.revision(scope: request.scope, generations: request.generations, deadline: deadline)
                guard let terminal = event.terminalSnapshot else { return }
                guard terminal.scope == request.scope, terminal.generations == request.generations else {
                    throw DiagnosticHistoryEntry.failure(.staleGeneration, scope: request.scope)
                }
                let identity = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
                let entry = try DiagnosticHistoryEntry(operation: identity, eventRevision: event.committedRevision,
                    kind: terminal.plan.kind, state: terminal.state,
                    effectCertainty: terminal.state == .succeeded && terminal.completion != nil ? .confirmed : event.effectCertainty,
                    failure: terminal.failure?.classification, observedAt: wallClock())
                guard entry.isError || entry.isRefresh else { return }
                let prior = try await history(scope: request.scope, generations: request.generations, deadline: deadline)
                if let acknowledged = try await outbox.diagnosticsCursor(for: request),
                   acknowledged.rawValue >= event.committedRevision.rawValue { return }
                let change = DiagnosticHistory.Change.append(entry)
                let next = try prior.history.applying(change)
                try await requireAcknowledged(removingFrom: prior, keeping: next, deadline: deadline)
                if let receipt = try await diagnostics.writeHistory(change, from: prior, operation: identity,
                    deadline: deadline, maintenance: nil), case .unknown(let failure) = receipt.disposition {
                    throw failure
                }
            }
        } catch let missing as CommittedEventResynchronization {
            throw missing.failure
        }
        _ = try await diagnostics.revision(scope: request.scope, generations: request.generations, deadline: deadline)
    }

    public func maintainHistory(_ maintenance: DiagnosticHistoryMaintenance, from snapshot: DiagnosticHistorySnapshot,
                                context: FrozenContext, operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> CommitReceipt? {
        let scope = context.scope
        guard operation.operationID == context.operationID, snapshot.revision.scope == scope,
              snapshot.revision.generations == context.generations else {
            throw DiagnosticHistoryEntry.failure(.staleGeneration, scope: scope)
        }
        _ = try await diagnostics.revision(scope: scope, generations: context.generations, deadline: deadline)
        let now = wallClock()
        guard !context.isExpired(at: now) else { throw DiagnosticHistoryEntry.failure(.deadlineExceeded, scope: scope) }
        let change: DiagnosticHistory.Change
        let approval: DiagnosticsRepository.HistoryApproval
        switch maintenance {
        case .pruneMonthOldErrors:
            guard now.timeIntervalSince1970.isFinite, let monthAgo = calendar.date(byAdding: .month, value: -1, to: now) else {
                throw DiagnosticHistoryEntry.failure(.invalidInput, scope: scope)
            }
            let cutoff = calendar.startOfDay(for: monthAgo)
            let expired = Set(snapshot.history.errors.filter { $0.observedAt <= cutoff }.map(\.id))
            change = .discard(errors: expired, refreshAttempts: [])
            approval = .init(context: context, wallNow: wallClock, request: nil, authorization: nil)
        case .clear(let review, let answer):
            let request = review.request
            guard review.revision == snapshot.revision, request.operation == operation, request.context == context,
                  deadline.instant <= review.decision.deadline.instant,
                  review.errors.isSubset(of: Set(snapshot.history.errors.map(\.id))),
                  review.refreshAttempts.isSubset(of: Set(snapshot.history.refreshAttempts.map(\.id))) else {
                throw DiagnosticHistoryEntry.failure(.staleGeneration, scope: scope)
            }
            let authorization = try review.authorization(for: answer)
            try authorization.validate(request, currentScope: scope, currentGenerations: context.generations,
                consumedDecisionIDs: [], wallClockNow: now, monotonicNow: clock.now())
            change = .discard(errors: review.errors, refreshAttempts: review.refreshAttempts)
            approval = .init(context: context, wallNow: wallClock, request: request, authorization: authorization)
        }
        let remaining = try snapshot.history.applying(change)
        try await requireAcknowledged(removingFrom: snapshot, keeping: remaining, deadline: deadline)
        return try await diagnostics.writeHistory(change, from: snapshot, operation: operation, deadline: deadline, maintenance: approval)
    }

    /// Clearing or evicting an unacknowledged entry could resurrect it on delivery retry.
    /// Check only removed outcomes that are no longer retained by either list.
    private func requireAcknowledged(removingFrom snapshot: DiagnosticHistorySnapshot, keeping next: DiagnosticHistory,
                                     deadline: MonotonicDeadline) async throws {
        let scope = snapshot.revision.scope
        let retained = Set((next.errors + next.refreshAttempts).map(\.id))
        let removed = Set(snapshot.history.errors + snapshot.history.refreshAttempts).filter { !retained.contains($0.id) }
        for entry in removed {
            if Task.isCancelled { throw DiagnosticHistoryEntry.failure(.cancelled, scope: scope) }
            guard !deadline.isExpired(at: clock.now()) else { throw DiagnosticHistoryEntry.failure(.deadlineExceeded, scope: scope) }
            let request = CommittedEventReplayRequest(operationID: entry.id.operation.operationID,
                owner: OperationOwner.owner(for: entry.kind), scope: scope, generations: snapshot.revision.generations, after: .init(rawValue: 0))
            guard let ack = try await outbox.diagnosticsCursor(for: request), ack.rawValue >= entry.id.eventRevision.rawValue else {
                throw DiagnosticHistoryEntry.failure(.unavailable, scope: scope)
            }
        }
    }
}
