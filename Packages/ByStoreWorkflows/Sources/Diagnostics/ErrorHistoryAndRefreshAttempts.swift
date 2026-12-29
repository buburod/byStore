@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M18's scoped error and refresh history. Mutations never remove an original operation.
public struct ErrorHistoryAndRefreshAttempts: Sendable {
    public typealias Selection = DiagnosticHistorySelection

    private let store: any DiagnosticHistoryPort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    @_spi(PrivateStore)
    public init(store: any DiagnosticHistoryPort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.clock = clock
        self.wallClock = wallClock
    }

    public func read(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> DiagnosticHistorySnapshot {
        try await store.history(scope: scope, generations: generations, deadline: deadline)
    }

    public func pruneMonthOldErrors(context: FrozenContext, operation: OperationIdentity,
                                    deadline: MonotonicDeadline) async throws -> CommitReceipt? {
        let current = try await read(scope: context.scope, generations: context.generations, deadline: deadline)
        return try await store.maintainHistory(.pruneMonthOldErrors, from: current,
            context: context, operation: operation, deadline: deadline)
    }

    /// The caller presents the exact requested selection. A fresh scoped decision gates every clear.
    public func clear(_ selection: Selection, reviewed: DiagnosticHistorySnapshot, context: FrozenContext,
                      operation: OperationIdentity, deadline: MonotonicDeadline,
                      confirm: @Sendable (Selection, MaintenanceRequest, DecisionRequest) async throws -> DecisionAnswer) async throws -> CommitReceipt? {
        let scope = context.scope
        if Task.isCancelled { throw DiagnosticHistoryEntry.failure(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()), !context.isExpired(at: wallClock()) else {
            throw DiagnosticHistoryEntry.failure(.deadlineExceeded, scope: scope)
        }
        guard let review = try DiagnosticHistoryClearReview(selection: selection, snapshot: reviewed, context: context,
            operation: operation, deadline: deadline) else { return nil }
        let answer: DecisionAnswer
        do {
            answer = try await confirm(review.selection, review.request, review.decision)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw DiagnosticHistoryEntry.failure(error is CancellationError || Task.isCancelled ? .cancelled : .unavailable, scope: scope)
        }
        return try await store.maintainHistory(.clear(review, answer), from: reviewed,
            context: context, operation: operation, deadline: deadline)
    }
}
