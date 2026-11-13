import Foundation

private enum IdentityContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .security,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func rejected(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.userRejected, domain: .userInteraction, operation: operation, scope: scope)
    }
}

private func isSafeIdentityTeam(_ value: AppleTeamID) -> Bool {
    let bytes = value.rawValue.utf8
    return (1...128).contains(bytes.count) && bytes.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
    }
}

private func protectedIdentityScope(
    installationID: InstallationID,
    owner: KeyOwnerScope
) throws -> Scope {
    switch owner {
    case .installation(let ownerInstallationID):
        guard ownerInstallationID == installationID else {
            throw IdentityContractFailure.stale()
        }
        return try Scope(installationID: installationID)
    case .account(let accountID):
        return try Scope(installationID: installationID, accountID: accountID)
    case .team(let accountTeam):
        return try Scope(
            installationID: installationID,
            accountID: accountTeam.accountID,
            teamID: accountTeam.appleTeamID
        )
    }
}

private func validateKeyOwner(
    _ owner: KeyOwnerScope,
    signingKey: SigningIdentityKey,
    scope: Scope
) throws {
    switch owner {
    case .installation(let installationID):
        guard installationID == scope.installationID,
              signingKey.accountTeam == nil else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    case .account(let accountID):
        guard signingKey.accountTeam.map({ $0.accountID == accountID }) ?? true,
              scope.accountID == nil || scope.accountID == accountID else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    case .team(let accountTeam):
        guard isSafeIdentityTeam(accountTeam.appleTeamID),
              signingKey.accountTeam == accountTeam,
              scope.accountID == nil || scope.accountID == accountTeam.accountID,
              scope.teamID == nil || scope.teamID == accountTeam.appleTeamID else {
            throw IdentityContractFailure.stale(scope: scope)
        }
    }
}

private func validateIdentityKeyOwnerBinding(
    _ owner: KeyOwnerScope,
    signingKey: SigningIdentityKey,
    generations: ContextGenerations
) throws {
    switch owner {
    case .installation:
        guard signingKey.accountTeam == nil,
              generations.account == nil,
              generations.session == nil,
              generations.team == nil else { throw IdentityContractFailure.invalid() }
    case .account(let accountID):
        guard signingKey.accountTeam.map({ $0.accountID == accountID }) ?? true,
              generations.account != nil,
              generations.session == nil,
              (signingKey.accountTeam?.appleTeamID == nil) == (generations.team == nil) else {
            throw IdentityContractFailure.invalid()
        }
    case .team(let accountTeam):
        guard isSafeIdentityTeam(accountTeam.appleTeamID),
              signingKey.accountTeam == accountTeam,
              generations.account != nil,
              generations.session == nil,
              generations.team != nil else { throw IdentityContractFailure.invalid() }
    }
}

public struct IdentityRevision: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw IdentityContractFailure.invalid() }
        self.rawValue = rawValue
    }
}

public enum IdentityUse: String, CaseIterable, Hashable, Sendable {
    case appleService
    case localSigning
}

