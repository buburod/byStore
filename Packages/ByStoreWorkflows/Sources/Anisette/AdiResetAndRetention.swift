@_spi(ProviderRegistryTransfer) import ByStoreDomain
import Foundation

/// Coordinates the requested local reset. M04 owns revocation and drain, M02 owns
/// the header-family CAS, and the M17-backed owner repository publishes the terminal result.
public struct AdiResetAndRetention: Sendable {
    private let state: any ADIResetStatePort
    private let runtime: any ADIResetRuntime
    private let configuration: ConfigurationService
    private let decisions: any DecisionPort
    private let clock: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock

    public init(
        state: any ADIResetStatePort, runtime: any ADIResetRuntime, configuration: ConfigurationService,
        decisions: any DecisionPort, clock: any MonotonicClock,
        wallClock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()
    ) {
        self.state = state
        self.runtime = runtime
        self.configuration = configuration
        self.decisions = decisions
        self.clock = clock
        self.wallClock = wallClock
    }

    public func reset(_ request: ADIResetRequest) async throws -> ADIResetReceipt {
        try check(request)
        switch try await reconcile(request) {
        case .committed(let receipt): return receipt
        case .reserved: throw request.failure(.unknownOutcome, certainty: .unknown)
        case .absent: break
        }
        try check(request)
        guard request.context.interactionPolicy == .foreground else { throw request.failure(.userRejected) }

        let headerPlan = try await previewHeaderReset(request)
        try check(request)
        let decision = try DecisionRequest(id: DecisionID(UUID()), operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, generations: request.context.generations,
            deadline: request.deadline, choices: [.approve, .reject])
        let answer: DecisionAnswer
        do {
            answer = try await decisions.request(ADIResetConsentPrompt(request: decision, reset: request),
                                                 interaction: .foreground)
        } catch {
            throw normalize(error, request: request)
        }
        try check(request)
        let validation = DecisionValidationContext(operationID: request.operation.operationID,
            attemptID: request.operation.attemptID, generations: request.context.generations)
        let choice: DecisionChoice
        do {
            choice = try decision.validate(answer, in: validation, at: clock.now())
        } catch DecisionValidationError.expired {
            throw request.failure(.deadlineExceeded)
        } catch {
            throw request.failure(.staleGeneration)
        }
        guard choice == .approve else { throw request.failure(.userRejected) }

        let authorizedPlan = try headerPlan.map { plan in
            guard plan.requiresExplicitAuthorization else { return plan }
            let approval = try ConfigurationChangeAuthorization(plan: plan, request: decision, answer: answer,
                validationContext: validation, at: clock.now(), expiresAt: request.context.deadline.instant)
            return try plan.authorizing(approval, at: wallClock.now())
        }
        try await checkSavedConfiguration(request)

        let reservation: ADIResetReservation
        do {
            reservation = try await state.reserveReset(request, decisionID: decision.id)
        } catch {
            throw normalize(error, request: request)
        }
        guard reservation.request == request, reservation.decisionID == decision.id else {
            throw request.failure(.unknownOutcome, certainty: .unknown)
        }
        do {
            try check(request)
            let revoked = try await runtime.revokeForReset(request)
            try check(request)
            guard revoked.request == request else { throw request.failure(.staleGeneration) }
            let drained = try await runtime.drainForReset(revoked)
            try check(request)
            guard drained.revocation == revoked else { throw request.failure(.staleGeneration) }
            try await checkSavedConfiguration(request)
            let settingsID: ConfigSnapshotID?
            if let authorizedPlan {
                // M04 already owns this reset's revoke/drain. Persist through M02 once,
                // without dispatching a second generation change for the same header family.
                let saved = try await configuration.commit(authorizedPlan)
                guard saved.id == authorizedPlan.proposedSnapshotID, saved.scope == request.settingsScope else {
                    throw request.failure(.unknownOutcome, certainty: .unknown)
                }
                settingsID = saved.id
            } else {
                settingsID = request.settingsID
            }
            try check(request)
            try await state.publishReset(reservation, drained: drained, settingsID: settingsID)
        } catch {
            // A cancellation or thrown acknowledgment cannot erase a committed owner result.
            // Reconciliation is a read of this attempt and is safe after the observer cancels.
            if let terminal = try? await confirmed(request) { return terminal }
            let primary = normalize(error, request: request)
            let certainty: EffectCertainty = primary.effectCertainty == .unknown ? .unknown : .partial
            throw request.failure(primary.code, certainty: certainty)
        }
        guard let terminal = try await confirmed(request) else {
            throw request.failure(.unknownOutcome, certainty: .unknown)
        }
        return terminal
    }

    public func reconcile(_ request: ADIResetRequest) async throws -> ADIResetReadback {
        try request.validateIdentity()
        do {
            let result = try await state.readReset(request)
            switch result {
            case .absent: break
            case .reserved(let reserved):
                guard reserved.request == request else { throw request.failure(.staleGeneration) }
                try reserved.validateIdentity()
            case .committed(let receipt):
                guard receipt.reservation.request == request else { throw request.failure(.staleGeneration) }
                try receipt.validateIdentity()
            }
            return result
        } catch {
            throw normalize(error, request: request)
        }
    }

    /// The caller can request logical retirement once the terminal reset is known
    /// and any retained ADI has a verified replacement. Physical cleanup is separate.
    public func retire(_ receipt: ADIResetReceipt, deadline: MonotonicDeadline) async throws -> ADIRetirementReceipt {
        let request = receipt.reservation.request
        try receipt.validateIdentity()
        if Task.isCancelled { throw request.failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw request.failure(.deadlineExceeded) }
        do {
            let retired = try await state.retireReset(receipt, deadline: deadline)
            guard retired.reset == receipt else { throw request.failure(.unknownOutcome, certainty: .unknown) }
            return retired
        } catch {
            throw normalize(error, request: request)
        }
    }

    private func confirmed(_ request: ADIResetRequest) async throws -> ADIResetReceipt? {
        let result = try await Task.detached { try await self.reconcile(request) }.value
        if case .committed(let receipt) = result { return receipt }
        return nil
    }

    private func previewHeaderReset(_ request: ADIResetRequest) async throws -> ChangePlan? {
        try await checkSavedConfiguration(request)
        guard request.headers == .remove, let scope = request.settingsScope, let id = request.settingsID else { return nil }
        let resets = try ProviderOverrideField.allCases.map { field in
            SettingChange.reset(SettingIdentity(id: try AnisetteHeaderSettings.settingID(for: field), scope: scope))
        }
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: id, context: request.context, changes: resets)
        return try await configuration.preview(draft, expectedRevision: id.revision.rawValue)
    }

    private func checkSavedConfiguration(_ request: ADIResetRequest) async throws {
        try check(request)
        if let scope = request.settingsScope, let id = request.settingsID {
            let snapshot = try await configuration.snapshot(scope)
            try check(request)
            guard snapshot.id == id, snapshot.scope == scope else { throw request.failure(.staleGeneration) }
        }
    }

    private func check(_ request: ADIResetRequest) throws {
        try request.validateEffect(at: clock.now(), wallTime: wallClock.now())
    }

    private func normalize(_ error: any Error, request: ADIResetRequest) -> Failure {
        let fallback = request.failure(.backendFailure)
        return Failure.normalized(error, as: fallback.classification,
                                  operationID: fallback.operationID, attemptID: fallback.attemptID, scope: fallback.scope)
    }
}
