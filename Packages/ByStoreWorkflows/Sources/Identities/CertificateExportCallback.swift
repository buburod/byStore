import ByStoreDomain
import Foundation

/// A callback carries the nonce only. The local match also needs the original M06 destination
/// request, which includes the identity revisions, scope, generations, operation and deadline.
public struct CertificateExportCallbackCorrelation: Hashable, Sendable, CustomDebugStringConvertible {
    public let nonce: RequestID
    fileprivate let request: IdentityProtectedDestinationRequest

    /// A match corroborates an existing attempt. M06 and the destination still own readback.
    public func matches(_ received: RequestID, for pending: IdentityProtectedDestinationRequest) -> Bool {
        received == nonce && pending == request
    }

    public var debugDescription: String { "CertificateExportCallbackCorrelation(<redacted>)" }
}

public enum CertificateExportCallbackOutcome: Hashable, Sendable, CustomDebugStringConvertible {
    case confirmed(CertificateExportCallbackCorrelation)
    case refused(Failure)
    case reconciliationRequired(CertificateExportCallbackCorrelation, Failure)

    public var debugDescription: String {
        switch self {
        case .confirmed: "CertificateExportCallbackOutcome(confirmed)"
        case .refused(let failure): "CertificateExportCallbackOutcome(refused, \(failure))"
        case .reconciliationRequired(_, let failure): "CertificateExportCallbackOutcome(reconciliationRequired, \(failure))"
        }
    }
}

/// Uses M06's ordinary protected export. The operation's request ID is the callback nonce.
/// M06 binds the entire operation to the admitted recipient, approval and one-use export lease.
public struct CertificateExportCallback: Sendable {
    private let export: P12IdentityExport

    public init(identities: any IdentityProtectedExportPort, clock: any MonotonicClock) {
        export = P12IdentityExport(identities: identities, clock: clock)
    }

    public func run(
        _ request: IdentityProtectedDestinationRequest, nonce: RequestID, protection: ExportProtection,
        interaction: InteractionPolicy
    ) async -> CertificateExportCallbackOutcome {
        guard request.operation.requestID == nonce, nonce.rawValue != Self.zeroUUID else {
            return .refused(failure(.invalidInput, for: request))
        }
        let correlation = CertificateExportCallbackCorrelation(nonce: nonce, request: request)
        switch await export.run(request, protection: protection, interaction: interaction) {
        case .delivered(let receipt):
            guard receipt.id != Self.zeroUUID, receipt.exportLeaseID != Self.zeroUUID else {
                return .reconciliationRequired(correlation, failure(.unknownOutcome, for: request))
            }
            return .confirmed(correlation)
        case .rejected(let primary):
            guard matchesRequest(primary, request) else {
                return .reconciliationRequired(correlation, failure(.unknownOutcome, for: request))
            }
            return .refused(primary)
        case .reconciliationRequired(let primary):
            if matchesRequest(primary, request), primary.effectCertainty == .unknown || primary.effectCertainty == .partial {
                return .reconciliationRequired(correlation, primary)
            }
            return .reconciliationRequired(correlation, failure(.unknownOutcome, for: request))
        }
    }

    private static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private func matchesRequest(_ failure: Failure, _ request: IdentityProtectedDestinationRequest) -> Bool {
        (failure.operationID == nil || failure.operationID == request.operation.operationID)
            && (failure.attemptID == nil || failure.attemptID == request.operation.attemptID)
            && (failure.scope == nil || failure.scope == request.identity.scope)
    }

    private func failure(_ code: FailureCode, for request: IdentityProtectedDestinationRequest) -> Failure {
        let unknown = code == .unknownOutcome
        return Failure(classification: .init(domain: .security, code: code, phase: unknown ? .committing : .validating,
            retry: unknown ? .afterReconciliation : .never, effectCertainty: unknown ? .unknown : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.identity.scope)
    }
}
