/// The P12 workflow may stage through the approved codec and ask M06 to admit the candidate.
/// The owner obtains and consumes consent itself. A caller cannot supply an approval token,
/// choose an existing identity, or bypass the authoritative fingerprint admission.
public protocol IdentityImportPort: Sendable {
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate
    func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID
}