/// A caller-selected policy. It records requirements; constructing it is not evidence that
/// the identity satisfies those requirements.
public struct IdentityPolicy: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRevocationEvidenceAgeSeconds: UInt64 = 365 * 24 * 60 * 60

    public let use: IdentityUse
    public let requiresTrustedIssuer: Bool
    public let requiresPositiveRevocationEvidence: Bool
    public let maximumRevocationEvidenceAgeSeconds: UInt64?

    public init(
        use: IdentityUse,
        requiresTrustedIssuer: Bool,
        requiresPositiveRevocationEvidence: Bool,
        maximumRevocationEvidenceAgeSeconds: UInt64?
    ) throws {
        guard (requiresPositiveRevocationEvidence == (maximumRevocationEvidenceAgeSeconds != nil)),
              maximumRevocationEvidenceAgeSeconds.map({ (1...Self.maximumRevocationEvidenceAgeSeconds).contains($0) }) ?? true else {
            throw IdentityContractFailure.invalid()
        }
        self.use = use
        self.requiresTrustedIssuer = requiresTrustedIssuer
        self.requiresPositiveRevocationEvidence = requiresPositiveRevocationEvidence
        self.maximumRevocationEvidenceAgeSeconds = maximumRevocationEvidenceAgeSeconds
    }

    public func validate(_ report: IdentityReport, at now: Date) throws {
        let lifecycleAllowsUse: Bool
        switch (use, report.lifecycleStatus) {
        case (.appleService, .active), (.localSigning, .active), (.localSigning, .retainedLocalOnly):
            lifecycleAllowsUse = true
        default:
            lifecycleAllowsUse = false
        }
        guard lifecycleAllowsUse,
              report.keyAvailability == .available,
              report.keyCorrespondence == .verified,
              report.certificate.validity.notBefore <= now,
              now < report.certificate.validity.notAfter,
              report.observedAt <= now else {
            throw IdentityContractFailure.stale(scope: report.scope)
        }
        if use == .appleService, report.signingKey.accountTeam == nil {
            throw IdentityContractFailure.stale(scope: report.scope)
        }
        if requiresTrustedIssuer, report.certificate.issuerTrust != .trusted {
            throw IdentityContractFailure.invalid(scope: report.scope)
        }
        if requiresPositiveRevocationEvidence {
            guard report.certificate.revocation.status == .good,
                  report.certificate.revocation.evidenceLevel != nil,
                  report.certificate.revocation.evidenceLevel != .claim,
                  let observedAt = report.certificate.revocation.observedAt,
                  let maximumAge = maximumRevocationEvidenceAgeSeconds,
                  observedAt <= now,
                  now.timeIntervalSince(observedAt) <= TimeInterval(maximumAge) else {
                throw IdentityContractFailure.stale(scope: report.scope)
            }
        }
    }

    public var description: String { "IdentityPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

/// A frozen certificate/key selection. Exact certificate and key fingerprints are both required;
/// neither a serial number nor a certificate by itself grants signing authority.
public struct IdentitySelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let keyGenerations: ContextGenerations
    public let policy: IdentityPolicy

    public init(
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        keyOwner: KeyOwnerScope,
        keyGenerations: ContextGenerations,
        policy: IdentityPolicy
    ) throws {
        try validateIdentityKeyOwnerBinding(
            keyOwner,
            signingKey: signingKey,
            generations: keyGenerations
        )
        self.identityID = identityID
        self.signingKey = signingKey
        self.keyOwner = keyOwner
        self.keyGenerations = keyGenerations
        self.policy = policy
    }

    public func validate(context: FrozenContext) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(scope: context.scope)
        }
        try validateKeyOwner(keyOwner, signingKey: signingKey, scope: context.scope)
        if let accountID = context.scope.accountID {
            let identityAccountID: AccountID?
            switch keyOwner {
            case .installation:
                identityAccountID = nil
            case .account(let ownerAccountID):
                identityAccountID = ownerAccountID
            case .team(let accountTeam):
                identityAccountID = accountTeam.accountID
            }
            guard identityAccountID == accountID else {
                throw IdentityContractFailure.stale(scope: context.scope)
            }
        }
        if let teamID = context.scope.teamID,
           signingKey.accountTeam?.appleTeamID != teamID {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if let accountGeneration = context.generations.account,
           keyGenerations.account != accountGeneration {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if let teamGeneration = context.generations.team,
           keyGenerations.team != teamGeneration {
            throw IdentityContractFailure.stale(scope: context.scope)
        }
        if policy.use == .appleService {
            guard let accountTeam = signingKey.accountTeam,
                  context.scope.accountID == accountTeam.accountID,
                  context.scope.teamID == accountTeam.appleTeamID,
                  context.generations.account != nil,
                  context.generations.session != nil,
                  context.generations.team != nil else {
                throw IdentityContractFailure.stale(scope: context.scope)
            }
        }
    }

    public var description: String { "IdentitySelection(<redacted>)" }
    public var debugDescription: String { description }
}

