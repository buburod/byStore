@_spi(PrivateStore) import ByStoreDomain

/// Coordinates the scoped M06 and M05 owners. The M17 lifecycle advances before a first
/// submission. Recovery can observe or finish that acquisition without submitting it again.
@_spi(PrivateStore)
public struct CertificateCreation: Sendable {
    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case created(IdentityReference)
        case declined(IdentityLifecycleState, Failure?)
        case recoveryRequired(IdentityLifecycleRecord, Failure?)

        public var description: String { "CertificateCreation.Result(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let custody: any CertificateAcquisitionCustody
    private let portal: any CertificateAcquisitionPortal
    private let clock: any MonotonicClock

    public init(custody: any CertificateAcquisitionCustody, portal: any CertificateAcquisitionPortal, clock: any MonotonicClock) {
        self.custody = custody
        self.portal = portal
        self.clock = clock
    }

    public func prepare(_ request: IdentityAcquisition, signing: SessionLease, name: PortalDisplayName,
        usage: PortalCertificateUsage, configurationScope: SettingScope,
        configurationRevision: ConfigurationRevision) async throws -> IdentityLifecycleRecord {
        try await custody.stageAcquisition(request, session: signing, machineName: name, usage: usage,
            configurationScope: configurationScope, configurationRevision: configurationRevision)
    }

    public func issue(_ prepared: IdentityLifecycleRecord, dispatch: CertificateAcquisitionDispatch,
        request: IdentityAcquisition, signing: SessionLease, mutation: SessionLease, reading: SessionLease) async throws -> Result {
        try check(request, signing: signing, reading: reading)
        try mutation.validate(scope: request.scope, purpose: .portalMutation, at: clock.now())
        guard mutation.reference == signing.reference, request.deadline.instant <= mutation.deadline.instant,
              prepared.state == .resourceOwned, let binding = prepared.acquisitionBinding else {
            throw failure(.staleGeneration, request: request)
        }
        let handedOff = try await custody.advanceAcquisition(prepared, state: .handoffAuthorized,
            dispatch: dispatch, request: request, session: signing)
        let (command, effect) = try handedOff.issuance(subject: request.scope, deadline: request.deadline)
        let receipt: PortalReceipt
        do {
            try check(request, signing: signing, reading: reading)
            receipt = try await portal.submitAcquisition(command, effect: effect,
                configuration: binding.configurationRevision, session: mutation)
        } catch {
            let primary = classified(error, request: request)
            let stopped: IdentityLifecycleState = switch primary.code {
            case .cancelled: .cancelled
            case .deadlineExceeded: .expired
            default: .refused
            }
            // The writer may close this handoff only if M05 proves no claim or a
            // not-dispatched result. A transport error alone cannot release the hold.
            if let closed = try? await custody.advanceAcquisition(handedOff, state: stopped, dispatch: nil,
                request: request, session: signing) {
                return .declined(closed.state, primary)
            }
            return .recoveryRequired(handedOff, primary)
        }
        return await finish(handedOff, command: command, effect: effect, receipt: receipt,
                            configuration: binding.configurationRevision, request: request, signing: signing, reading: reading)
    }

    public func cancel(_ request: IdentityAcquisition, signing: SessionLease) async throws -> Result? {
        guard let record = try await custody.acquisition(request, session: signing) else { return nil }
        if record.state == .terminalConfirmed { return .created(try record.publishedAcquisition()) }
        if !record.state.holdsAcquisition { return .declined(record.state, nil) }
        do {
            let stopped = try await custody.advanceAcquisition(record, state: .cancelled, dispatch: nil,
                request: request, session: signing)
            return .declined(stopped.state, nil)
        } catch {
            return .recoveryRequired(record, classified(error, request: request))
        }
    }

    public func reconcile(_ request: IdentityAcquisition, signing: SessionLease, reading: SessionLease) async throws -> Result? {
        try check(request, signing: signing, reading: reading)
        guard let record = try await custody.acquisition(request, session: signing) else { return nil }
        if record.state == .terminalConfirmed { return .created(try record.publishedAcquisition()) }
        if !record.state.holdsAcquisition { return .declined(record.state, nil) }
        guard let binding = record.acquisitionBinding, binding.dispatch != nil else { return .recoveryRequired(record, nil) }
        let (command, effect) = try record.issuance(subject: request.scope, deadline: request.deadline)
        do {
            let receipt = try await portal.certificateAcquisitionReceipt(command, effect: effect,
                configuration: binding.configurationRevision, session: reading)
            try check(request, signing: signing, reading: reading)
            guard let receipt else {
                let refused = try await custody.advanceAcquisition(record, state: .refused, dispatch: nil,
                    request: request, session: signing)
                return .declined(refused.state, nil)
            }
            return await finish(record, command: command, effect: effect, receipt: receipt,
                configuration: binding.configurationRevision, request: request, signing: signing, reading: reading)
        } catch {
            return .recoveryRequired(record, classified(error, request: request))
        }
    }

    private func finish(_ record: IdentityLifecycleRecord, command: PortalCommand, effect: EffectIntent,
        receipt: PortalReceipt, configuration: ConfigurationRevision, request: IdentityAcquisition,
        signing: SessionLease, reading: SessionLease) async -> Result {
        do {
            try check(request, signing: signing, reading: reading)
            let exact = try PortalReceipt(command: command, effect: effect, effectReceipt: receipt.effectReceipt,
                                          resourceResults: receipt.resourceResults)
            guard exact == receipt else { throw failure(.integrityFailure, request: request) }
            if receipt.requiresReconciliation {
                let state: IdentityLifecycleState = receipt.certainty == .partial ? .outcomePartial : .outcomeUnknown
                guard record.state.permitsAcquisitionTransition(to: state) else { return .recoveryRequired(record, nil) }
                let pending = try await custody.advanceAcquisition(record, state: state, dispatch: nil,
                    request: request, session: signing)
                return .recoveryRequired(pending, nil)
            }
            let material = try await portal.issuedCertificate(command, effect: effect, receipt: receipt,
                configuration: configuration, session: reading)
            try check(request, signing: signing, reading: reading)
            guard material.receipt == receipt else { throw failure(.integrityFailure, request: request) }
            return .created(try await custody.activateAcquisition(record, material: material, request: request, session: signing))
        } catch {
            return .recoveryRequired(record, classified(error, request: request))
        }
    }

    private func check(_ request: IdentityAcquisition, signing: SessionLease, reading: SessionLease) throws {
        try request.validate(session: signing, at: clock.now())
        try reading.validate(scope: request.scope, purpose: .portalRead, at: clock.now())
        guard reading.reference == signing.reference, request.deadline.instant <= reading.deadline.instant else {
            throw failure(.staleGeneration, request: request)
        }
    }

    private func classified(_ error: any Error, request: IdentityAcquisition) -> Failure {
        error as? Failure ?? failure(error is CancellationError ? .cancelled : .unavailable, request: request)
    }

    private func failure(_ code: FailureCode, request: IdentityAcquisition) -> Failure {
        Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .security, code: code,
            phase: .acquiring, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: request.operation.operationID, attemptID: request.operation.attemptID,
            scope: request.scope.scope)
    }
}
