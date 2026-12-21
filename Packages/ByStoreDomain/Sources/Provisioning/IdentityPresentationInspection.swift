/// Revision-bound M06 observations for the identity screen. Neither observation admits a
/// destination, authorizes an effect or exposes key material to presentation.
public protocol IdentityPresentationInspectionPort: Sendable {
    func inspectKeyTransfer(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityKeyTransferReport
    func inspectCertificateRevocation(_ request: IdentityCertificateRevocationRequest) async throws
}

public struct IdentityKeyTransferReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum KeyState: Hashable, Sendable {
        case transferable
        case intrinsicallyUnsupported
        case missing
        case unavailable
        case ineligibleLifecycle
    }

    public let identity: IdentityReference
    /// The persisted M06 lifecycle as read at the requested revision. It conveys no live signing
    /// or Portal eligibility. Legacy rows may lack this owner binding.
    public let localLifecycle: IdentityLifecycleStatus?
    public let policy: IdentityKeyExportability
    public let keyState: KeyState

    public init(identity: IdentityReference, localLifecycle: IdentityLifecycleStatus?,
                policy: IdentityKeyExportability, keyState: KeyState) {
        self.identity = identity
        self.localLifecycle = localLifecycle
        self.policy = policy
        self.keyState = keyState
    }

    public var description: String { "IdentityKeyTransferReport(<redacted>)" }
    public var debugDescription: String { description }
}