public struct IdentityAcquisition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let keyOwner: KeyOwnerScope
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        keyOwner: KeyOwnerScope,
        deadline: MonotonicDeadline
    ) throws {
        guard let teamID = scope.teamID, isSafeIdentityTeam(teamID) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        switch keyOwner {
        case .account(let accountID) where accountID == scope.accountID:
            break
        case .team(let accountTeam) where accountTeam.accountID == scope.accountID
            && accountTeam.appleTeamID == teamID:
            break
        default:
            throw IdentityContractFailure.stale(operation: operation, scope: scope.scope)
        }
        self.operation = operation
        self.scope = scope
        self.keyOwner = keyOwner
        self.deadline = deadline
    }

    public func validate(session: SessionLease, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .signingIdentity, at: now)
        guard deadline.instant <= session.deadline.instant else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "IdentityAcquisition(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CertificateValidity: Hashable, Sendable {
    public let notBefore: Date
    public let notAfter: Date

    public init(notBefore: Date, notAfter: Date) throws {
        guard notBefore.timeIntervalSince1970.isFinite,
              notAfter.timeIntervalSince1970.isFinite,
              notBefore < notAfter else { throw IdentityContractFailure.invalid() }
        self.notBefore = notBefore
        self.notAfter = notAfter
    }

    public func contains(_ date: Date) -> Bool {
        notBefore <= date && date < notAfter
    }
}

/// Bounded X.509 name text for display and inspection. It is not a trust decision.
public struct CertificateDistinguishedName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard !rawValue.isEmpty,
              rawValue.utf8.count <= 512,
              !rawValue.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw IdentityContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "CertificateDistinguishedName(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityKeyAvailability: String, CaseIterable, Hashable, Sendable {
    case available
    case missing
    case locked
    case unknown
}

/// Owner observation of signing-identity lifecycle, separate from certificate trust and key
/// availability. A retained identity is usable locally only under an explicit local policy.
public enum IdentityLifecycleStatus: String, CaseIterable, Hashable, Sendable {
    case active
    case retainedLocalOnly
    case unavailable
    case revoked
    case expired
    case deleted
    case unknown
}

public enum IdentityKeyCorrespondence: String, CaseIterable, Hashable, Sendable {
    case verified
    case mismatch
    case unknown
}

public enum IdentityIssuerTrust: String, CaseIterable, Hashable, Sendable {
    case trusted
    case untrusted
    case unknown
}

public enum CertificateRevocationStatus: String, CaseIterable, Hashable, Sendable {
    case good
    case revoked
    case unknown
    case unavailable
}

/// Redacted evidence metadata only; raw OCSP, certificate and backend responses remain outside Domain.
public struct CertificateRevocationEvidence: Hashable, Sendable {
    public let status: CertificateRevocationStatus
    public let evidenceLevel: EvidenceLevel?
    public let observedAt: Date?

    public init(
        status: CertificateRevocationStatus,
        evidenceLevel: EvidenceLevel?,
        observedAt: Date?
    ) throws {
        let hasObservation = evidenceLevel != nil && observedAt != nil
        let requiresObservation = status == .good || status == .revoked
        let hasNoObservation = evidenceLevel == nil && observedAt == nil
        guard (requiresObservation && hasObservation) || (!requiresObservation && hasNoObservation) else {
            throw IdentityContractFailure.invalid()
        }
        if let observedAt, !observedAt.timeIntervalSince1970.isFinite {
            throw IdentityContractFailure.invalid()
        }
        self.status = status
        self.evidenceLevel = evidenceLevel
        self.observedAt = observedAt
    }
}

