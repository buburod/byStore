import ByStoreDomain

public struct AccountLogoutReport: Sendable {
    public let selection: AccountUnselectionReceipt
    public let results: [AccountLogoutEffect: Result<AccountLogoutEffectReadback, Failure>]

    /// Full logout success requires a matching observation from every responsible owner.
    public func confirmedReceipt() throws -> LogoutReceipt {
        for effect in AccountLogoutEffect.allCases {
            guard let result = results[effect] else {
                throw LogoutRetentionWorkflow.failure(.unavailable, selection.request, afterPublication: true)
            }
            _ = try result.get()
        }
        return try LogoutReceipt(request: selection.request, accountGeneration: selection.accountGeneration,
                                 sessionGeneration: selection.sessionGeneration)
    }
}

/// Coordinates the scoped M03 logout. The local writer and each original owner
/// keep their own authorization, durable state, and recovery evidence.
public struct LogoutRetentionWorkflow: Sendable {
    private let selection: any AccountLogoutSelectionPort
    private let jobs: any AccountLogoutDrainPort
    private let credentials: any AccountLogoutEffectPort
    private let identities: any AccountLogoutEffectPort
    private let provider: any AccountLogoutEffectPort
    private let configuration: any AccountLogoutEffectPort
    private let clock: any MonotonicClock

    public init(
        selection: any AccountLogoutSelectionPort, jobs: any AccountLogoutDrainPort,
        credentials: any AccountLogoutEffectPort, identities: any AccountLogoutEffectPort,
        provider: any AccountLogoutEffectPort, configuration: any AccountLogoutEffectPort, clock: any MonotonicClock
    ) {
        self.selection = selection
        self.jobs = jobs
        self.credentials = credentials
        self.identities = identities
        self.provider = provider
        self.configuration = configuration
        self.clock = clock
    }

    public func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> AccountLogoutReport {
        try request.context.validate(at: clock.now())
        switch try await selection.reconcileLogoutSelection(request) {
        case .committed(let existing):
            return try await report(for: existing, matching: request, dispatch: false)
        case .unresolved:
            throw Self.failure(.unknownOutcome, request)
        case .notStarted:
            try request.context.validate(at: clock.now())
            let committed = try await selection.commitLogoutSelection(request, decisions: decisions, jobs: jobs)
            return try await report(for: committed, matching: request, dispatch: true)
        }
    }

    public func reconcile(_ request: AccountLogoutRequest) async throws -> AccountLogoutReport? {
        switch try await selection.reconcileLogoutSelection(request) {
        case .notStarted: return nil
        case .unresolved: throw Self.failure(.unknownOutcome, request)
        case .committed(let receipt): return try await report(for: receipt, matching: request, dispatch: false)
        }
    }

    private func report(
        for receipt: AccountUnselectionReceipt, matching request: AccountLogoutRequest, dispatch: Bool
    ) async throws -> AccountLogoutReport {
        guard receipt.request == request else { throw Self.failure(.staleGeneration, request) }
        var results: [AccountLogoutEffect: Result<AccountLogoutEffectReadback, Failure>] = [:]
        for effect in AccountLogoutEffect.allCases {
            results[effect] = await settle(effect, after: receipt, dispatch: dispatch)
        }
        return AccountLogoutReport(selection: receipt, results: results)
    }

    private func settle(
        _ effect: AccountLogoutEffect, after receipt: AccountUnselectionReceipt, dispatch: Bool
    ) async -> Result<AccountLogoutEffectReadback, Failure> {
        let owner = authority(for: effect)
        var dispatchFailure: Failure?
        if effect == .credentials && !receipt.credentialCoverageComplete {
            dispatchFailure = Self.failure(.unavailable, receipt.request, afterPublication: true)
        } else if dispatch {
            do {
                try receipt.request.context.validate(at: clock.now())
                try await owner.applyLogoutEffect(effect, after: receipt)
            } catch {
                dispatchFailure = Self.failure((error as? Failure)?.code ?? .unknownOutcome, receipt.request,
                                               afterPublication: true)
            }
        }
        do {
            // Readback is independent of the caller's cancellation. It cannot authorize another effect.
            let observation = try await Task.detached { try await owner.readLogoutEffect(effect, after: receipt) }.value
            guard let observation else {
                return .failure(dispatchFailure ?? Self.failure(.unknownOutcome, receipt.request, afterPublication: true))
            }
            guard observation.selection == receipt, observation.effect == effect,
                  observation.confirmed == effect.choice(in: receipt.request.retention) else {
                return .failure(Self.failure(.staleGeneration, receipt.request, afterPublication: true))
            }
            return .success(observation)
        } catch {
            return .failure(dispatchFailure ?? Self.failure(.unknownOutcome, receipt.request, afterPublication: true))
        }
    }

    private func authority(for effect: AccountLogoutEffect) -> any AccountLogoutEffectPort {
        switch effect {
        case .credentials: credentials
        case .signingIdentities: identities
        case .providerState: provider
        case .anisetteHeaders, .sideSignHeaders: configuration
        }
    }

    fileprivate static func failure(
        _ code: FailureCode, _ request: AccountLogoutRequest, afterPublication: Bool = false
    ) -> Failure {
        let context = request.context
        let certainty: EffectCertainty = code == .unknownOutcome ? .unknown : afterPublication ? .partial : .unavailable
        let reconcile = afterPublication || code == .unknownOutcome
        return Failure(classification: FailureClassification(domain: .authentication, code: code,
            phase: .observing, retry: reconcile ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: reconcile ? .reconcileEffect : .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope.scope)
    }
}
