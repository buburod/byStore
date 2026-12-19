import ByStoreDomain

/// A delivery receipt proves the completed handoff. Uncertain delivery must be reconciled
/// through M06 and never retried by this workflow.
public enum P12IdentityExportOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case delivered(IdentityProtectedHandoffReceipt)
    case rejected(Failure)
    case reconciliationRequired(Failure)

    public var description: String {
        switch self {
        case .delivered: "P12IdentityExportOutcome(delivered)"
        case .rejected(let failure): "P12IdentityExportOutcome(rejected, \(failure))"
        case .reconciliationRequired(let failure): "P12IdentityExportOutcome(reconciliationRequired, \(failure))"
        }
    }
    public var debugDescription: String { description }
}

/// Coordinates a portable export without handling keys, passwords or output bytes. M06 owns
/// admission, consent, lease consumption and the durable result. Key-copy has separate consent.
public struct P12IdentityExport: Sendable {
    private let identities: any IdentityProtectedExportPort
    private let clock: any MonotonicClock

    public init(identities: any IdentityProtectedExportPort, clock: any MonotonicClock) {
        self.identities = identities
        self.clock = clock
    }

    public func run(_ request: IdentityProtectedDestinationRequest, protection: ExportProtection,
                    interaction: InteractionPolicy) async -> P12IdentityExportOutcome {
        await ProtectedIdentityTransfer(identities: identities, clock: clock)
            .run(request, protection: protection, interaction: interaction, purpose: .portableExport)
    }
}

/// Shared orchestration only. M06 owns admission, consumption and durable handoff.
struct ProtectedIdentityTransfer: Sendable {
    let identities: any IdentityProtectedExportPort
    let clock: any MonotonicClock

    func run(_ request: IdentityProtectedDestinationRequest, protection: ExportProtection,
             interaction: InteractionPolicy, purpose: IdentityProtectedTransferPurpose) async -> P12IdentityExportOutcome {
        var submitted = false
        do {
            try request.validate(at: clock.now())
            guard request.purpose == purpose, protection.owner == .identities,
                  protection.purpose == purpose.protectionPurpose, protection.mode == .encrypted,
                  protection.destination == request.destination, protection.recipientID == request.recipientID,
                  protection.format == .pkcs12Identity, protection.requiresPassphrase,
                  protection.passphrase != nil else { throw failure(.invalidInput, request) }
            let admission = try await identities.admitProtectedDestination(request)
            try request.validate(at: clock.now())
            guard admission.request == request else { throw failure(.staleGeneration, request) }
            let approved = try await identities.authorizeProtectedTransfer(admission, protection: protection, interaction: interaction)
            try request.validate(at: clock.now())
            guard approved.destinationAdmission == admission, approved.protection == protection else {
                throw failure(.staleGeneration, request)
            }
            submitted = true
            let receipt = try await identities.transferProtectedIdentity(approved)
            guard receipt.identity == request.identity, receipt.operation == request.operation,
                  receipt.purpose == purpose, receipt.destination == request.destination,
                  receipt.recipientID == request.recipientID else {
                return .reconciliationRequired(failure(.unknownOutcome, request))
            }
            // A confirmed handoff remains confirmed even if cancellation arrives after return.
            return .delivered(receipt)
        } catch {
            let primary = (error as? Failure) ?? failure(error is CancellationError ? .cancelled : .backendFailure, request)
            if primary.code == .unknownOutcome || primary.code == .partialEffect
                || primary.effectCertainty == .unknown || primary.effectCertainty == .partial
                || (submitted && !(error is Failure)) {
                return .reconciliationRequired(primary)
            }
            return .rejected(primary)
        }
    }

    private func failure(_ code: FailureCode, _ request: IdentityProtectedDestinationRequest) -> Failure {
        Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .security,
            code: code, phase: .validating, retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .unknownOutcome ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.identity.scope)
    }
}
