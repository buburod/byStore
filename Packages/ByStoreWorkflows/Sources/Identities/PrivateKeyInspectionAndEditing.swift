import ByStoreDomain

/// A protected key-copy is delivered only to an M06-admitted recipient.
public enum ProtectedPrivateKeyCopyOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case delivered(IdentityProtectedHandoffReceipt)
    case rejected(Failure)
    case reconciliationRequired(Failure)

    public var description: String {
        switch self {
        case .delivered: "ProtectedPrivateKeyCopyOutcome(delivered)"
        case .rejected(let failure): "ProtectedPrivateKeyCopyOutcome(rejected, \(failure))"
        case .reconciliationRequired(let failure): "ProtectedPrivateKeyCopyOutcome(reconciliationRequired, \(failure))"
        }
    }
    public var debugDescription: String { description }
}

/// Coordinates a protected copy without exposing key material to presentation.
public struct PrivateKeyInspectionAndEditing: Sendable {
    private let identities: any IdentityProtectedExportPort
    private let clock: any MonotonicClock

    public init(identities: any IdentityProtectedExportPort, clock: any MonotonicClock) {
        self.identities = identities
        self.clock = clock
    }

    public func copy(_ request: IdentityProtectedDestinationRequest, protection: ExportProtection,
                     interaction: InteractionPolicy) async -> ProtectedPrivateKeyCopyOutcome {
        let result = await ProtectedIdentityTransfer(identities: identities, clock: clock)
            .run(request, protection: protection, interaction: interaction, purpose: .protectedKeyCopy)
        switch result {
        case .delivered(let receipt): return .delivered(receipt)
        case .rejected(let failure): return .rejected(failure)
        case .reconciliationRequired(let failure): return .reconciliationRequired(failure)
        }
    }
}
