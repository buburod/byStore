import Foundation

private enum AccountsContractFailure {
    static func invalidInput(
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        make(
            code: .invalidInput,
            retry: .never,
            recovery: .none,
            operation: operation,
            scope: scope
        )
    }

    static func staleContext(
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        make(
            code: .staleGeneration,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        make(
            code: .deadlineExceeded,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .cancellation,
                code: .cancelled,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    private static func make(
        code: FailureCode,
        retry: RetryDisposition,
        recovery: RecoveryAction,
        operation: OperationIdentity?,
        scope: Scope?
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authentication,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }
}

private func isSafeDisplayText(_ value: String, maximumUTF8Count: Int) -> Bool {
    guard !value.isEmpty, value.utf8.count <= maximumUTF8Count else { return false }
    return !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func isSafeExternalCode(_ value: String) -> Bool {
    guard (1...128).contains(value.utf8.count) else { return false }
    return value.utf8.allSatisfy { byte in
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 45 || byte == 46 || byte == 58 || byte == 95
    }
}

private func isSafeOpaqueIdentifier(_ value: String, maximumUTF8Count: Int = 256) -> Bool {
    guard !value.isEmpty, value.utf8.count <= maximumUTF8Count else { return false }
    let forbidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
    return !value.unicodeScalars.contains(where: forbidden.contains)
}

private func accountSessionVaultScope(for scope: AccountTeamScope) throws -> Scope {
    try Scope(installationID: scope.installationID, accountID: scope.accountID)
}

/// A login locator, not a stable account identity. The exact spelling is preserved for the
/// authentication adapter; descriptions and debug output never reveal it.
public struct AccountEmailLocator: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        let parts = rawValue.split(separator: "@", omittingEmptySubsequences: false)
        let forbidden = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        guard rawValue.utf8.count <= 320,
              parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !rawValue.unicodeScalars.contains(where: forbidden.contains) else {
            throw AccountsContractFailure.invalidInput()
        }
        self.rawValue = rawValue
    }

    public var description: String { "AccountEmailLocator(<redacted>)" }
    public var debugDescription: String { description }
}

/// Unverified external identity data. A claim imported from a transfer is not proof of ownership.
public struct AppleAccountIdentityClaim: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let realmID: AppleRealmID
    public let dsid: AppleDSID

    public init(realmID: AppleRealmID, dsid: AppleDSID) throws {
        guard isSafeOpaqueIdentifier(realmID.rawValue), isSafeOpaqueIdentifier(dsid.rawValue) else {
            throw AccountsContractFailure.invalidInput()
        }
        self.realmID = realmID
        self.dsid = dsid
    }

    public var description: String { "AppleAccountIdentityClaim(<redacted>)" }
    public var debugDescription: String { description }
}

/// Identity observed after an accepted Apple authentication response. Constructing this DTO
/// does not itself establish service proof; the M03 adapter is the authority that may issue it.
public struct VerifiedAppleAccountIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let claim: AppleAccountIdentityClaim

    public init(claim: AppleAccountIdentityClaim) {
        self.claim = claim
    }

