import ByStoreDomain

/// The caller selects the exact owner intent. M06 handles consent, dispatch and recovery,
/// including a confirmed remote result that still requires local lifecycle settlement.
public struct CertificateRevocation: Sendable {
    private let identities: any IdentityCertificateRevocationPort

    public init(identities: any IdentityCertificateRevocationPort) {
        self.identities = identities
    }

    public func run(_ request: IdentityCertificateRevocationRequest,
                    interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult {
        try await identities.revokeCertificate(request, interaction: interaction)
    }

    public func reconcile(_ request: IdentityCertificateRevocationRequest,
                          resolution: IdentityCertificateRevocationResolution) async throws
    -> IdentityCertificateRevocationResult {
        try await identities.reconcileCertificateRevocation(request, resolution: resolution)
    }
}
