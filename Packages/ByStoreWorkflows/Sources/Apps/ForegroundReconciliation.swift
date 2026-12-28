@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Scoped M11 recovery entry points for the foreground owner. A proposal reports committed facts.
/// Device readback and subsequent dispatch remain with their existing owners.
public struct ForegroundReconciliation: Sendable {
    private let journal: any AppRecoveryJournalPort
    private let decisions: any DecisionPort
    private let clock: any MonotonicClock
    private let wallTime: @Sendable () -> Date
    private let verifiedCheckpoint: @Sendable (OperationSnapshot, MonotonicDeadline) async throws -> SHA256Digest?

    @_spi(PrivateStore)
    public init(
        journal: any AppRecoveryJournalPort, decisions: any DecisionPort, clock: any MonotonicClock,
        wallTime: @escaping @Sendable () -> Date = Date.init,
        verifiedCheckpoint: @escaping @Sendable (OperationSnapshot, MonotonicDeadline) async throws -> SHA256Digest? = { _, _ in nil }
    ) {
        self.journal = journal
        self.decisions = decisions
        self.clock = clock
        self.wallTime = wallTime
        self.verifiedCheckpoint = verifiedCheckpoint
    }

    public func reconcile(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> RecoveryPlan {
        let snapshot = try await snapshot(id, scope: scope, generations: generations, deadline: deadline)
        let unresolved = snapshot.effects.filter(\.isUnresolved)
        let canExecute = !snapshot.plan.context.isExpired(at: wallTime()) && !snapshot.plan.deadline.isExpired(at: clock.now())
        var digest: SHA256Digest?
        let action: RecoveryPlanAction
        switch snapshot.state {
        case .waitingPrerequisites:
            action = .requireUserAction
        case .interrupted:
            if canExecute, !snapshot.cancellationRequested, snapshot.hasIndependentlySettledEffects {
                digest = try await checkpoint(snapshot, deadline: deadline)
            }
            action = digest == nil ? .requireUserAction : .resumeLocalCheckpoint
        case .recoveryRequired where !unresolved.isEmpty:
            action = .reconcileEffects
        case .recoveryRequired:
            action = canExecute && snapshot.plan.parentOperationID == nil && snapshot.permitsAppRecoveryRetry
                ? .startNewAttempt : .requireUserAction
        default:
            throw Self.failure(.invalidInput, operation: id, scope: scope)
        }

        let effectiveDeadline = action == .resumeLocalCheckpoint || action == .startNewAttempt
            ? MonotonicDeadline(instant: min(deadline.instant, snapshot.plan.deadline.instant))
            : deadline
        try check(effectiveDeadline, operation: id, scope: scope)
        let plan = try RecoveryPlan(id: UUID(), snapshot: snapshot, currentScope: scope,
            currentGenerations: generations, action: action, checkpointDigest: digest,
            effectIDs: Set(unresolved.map(\.intent.effectID)), observations: unresolved.compactMap(\.observation),
            receipts: unresolved.compactMap(\.receipt), expiresAt: effectiveDeadline, issuedAt: clock.now())
        try await journal.saveRecoveryProposal(plan)
        try check(effectiveDeadline, operation: id, scope: scope)
        return plan
    }

    /// The M11 owner asks its injected foreground decision port about this exact proposal.
    public func authorize(_ plan: RecoveryPlan, interaction: InteractionPolicy) async throws -> RecoveryAuthorization {
        guard interaction == .foreground, plan.owner == .appManagement, plan.action != .requireUserAction else {
            throw Self.failure(.userRejected, operation: plan.operationID, scope: plan.scope)
        }
        let current = try await currentSnapshot(plan)
        let request = try DecisionRequest(id: .init(plan.id), operationID: plan.operationID,
            attemptID: current.attemptID, generations: plan.generations, deadline: plan.expiresAt,
            choices: [.approve, .reject])
        let answer: DecisionAnswer
        do {
            answer = try await decisions.request(request, interaction: interaction)
        } catch {
            throw Failure.normalized(error, as: Self.failure(.unavailable, operation: plan.operationID, scope: plan.scope).classification)
        }
        _ = try await currentSnapshot(plan)
        let authorization = try await journal.issueRecoveryAuthorization(plan, request: request, answer: answer)
        try authorization.validate(plan: plan, snapshot: current, currentScope: plan.scope,
                                   currentGenerations: plan.generations, at: clock.now())
        return authorization
    }

    public func recover(_ plan: RecoveryPlan, authorization: RecoveryAuthorization) async throws -> OperationHandle {
        let current = try await currentSnapshot(plan)
        try authorization.validate(plan: plan, snapshot: current, currentScope: current.scope,
                                   currentGenerations: current.generations, at: clock.now())
        if plan.action == .resumeLocalCheckpoint {
            guard let digest = try await checkpoint(current, deadline: plan.expiresAt), digest == plan.checkpointDigest else {
                throw Self.failure(.integrityFailure, operation: plan.operationID, scope: plan.scope)
            }
        }
        return try await journal.commitRecovery(plan, authorization: authorization, before: current)
    }

    private func currentSnapshot(_ plan: RecoveryPlan) async throws -> OperationSnapshot {
        guard plan.owner == .appManagement else {
            throw Self.failure(.userRejected, operation: plan.operationID, scope: plan.scope)
        }
        let current = try await snapshot(plan.operationID, scope: plan.scope, generations: plan.generations,
                                         deadline: plan.expiresAt)
        guard current.attemptID == plan.attemptID, current.plan.version == plan.planVersion,
              current.revision == plan.committedRevision else {
            throw Self.failure(.staleGeneration, operation: plan.operationID, scope: plan.scope)
        }
        if plan.action == .resumeLocalCheckpoint || plan.action == .startNewAttempt {
            guard !current.plan.context.isExpired(at: wallTime()), !current.plan.deadline.isExpired(at: clock.now()) else {
                throw Self.failure(.deadlineExceeded, operation: plan.operationID, scope: plan.scope)
            }
        }
        return current
    }

    private func snapshot(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        try check(deadline, operation: id, scope: scope)
        let value = try await journal.recoverySnapshot(id, scope: scope, generations: generations, deadline: deadline)
        try check(deadline, operation: id, scope: scope)
        guard value.operationID == id, value.scope == scope, value.generations == generations else {
            throw Self.failure(.staleGeneration, operation: id, scope: scope)
        }
        try OperationOwner.appManagement.validate(owns: value.plan.kind, operation: value)
        return value
    }

    private func checkpoint(_ snapshot: OperationSnapshot, deadline: MonotonicDeadline) async throws -> SHA256Digest? {
        let digest: SHA256Digest?
        do {
            digest = try await verifiedCheckpoint(snapshot, deadline)
        } catch {
            throw Failure.normalized(error, as: Self.failure(.unavailable, operation: snapshot.operationID,
                                                             scope: snapshot.scope).classification)
        }
        try check(deadline, operation: snapshot.operationID, scope: snapshot.scope)
        return digest
    }

    private func check(_ deadline: MonotonicDeadline, operation: OperationID, scope: Scope) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, operation: operation, scope: scope) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, operation: operation, scope: scope) }
    }

    private static func failure(_ code: FailureCode, operation: OperationID, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .observing, retry: .afterReconciliation, effectCertainty: .unavailable,
            recoveryAction: .reconcileEffect), operationID: operation, scope: scope)
    }
}
