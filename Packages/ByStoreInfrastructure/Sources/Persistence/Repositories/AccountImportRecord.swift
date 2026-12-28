@_spi(AccountTransfer) import ByStoreDomain
import Foundation

/// M12's exact protected import record in the existing M17 recovery journal.
struct AccountImportRecord: Codable, Hashable, Sendable, CustomDebugStringConvertible {
    // At most two ADI items, a signing key and certificate, one credential, and 32 protected files.
    static let maximumDestinationResources = 37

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

    struct Destination: Codable, Hashable, Sendable {
        let scope: Scope
        let generations: ContextGenerations
        let resources: [JournalRecoveryResourceArchive]

        init(scope: AccountTeamScope, resources: [RecoveryResource]) {
            self.scope = scope.scope
            generations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
            self.resources = resources.map(JournalRecoveryResourceArchive.init).sorted { $0.stableIdentity < $1.stableIdentity }
        }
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
    // Older pending rows were admitted with both owner associations.
    var contents: AccountTransferContents? = nil
    var format: AccountTransferFormat? = nil
    var protectedArtifact: ProtectedFileReference? = nil
    var emailLocator: String? = nil
    var destination: Destination? = nil

    var ownerContents: AccountTransferContents {
        contents ?? .init(includesProviderState: true, includesSigningIdentity: true)
    }

    var key: String {
        RecoveryRecordCodec.key(kind: .accountImport, identity: "\(scope.installationID.rawValue):\(transferID)")
    }

    var reference: PendingAccountImportReference {
        PendingAccountImportReference(
            transferID: transferID, candidateID: candidateID, candidateRevision: candidateRevision,
            operation: operation, digest: digest, scope: scope, generations: generations, revision: revision
        )
    }

    var status: AccountTransferStatus {
        let state: AccountTransferStatus.Phase
        switch phase {
        case .preparing: state = .preparing
        case .pending: state = .pending
        case .cancelled: state = .cancelled
        case .published: state = .published
        }
        return AccountTransferStatus(reference: reference, phase: state)
    }