/// Public certificate metadata stays distinct from the private-key reference and signing-identity
/// binding. Certificate DER bytes remain protected in the owning adapter.
public struct CertificateMetadata: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let certificateID: CertificateID
    public let publicKeyFingerprint: PublicKeyFingerprint
    public let subject: CertificateDistinguishedName?
    public let issuer: CertificateDistinguishedName?
    public let teamClaim: AccountTeamKey?
    public let remoteCertificateID: AppleResourceID?
    public let validity: CertificateValidity
    public let issuerTrust: IdentityIssuerTrust
    public let revocation: CertificateRevocationEvidence

    public init(
        certificateID: CertificateID,
        publicKeyFingerprint: PublicKeyFingerprint,
        subject: CertificateDistinguishedName?,
        issuer: CertificateDistinguishedName?,
        teamClaim: AccountTeamKey?,
        remoteCertificateID: AppleResourceID?,
        validity: CertificateValidity,
        issuerTrust: IdentityIssuerTrust,
        revocation: CertificateRevocationEvidence
    ) throws {
        if let teamClaim, !isSafeIdentityTeam(teamClaim.appleTeamID) {
            throw IdentityContractFailure.invalid()
        }
        if let remoteCertificateID {
            let bytes = remoteCertificateID.rawValue.utf8
            guard (1...128).contains(bytes.count), bytes.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
            }) else {
                throw IdentityContractFailure.invalid()
            }
        }
        self.certificateID = certificateID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.subject = subject
        self.issuer = issuer
        self.teamClaim = teamClaim
        self.remoteCertificateID = remoteCertificateID
        self.validity = validity
        self.issuerTrust = issuerTrust
        self.revocation = revocation
    }

    public var description: String { "CertificateMetadata(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileMembershipStatus: String, CaseIterable, Hashable, Sendable {
    case unknown
    case none
    case present
}

/// M07 profile references are observations, never an authorization decision owned by M06.
public struct IdentityProfileMembership: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumProfiles = 256

    public let status: ProfileMembershipStatus
    public let profileIDs: [ProfileID]

    public init(status: ProfileMembershipStatus, profileIDs: [ProfileID]) throws {
        guard profileIDs.count <= Self.maximumProfiles,
              Set(profileIDs).count == profileIDs.count,
              (status == .present) == !profileIDs.isEmpty,
              status != .unknown || profileIDs.isEmpty else {
            throw IdentityContractFailure.invalid()
        }
        self.status = status
        self.profileIDs = profileIDs.sorted { $0.digest.hex < $1.digest.hex }
    }

    public var description: String { "IdentityProfileMembership(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable last-good inspection result. A partial, stale or failed read must not replace it.
public struct IdentityReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let scope: Scope
    public let generations: ContextGenerations
    public let revision: IdentityRevision
    public let lifecycleStatus: IdentityLifecycleStatus
    public let keyAvailability: IdentityKeyAvailability
    public let keyCorrespondence: IdentityKeyCorrespondence
    public let certificate: CertificateMetadata
    public let profileMembership: IdentityProfileMembership
    public let observedAt: Date

    public init(
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        keyOwner: KeyOwnerScope,
        scope: Scope,
        generations: ContextGenerations,
        revision: IdentityRevision,
        lifecycleStatus: IdentityLifecycleStatus,
        keyAvailability: IdentityKeyAvailability,
        keyCorrespondence: IdentityKeyCorrespondence,
        certificate: CertificateMetadata,
        profileMembership: IdentityProfileMembership,
        observedAt: Date
    ) throws {
        try validateIdentityKeyOwnerBinding(
            keyOwner,
            signingKey: signingKey,
            generations: generations
        )
        try validateKeyOwner(keyOwner, signingKey: signingKey, scope: scope)
        guard signingKey.certificateID == certificate.certificateID,
              signingKey.publicKeyFingerprint == certificate.publicKeyFingerprint,
              certificate.teamClaim == nil || certificate.teamClaim == signingKey.accountTeam,
              observedAt.timeIntervalSince1970.isFinite,
              (scope.accountID == nil) == (generations.account == nil),
              (scope.teamID == nil) == (generations.team == nil) else {
            throw IdentityContractFailure.invalid(scope: scope)
        }
        self.identityID = identityID
        self.signingKey = signingKey
        self.keyOwner = keyOwner
        self.scope = scope
        self.generations = generations
        self.revision = revision
        self.lifecycleStatus = lifecycleStatus
        self.keyAvailability = keyAvailability
        self.keyCorrespondence = keyCorrespondence
        self.certificate = certificate
        self.profileMembership = profileMembership
        self.observedAt = observedAt
    }

    public func validate(selection: IdentitySelection, policy: IdentityPolicy, at now: Date) throws {
        guard identityID == selection.identityID,
              signingKey == selection.signingKey,
              keyOwner == selection.keyOwner,
              generations.account == selection.keyGenerations.account,
              generations.team == selection.keyGenerations.team else {
            throw IdentityContractFailure.stale(scope: scope)
        }
        try policy.validate(self, at: now)
    }

    public var description: String { "IdentityReport(<redacted>)" }
    public var debugDescription: String { description }
}

