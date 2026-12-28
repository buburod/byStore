@_spi(AccountTransfer) import ByStoreDomain
import Foundation

/// M12 selects the account transfer format and verifies the owner receipts.
/// The encrypted stage uses the existing BSTX codec under M17 protection. Its
/// material is supplied by the owning ports. Workflows handles only capabilities.
@_spi(AccountTransfer)
public struct AccountBackupExportImport: Sendable {
    private let imports: AccountTransferCoordinator
    private let clock: any MonotonicClock
    private let revalidateExport: @Sendable (VaultScope) async throws -> Void
    private let stageBSTXAccount: @Sendable (VaultScope, ExportProtection, UUID) async throws -> ExportLease

    public init(
        imports: AccountTransferCoordinator, clock: any MonotonicClock,
        revalidateExport: @escaping @Sendable (VaultScope) async throws -> Void,
        stageBSTXAccount: @escaping @Sendable (VaultScope, ExportProtection, UUID) async throws -> ExportLease
    ) {
        self.imports = imports
        self.clock = clock
        self.revalidateExport = revalidateExport
        self.stageBSTXAccount = stageBSTXAccount
    }

    /// The owner revalidates the frozen account revision and approved associations
    /// on reentry. This creates a staged lease for the existing M17 handoff.
    public func prepareExport(
        _ protection: ExportProtection, authorization: VaultScope, handoffID: UUID
    ) async throws -> ExportLease {
        let operation = authorization.operation
        let scope = authorization.scope
        let generations = authorization.generations
        try checkpoint(operation, scope, authorization.deadline)
        guard authorization.owner == .accountTransfer, authorization.allowedActions.contains(.export),
              authorization.allowedPurposes.contains(.accountTransfer), scope.accountID != nil, generations.account != nil,
              scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              (scope.teamID != nil) == (generations.team != nil),
              protection.owner == .accountTransfer, protection.purpose == .accountTransfer,
              protection.format == .accountTransfer, protection.mode == .encrypted, protection.requiresPassphrase else {
            throw failure(.userRejected, operation, scope)
        }
        do {
            try protection.validate(operation: operation, scope: scope, generations: generations, at: clock.now())
            try await revalidateExport(authorization)
            try checkpoint(operation, scope, authorization.deadline)
            try protection.validate(operation: operation, scope: scope, generations: generations, at: clock.now())
        } catch {
            try checkpoint(operation, scope, authorization.deadline)
            if error is CancellationError { throw failure(.cancelled, operation, scope) }
            throw correlated(error, operation, scope, otherwise: .unavailable)
        }

        let lease: ExportLease
        do {
            lease = try await stageBSTXAccount(authorization, protection, handoffID)
        } catch {
            throw correlated(error, operation, scope, otherwise: .unknownOutcome)
        }
        do {
            try checkpoint(operation, scope, authorization.deadline)
            try await revalidateExport(authorization)
            try checkpoint(operation, scope, authorization.deadline)
            try lease.validate(owner: .accountTransfer, protection: protection, handoffID: handoffID,
                               operation: operation, scope: scope, generations: generations, at: clock.now())
            guard lease.deadline.instant <= authorization.deadline.instant else {
                throw failure(.unknownOutcome, operation, scope)
            }
            return lease
        } catch {
            // The protected stage can already exist. Preserve the original
            // operation for the owner to reconcile and retire that exact output.
            throw failure(.unknownOutcome, operation, scope)
        }
    }

    /// Format selection is explicit. Both paths stage a pending candidate through
    /// the same owner lifecycle, which separately authorizes publication.
    public func stageImport(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        let status: AccountTransferStatus
        do {
            status = try await imports.stage(input, format: format, decisions: decisions)
        } catch {
            throw correlated(error, input.operation, input.scope, otherwise: .unknownOutcome)
        }
        guard !Task.isCancelled, !input.deadline.isExpired(at: clock.now()) else {
            throw failure(.unknownOutcome, input.operation, input.scope)
        }
        return status
    }

    private func checkpoint(_ operation: OperationIdentity, _ scope: Scope, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, operation, scope) }
    }

    private func correlated(
        _ error: Error, _ operation: OperationIdentity, _ scope: Scope, otherwise code: FailureCode
    ) -> Failure {
        guard let typed = error as? Failure,
              typed.operationID.map({ $0 == operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == operation.attemptID }) ?? true,
              typed.scope.map({ $0 == scope }) ?? true else { return failure(code, operation, scope) }
        return Failure(classification: typed.classification, operationID: operation.operationID,
                       attemptID: operation.attemptID, scope: scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .security
        return Failure(classification: .init(domain: domain, code: code, phase: unknown ? .packaged : .validating,
            retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
