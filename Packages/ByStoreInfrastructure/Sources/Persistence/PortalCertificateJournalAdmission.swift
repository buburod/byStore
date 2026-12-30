import CoreData
import Foundation
import ByStoreDomain

/// The scoped provider holds its current M03 session and M06 consent fence from successful
/// validation until the body returns. Acquiring the M17 writer must occur inside the body.
/// A production provider requires the later M03 producer and M06 lifecycle integration.
protocol PortalCertificateAuthorityFence: Sendable {
    func withCurrent<Result: Sendable>(
        _ request: PortalCertificateAuthorization,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result

    /// A current M03 signing-identity lease fences local owner settlement only.
    func withCurrentSigningAuthority<Result: Sendable>(
        _ session: SessionLease,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result
}

extension PortalCertificateAuthorityFence {
    func withCurrentSigningAuthority<Result: Sendable>(
        _ session: SessionLease,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        throw PortalTransportFailure.make(.unavailable, scope: session.scope.scope)
    }
}

/// The authorization is a request to the owner fence. Constructing it grants no authority.
struct PortalCertificateAuthorization: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let consentID: UUID
    let original: PortalCertificateObservation
    let signingSession: SessionLease
    let portalSession: SessionLease
    let identityEffect: EffectIntent
    let portalEffect: EffectIntent
    let configurationScope: SettingScope
    var ownerLeafReference: SecretRef? = nil
    var ownerConsent: IdentityCertificateRevocationConsent? = nil

    var description: String { "PortalCertificateAuthorization(<redacted>)" }
    var debugDescription: String { description }

    var identity: PortalCertificateJournalIdentity {
        PortalCertificateJournalIdentity(self)
    }
}

/// A prepared transport can either synchronously submit the already bound request once or
/// definitively refuse. Waiting for the response is a distinct, asynchronous step.
struct PortalPreparedRevocation: Sendable {
    let requestID: RequestID
    let submit: @Sendable () -> PortalSubmittedRevocation?
}

struct PortalSubmittedRevocation: Sendable {
    let response: @Sendable () async throws -> PortalWireReply
}

enum PortalCertificateOutcome: String, Codable, Hashable, Sendable {
    case notDispatched
    case confirmedSuccess
    case confirmedRejection
    case partial
    case unknown

    var retainsProtection: Bool {
        switch self {
        case .notDispatched, .confirmedRejection:
            return false
        case .confirmedSuccess, .partial, .unknown:
            // A successful Portal effect has no M06 lifecycle authority. Keep the key
            // fenced until the exact owner transition can be reconciled.
            return true
        }
    }
}

/// Stable journal identity. Lease references, deadlines and private material are transient.
/// The existing digest binds the exact session, route, target and revisions without serializing them as authority.
struct PortalCertificateJournalIdentity: Codable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    let intent: OperationIdentity
    let intentEffect: EffectID
    let operation: OperationIdentity
    let effect: EffectID
    let consent: UUID
    let resource: AccountTeamResourceKey
    let signingKey: SigningIdentityKey
    let identityID: IdentityID
    let scope: Scope
    let generations: ContextGenerations
    let identityGenerations: ContextGenerations
    let identityRevision: UInt64
    let inventoryRevision: UInt64
    let configurationRevision: ConfigurationRevision
    let configurationScope: SettingScope
    let observationDigest: SHA256Digest
    let identityPriorDigest: SHA256Digest
    let identityDesiredDigest: SHA256Digest
    let effectDesiredDigest: SHA256Digest?
    let ownerPlan: OwnerPlan?

    struct OwnerPlan: Codable, Hashable, Sendable {
        let revision: UInt64
        let digest: SHA256Digest
    }

