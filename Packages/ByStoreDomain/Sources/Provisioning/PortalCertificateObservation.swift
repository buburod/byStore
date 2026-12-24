import CryptoKit
import Foundation

/// Consistency evidence over one exact certificate observation and authorization context.
public struct PortalCertificateObservationDigest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let digest: SHA256Digest

    fileprivate init(_ digest: SHA256Digest) {
        self.digest = digest
    }

    public var description: String { "PortalCertificateObservationDigest(<redacted>)" }
    public var debugDescription: String { description }
}

/// The certificate list route is part of the target identity. Consumers select it from the
/// authenticated team program established by M03.
public enum PortalCertificateListRoute: String, Hashable, Sendable {
    case developerPortal
    case developerServices2
}

/// Correlates the M06 revocation intent and the distinct M05 operation. It is an immutable
/// description for owner admission. M17 still requires the exact durable owner authorization.
public struct PortalCertificateRevocationBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let intent: IdentityEffectPrecondition
    public let identity: IdentityReference
    public let configurationRevision: ConfigurationRevision
    public let operation: OperationIdentity
    public let effectID: EffectID
    public let route: PortalCertificateListRoute
    public let sessionReference: SessionReference
    public let sessionLeaseID: UUID
    public let sessionDeadline: MonotonicDeadline

    public init(
        intent: IdentityEffectPrecondition,
        identityEffect: EffectIntent,
        identity: IdentityReference,
        configurationRevision: ConfigurationRevision,
        operation: OperationIdentity,
        effectID: EffectID,
        route: PortalCertificateListRoute,
        signingSession: SessionLease,
        portalSession: SessionLease,
        at now: MonotonicInstant
    ) throws {
        try intent.validate(session: signingSession, effect: identityEffect, at: now)
        try portalSession.validate(scope: intent.scope, purpose: .portalMutation, at: now)
        let scope = intent.scope
        guard identity.identityID == intent.identityID,
              identity.identityRevision == intent.revision,
              identity.scope == scope.scope,
              identity.generations.account == scope.generations.account,
              identity.generations.team == scope.generations.team,
              scope.scope.deviceID == nil, scope.scope.appID == nil, scope.scope.sourceID == nil,
              signingSession.reference == portalSession.reference,
              signingSession.leaseID != portalSession.leaseID,
              operation.operationID != intent.operation.operationID,
              operation.attemptID != intent.operation.attemptID,
              effectID != intent.effectID,
              intent.deadline.instant <= portalSession.deadline.instant else {
            throw PortalContractFailure.stale(operation: operation, scope: scope.scope)
        }
        self.intent = intent
        self.identity = identity
        self.configurationRevision = configurationRevision
        self.operation = operation
        self.effectID = effectID
        self.route = route
        sessionReference = portalSession.reference
        sessionLeaseID = portalSession.leaseID
        sessionDeadline = portalSession.deadline
    }

    fileprivate func validate(
        session: SessionLease,
        identity currentIdentity: IdentityReference,
        configurationRevision currentConfiguration: ConfigurationRevision,
        at now: MonotonicInstant
    ) throws {
        let scope = intent.scope
        guard !Task.isCancelled else {
            throw PortalContractFailure.cancelled(operation: operation, scope: scope.scope)
        }
        guard !intent.deadline.isExpired(at: now) else {
            throw PortalContractFailure.expired(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .portalMutation, at: now)
        guard currentIdentity == identity, currentConfiguration == configurationRevision,
              session.reference == sessionReference, session.leaseID == sessionLeaseID,
              session.deadline == sessionDeadline else {
            throw PortalContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "PortalCertificateRevocationBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// One decoded row from the bounded authenticated listing. M05 must account for every row and
/// obtain canonical leaf DER from its parser before constructing this value.
@_spi(PortalTransport)
public struct PortalCertificateListRow: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let resource: PortalResourceKey
    public let certificateID: CertificateID
    /// nil means the wire field is absent. A present, unrecognized field remains .unknown.
    public let status: PortalCertificateStatus?

    public init(resource: PortalResourceKey, leafDER: Data, status: PortalCertificateStatus?) throws {
        guard resource.kind == .certificate,
              !leafDER.isEmpty, leafDER.count <= IdentityCertificateMaterialRead.maximumTotalBytes else {
            throw PortalContractFailure.invalid()
        }
        self.resource = resource
        certificateID = CertificateID(digest: try SHA256Digest(bytes: Data(SHA256.hash(data: leafDER))))
        self.status = status
    }

    public var description: String { "PortalCertificateListRow(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PortalTransport)
public enum PortalCertificateListCompleteness: Sendable {
    case complete
    case incomplete
}

/// Consistency evidence derived from a complete, authenticated listing and the exact M06 material
/// read. Construction belongs to the selected transport. It grants no dispatch or lifecycle authority.
public struct PortalCertificateObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Reuse the established discovery ceiling of 1,024 bounded pages.
    private static let maximumResources = 1_024 * PortalPageRequest.maximumPageSize

    public let binding: PortalCertificateRevocationBinding
    public let resource: PortalResourceKey
    public let status: PortalCertificateStatus
    public let digest: PortalCertificateObservationDigest
    public let requestID: RequestID
    public let startedAt: MonotonicInstant
    public let completedAt: MonotonicInstant

    @_spi(PortalTransport)
    public init(
        binding: PortalCertificateRevocationBinding,
        resource: PortalResourceKey,
        material: IdentityCertificateMaterialRead,
        rows: [PortalCertificateListRow],
        completeness: PortalCertificateListCompleteness,
        route: PortalCertificateListRoute,
        requestID: RequestID,
        startedAt: MonotonicInstant,
        completedAt: MonotonicInstant,
        session: SessionLease,
        at now: MonotonicInstant
    ) throws {
        let scope = binding.intent.scope
        try binding.validate(session: session, identity: material.identity,
                             configurationRevision: binding.configurationRevision, at: now)
        guard startedAt <= completedAt, completedAt <= now,
              route == binding.route, let teamID = scope.teamID,
              rows.count <= Self.maximumResources,
              resource.kind == .certificate else {
            throw PortalContractFailure.invalid(operation: binding.operation, scope: scope.scope)
        }
        guard case .complete = completeness else {
            throw PortalContractFailure.make(
                .unavailable, domain: .authorization, operation: binding.operation, scope: scope.scope
            )
        }
        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: teamID)
        let fingerprint = binding.intent.signingKey.certificateID
        let actual = try SHA256Digest(bytes: Data(SHA256.hash(data: material.leafDER)))
        guard resource.accountTeam == team, material.certificateID == fingerprint,
              actual == fingerprint.digest,
              rows.allSatisfy({ $0.resource.accountTeam == team }),
              Set(rows.map(\.resource)).count == rows.count else {
            throw PortalContractFailure.stale(operation: binding.operation, scope: scope.scope)
        }

        let matches = rows.filter { $0.certificateID == fingerprint }
        // ADR-031 admits the exact listed free-team leaf without inferring an active status.
        guard matches.count == 1, let match = matches.first, match.resource == resource,
              route == .developerPortal ? match.status == .active : match.status == nil else {
            throw PortalContractFailure.make(
                .unavailable, domain: .authorization, operation: binding.operation, scope: scope.scope
            )
        }
        self.binding = binding
        self.resource = resource
        status = match.status ?? .unknown
        self.requestID = requestID
        self.startedAt = startedAt
        self.completedAt = completedAt
        digest = try Self.digest(binding: binding, resource: resource, status: status)
    }

    /// Check the exact facts and independent current bindings at the final handoff boundary.
    /// The caller performs durable, single-use admission in the same local serialization boundary.
    public func validateFresh(
        _ fresh: Self,
        effect: EffectIntent,
        session: SessionLease,
        currentIdentity: IdentityReference,
        currentConfigurationRevision: ConfigurationRevision,
        at now: MonotonicInstant
    ) throws {
        try validateForReservation(effect: effect, session: session, currentIdentity: currentIdentity,
                                   currentConfigurationRevision: currentConfigurationRevision, at: now)
        guard fresh.binding == binding, fresh.resource == resource,
              fresh.digest == digest, fresh.requestID != requestID,
              fresh.startedAt >= completedAt, fresh.completedAt <= now else {
            throw PortalContractFailure.stale(operation: binding.operation, scope: binding.intent.scope.scope)
        }
    }

    /// Validate the exact immutable binding before a reservation. Freshness still requires a
    /// second authenticated listing and a single-use M17 admission.
    @_spi(PortalTransport)
    public func validateForReservation(
        effect: EffectIntent,
        session: SessionLease,
        currentIdentity: IdentityReference,
        currentConfigurationRevision: ConfigurationRevision,
        at now: MonotonicInstant
    ) throws {
        try binding.validate(session: session, identity: currentIdentity,
                             configurationRevision: currentConfigurationRevision, at: now)
        let expectedSubjects: Set<EvidenceSubjectID> = [.team(resource.accountTeam), resource.evidenceSubject]
        guard completedAt <= now,
              effect.operationID == binding.operation.operationID,
              effect.attemptID == binding.operation.attemptID,
              effect.effectID == binding.effectID, effect.kind == .portalMutation,
              effect.scope == binding.intent.scope.scope, effect.generations == binding.intent.scope.generations,
              effect.subjectIDs.count == expectedSubjects.count,
              Set(effect.subjectIDs) == expectedSubjects, effect.priorDigest == digest.digest,
              effect.desiredDigest != nil, effect.deadline == binding.intent.deadline, effect.requiresObservation else {
            throw PortalContractFailure.stale(operation: binding.operation, scope: binding.intent.scope.scope)
        }
    }

    private static func digest(
        binding: PortalCertificateRevocationBinding,
        resource: PortalResourceKey,
        status: PortalCertificateStatus
    ) throws -> PortalCertificateObservationDigest {
        let scope = binding.intent.scope
        guard let account = scope.generations.account, let session = scope.generations.session,
              let team = scope.generations.team else {
            throw PortalContractFailure.invalid(operation: binding.operation, scope: scope.scope)
        }
        let fields = [
            bytes("byStore.portal.certificate.observation.v1"), binding.intent.signingKey.certificateID.digest.bytes,
            bytes(resource.kind.rawValue), bytes(resource.resourceID.rawValue),
            uuid(scope.installationID.rawValue), uuid(scope.accountID.rawValue), bytes(resource.accountTeam.appleTeamID.rawValue),
            bytes(status.rawValue), bytes(binding.route.rawValue),
            uuid(binding.sessionReference.sessionID.rawValue), uuid(binding.sessionLeaseID), bytes(ApplePurpose.portalMutation.rawValue),
            uuid(binding.intent.operation.operationID.rawValue), uuid(binding.intent.operation.attemptID.rawValue),
            uuid(binding.intent.effectID.rawValue), uuid(binding.operation.operationID.rawValue),
            uuid(binding.operation.attemptID.rawValue), uuid(binding.effectID.rawValue),
            uuid(binding.identity.identityID.rawValue), number(binding.identity.identityRevision.rawValue),
            number(binding.identity.inventoryRevision.rawValue), number(binding.configurationRevision.rawValue),
            number(account.rawValue), number(session.rawValue), number(team.rawValue)
        ]
        var hash = SHA256()
        for field in fields {
            hash.update(data: number(UInt64(field.count)))
            hash.update(data: field)
        }
        return try PortalCertificateObservationDigest(SHA256Digest(bytes: Data(hash.finalize())))
    }

    private static func bytes(_ text: String) -> Data { Data(text.utf8) }
    private static func uuid(_ value: UUID) -> Data { bytes(value.uuidString.lowercased()) }

    private static func number(_ integer: UInt64) -> Data {
        withUnsafeBytes(of: integer.bigEndian) { Data($0) }
    }

    public var description: String { "PortalCertificateObservation(<redacted>)" }
    public var debugDescription: String { description }
}
