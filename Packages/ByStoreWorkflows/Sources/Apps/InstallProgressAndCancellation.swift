@_spi(PrivateStore) import ByStoreDomain

/// M11's scoped observation and explicit cancellation. Only M17 publishes committed events;
/// the owner of the running attempt stops new work and retains its borrows until they drain.
public struct InstallProgressAndCancellation: Sendable {
    private let journal: any AppOperationProgressJournalPort
    private let clock: any MonotonicClock
    private let requestStop: @Sendable (OperationIdentity) async -> Void
    private let awaitDrain: @Sendable (OperationIdentity) async throws -> Void

    @_spi(PrivateStore)
    public init(
        journal: any AppOperationProgressJournalPort,
        clock: any MonotonicClock,
        requestStop: @escaping @Sendable (OperationIdentity) async -> Void,
        awaitDrain: @escaping @Sendable (OperationIdentity) async throws -> Void
    ) {
        self.journal = journal
        self.clock = clock
        self.requestStop = requestStop
        self.awaitDrain = awaitDrain
    }

    public func snapshot(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        try check(deadline, id: id, scope: scope)
        let current = try await journal.recoverySnapshot(id, scope: scope, generations: generations, deadline: deadline)
        try check(deadline, id: id, scope: scope)
        guard current.operationID == id, OperationOwner.owner(for: current.plan.kind) == .appManagement,
              current.scope == scope, current.generations == generations else {
            throw Self.failure(.staleGeneration, id: id, scope: scope)
        }
        return current
    }

    public func events(
        _ id: OperationID, after cursor: EventSequence, scope: Scope, generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try check(deadline, id: id, scope: scope)
        return try await journal.progressEvents(id, scope: scope, generations: generations,
                                                after: cursor, deadline: deadline)
    }

    /// The user's cancellation request has its own deadline. An expired operation can still
    /// be stopped. Signal the exact running attempt only after the request is durable.
    public func cancel(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> CancelDisposition {
        let before = try await snapshot(id, scope: scope, generations: generations, deadline: deadline)
        switch before.state {
        case .created:
            _ = try await commit(before, to: .cancelled, evidence: .cancelledBeforeStart, deadline: deadline)
        case .queued, .waitingPrerequisites:
            _ = try await commit(before, to: .cancelled, evidence: .cancellationRequested, deadline: deadline)
        case .interrupted:
            _ = try await commit(before, to: .cancelled, evidence: .cancelledWithoutExternalEffects, deadline: deadline)
        case .running:
            let recorded = try await commit(before, to: .cancelling, evidence: .cancellationRequested, deadline: deadline)
            await requestStop(Self.identity(of: recorded))
            return .awaitingUninterruptibleCall
        case .cancelling:
            // A previous caller may have lost the receipt. The exact attempt can be signaled
            // again without a new journal event or native dispatch.
            await requestStop(Self.identity(of: before))
            return .awaitingUninterruptibleCall
        case .recoveryRequired:
            throw Self.failure(.unknownOutcome, id: id, scope: scope, attempt: before.attemptID)
        case .cancelled, .failed, .succeeded:
            return .alreadyTerminal
        }
        return .accepted
    }

    /// The owner waits for the exact attempt's work and cleanup boundary before recording a
    /// drain. Completion of a worker alone does not establish an external effect or rollback.
    @_spi(PrivateStore)
    public func finishCancellation(
        _ attempt: OperationIdentity, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        let before = try await cancellationSnapshot(attempt, scope: scope, generations: generations, deadline: deadline)
        if before.state.isTerminal || before.state == .recoveryRequired { return before }

        do {
            try await awaitDrain(attempt)
        } catch {
            let classification = Self.failure(.unavailable, id: attempt.operationID, scope: scope).classification
            throw Failure.normalized(error, as: classification, operationID: attempt.operationID,
                                     attemptID: attempt.attemptID, scope: scope)
        }
        let current = try await cancellationSnapshot(attempt, scope: scope, generations: generations, deadline: deadline)
        if current.state.isTerminal || current.state == .recoveryRequired { return current }
        if current.effects.contains(where: \.isUnresolved) {
            return try await commit(current, to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown),
                                    deadline: deadline)
        }
        if current.effects.contains(where: { $0.certainty == .partial }) {
            return try await commit(current, to: .recoveryRequired, evidence: .uncertainOutcome(.partialEffect),
                                    deadline: deadline)
        }
        return try await commit(current, to: .cancelled, evidence: .callsDrained, deadline: deadline)
    }

    private func cancellationSnapshot(
        _ attempt: OperationIdentity, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        let current = try await snapshot(attempt.operationID, scope: scope, generations: generations, deadline: deadline)
        guard Self.identity(of: current) == attempt, current.cancellationRequested,
              current.state == .cancelling || current.state.isTerminal || current.state == .recoveryRequired else {
            throw Self.failure(.staleGeneration, id: attempt.operationID, scope: scope, attempt: attempt.attemptID)
        }
        return current
    }

    private func commit(
        _ before: OperationSnapshot, to state: OperationState, evidence: OperationTransitionEvidence,
        deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        try check(deadline, id: before.operationID, scope: before.scope)
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: .transition(to: state, evidence: evidence))
        let next = try OperationReducer().reduce(before, event)
        let expected = try CommittedOperationEvent(before: before, event: event, committedSnapshot: next)
        let command = next.state.isTerminal
            ? JournalCommand.commitOutcome(event: expected, installedState: nil)
            : .transition(before: before, event: event, committedSnapshot: next)
        let receipt = try await journal.commitCancellation(command, deadline: deadline)
        switch receipt.outcome {
        case .transitioned(expected) where !next.state.isTerminal,
             .outcomeCommitted(expected, installedState: nil) where next.state.isTerminal:
            break
        case .unknown(let failure):
            throw failure
        default:
            throw Self.failure(.integrityFailure, id: before.operationID, scope: before.scope, attempt: before.attemptID)
        }
        return next
    }

    private func check(_ deadline: MonotonicDeadline, id: OperationID, scope: Scope) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, id: id, scope: scope) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, id: id, scope: scope) }
    }

    private static func identity(of snapshot: OperationSnapshot) -> OperationIdentity {
        OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                          parentOperationID: snapshot.plan.parentOperationID, requestID: snapshot.plan.requestID)
    }

    private static func failure(_ code: FailureCode, id: OperationID, scope: Scope, attempt: AttemptID? = nil) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .observing, retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none), operationID: id, attemptID: attempt, scope: scope)
    }
}