    init(_ authorization: PortalCertificateAuthorization) {
        let observation = authorization.original
        let binding = observation.binding
        intent = binding.intent.operation
        intentEffect = binding.intent.effectID
        operation = binding.operation
        effect = binding.effectID
        consent = authorization.consentID
        resource = observation.resource.identity
        signingKey = binding.intent.signingKey
        identityID = binding.identity.identityID
        scope = binding.intent.scope.scope
        generations = binding.intent.scope.generations
        identityGenerations = binding.identity.generations
        identityRevision = binding.identity.identityRevision.rawValue
        inventoryRevision = binding.identity.inventoryRevision.rawValue
        configurationRevision = binding.configurationRevision
        configurationScope = authorization.configurationScope
        observationDigest = observation.digest.digest
        identityPriorDigest = binding.intent.priorStateDigest
        identityDesiredDigest = binding.intent.desiredStateDigest
        effectDesiredDigest = authorization.portalEffect.desiredDigest
        if authorization.ownerLeafReference != nil {
            ownerPlan = OwnerPlan(revision: authorization.identityEffect.planVersion.revision,
                                  digest: authorization.identityEffect.planVersion.digest)
        } else {
            ownerPlan = nil
        }
    }

    func matches(_ request: IdentityCertificateRevocationRequest) -> Bool {
        intent == request.operation && intentEffect == request.intent.effectID
            && identityID == request.identity.identityID
            && signingKey.certificateID == request.certificateID
            && resource == request.resource.identity
            && scope == request.identity.scope && generations == request.owner.generations
            && identityGenerations == request.identity.generations
            && identityRevision == request.identity.identityRevision.rawValue
            && inventoryRevision == request.identity.inventoryRevision.rawValue
            && configurationScope == request.configurationScope
            && configurationRevision == request.configurationRevision
            && ownerPlan == OwnerPlan(revision: request.intent.planVersion.revision, digest: request.intent.planVersion.digest)
            && request.intent.priorDigest == identityPriorDigest
            && request.intent.desiredDigest == identityDesiredDigest
    }

    static let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    var key: String { Self.journalKey(installationID: scope.installationID, operationID: intent.operationID) }

    static func journalKey(installationID: InstallationID, operationID: OperationID) -> String {
        RecoveryRecordCodec.key(kind: .portalCertificateDispatch,
            identity: "\(installationID.rawValue.uuidString.lowercased()):\(operationID.rawValue.uuidString.lowercased())")
    }

    func validate() throws {
        guard let teamID = scope.teamID, let accountID = scope.accountID,
              consent != Self.zeroUUID, resource.kind == .certificate,
              resource.accountTeam == AccountTeamKey(accountID: accountID, appleTeamID: teamID),
              signingKey.accountTeam == resource.accountTeam,
              operation.operationID != intent.operationID, operation.attemptID != intent.attemptID,
              effect != intentEffect, identityRevision > 0, inventoryRevision > 0,
              generations.account != nil, generations.session != nil, generations.team != nil,
              identityGenerations.account == generations.account, identityGenerations.team == generations.team,
              configurationScope.identity.installationID == scope.installationID,
              configurationScope.kind == .global || configurationScope.identity == scope,
              effectDesiredDigest != nil else {
            throw PortalTransportFailure.make(.integrityFailure, scope: scope)
        }
        _ = try PortalResourceKey(identity: resource)
        _ = try AccountTeamScope(scope: scope, generations: generations)
    }

    var description: String { "PortalCertificateJournalIdentity(<redacted>)" }
    var debugDescription: String { description }
}