    public var description: String { "VerifiedAppleAccountIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

public struct AccountRecordRevision: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

public struct TeamMembershipRevision: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

public struct TransferCandidateRevision: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// A reference to one account metadata revision and its owner generation. M03 must never
/// publish a lower generation for the same stable account identity than it has durably
/// committed, including after restoration or temporary snapshot absence. Recreating an
/// account under a different AccountID starts an independent generation lineage.
public struct AccountReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountID: AccountID
    public let revision: AccountRecordRevision
    public let generation: AccountGeneration

    public init(accountID: AccountID, revision: AccountRecordRevision, generation: AccountGeneration) {
        self.accountID = accountID
        self.revision = revision
        self.generation = generation
    }

    public var description: String { "AccountReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// Team authorization always names both the account and the Apple team.
public struct TeamMembershipReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let membershipID: TeamMembershipID
    public let accountTeam: AccountTeamKey
    public let revision: TeamMembershipRevision

    public init(
        membershipID: TeamMembershipID,
        accountTeam: AccountTeamKey,
        revision: TeamMembershipRevision
    ) {
        self.membershipID = membershipID
        self.accountTeam = accountTeam
        self.revision = revision
    }

    public var description: String { "TeamMembershipReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// Account/team scope frozen with the owner generations that authorize its use.
/// A team requires both a live session generation and a team generation.
public struct AccountTeamScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations

    public var installationID: InstallationID { scope.installationID }
    public var accountID: AccountID { scope.accountID! }
    public var teamID: AppleTeamID? { scope.teamID }

    public init(scope: Scope, generations: ContextGenerations) throws {
        guard scope.accountID != nil, generations.account != nil else {
            throw AccountsContractFailure.invalidInput(scope: scope)
        }
        if scope.teamID == nil {
            guard generations.team == nil else {
                throw AccountsContractFailure.invalidInput(scope: scope)
            }
        } else {
            guard generations.session != nil, generations.team != nil else {
                throw AccountsContractFailure.invalidInput(scope: scope)
            }
        }
        self.scope = scope
        self.generations = generations
    }

    public init(
        installationID: InstallationID,
        accountID: AccountID,
        accountGeneration: AccountGeneration,
        sessionGeneration: SessionGeneration? = nil,
        teamID: AppleTeamID? = nil,
        teamGeneration: TeamGeneration? = nil
    ) throws {
        let scope = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID
        )
        try self.init(
            scope: scope,
            generations: ContextGenerations(
                account: accountGeneration,
                session: sessionGeneration,
                team: teamGeneration
            )
        )
    }

    public func validate(scope expectedScope: Scope, generations expectedGenerations: ContextGenerations) throws {
        guard scope == expectedScope, generations == expectedGenerations else {
            throw AccountsContractFailure.staleContext(scope: scope)
        }
    }

    public var description: String { "AccountTeamScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable reference to one selected provider policy revision. Endpoint trust and policy
/// approval remain the provider owner's responsibility.
public struct ProviderPolicyReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let providerID: ProviderID
    public let revision: ProviderConfigurationRevision

    public init(providerID: ProviderID, revision: ProviderConfigurationRevision) throws {
        guard isSafeOpaqueIdentifier(providerID.rawValue) else {
            throw AccountsContractFailure.invalidInput()
        }
        self.providerID = providerID
        self.revision = revision
    }

    public var description: String { "ProviderPolicyReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// Closed list of Apple-authenticated scopes that may receive an M03 session lease.
public enum ApplePurpose: String, CaseIterable, Hashable, Sendable {
    case portalRead
    case portalMutation
    case signingIdentity
    case provisioning
}

public enum AccountLifecycleStatus: String, CaseIterable, Hashable, Sendable {
    case unverified
    case verified
    case signedOut
    case locked
}

public enum AppleTeamKind: String, CaseIterable, Hashable, Sendable {
    case individual
    case organization
    case unknown
}

public enum AppleDeveloperProgram: String, CaseIterable, Hashable, Sendable {
    case free
    case paid
    case unknown
}

public struct TeamPermissionCode: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isSafeExternalCode(rawValue) else { throw AccountsContractFailure.invalidInput() }
        self.rawValue = rawValue
    }

    public var description: String { "TeamPermissionCode(<redacted>)" }
    public var debugDescription: String { description }
}

public struct TeamQuotaCode: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isSafeExternalCode(rawValue) else { throw AccountsContractFailure.invalidInput() }
        self.rawValue = rawValue
    }

    public var description: String { "TeamQuotaCode(<redacted>)" }
    public var debugDescription: String { description }
}

public struct TeamPermissionEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: TeamPermissionCode
    public let granted: Bool
    public let evidenceLevel: EvidenceLevel
    public let observedAt: Date

    public init(code: TeamPermissionCode, granted: Bool, evidenceLevel: EvidenceLevel, observedAt: Date) throws {
        guard observedAt.timeIntervalSince1970.isFinite else { throw AccountsContractFailure.invalidInput() }
        self.code = code
        self.granted = granted
        self.evidenceLevel = evidenceLevel
        self.observedAt = observedAt
    }

