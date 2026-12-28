import ByStoreDomain

/// M12's callback intake for one frozen helper attempt. The injected producer is
/// the authoritative BackupsPort.acceptHelper implementation, including its durable
/// one-use check. This actor fences concurrent ingress for the pending attempt.
public actor BackupResultCallback {
    public nonisolated let plan: BackupPlan
    private let clock: any MonotonicClock
    private let revalidate: @Sendable (BackupPlan) async throws -> Void
    private let consume: @Sendable (HelperResponse) async throws -> HelperReceipt
    private var submitted = false

    public init(
        plan: BackupPlan, clock: any MonotonicClock,
        revalidate: @escaping @Sendable (BackupPlan) async throws -> Void,
        acceptHelper: @escaping @Sendable (HelperResponse) async throws -> HelperReceipt
    ) {
        self.plan = plan
        self.clock = clock
        self.revalidate = revalidate
        self.consume = acceptHelper
    }

    /// The app uses this before reading from the frozen transfer root. A read
    /// does not reserve the callback or establish current ownership.
    public func checkPending() async throws {
        guard !submitted else { throw failure(.staleGeneration) }
        try await checkOwner()
        guard !submitted else { throw failure(.staleGeneration) }
    }

    public func accept(
        _ response: HelperResponse, revalidateIngress: @Sendable () throws -> Void
    ) async throws -> HelperReceipt {
        try await checkPending()
        try revalidateIngress()
        let submittedAt = clock.now()
        _ = try plan.accept(response, at: submittedAt)
        submitted = true

        let receipt: HelperReceipt
        do {
            receipt = try await consume(response)
        } catch let failure as Failure where belongsToPlan(failure) {
            throw failure
        } catch {
            throw uncertain()
        }
        do {
            try await checkOwner()
            try revalidateIngress()
            let expected = try plan.accept(response, at: receipt.acceptedAt)
            guard receipt.acceptedAt >= submittedAt, receipt.acceptedAt <= clock.now(), receipt == expected else {
                throw uncertain()
            }
            return receipt
        } catch {
            // The producer may already have consumed the nonce. Resume through
            // the owner's observation/reconciliation path for this exact attempt.
            throw uncertain()
        }
    }

    private func checkOwner() async throws {
        try checkpoint()
        do {
            try await revalidate(plan)
        } catch {
            try checkpoint()
            if let failure = error as? Failure, belongsToPlan(failure) { throw failure }
            throw failure(.unavailable)
        }
        try checkpoint()
    }

    private func checkpoint() throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !plan.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
    }

    private func belongsToPlan(_ failure: Failure) -> Bool {
        failure.scope == plan.scope && failure.operationID == plan.operation.operationID
            && failure.attemptID == plan.operation.attemptID
    }

    private func failure(_ code: FailureCode) -> Failure {
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .application
        return Failure(classification: .init(domain: domain, code: code, phase: .observing, retry: .never,
            effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
    }

    private func uncertain() -> Failure {
        Failure(classification: .init(domain: .application, code: .unknownOutcome, phase: .submitted,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
    }
}