struct PortalCertificateJournalRecord: Codable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    struct Claim: Codable, Hashable, Sendable {
        let id: UUID
        let requestID: RequestID
    }

    struct OwnerSettlement: Codable, Hashable, Sendable {
        let claimID: UUID
        let outcomeRevision: UInt64
        let identityRevision: UInt64
        let inventoryRevision: UInt64
    }

    let identity: PortalCertificateJournalIdentity
    let reservedRevision: UInt64
    let protectedResources: [RecoveryPhysicalResourceIdentity]
    var revision: UInt64
    var claim: Claim?
    var outcome: PortalCertificateOutcome?
    var ownerLeafReference: SecretRef? = nil
    var ownerSettlement: OwnerSettlement? = nil

    var retainsProtection: Bool { ownerSettlement == nil && (outcome?.retainsProtection ?? true) }

    func validate(rowRevision: UInt64, maximumRevision: UInt64) throws {
        try identity.validate()
        guard reservedRevision > 0, revision == rowRevision, revision <= maximumRevision,
              (ownerLeafReference == nil) == (identity.ownerPlan == nil),
              protectedResources.count == 1, protectedResources.allSatisfy({
                  $0.family == .signingKeys && $0.storage == .vault && $0.owner == .identities
                      && $0.scope == identity.scope && $0.generations == identity.identityGenerations
              }) else {
            throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
        }
        if let claim {
            guard claim.id != PortalCertificateJournalIdentity.zeroUUID,
                  claim.requestID.rawValue != PortalCertificateJournalIdentity.zeroUUID, reservedRevision < revision else {
                throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
            }
        } else if !(outcome == nil && revision == reservedRevision)
                    && !(outcome == .notDispatched && ownerLeafReference != nil && revision > reservedRevision) {
            throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
        }
        try ownerLeafReference?.validate(owner: .identities, purpose: .identityCertificateMaterial,
            scope: identity.scope, generations: identity.identityGenerations, protectionClass: .identityCertificateMaterial)
        if let settlement = ownerSettlement {
            let (nextIdentity, identityOverflow) = identity.identityRevision.addingReportingOverflow(1)
            guard ownerLeafReference != nil, outcome == .confirmedSuccess, settlement.claimID == claim?.id,
                  settlement.outcomeRevision > reservedRevision, settlement.outcomeRevision < revision,
                  !identityOverflow, settlement.identityRevision == nextIdentity,
                  settlement.inventoryRevision > identity.inventoryRevision else {
                throw PortalTransportFailure.make(.integrityFailure, scope: identity.scope)
            }
        }
    }

    var description: String { "PortalCertificateJournalRecord(<redacted>)" }
    var debugDescription: String { description }
}

/// M06's exact owner proposal. M17 consumes it only with the recorded successful claim,
/// the unchanged owner binding and an independently fenced current signing-identity lease.
struct PortalCertificateOwnerTransition: Sendable {
    let record: PortalCertificateJournalRecord
    let prior: IdentityKeyBindingRecord
    let revoked: IdentityKeyBindingRecord
    let session: SessionLease
    let resolution: IdentityCertificateRevocationResolution
    let expectedInventoryRevision: UInt64

    static func bindingAfterRevocation(_ binding: IdentityKeyBindingRecord) throws -> IdentityKeyBindingRecord {
        let report = binding.identity
        let (revision, overflow) = report.revision.rawValue.addingReportingOverflow(1)
        guard !overflow else { throw PortalTransportFailure.make(.invariantViolation, scope: report.scope) }
        let updated = try IdentityReport(identityID: report.identityID, signingKey: report.signingKey,
            keyOwner: report.keyOwner, scope: report.scope, generations: report.generations,
            revision: IdentityRevision(rawValue: revision), lifecycleStatus: .revoked,
            keyAvailability: report.keyAvailability, keyCorrespondence: report.keyCorrespondence,
            certificate: report.certificate, profileMembership: report.profileMembership, observedAt: report.observedAt)
        return try IdentityKeyBindingRecord(identity: updated, keyReference: binding.keyReference,
            certificateMaterialReference: binding.certificateMaterialReference, exportPolicy: binding.exportPolicy)
    }
}

enum PortalCertificateAdmissionResult: Sendable {
    case reserved(PortalCertificateJournalRecord)
    case existing(PortalCertificateJournalRecord)
    case refused(PortalCertificateJournalRecord)
    case submitted(PortalCertificateJournalRecord, PortalSubmittedRevocation)
}

/// Represents a verified reply whose durable save may be retried by exact claim. It is not
/// dispatch authority and cannot be constructed by a caller of the adapter.
struct PortalCertificateOutcomeEvidence: Sendable {
    fileprivate let identity: PortalCertificateJournalIdentity
    fileprivate let claim: PortalCertificateJournalRecord.Claim
    fileprivate let outcome: PortalCertificateOutcome