    func validate(maximumRevision: UInt64) throws {
        guard scope.accountID != nil, scope.deviceID == nil, scope.appID == nil, scope.sourceID == nil,
              generations.account != nil, generations.device == nil, generations.pairing == nil,
              (scope.teamID == nil) == (generations.team == nil),
              (contents == nil) == (format == nil),
              (protectedArtifact == nil) == (format == nil),
              (emailLocator == nil) == (format == nil),
              candidateRevision.rawValue > 0, retainedUntil.timeIntervalSinceReferenceDate.isFinite,
              revision > 0, revision <= maximumRevision else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        if format == .legacySideconf, !(ownerContents.includesProviderState && ownerContents.includesSigningIdentity) {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        if let file = protectedArtifact {
            guard file.owner == .accountTransfer, file.scope == scope, file.operation == operation,
                  file.generations == generations, file.digest == digest, file.revision == 2 else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        }
        if let emailLocator { _ = try AccountEmailLocator(rawValue: emailLocator) }
        try claimedIdentity?.validate()
        try material.validate(owner: .accountTransfer, purpose: .accountTransfer,
                              scope: scope, generations: generations, protectionClass: .transferMaterial)
        if let stagedSigningKey {
            guard ownerContents.includesSigningIdentity, phase != .preparing, stagedSigningKey.owner == .identities,
                  stagedSigningKey.purpose == .signingKey, stagedSigningKey.protectionClass == .signingKey,
                  stagedSigningKey.scope.accountID == scope.accountID,
                  stagedSigningKey.scope.installationID == scope.installationID,
                  stagedSigningKey.generations.account == generations.account,
                  stagedSigningKey.generations.session == nil else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        }
        if destination != nil || (format != nil && publication != nil) {
            _ = try destinationResources()
        }
        if let publication {
            guard phase == .published, publicationDecisionID != nil, publicationDecisionID != decisionID,
                  (stagedSigningKey != nil) == ownerContents.includesSigningIdentity, publication.batchID == transferID,
                  publication.storeRevision == revision, publication.scopedRevision > 0,
                  publication.scope.accountID == scope.accountID,
                  publication.scope.installationID == scope.installationID,
                  publication.generations.account == generations.account,
                  publication.generations.session == nil,
                  destination.map({ $0.scope == publication.scope && $0.generations == publication.generations }) ?? true,
                  PrivatePersistenceKey.isFingerprint(publication.mutationDigest) else {
                throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
            }
        } else if phase == .published || publicationDecisionID != nil {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
    }

    func protectedResources() throws -> [RecoveryResource] {
        guard let file = protectedArtifact else {
            throw AccountRepositoryFailure.make(.unavailable, operation: operation, scope: scope)
        }
        let files = try RecoveryPartition(family: .accountTransferState, scope: scope, storage: .files(rootID: file.rootID))
        let vault = try RecoveryPartition(family: .accountTransferState, scope: scope, storage: .vault)
        let namespace = try ScopedVault.recoveryNamespaceDigest(for: .accountTransfer(candidateID))
        return [
            try RecoveryResource(partition: files, reference: .file(file)),
            try RecoveryResource(partition: vault, reference: .vault(material, namespaceDigest: namespace))
        ]
    }

    func destinationResources() throws -> [RecoveryResource] {
        guard let destination, format != nil, phase != .preparing, destination.resources.count <= Self.maximumDestinationResources else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        let resources = try destination.resources.map { try $0.value() }
        guard reference.matchesDestination(scope: destination.scope, generations: destination.generations),
              destination.generations.session == nil,
              Set(resources.map(\.key)).count == resources.count,
              resources.allSatisfy({ validDestinationResource($0, destination: destination) }),
              resources.filter({ $0.key.partition.family == .signingKeys }).count == (ownerContents.includesSigningIdentity ? 1 : 0),
              resources.contains(where: {
                  if case .vault(let reference, _) = $0.reference { return reference == stagedSigningKey }
                  return false
              }) == ownerContents.includesSigningIdentity,
              (stagedSigningKey != nil) == ownerContents.includesSigningIdentity else {
            throw AccountRepositoryFailure.make(.integrityFailure, operation: operation, scope: scope)
        }
        return resources
    }

    private func validDestinationResource(_ resource: RecoveryResource, destination: Destination) -> Bool {
        switch resource.reference {
        case .file(let file):
            guard file.operation == operation else { return false }
            switch resource.key.partition.family {
            case .anisetteState:
                return ownerContents.includesProviderState && matchesAccountResource(resource, destination: destination)
            case .identityFiles:
                return ownerContents.includesSigningIdentity && file.scope == destination.scope
                    && file.generations == destination.generations
            default:
                return false
            }
        case .vault(let secret, _):
            switch resource.key.partition.family {
            case .accountCredentials, .anisetteState:
                return (secret.owner != .anisette || ownerContents.includesProviderState)
                    && matchesAccountResource(resource, destination: destination)
            case .signingKeys:
                return ownerContents.includesSigningIdentity && secret.scope.teamID != nil
                    && secret.scope == destination.scope && secret.generations == destination.generations
            case .identityFiles:
                return ownerContents.includesSigningIdentity && secret.scope == destination.scope
                    && secret.generations == destination.generations
            default:
                return false
            }
        }
    }

    private func matchesAccountResource(_ resource: RecoveryResource, destination: Destination) -> Bool {
        let scope = resource.key.partition.scope
        return scope.installationID == destination.scope.installationID && scope.accountID == destination.scope.accountID
            && scope.teamID == nil && scope.deviceID == nil && scope.appID == nil && scope.sourceID == nil
            && resource.generations == ContextGenerations(account: destination.generations.account)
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
    var protection: AccountTransferProtection? = nil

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
