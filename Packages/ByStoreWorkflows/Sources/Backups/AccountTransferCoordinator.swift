@_spi(AccountTransfer) import ByStoreDomain

/// M12 coordinates admission and recovery for one exact protected account import.
@_spi(AccountTransfer)
public struct AccountTransferCoordinator: Sendable {
    private let owner: any AccountTransferLifecyclePort
    private let clock: any MonotonicClock

    public init(owner: any AccountTransferLifecyclePort, clock: any MonotonicClock) {
        self.owner = owner
        self.clock = clock
    }

    public func stage(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        try check(input.deadline, operation: input.operation, scope: input.scope)
        try input.validate(operation: input.operation, scope: input.scope, generations: input.generations, at: clock.now())
        let staged = try await owner.stage(input, format: format, decisions: decisions)
        try validate(staged.reference, for: input)
        guard staged.phase == .pending else { throw failure(.unavailable, operation: input.operation, scope: input.scope) }
        return staged
    }

    public func publish(
        _ pending: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        authenticationDecisions: any DecisionPort,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        try check(deadline, operation: pending.operation, scope: pending.scope)
        if let credential {
            try credential.validate(issuer: .appPresentation, consumer: .accounts, purpose: .accountCredential,
                operation: pending.operation, scope: pending.scope, generations: pending.generations, at: clock.now())
        }
        let published = try await owner.publish(pending, credential: credential, deadline: deadline,
            authenticationDecisions: authenticationDecisions, decisions: decisions)
        try validate(published.reference, against: pending)
        guard published.phase == .published, published.reference.revision > pending.revision else {
            throw failure(.unknownOutcome, operation: pending.operation, scope: pending.scope)
        }
        return published
    }

    public func reconcileStage(
        _ input: ProtectedTransferInput, deadline: MonotonicDeadline
    ) async throws -> AccountTransferStatus? {
        try check(deadline, operation: input.operation, scope: input.scope)
        guard let status = try await owner.reconcileStage(input, deadline: deadline) else { return nil }
        try validate(status.reference, for: input)
        return status
    }

    public func reconcilePublication(
        _ pending: PendingAccountImportReference, deadline: MonotonicDeadline
    ) async throws -> AccountTransferStatus? {
        try check(deadline, operation: pending.operation, scope: pending.scope)
        guard let status = try await owner.reconcilePublication(pending, deadline: deadline) else { return nil }
        try validate(status.reference, against: pending)
        return status
    }

    public func cancel(_ pending: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus {
        try check(deadline, operation: pending.operation, scope: pending.scope)
        let status = try await owner.cancel(pending, deadline: deadline)
        try validate(status.reference, against: pending)
        guard status.phase == .cancelled else { throw failure(.userRejected, operation: pending.operation, scope: pending.scope) }
        return status
    }

    private func validate(_ reference: PendingAccountImportReference, for input: ProtectedTransferInput) throws {
        guard reference.transferID == input.id, reference.operation == input.operation,
              reference.scope == input.scope, reference.generations == input.generations,
              reference.revision > 0 else {
            throw failure(.staleGeneration, operation: input.operation, scope: input.scope)
        }
    }

    private func validate(_ received: PendingAccountImportReference, against expected: PendingAccountImportReference) throws {
        guard received.transferID == expected.transferID, received.candidateID == expected.candidateID,
              received.candidateRevision == expected.candidateRevision, received.operation == expected.operation,
              received.scope == expected.scope, received.generations == expected.generations,
              received.digest == expected.digest, received.revision >= expected.revision else {
            throw failure(.staleGeneration, operation: expected.operation, scope: expected.scope)
        }
    }

    private func check(_ deadline: MonotonicDeadline, operation: OperationIdentity, scope: Scope) throws {
        if Task.isCancelled { throw failure(.cancelled, operation: operation, scope: scope) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, operation: operation, scope: scope) }
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: .committing, retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