    var exactIdentity: PortalCertificateJournalIdentity { identity }
    var exactClaim: PortalCertificateJournalRecord.Claim { claim }
    var verifiedOutcome: PortalCertificateOutcome { outcome }
}

struct PortalCertificateOutcomePending: Error, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let evidence: PortalCertificateOutcomeEvidence
    var description: String { "PortalCertificateOutcomePending(<redacted>)" }
    var debugDescription: String { description }
}

/// Runs only the approved certificate admission. It starts no workflow and doesn't choose a
/// replacement authorization on an uncertain or already-reserved intent.
struct PortalCertificateJournalAdmission: Sendable {
    let store: PrivateStore
    let schema: StoreSchema
    let authority: any PortalCertificateAuthorityFence

    func read(_ identity: PortalCertificateJournalIdentity) async throws -> PortalCertificateJournalRecord? {
        try await store.readPortalCertificateRecord(identity, schema: schema)
    }

    func read(_ original: IdentityCertificateRevocationRequest) async throws -> PortalCertificateJournalRecord? {
        try await store.readPortalCertificateRecord(original, schema: schema)
    }

    func closeUnclaimed(_ reservation: PortalCertificateJournalRecord) async throws -> PortalCertificateJournalRecord {
        try await store.closeUnclaimedPortalCertificate(reservation, schema: schema)
    }

    func settle(_ transition: PortalCertificateOwnerTransition) async throws -> PortalCertificateJournalRecord {
        try await authority.withCurrentSigningAuthority(transition.session) {
            try await store.settlePortalCertificateOwnerTransition(transition, schema: schema)
        }
    }

    func reserve(_ request: PortalCertificateAuthorization) async throws -> PortalCertificateAdmissionResult {
        try await authority.withCurrent(request) {
            try await store.reservePortalCertificate(request, schema: schema)
        }
    }

    func submit(_ request: PortalCertificateAuthorization, fresh: PortalCertificateObservation,
                expected: PortalCertificateJournalRecord, prepared: PortalPreparedRevocation) async throws
    -> PortalCertificateAdmissionResult {
        try await authority.withCurrent(request) {
            try await store.submitPortalCertificate(request, fresh: fresh, expected: expected,
                prepared: prepared, schema: schema)
        }
    }

    func reconcile(_ pending: PortalCertificateOutcomePending) async throws -> PortalCertificateJournalRecord {
        try await store.recordPortalCertificateOutcome(pending.evidence, schema: schema)
    }

    func record(delivery: PortalCertificateJournalRecord, outcome: PortalCertificateOutcome) async throws
    -> PortalCertificateJournalRecord {
        guard let claim = delivery.claim else {
            throw PortalTransportFailure.make(.integrityFailure, scope: delivery.identity.scope)
        }
        let evidence = PortalCertificateOutcomeEvidence(identity: delivery.identity, claim: claim, outcome: outcome)
        do {
            // A cancellation from after submission must not discard a verified reply.
            return try await store.recordPortalCertificateOutcome(evidence, schema: schema)
        } catch {
            throw PortalCertificateOutcomePending(evidence: evidence)
        }
    }
}

/// Called by the M17 writer with its existing context and barrier held. Cancellation is latched
/// independently of Core Data's executor and ordered with the synchronous transport handoff.
final class PortalHandoffCancellation: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }

    func handoff(at clock: any MonotonicClock, deadline: MonotonicDeadline,
                 prepared: PortalPreparedRevocation) -> PortalSubmittedRevocation? {
        submit(at: clock, deadline: deadline, prepared.submit)
    }

    func submit<Result>(at clock: any MonotonicClock, deadline: MonotonicDeadline, _ handoff: () -> Result?) -> Result? {
        lock.withLock {
            guard !cancelled, !Task.isCancelled, !deadline.isExpired(at: clock.now()) else { return nil }
            return handoff()
        }
    }
}
