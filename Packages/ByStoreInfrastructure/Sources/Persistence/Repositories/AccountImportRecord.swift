import ByStoreDomain
import Foundation

/// M12's exact protected import record in the existing M17 recovery journal.
struct AccountImportRecord: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    enum Phase: String, Codable, Sendable {
        case preparing, pending, cancelled, published
    }

    struct IdentityClaim: Hashable, Codable, Sendable, CustomDebugStringConvertible {
        let realm: AppleRealmID
        let dsid: AppleDSID

        init(_ claim: AppleAccountIdentityClaim) {
            realm = claim.realmID
            dsid = claim.dsid
        }

        func validate() throws {
            _ = try AppleAccountIdentityClaim(realmID: realm, dsid: dsid)
        }

        var debugDescription: String { "AccountImportRecord.IdentityClaim(<redacted>)" }
    }

    let transferID: UUID
    let candidateID: AccountTransferCandidateID
    let candidateRevision: TransferCandidateRevision
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let digest: SHA256Digest
    let decisionID: DecisionID
    let provider: ProviderRevision
    let material: SecretRef
    let retainedUntil: Date
    var revision: UInt64
    var phase: Phase
    var claimedIdentity: IdentityClaim? = nil
    var stagedSigningKey: SecretRef? = nil
    var publicationDecisionID: DecisionID? = nil
    var publication: ConfigurationGenerationCommitWitness?

    var key: String {
        RecoveryRecordCodec.key(kind: .accountImport, identity: "\(scope.installationID.rawValue):\(transferID)")
    }

    var reference: PendingAccountImportReference {
        PendingAccountImportReference(
            transferID: transferID, candidateID: candidateID, candidateRevision: candidateRevision,
            operation: operation, digest: digest, scope: scope, generations: generations, revision: revision
        )
    }

    func validate(maximumRevision: UInt64) throws {
        guard scope.accountID != nil, scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              generations.account != nil, generations.device == nil, generations.pairing == nil,
              (scope.teamID == nil) == (generations.team == nil),
              candidateRevision.rawValue > 0, retainedUntil.timeIntervalSinceReferenceDate.isFinite,
              revision > 0, revision <= maximumRevision else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        try claimedIdentity?.validate()
        try material.validate(owner: .accountTransfer, purpose: .accountTransfer,
                              scope: scope, generations: generations, protectionClass: .transferMaterial)
        if let stagedSigningKey {
            guard phase != .preparing, stagedSigningKey.owner == .identities,
                  stagedSigningKey.purpose == .signingKey, stagedSigningKey.protectionClass == .signingKey,
                  stagedSigningKey.scope.accountID == scope.accountID,
                  stagedSigningKey.scope.installationID == scope.installationID,
                  stagedSigningKey.generations.account == generations.account,
                  stagedSigningKey.generations.session == nil else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        }
        if let publication {
            guard phase == .published, publicationDecisionID != nil, publicationDecisionID != decisionID,
                  stagedSigningKey != nil, publication.batchID == transferID,
                  publication.storeRevision == revision, publication.scopedRevision > 0,
                  publication.scope.accountID == scope.accountID,
                  publication.scope.installationID == scope.installationID,
                  publication.generations.account == generations.account,
                  publication.generations.session == nil,
                  PrivatePersistenceKey.isFingerprint(publication.mutationDigest) else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        } else if phase == .published || publicationDecisionID != nil {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
    }

    var debugDescription: String { "AccountImportRecord(\(phase.rawValue), <redacted>)" }
}

struct AccountImportAdmission: Sendable, CustomDebugStringConvertible {
    let candidate: PendingAccountImportReference
    let authenticatedIdentity: VerifiedAppleAccountIdentity
    let authenticatedScope: AccountTeamScope
    let provider: ProviderRevision
    let deadline: MonotonicDeadline
    let observedStoreRevision: StoreRevision
    let destinationDecision: DecisionID

    var debugDescription: String { "AccountImportAdmission(<redacted>)" }
}

enum AccountRepositoryFailure {
    static func make(_ code: FailureCode, operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        let domain: FailureDomain
        switch code {
        case .cancelled: domain = .cancellation
        case .userRejected, .staleGeneration: domain = .authorization
        default: domain = .persistence
        }
        return Failure(
            classification: FailureClassification(
                domain: domain, code: code, phase: .committing, retry: code == .unknownOutcome ? .afterReconciliation : .userAction,
                effectCertainty: code == .unknownOutcome ? .unknown : .unavailable,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
            ),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope
        )
    }
}
