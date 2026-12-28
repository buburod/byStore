@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Publishes one verified temporary generation through the M12 repository. Files
/// are already prepared under M17 authority. The old generation keeps its own key
/// and holds, including when a publication is interrupted.
@_spi(PrivateStore)
public actor BackupTemporaryPromotion {
    private let plan: BackupPlan
    private let candidate: BackupOwnerRecord
    private let expected: StoreRevision
    private let batchID: UUID
    private let clock: any MonotonicClock
    private let revalidate: @Sendable (Scope, ContextGenerations) async throws -> Void
    private let read: @Sendable (BackupID, MonotonicDeadline) async throws -> BackupOwnerRecord?
    private let publish: @Sendable (BackupOwnerRecord, StoreRevision, UUID, MonotonicDeadline) async throws -> CommitReceipt
    private let readBatch: @Sendable (BackupOwnerRecord, StoreRevision, UUID, MonotonicDeadline) async throws -> CommitReceipt?
    private var submitted = false

    public init(
        plan: BackupPlan, candidate: BackupOwnerRecord, expected: StoreRevision, batchID: UUID, clock: any MonotonicClock,
        revalidate: @escaping @Sendable (Scope, ContextGenerations) async throws -> Void,
        readBackup: @escaping @Sendable (BackupID, MonotonicDeadline) async throws -> BackupOwnerRecord?,
        publish: @escaping @Sendable (BackupOwnerRecord, StoreRevision, UUID, MonotonicDeadline) async throws -> CommitReceipt,
        reconcile: @escaping @Sendable (BackupOwnerRecord, StoreRevision, UUID, MonotonicDeadline) async throws -> CommitReceipt?
    ) {
        self.plan = plan
        self.candidate = candidate
        self.expected = expected
        self.batchID = batchID
        self.clock = clock
        self.revalidate = revalidate
        self.read = readBackup
        self.publish = publish
        self.readBatch = reconcile
    }

    public func promote() async throws -> CommitReceipt {
        let deadline = plan.deadline
        let manifest = try binding()
        try checkpoint(deadline)
        guard !submitted else { throw failure(.staleGeneration) }
        do {
            try await verifyPrevious(deadline)
            try await checkCurrent(deadline)
        } catch { throw normalized(error, fallback: .unavailable) }
        guard !submitted else { throw failure(.staleGeneration) }
        submitted = true

        let receipt: CommitReceipt
        do {
            receipt = try await publish(candidate, expected, batchID, deadline)
        } catch { throw normalized(error, fallback: .unknownOutcome) }
        return try await confirm(receipt, manifest: manifest, deadline: deadline)
    }

    /// The caller can restore this same intent for a bounded readback after
    /// reopening the store. A missing receipt is an unresolved observation.
    public func reconcile(until deadline: MonotonicDeadline) async throws -> CommitReceipt? {
        let manifest = try binding()
        try checkpoint(deadline)
        submitted = true
        do {
            try await checkCurrent(deadline)
            guard let receipt = try await readBatch(candidate, expected, batchID, deadline) else {
                try checkpoint(deadline)
                return nil
            }
            return try await confirm(receipt, manifest: manifest, deadline: deadline)
        } catch { throw normalized(error, fallback: .unknownOutcome) }
    }

    private func binding() throws -> BackupManifest {
        guard plan.request.kind == .manual || plan.request.kind == .deactivate,
              case .backup(let manifest) = candidate.subject,
              candidate.state == .committed, candidate.revision == 1, manifest.completeness == .complete,
              candidate.scope == plan.scope, candidate.generations == plan.generations,
              candidate.origin == plan.operation, candidate.lastMutation == plan.operation,
              manifest.id.recordID == plan.reservedBackupRecordID, manifest.helperNonce == plan.helperNonce,
              manifest.transferRootID == plan.expectedTransferRootID, manifest.helper == plan.helper,
              manifest.installedApplicationID == plan.target.installedApplicationID,
              manifest.installedKey == plan.target.key, manifest.installedRevision == plan.target.revision,
              manifest.originalBundleID == plan.target.originalMainBundleID, manifest.originalPayload == plan.originalPayload,
              manifest.expectedRoots == plan.request.roots, manifest.id.recordID != plan.lastGoodBackup?.id.recordID,
              expected.scope == plan.scope, expected.generations == plan.generations else {
            throw failure(.staleGeneration)
        }
        return manifest
    }

    private func verifyPrevious(_ deadline: MonotonicDeadline) async throws {
        try checkpoint(deadline)
        if let prior = plan.lastGoodBackup {
            let previous = try await read(prior.id, deadline)
            try checkpoint(deadline)
            guard let previous, previous.subject == .backup(prior), previous.state == .committed else {
                throw failure(.staleGeneration)
            }
        }
    }

    private func confirm(_ receipt: CommitReceipt, manifest: BackupManifest, deadline: MonotonicDeadline) async throws -> CommitReceipt {
        do {
            try checkpoint(deadline)
            guard receipt.batchID == batchID, receipt.expectedRevision == expected,
                  receipt.disposition == .committed, receipt.resultingRevision == (try expected.successor()),
                  try await read(manifest.id, deadline) == candidate else {
                throw failure(.unknownOutcome)
            }
            try await verifyPrevious(deadline)
            try await checkCurrent(deadline)
            return receipt
        } catch { throw failure(.unknownOutcome) }
    }

    private func checkCurrent(_ deadline: MonotonicDeadline) async throws {
        try checkpoint(deadline)
        try await revalidate(plan.scope, plan.generations)
        try checkpoint(deadline)
    }

    private func checkpoint(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
    }

    private func normalized(_ error: Error, fallback: FailureCode) -> Failure {
        guard let typed = error as? Failure, typed.scope.map({ $0 == plan.scope }) ?? true,
              typed.operationID.map({ $0 == plan.operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == plan.operation.attemptID }) ?? true else { return failure(fallback) }
        return Failure(classification: typed.classification, operationID: plan.operation.operationID,
                       attemptID: plan.operation.attemptID, scope: plan.scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
            code: code, phase: unknown ? .committing : .validating, retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
    }
}