/// Short-lived, operation-bound borrowing capability. It contains a SecretRef only; private-key
/// bytes, handles, pointers and Codable representations never cross the Domain boundary. A signer
/// retains the lease until its key borrow drains; cancellation does not authorize early release.
public struct SigningLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let selection: IdentitySelection
    public let keyReference: SecretRef
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let deadline: MonotonicDeadline

    public init(
        selection: IdentitySelection,
        keyReference: SecretRef,
        operation: OperationIdentity,
        context: FrozenContext,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        try selection.validate(context: context)
        guard context.operationID == operation.operationID else {
            throw IdentityContractFailure.stale(operation: operation, scope: context.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: context.scope)
        }
        let expectedScope = try protectedIdentityScope(
            installationID: context.scope.installationID,
            owner: selection.keyOwner
        )
        try keyReference.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: expectedScope,
            generations: selection.keyGenerations,
            protectionClass: .signingKey
        )
        self.selection = selection
        self.keyReference = keyReference
        self.operation = operation
        self.context = context
        self.deadline = deadline
    }

    public func validate(
        selection expectedSelection: IdentitySelection,
        operation expectedOperation: OperationIdentity,
        context expectedContext: FrozenContext,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: operation, scope: context.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: context.scope)
        }
        guard selection == expectedSelection,
              operation == expectedOperation,
              context == expectedContext,
              context.operationID == operation.operationID else {
            throw IdentityContractFailure.stale(operation: expectedOperation, scope: expectedContext.scope)
        }
        try selection.validate(context: context)
        try keyReference.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: protectedIdentityScope(installationID: context.scope.installationID, owner: selection.keyOwner),
            generations: selection.keyGenerations,
            protectionClass: .signingKey
        )
    }

    public var description: String { "SigningLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-specific preconditions joined to the shared write-ahead effect identity. Adapters
/// validate this value before submitting a remote revocation.
public struct IdentityEffectPrecondition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let effectID: EffectID
    public let identityID: IdentityID
    public let signingKey: SigningIdentityKey
    public let scope: AccountTeamScope
    public let revision: IdentityRevision
    public let priorStateDigest: SHA256Digest
    public let desiredStateDigest: SHA256Digest
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        effectID: EffectID,
        identityID: IdentityID,
        signingKey: SigningIdentityKey,
        scope: AccountTeamScope,
        revision: IdentityRevision,
        priorStateDigest: SHA256Digest,
        desiredStateDigest: SHA256Digest,
        deadline: MonotonicDeadline
    ) throws {
        guard let teamID = scope.teamID,
              signingKey.accountTeam == AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID),
              isSafeIdentityTeam(teamID) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        self.operation = operation
        self.effectID = effectID
        self.identityID = identityID
        self.signingKey = signingKey
        self.scope = scope
        self.revision = revision
        self.priorStateDigest = priorStateDigest
        self.desiredStateDigest = desiredStateDigest
        self.deadline = deadline
    }

    public func validate(session: SessionLease, effect: EffectIntent, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .signingIdentity, at: now)
        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!)
        let expectedSubjects: Set<EvidenceSubjectID> = [.team(team), .certificate(signingKey.certificateID)]
        guard deadline.instant <= session.deadline.instant,
              effect.operationID == operation.operationID,
              effect.attemptID == operation.attemptID,
              effect.effectID == effectID,
              effect.kind == .portalMutation,
              effect.scope == scope.scope,
              effect.generations == scope.generations,
              effect.subjectIDs.count == 2,
              Set(effect.subjectIDs) == expectedSubjects,
              effect.priorDigest == priorStateDigest,
              effect.desiredDigest == desiredStateDigest,
              effect.deadline == deadline,
              effect.requiresObservation else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "IdentityEffectPrecondition(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityRevocationOutcome: String, CaseIterable, Hashable, Sendable {
    case revoked
    case unknown
}