    public var description: String { "TeamPermissionEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

public struct TeamQuotaEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: TeamQuotaCode
    public let observedValue: UInt64?
    public let limit: UInt64?
    public let evidenceLevel: EvidenceLevel
    public let observedAt: Date

    public init(
        code: TeamQuotaCode,
        observedValue: UInt64?,
        limit: UInt64?,
        evidenceLevel: EvidenceLevel,
        observedAt: Date
    ) throws {
        guard observedAt.timeIntervalSince1970.isFinite,
              observedValue != nil || limit != nil else {
            throw AccountsContractFailure.invalidInput()
        }
        self.code = code
        self.observedValue = observedValue
        self.limit = limit
        self.evidenceLevel = evidenceLevel
        self.observedAt = observedAt
    }

    public var description: String { "TeamQuotaEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// An immutable account-owned team snapshot. Permission and quota observations retain their
/// evidence level instead of becoming unqualified Boolean capabilities.
public struct TeamMembershipSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: TeamMembershipReference
    public let displayName: String
    public let kind: AppleTeamKind
    public let program: AppleDeveloperProgram
    public let permissionEvidence: Set<TeamPermissionEvidence>
    public let quotaEvidence: Set<TeamQuotaEvidence>
    public let fetchedAt: Date

    public init(
        reference: TeamMembershipReference,
        displayName: String,
        kind: AppleTeamKind,
        program: AppleDeveloperProgram,
        permissionEvidence: Set<TeamPermissionEvidence> = [],
        quotaEvidence: Set<TeamQuotaEvidence> = [],
        fetchedAt: Date
    ) throws {
        guard isSafeDisplayText(displayName, maximumUTF8Count: 256),
              isSafeExternalCode(reference.accountTeam.appleTeamID.rawValue),
              fetchedAt.timeIntervalSince1970.isFinite else {
            throw AccountsContractFailure.invalidInput()
        }
        self.reference = reference
        self.displayName = displayName
        self.kind = kind
        self.program = program
        self.permissionEvidence = permissionEvidence
        self.quotaEvidence = quotaEvidence
        self.fetchedAt = fetchedAt
    }

    public var description: String { "TeamMembershipSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// Private owner record. Only an opaque scoped vault reference may be present; raw credentials
/// and live session handles have no representation here.
public struct AccountRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: AccountReference
    public let installationID: InstallationID
    public let emailLocator: AccountEmailLocator
    public let displayName: String?
    public let verifiedIdentity: VerifiedAppleAccountIdentity?
    public let status: AccountLifecycleStatus
    public let selectedMembership: TeamMembershipReference?
    public let credentialReference: SecretRef?

    public init(
        reference: AccountReference,
        installationID: InstallationID,
        emailLocator: AccountEmailLocator,
        displayName: String?,
        verifiedIdentity: VerifiedAppleAccountIdentity?,
        status: AccountLifecycleStatus,
        selectedMembership: TeamMembershipReference?,
        credentialReference: SecretRef?
    ) throws {
        guard (status != .verified || verifiedIdentity != nil),
              (status != .unverified || verifiedIdentity == nil) else {
            throw AccountsContractFailure.invalidInput()
        }
        guard status == .verified || credentialReference == nil else {
            throw AccountsContractFailure.invalidInput()
        }
        if let displayName, !isSafeDisplayText(displayName, maximumUTF8Count: 256) {
            throw AccountsContractFailure.invalidInput()
        }
        if let selectedMembership, selectedMembership.accountTeam.accountID != reference.accountID {
            throw AccountsContractFailure.invalidInput()
        }
        if let credentialReference {
            let scope = try Scope(installationID: installationID, accountID: reference.accountID)
            try credentialReference.validate(
                owner: .accounts,
                purpose: .accountCredential,
                scope: scope,
                generations: ContextGenerations(account: reference.generation),
                protectionClass: .accountCredential
            )
        }
        self.reference = reference
        self.installationID = installationID
        self.emailLocator = emailLocator
        self.displayName = displayName
        self.verifiedIdentity = verifiedIdentity
        self.status = status
        self.selectedMembership = selectedMembership
        self.credentialReference = credentialReference
    }

    public func snapshot(memberships: [TeamMembershipSnapshot]) throws -> AccountSnapshot {
        try AccountSnapshot(
            reference: reference,
            emailLocator: emailLocator,
            displayName: displayName,
            verifiedIdentity: verifiedIdentity,
            status: status,
            selectedMembership: selectedMembership,
            memberships: memberships
        )
    }

    public var description: String { "AccountRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Public account view. It deliberately omits credential and session references.
public struct AccountSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: AccountReference
    public let emailLocator: AccountEmailLocator
    public let displayName: String?
    public let verifiedIdentity: VerifiedAppleAccountIdentity?
    public let status: AccountLifecycleStatus
    public let selectedMembership: TeamMembershipReference?
    public let memberships: [TeamMembershipSnapshot]

    public init(
        reference: AccountReference,
        emailLocator: AccountEmailLocator,
        displayName: String?,
        verifiedIdentity: VerifiedAppleAccountIdentity?,
        status: AccountLifecycleStatus,
        selectedMembership: TeamMembershipReference?,
        memberships: [TeamMembershipSnapshot]
    ) throws {
        guard (status != .verified || verifiedIdentity != nil),
              (status != .unverified || verifiedIdentity == nil) else {
            throw AccountsContractFailure.invalidInput()
        }
        if let displayName, !isSafeDisplayText(displayName, maximumUTF8Count: 256) {
            throw AccountsContractFailure.invalidInput()
        }
        guard memberships.allSatisfy({ $0.reference.accountTeam.accountID == reference.accountID }) else {
            throw AccountsContractFailure.invalidInput()
        }
        let membershipIDs = memberships.map(\.reference.membershipID)
        let teamIDs = memberships.map(\.reference.accountTeam.appleTeamID)
        guard Set(membershipIDs).count == membershipIDs.count,
              Set(teamIDs).count == teamIDs.count else {
            throw AccountsContractFailure.invalidInput()
        }
        if let selectedMembership {
            guard selectedMembership.accountTeam.accountID == reference.accountID,
                  memberships.contains(where: { $0.reference == selectedMembership }) else {
                throw AccountsContractFailure.invalidInput()
            }
        }
        self.reference = reference
        self.emailLocator = emailLocator
        self.displayName = displayName
        self.verifiedIdentity = verifiedIdentity
        self.status = status
        self.selectedMembership = selectedMembership
        self.memberships = memberships.sorted {
            $0.reference.membershipID.rawValue.uuidString < $1.reference.membershipID.rawValue.uuidString
        }
    }

    public var description: String { "AccountSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// Login request bound to one account candidate and one operation attempt.
public struct LoginInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let emailLocator: AccountEmailLocator
    public let password: SecretInput
    public let providerPolicy: ProviderPolicyReference
    public let deadline: MonotonicDeadline
    public let interactionPolicy: InteractionPolicy

    public init(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        emailLocator: AccountEmailLocator,
        password: SecretInput,
        providerPolicy: ProviderPolicyReference,
        deadline: MonotonicDeadline,
        interactionPolicy: InteractionPolicy
    ) {
        self.operation = operation
        self.scope = scope
        self.emailLocator = emailLocator
        self.password = password
        self.providerPolicy = providerPolicy
        self.deadline = deadline
        self.interactionPolicy = interactionPolicy
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard password.deadline.instant <= deadline.instant else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        try password.validate(
            issuer: .appPresentation,
            consumer: .accounts,
            purpose: .accountCredential,
            operation: operation,
            scope: scope.scope,
            generations: scope.generations,
            at: now
        )
    }

    public var description: String { "LoginInput(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ChallengeKind: String, CaseIterable, Hashable, Sendable {
    case twoFactor
    case trustedDevice
    case accountRepair
}

public enum ChallengeMethod: String, CaseIterable, Hashable, Sendable {
    case trustedDevice
    case sms
    case voice
    case pushedCode
}

/// Attempt-bound challenge descriptor. Answers are supplied separately as consume-once SecretInput.
public struct ChallengeID: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UUID
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let kind: ChallengeKind
    public let permittedMethods: Set<ChallengeMethod>
    public let deadline: MonotonicDeadline

    public init(
        rawValue: UUID,
        operation: OperationIdentity,
        scope: AccountTeamScope,
        kind: ChallengeKind,
        permittedMethods: Set<ChallengeMethod>,
        deadline: MonotonicDeadline
    ) throws {
        guard kind == .accountRepair || !permittedMethods.isEmpty else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        self.rawValue = rawValue
        self.operation = operation
        self.scope = scope
        self.kind = kind
        self.permittedMethods = permittedMethods
        self.deadline = deadline
    }

    public func validate(answer: SecretInput, at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard answer.deadline.instant <= deadline.instant else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        try answer.validate(
            issuer: .appPresentation,
            consumer: .accounts,
            purpose: .accountChallenge,
            operation: operation,
            scope: scope.scope,
            generations: scope.generations,
            at: now
        )
    }

    public var description: String { "ChallengeID(<redacted>)" }
    public var debugDescription: String { description }
}

public enum AccountRepairReason: String, CaseIterable, Hashable, Sendable {
    case verificationRequired
    case termsReview
    case passwordChangeRequired
    case accountLocked
    case providerRepairRequired
}

public struct AccountRepairRequirement: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let reason: AccountRepairReason
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        operation: OperationIdentity,
        scope: AccountTeamScope,
        reason: AccountRepairReason,
        deadline: MonotonicDeadline
    ) {
        self.id = id
        self.operation = operation
        self.scope = scope
        self.reason = reason
        self.deadline = deadline
    }

    public var description: String { "AccountRepairRequirement(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ChallengeProgress: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case waiting(ChallengeID)
    case succeeded(AccountSnapshot)
    case repairRequired(AccountRepairRequirement)

    public var description: String {
        switch self {
        case .waiting: "ChallengeProgress(waiting, <redacted>)"
        case .succeeded: "ChallengeProgress(succeeded, <redacted>)"
        case .repairRequired: "ChallengeProgress(repairRequired, <redacted>)"
        }
    }

    public var debugDescription: String { description }
}

/// Monotonic owner update for one exact account-team scope. The account owner increments
/// `revision` for every challenge, repair, success, or replacement update in that scope.
/// Presentation consumers retain only the latest revision, so delayed callbacks cannot
/// regress progress without keeping an unbounded history of challenge identifiers.
public struct AccountChallengeProgress: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let revision: UInt64
    public let progress: ChallengeProgress

    public init(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        revision: UInt64,
        progress: ChallengeProgress
    ) throws {
        guard revision > 0 else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        switch progress {
        case .waiting(let challenge):
            guard challenge.operation == operation, challenge.scope == scope else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        case .succeeded(let snapshot):
            guard snapshot.reference.accountID == scope.accountID,
                  snapshot.reference.generation == scope.generations.account else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        case .repairRequired(let requirement):
            guard requirement.operation == operation, requirement.scope == scope else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        }
        self.operation = operation
        self.scope = scope
        self.revision = revision
        self.progress = progress
    }

    public var description: String { "AccountChallengeProgress(<redacted>)" }
    public var debugDescription: String { description }
}

/// Session identity metadata contains no token. Its generations distinguish a new login from
/// an old accepted session, even when the account ID is unchanged.
public struct SessionReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sessionID: SessionID
    public let accountID: AccountID
    public let accountGeneration: AccountGeneration
    public let sessionGeneration: SessionGeneration
    public let providerPolicy: ProviderPolicyReference

    public init(
        sessionID: SessionID,
        accountID: AccountID,
        accountGeneration: AccountGeneration,
        sessionGeneration: SessionGeneration,
        providerPolicy: ProviderPolicyReference
    ) {
        self.sessionID = sessionID
        self.accountID = accountID
        self.accountGeneration = accountGeneration
        self.sessionGeneration = sessionGeneration
        self.providerPolicy = providerPolicy
    }

    public var description: String { "SessionReference(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SessionExpiryEvidence: Hashable, Sendable {
    case known(Date)
    case unknown
}

/// Owner record for an accepted or restorable session. The token is represented only by its
/// account-scoped opaque reference; expiry uncertainty remains explicit.
public struct AuthenticationSessionRecord: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let reference: SessionReference
    public let verifiedIdentity: VerifiedAppleAccountIdentity
    public let credentialReference: SecretRef
    public let acquiredAt: Date
    public let lastAcceptedAt: Date?
    public let expiryEvidence: SessionExpiryEvidence

    public init(
        reference: SessionReference,
        verifiedIdentity: VerifiedAppleAccountIdentity,
        credentialReference: SecretRef,
        installationID: InstallationID,
        acquiredAt: Date,
        lastAcceptedAt: Date?,
        expiryEvidence: SessionExpiryEvidence
    ) throws {
        guard acquiredAt.timeIntervalSince1970.isFinite,
              lastAcceptedAt?.timeIntervalSince1970.isFinite ?? true else {
            throw AccountsContractFailure.invalidInput()
        }
        let scope = try Scope(installationID: installationID, accountID: reference.accountID)
        try credentialReference.validate(
            owner: .accounts,
            purpose: .accountCredential,
            scope: scope,
            generations: ContextGenerations(
                account: reference.accountGeneration,
                session: reference.sessionGeneration
            ),
            protectionClass: .accountCredential
        )
        if case .known(let expiry) = expiryEvidence, !expiry.timeIntervalSince1970.isFinite {
            throw AccountsContractFailure.invalidInput()
        }
        self.reference = reference
        self.verifiedIdentity = verifiedIdentity
        self.credentialReference = credentialReference
        self.acquiredAt = acquiredAt
        self.lastAcceptedAt = lastAcceptedAt
        self.expiryEvidence = expiryEvidence
    }

    public var description: String { "AuthenticationSessionRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Purpose-scoped, in-memory authorization for an accepted Apple session.
public struct SessionLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let leaseID: UUID
    public let reference: SessionReference
    public let scope: AccountTeamScope
    public let purpose: ApplePurpose
    public let credentialReference: SecretRef
    public let deadline: MonotonicDeadline

    public init(
        leaseID: UUID,
        reference: SessionReference,
        scope: AccountTeamScope,
        purpose: ApplePurpose,
        credentialReference: SecretRef,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(scope: scope.scope)
        }
        guard scope.accountID == reference.accountID,
              scope.generations.account == reference.accountGeneration,
              scope.generations.session == reference.sessionGeneration else {
            throw AccountsContractFailure.staleContext(scope: scope.scope)
        }
        let vaultScope = try accountSessionVaultScope(for: scope)
        try credentialReference.validate(
            owner: .accounts,
            purpose: .accountCredential,
            scope: vaultScope,
            generations: ContextGenerations(
                account: scope.generations.account,
                session: scope.generations.session
            ),
            protectionClass: .accountCredential
        )
        self.leaseID = leaseID
        self.reference = reference
        self.scope = scope
        self.purpose = purpose
        self.credentialReference = credentialReference
        self.deadline = deadline
    }

    public func validate(
        scope expectedScope: AccountTeamScope,
        purpose expectedPurpose: ApplePurpose,
        at now: MonotonicInstant
    ) throws {
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(scope: scope.scope)
        }
        guard scope == expectedScope,
              purpose == expectedPurpose,
              reference.accountID == expectedScope.accountID,
              reference.accountGeneration == expectedScope.generations.account,
              reference.sessionGeneration == expectedScope.generations.session else {
            throw AccountsContractFailure.staleContext(scope: scope.scope)
        }
        let vaultScope = try accountSessionVaultScope(for: expectedScope)
        try credentialReference.validate(
            owner: .accounts,
            purpose: .accountCredential,
            scope: vaultScope,
            generations: ContextGenerations(
                account: expectedScope.generations.account,
                session: expectedScope.generations.session
            ),
            protectionClass: .accountCredential
        )
    }

    public var description: String { "SessionLease(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SessionStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case storedUnverified(SessionReference)
    case liveAccepted(SessionLease)
    case expired(SessionReference)
    case invalidated(SessionReference)
    case locked(SessionReference)

    public var description: String {
        switch self {
        case .storedUnverified: "SessionStatus(storedUnverified)"
        case .liveAccepted: "SessionStatus(liveAccepted)"
        case .expired: "SessionStatus(expired)"
        case .invalidated: "SessionStatus(invalidated)"
        case .locked: "SessionStatus(locked)"
        }
    }

    public var debugDescription: String { description }
}

public enum SessionInvalidation: String, CaseIterable, Hashable, Sendable {
    case explicit
    case logout
    case accountSwitch
    case credentialsRejected
    case providerIdentityChanged
    case expired
    case securityPolicy
}

/// Policy selected by the caller before changing account scope. It describes drain behavior;
/// it does not itself cancel or replan operations.
public enum DrainPolicy: String, CaseIterable, Hashable, Sendable {
    case waitForSafeBoundary
    case cancelQueuedWork
    case requireExplicitReplan
}

public enum ScopedMaterialRetention: String, CaseIterable, Codable, Hashable, Sendable {
    case retainWithinOwnerScope
    case remove
}

/// Four independent, owner-scoped choices. Sign-out always keeps account metadata
/// and retires authentication authority. Permanent account removal is a separate operation.
public struct LogoutRetention: Codable, Hashable, Sendable {
    public let signingIdentities: ScopedMaterialRetention
    public let providerState: ScopedMaterialRetention
    public let anisetteHeaders: ScopedMaterialRetention
    public let sideSignHeaders: ScopedMaterialRetention

    public init(signingIdentities: ScopedMaterialRetention, providerState: ScopedMaterialRetention,
                anisetteHeaders: ScopedMaterialRetention, sideSignHeaders: ScopedMaterialRetention) {
        self.signingIdentities = signingIdentities
        self.providerState = providerState
        self.anisetteHeaders = anisetteHeaders
        self.sideSignHeaders = sideSignHeaders
    }

    public var accountCredentialsAreRemoved: Bool { true }
}

/// M03 freezes the selection before presentation asks for the user's choices.
public struct AccountLogoutContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let account: AccountReference
    public let scope: AccountTeamScope
    public let selectionRevision: UInt64
    public let operation: OperationIdentity
    public let deadline: MonotonicDeadline

    public init(account: AccountReference, scope: AccountTeamScope, selectionRevision: UInt64,
                operation: OperationIdentity, deadline: MonotonicDeadline) throws {
        guard account.accountID == scope.accountID, account.generation == scope.generations.account,
              account.revision.rawValue > 0, selectionRevision > 0, scope.scope.deviceID == nil,
              scope.scope.appID == nil, scope.scope.sourceID == nil,
              scope.generations.device == nil, scope.generations.pairing == nil else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        self.account = account
        self.scope = scope
        self.selectionRevision = selectionRevision
        self.operation = operation
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw AccountsContractFailure.cancelled(operation: operation, scope: scope.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "AccountLogoutContext(<redacted>)" }
    public var debugDescription: String { description }
}

public struct AccountLogoutRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let context: AccountLogoutContext
    public let retention: LogoutRetention

    public init(context: AccountLogoutContext, retention: LogoutRetention) {
        self.context = context
        self.retention = retention
    }

    public var description: String { "AccountLogoutRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The existing foreground decision channel discloses the exact immutable retention choices.
public struct AccountLogoutConsentPrompt: Hashable, Sendable {
    public let logout: AccountLogoutRequest
    public let request: DecisionRequest

    public init(logout: AccountLogoutRequest, id: DecisionID) throws {
        self.logout = logout
        let context = logout.context
        self.request = try DecisionRequest(id: id, operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.scope.generations,
            deadline: context.deadline, choices: [.approve, .reject])
    }
}

/// Issued only after the owner has confirmed the full logout outcome and credential cleanup.
/// A local selection CAS receipt alone cannot establish physical cleanup.
public struct LogoutReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: AccountLogoutRequest
    public let accountGeneration: AccountGeneration
    public let sessionGeneration: SessionGeneration?
    public var accountID: AccountID { request.context.account.accountID }
    public var invalidatedAccountGeneration: AccountGeneration { request.context.account.generation }
    public var invalidatedSessionGeneration: SessionGeneration? { request.context.scope.generations.session }
    public var retention: LogoutRetention { request.retention }
    public var accountCredentialsRemoved: Bool { true }

    public init(request: AccountLogoutRequest, accountGeneration: AccountGeneration,
                sessionGeneration: SessionGeneration?) throws {
        guard accountGeneration == (try request.context.account.generation.successor()),
              sessionGeneration == (try request.context.scope.generations.session?.successor()) else {
            throw AccountsContractFailure.staleContext(operation: request.context.operation, scope: request.context.scope.scope)
        }
        self.request = request
        self.accountGeneration = accountGeneration
        self.sessionGeneration = sessionGeneration
    }

    public var description: String { "LogoutReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public struct AccountTransferCandidateID: Hashable, Codable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }
}

/// M12's isolated, validated account-transfer result. It carries allowlisted metadata and an
/// opaque staged reference only; it contains no decoded password, token, key or provider blob.
public struct AccountTransferCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: AccountTransferCandidateID
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let revision: TransferCandidateRevision
    public let emailLocator: AccountEmailLocator
    public let claimedIdentity: AppleAccountIdentityClaim?
    public let stagedMaterial: SecretRef
    public let deadline: MonotonicDeadline

    public init(
        id: AccountTransferCandidateID,
        operation: OperationIdentity,
        scope: AccountTeamScope,
        revision: TransferCandidateRevision,
        emailLocator: AccountEmailLocator,
        claimedIdentity: AppleAccountIdentityClaim?,
        stagedMaterial: SecretRef,
        deadline: MonotonicDeadline
    ) {
        self.id = id
        self.operation = operation
        self.scope = scope
        self.revision = revision
        self.emailLocator = emailLocator
        self.claimedIdentity = claimedIdentity
        self.stagedMaterial = stagedMaterial
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try stagedMaterial.validate(
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: scope.scope,
            generations: scope.generations,
            protectionClass: .transferMaterial
        )
    }

    public var description: String { "AccountTransferCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// One M03-authorized account metadata batch for M17's later compare-and-swap commit.
/// Possession of this value is not a storage or authentication capability.
public struct OwnerApprovedAccountBatch: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let candidateID: AccountTransferCandidateID
    public let candidateRevision: TransferCandidateRevision
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let account: AccountRecord
    public let memberships: [TeamMembershipSnapshot]
    public let expectedAccountRevision: AccountRecordRevision?
    public let stagedMaterial: SecretRef
    public let pendingImport: PendingAccountImportReference?
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        candidateID: AccountTransferCandidateID,
        candidateRevision: TransferCandidateRevision,
        operation: OperationIdentity,
        scope: AccountTeamScope,
        account: AccountRecord,
        memberships: [TeamMembershipSnapshot],
        expectedAccountRevision: AccountRecordRevision?,
        stagedMaterial: SecretRef,
        deadline: MonotonicDeadline,
        pendingImport: PendingAccountImportReference? = nil
    ) throws {
        guard account.reference.accountID == scope.accountID,
              account.reference.generation == scope.generations.account,
              account.installationID == scope.installationID,
              memberships.allSatisfy({ $0.reference.accountTeam.accountID == scope.accountID }) else {
            throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
        }
        if let expectedAccountRevision {
            let next: AccountRecordRevision
            let (rawValue, overflow) = expectedAccountRevision.rawValue.addingReportingOverflow(1)
            guard !overflow else { throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope) }
            next = AccountRecordRevision(rawValue: rawValue)
            guard next == account.reference.revision else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        }
        if let selectedMembership = account.selectedMembership,
           !memberships.contains(where: { $0.reference == selectedMembership }) {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
        if let pendingImport {
            guard pendingImport.operation == operation, pendingImport.candidateID == candidateID,
                  pendingImport.candidateRevision == candidateRevision, pendingImport.matchesDestination(scope),
                  account.verifiedIdentity != nil, account.status == .verified else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        }
        try stagedMaterial.validate(
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: pendingImport?.scope ?? scope.scope,
            generations: pendingImport?.generations ?? scope.generations,
            protectionClass: .transferMaterial
        )
        self.id = id
        self.candidateID = candidateID
        self.candidateRevision = candidateRevision
        self.operation = operation
        self.scope = scope
        self.account = account
        self.memberships = memberships.sorted {
            $0.reference.membershipID.rawValue.uuidString < $1.reference.membershipID.rawValue.uuidString
        }
        self.expectedAccountRevision = expectedAccountRevision
        self.stagedMaterial = stagedMaterial
        self.pendingImport = pendingImport
        self.deadline = deadline
    }

    public func validate(candidate: AccountTransferCandidate, at now: MonotonicInstant) throws {
        try candidate.validate(at: now)
        guard candidateID == candidate.id,
              candidateRevision == candidate.revision,
              operation == candidate.operation,
              scope == candidate.scope,
              stagedMaterial == candidate.stagedMaterial,
              deadline == candidate.deadline,
              account.emailLocator == candidate.emailLocator else {
            throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
        }
        if let claimedIdentity = candidate.claimedIdentity,
           let verifiedIdentity = account.verifiedIdentity,
           verifiedIdentity.claim != claimedIdentity {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: scope.scope)
        }
    }

    /// Validates immutable M03 approval bindings again before M17 promotes destination records.
    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw AccountsContractFailure.cancelled(operation: operation, scope: scope.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard account.reference.accountID == scope.accountID,
              account.reference.generation == scope.generations.account,
              account.installationID == scope.installationID,
              memberships.allSatisfy({ $0.reference.accountTeam.accountID == scope.accountID }),
              memberships.allSatisfy({ $0.fetchedAt.timeIntervalSince1970.isFinite }) else {
            throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
        }
        if let expectedAccountRevision {
            let (next, overflow) = expectedAccountRevision.rawValue.addingReportingOverflow(1)
            guard !overflow, account.reference.revision.rawValue == next else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        } else if account.reference.revision.rawValue != 1 {
            throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
        }
        if let pendingImport {
            guard pendingImport.operation == operation, pendingImport.candidateID == candidateID,
                  pendingImport.candidateRevision == candidateRevision, pendingImport.matchesDestination(scope),
                  account.verifiedIdentity != nil, account.status == .verified else {
                throw AccountsContractFailure.staleContext(operation: operation, scope: scope.scope)
            }
        }
        try stagedMaterial.validate(
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: pendingImport?.scope ?? scope.scope,
            generations: pendingImport?.generations ?? scope.generations,
            protectionClass: .transferMaterial
        )
    }

    public var description: String { "OwnerApprovedAccountBatch(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-facing M03 contract. Implementations are injected by app composition; this Domain
/// declaration performs no authentication, persistence, network, UI, or Keychain effects.
public protocol AccountsPort: Sendable {
    func login(_ input: LoginInput, decisions: DecisionPort) async throws -> AccountSnapshot
    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress
    func restore(_ account: AccountID) async throws -> SessionStatus
    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease
    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws
    func invalidate(_ account: AccountID, reason: SessionInvalidation) async
    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws
    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch
    func prepareLogout(_ account: AccountReference, operation: OperationIdentity) async throws -> AccountLogoutContext
    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt
}

public extension AccountsPort {
    func prepareLogout(_ account: AccountReference, operation: OperationIdentity) async throws -> AccountLogoutContext {
        throw Failure(classification: FailureClassification(domain: .authentication, code: .unavailable,
            phase: .validating, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: operation.operationID, attemptID: operation.attemptID)
    }
}

public enum AccountSwitchDestination: Hashable, Sendable {
    case existing(AccountReference)
    case new(AccountID)

    public var accountID: AccountID {
        switch self {
        case .existing(let reference): reference.accountID
        case .new(let accountID): accountID
        }
    }
}

/// An M03 selection request frozen before draining the source account's work.
public struct AccountSwitchRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let source: AccountReference
    public let sourceScope: AccountTeamScope
    public let destination: AccountSwitchDestination
    public let selectionRevision: UInt64
    public let policy: DrainPolicy
    public let deadline: MonotonicDeadline

    public init(operation: OperationIdentity, source: AccountReference, sourceScope: AccountTeamScope,
                destination: AccountSwitchDestination, selectionRevision: UInt64, policy: DrainPolicy,
                deadline: MonotonicDeadline) throws {
        guard source.accountID == sourceScope.accountID, source.generation == sourceScope.generations.account,
              source.accountID != destination.accountID, source.revision.rawValue > 0,
              selectionRevision > 0 else {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: sourceScope.scope)
        }
        if case .existing(let reference) = destination, reference.revision.rawValue == 0 {
            throw AccountsContractFailure.invalidInput(operation: operation, scope: sourceScope.scope)
        }
        self.operation = operation
        self.source = source
        self.sourceScope = sourceScope
        self.destination = destination
        self.selectionRevision = selectionRevision
        self.policy = policy
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw AccountsContractFailure.cancelled(operation: operation, scope: sourceScope.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw AccountsContractFailure.expired(operation: operation, scope: sourceScope.scope)
        }
    }

    public var description: String { "AccountSwitchRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The dependent job owners apply the chosen policy to the exact source generation.
/// They stop admitting affected work and keep that fence through the owner's commit.
/// Frozen contexts and unresolved attempts remain attached to their original owners.
public protocol AccountSwitchDrainPort: Sendable {
    func withDrainedAccountJobs<Result: Sendable>(
        _ request: AccountSwitchRequest, _ commit: @Sendable () async throws -> Result
    ) async throws -> Result
}
