import ByStoreDomain

/// Adapter for the existing M06 codec and repository. It owns no identity state or consent.
public struct ProtectedIdentityImportPort: IdentityImportPort {
    private let codec: ProtectedPKCS12Codec
    private let identities: IdentitiesRepository

    public init(inputAccess: any VaultSecretInputAccess, identities: IdentitiesRepository) {
        codec = ProtectedPKCS12Codec(inputAccess: inputAccess, identities: identities)
        self.identities = identities
    }

    public func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        try await codec.importCandidate(input)
    }

    public func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID {
        try await identities.commitPKCS12Candidate(candidate, interaction: interaction)
    }
}