/// Exact outcome of an identity revocation effect. Unknown and partial outcomes require
/// reconciliation and cannot be treated as a successful revocation.
public struct IdentityReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let precondition: IdentityEffectPrecondition
    public let effectReceipt: EffectReceipt
    public let outcome: IdentityRevocationOutcome

    public var certainty: EffectCertainty { effectReceipt.certainty }
    public var requiresReconciliation: Bool { certainty == .partial || certainty == .unknown }

    public init(
        precondition: IdentityEffectPrecondition,
        effect: EffectIntent,
        effectReceipt: EffectReceipt,
        outcome: IdentityRevocationOutcome
    ) throws {
        let team = AccountTeamKey(accountID: precondition.scope.accountID, appleTeamID: precondition.scope.teamID!)
        let expectedSubjects: Set<EvidenceSubjectID> = [.team(team), .certificate(precondition.signingKey.certificateID)]
        guard effect.operationID == precondition.operation.operationID,
              effect.attemptID == precondition.operation.attemptID,
              effect.effectID == precondition.effectID,
              effect.scope == precondition.scope.scope,
              effect.generations == precondition.scope.generations,
              effect.kind == .portalMutation,
              effect.subjectIDs.count == 2,
              Set(effect.subjectIDs) == expectedSubjects,
              effect.priorDigest == precondition.priorStateDigest,
              effect.desiredDigest == precondition.desiredStateDigest,
              effect.deadline == precondition.deadline,
              effect.requiresObservation,
              effectReceipt.operationID == effect.operationID,
              effectReceipt.effectID == effect.effectID,
              effectReceipt.scope == effect.scope,
              effectReceipt.generations == effect.generations,
              effectReceipt.subjectIDs == effect.subjectIDs,
              effectReceipt.evidence.expectedDigest == effect.desiredDigest,
              effectReceipt.certainty == .confirmed || effectReceipt.certainty == .partial
                  || effectReceipt.certainty == .unknown,
              (effectReceipt.certainty == .confirmed) == (outcome == .revoked),
              effectReceipt.certainty == .confirmed
                  ? effectReceipt.evidence.actualDigest == effect.desiredDigest
                  : effectReceipt.evidence.actualDigest != effect.desiredDigest else {
            throw IdentityContractFailure.stale(operation: precondition.operation, scope: precondition.scope.scope)
        }
        self.precondition = precondition
        self.effectReceipt = effectReceipt
        self.outcome = outcome
    }

    public var description: String { "IdentityReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public enum IdentityImportFormat: String, CaseIterable, Hashable, Sendable {
    case pkcs12
}

/// One-use protected input staged by the application boundary. The referenced bytes and password
/// never enter this DTO, Codable state, diagnostics or port snapshots.
public struct ProtectedIdentityInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumInputBytes = 32 * 1024 * 1024

    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let material: SecretInput
    public let format: IdentityImportFormat
    public let maximumByteCount: Int
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        material: SecretInput,
        format: IdentityImportFormat,
        maximumByteCount: Int,
        deadline: MonotonicDeadline
    ) throws {
        guard (1...Self.maximumInputBytes).contains(maximumByteCount) else {
            throw IdentityContractFailure.invalid(operation: operation, scope: scope)
        }
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.material = material
        self.format = format
        self.maximumByteCount = maximumByteCount
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try material.validate(
            issuer: .appPresentation,
            consumer: .identities,
            purpose: .signingKey,
            operation: operation,
            scope: scope,
            generations: generations,
            at: now
        )
    }

    public var description: String { "ProtectedIdentityInput(<redacted>)" }
    public var debugDescription: String { description }
}

public struct IdentityCandidateRevision: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw IdentityContractFailure.invalid() }
        self.rawValue = rawValue
    }
}

public enum IdentityOrigin: String, CaseIterable, Hashable, Sendable {
    case acquired
    case imported
}

/// Fully parsed but not yet committed identity material. The protected reference is scoped to the
/// candidate operation; import does not change the active or last-good identity.
public struct IdentityCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let revision: IdentityCandidateRevision
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let signingKey: SigningIdentityKey
    public let stagedKey: SecretRef
    public let validity: CertificateValidity
    public let origin: IdentityOrigin
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        revision: IdentityCandidateRevision,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        signingKey: SigningIdentityKey,
        stagedKey: SecretRef,
        validity: CertificateValidity,
        origin: IdentityOrigin,
        deadline: MonotonicDeadline
    ) throws {
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        self.id = id
        self.revision = revision
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.signingKey = signingKey
        self.stagedKey = stagedKey
        self.validity = validity
        self.origin = origin
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
    }

    public var description: String { "IdentityCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// Explicit owner approval to promote one exact candidate. Authorization cannot be replayed across
/// candidate revisions, account/team scope, operation attempts or expiry.
public struct ImportAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let authorizationID: UUID
    public let decisionID: DecisionID
    public let operation: OperationIdentity
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let scope: Scope
    public let generations: ContextGenerations
    public let keyOwner: KeyOwnerScope
    public let explicitApproval: Bool
    public let expectedIdentityRevision: IdentityRevision?
    public let deadline: MonotonicDeadline

    public init(
        authorizationID: UUID,
        decisionID: DecisionID,
        operation: OperationIdentity,
        candidateID: UUID,
        candidateRevision: IdentityCandidateRevision,
        scope: Scope,
        generations: ContextGenerations,
        keyOwner: KeyOwnerScope,
        explicitApproval: Bool,
        expectedIdentityRevision: IdentityRevision?,
        deadline: MonotonicDeadline
    ) {
        self.authorizationID = authorizationID
        self.decisionID = decisionID
        self.operation = operation
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.scope = scope
        self.generations = generations
        self.keyOwner = keyOwner
        self.explicitApproval = explicitApproval
        self.expectedIdentityRevision = expectedIdentityRevision
        self.deadline = deadline
    }

    public func validate(candidate: IdentityCandidate, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw IdentityContractFailure.cancelled(operation: operation, scope: scope) }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        guard explicitApproval else {
            throw IdentityContractFailure.rejected(operation: operation, scope: scope)
        }
        try candidate.validate(at: now)
        guard operation == candidate.operation,
              candidateID == candidate.id,
              candidateRevision == candidate.revision,
              scope == candidate.scope,
              generations == candidate.generations else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
        try validateKeyOwner(keyOwner, signingKey: candidate.signingKey, scope: scope)
    }

    public var description: String { "ImportAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06-authorized metadata for M17's later compare-and-swap commit. It contains protected
/// references only; possession is not a persistence or key-use capability.
public struct OwnerApprovedIdentityBatch: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let candidateID: UUID
    public let candidateRevision: IdentityCandidateRevision
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    /// Exact M06-issued identity state that M17 will publish after transfer staging.
    public let destinationReport: IdentityReport
    public let signingKey: SigningIdentityKey
    public let keyOwner: KeyOwnerScope
    public let stagedKey: SecretRef
    public let expectedIdentityRevision: IdentityRevision?
    /// The approval expires with the earlier of its candidate and explicit authorization.
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        candidate: IdentityCandidate,
        authorization: ImportAuthorization,
        at now: MonotonicInstant,
        destinationReport: IdentityReport
    ) throws {
        try authorization.validate(candidate: candidate, at: now)
        try Self.validateDestinationReport(
            destinationReport,
            candidate: candidate,
            keyOwner: authorization.keyOwner,
            expectedRevision: authorization.expectedIdentityRevision
        )
        self.id = id
        candidateID = candidate.id
        candidateRevision = candidate.revision
        operation = candidate.operation
        scope = candidate.scope
        generations = candidate.generations
        self.destinationReport = destinationReport
        signingKey = candidate.signingKey
        keyOwner = authorization.keyOwner
        stagedKey = candidate.stagedKey
        expectedIdentityRevision = authorization.expectedIdentityRevision
        deadline = MonotonicDeadline(instant: min(
            candidate.deadline.instant,
            authorization.deadline.instant
        ))
    }

    public func validate(candidate: IdentityCandidate, authorization: ImportAuthorization, at now: MonotonicInstant) throws {
        try authorization.validate(candidate: candidate, at: now)
        try validate(at: now)
        try Self.validateDestinationReport(
            destinationReport,
            candidate: candidate,
            keyOwner: authorization.keyOwner,
            expectedRevision: authorization.expectedIdentityRevision
        )
        guard candidateID == candidate.id,
              candidateRevision == candidate.revision,
              operation == candidate.operation,
              scope == candidate.scope,
              generations == candidate.generations,
              destinationReport.scope == candidate.scope,
              Self.destinationGenerations(
                  destinationReport.generations,
                  matchCandidate: candidate.generations
              ),
              signingKey == candidate.signingKey,
              keyOwner == authorization.keyOwner,
              stagedKey == candidate.stagedKey,
              expectedIdentityRevision == authorization.expectedIdentityRevision,
              deadline.instant == min(candidate.deadline.instant, authorization.deadline.instant) else {
            throw IdentityContractFailure.stale(operation: operation, scope: scope)
        }
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw IdentityContractFailure.cancelled(operation: operation, scope: scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw IdentityContractFailure.expired(operation: operation, scope: scope)
        }
        try stagedKey.validate(
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
    }

    private static func validateDestinationReport(
        _ report: IdentityReport,
        candidate: IdentityCandidate,
        keyOwner: KeyOwnerScope,
        expectedRevision: IdentityRevision?
    ) throws {
        let (nextRevision, overflow) = (expectedRevision?.rawValue ?? 0).addingReportingOverflow(1)
        guard !overflow,
              report.scope == candidate.scope,
              destinationGenerations(report.generations, matchCandidate: candidate.generations),
              report.signingKey == candidate.signingKey,
              report.keyOwner == keyOwner,
              report.revision.rawValue == nextRevision else {
            throw IdentityContractFailure.stale(operation: candidate.operation, scope: candidate.scope)
        }
    }

    /// Candidate approval may be bound to the live account session that authorized import.
    /// The published IdentityReport is durable owner state and therefore cannot retain that
    /// session generation. All durable generations must still match exactly.
    private static func destinationGenerations(
        _ reportGenerations: ContextGenerations,
        matchCandidate candidateGenerations: ContextGenerations
    ) -> Bool {
        reportGenerations.session == nil
            && reportGenerations.account == candidateGenerations.account
            && reportGenerations.team == candidateGenerations.team
            && reportGenerations.device == candidateGenerations.device
            && reportGenerations.pairing == candidateGenerations.pairing
    }

    public var description: String { "OwnerApprovedIdentityBatch(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06 public boundary. Implementations serialize key mutations, validate frozen bindings before
/// effects and retain last-good state until a complete, validated result is available.
public protocol IdentitiesPort: Sendable {
    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease
    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID
    func export(_ id: IdentityID, protection: ExportProtection) async throws -> ExportLease
}
