import ByStoreDomain
import Dispatch
import Foundation

/// Temporal certificate validity only. This value does not establish issuer trust, revocation
/// status, private-key availability, key correspondence, or signing eligibility.
public enum CertificateTemporalValidity: String, CaseIterable, Hashable, Sendable {
    case notYetValid
    case valid
    case expired
}

/// A read-only certificate status request pinned to the exact selected M06 inventory row.
public struct CertificateStatusRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identity: IdentityReference
    public let operation: OperationIdentity
    public let deadline: MonotonicDeadline
    public let policy: IdentityPolicy

    public init(
        identity: IdentityReference,
        operation: OperationIdentity,
        deadline: MonotonicDeadline,
        policy: IdentityPolicy
    ) {
        self.identity = identity
        self.operation = operation
        self.deadline = deadline
        self.policy = policy
    }

    public var description: String { "CertificateStatusRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable result of a temporal and revocation observation. It is not persisted and is not an
/// IdentityPolicy authorization decision. A caller must still resolve and validate a current
/// M06 selection before a signing operation.
public struct CertificateStatusSnapshot: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let expiration: CertificateExpirationStatus
    public let revocation: CertificateStatusEvidence
    public let checkedAt: Date
    public let evidenceFreshUntil: Date?

    fileprivate init(
        expiration: CertificateExpirationStatus,
        revocation: CertificateStatusEvidence,
        checkedAt: Date,
        evidenceFreshUntil: Date?
    ) {
        self.expiration = expiration
        self.revocation = revocation
        self.checkedAt = checkedAt
        self.evidenceFreshUntil = evidenceFreshUntil
    }

    public var description: String { "CertificateStatusSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// M06 status orchestration. It reads a revision-pinned identity and its M17-held public
/// certificate material, delegates trust/revocation evaluation to Infrastructure, then checks
/// identity revision and generations again before returning. It never writes M06 status state.
public struct CertificateExpirationStatusService: Sendable {
    private let identities: any IdentitiesPort
    private let evaluator: any CertificateStatusEvaluationPort
    private let monotonicNow: @Sendable () -> MonotonicInstant
    private let wallNow: @Sendable () -> Date

    public init(
        identities: any IdentitiesPort,
        evaluator: any CertificateStatusEvaluationPort,
        monotonicNow: @escaping @Sendable () -> MonotonicInstant = {
            MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        },
        wallNow: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.identities = identities
        self.evaluator = evaluator
        self.monotonicNow = monotonicNow
        self.wallNow = wallNow
    }

    public func inspect(_ request: CertificateStatusRequest) async throws -> CertificateStatusSnapshot {
        try checkBoundary(request, phase: .validating)
        let report = try await identities.inspect(request.identity)
        try checkBoundary(request, phase: .observing)
        try validate(report, matches: request.identity, operation: request.operation)

        let initialTime = wallNow()
        let initialExpiration = try CertificateExpirationStatus(report: report, at: initialTime)
        guard initialExpiration.result == .valid else {
            let action: CertificateStatusNextAction = initialExpiration.result == .expired
                ? .replaceCertificate : .inspectIdentity
            let evidence = try CertificateStatusEvidence(
                identity: request.identity,
                certificateID: report.certificate.certificateID,
                status: .unknown,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: action
            )
            let snapshot = CertificateStatusSnapshot(
                expiration: initialExpiration,
                revocation: evidence,
                checkedAt: initialTime,
                evidenceFreshUntil: nil
            )
            try checkBoundary(request, phase: .observing)
            return snapshot
        }

        let material: IdentityCertificateMaterialRead
        do {
            let materialRequest = IdentityCertificateMaterialRequest(
                identity: request.identity,
                operation: request.operation,
                deadline: request.deadline
            )
            material = try await identities.readCertificateMaterial(materialRequest)
        } catch let failure as Failure where failure.code == .unavailable {
            try checkBoundary(request, phase: .observing)
            let checkedAt = wallNow()
            let latest = try await identities.inspect(request.identity)
            try checkBoundary(request, phase: .observing)
            try validate(latest, matches: request.identity, operation: request.operation)
            let expiration = try CertificateExpirationStatus(report: latest, at: checkedAt)
            let unavailable = try CertificateStatusEvidence(
                identity: request.identity,
                certificateID: latest.certificate.certificateID,
                status: .unknown,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: .inspectIdentity
            )
            let snapshot = CertificateStatusSnapshot(
                expiration: expiration,
                revocation: unavailable,
                checkedAt: checkedAt,
                evidenceFreshUntil: nil
            )
            try checkBoundary(request, phase: .observing)
            return snapshot
        }
        try checkBoundary(request, phase: .observing)
        guard material.identity == request.identity,
              material.certificateID == report.certificate.certificateID else {
            throw IdentityStatusFailure.stale(operation: request.operation, scope: request.identity.scope)
        }

        let requestedAt = wallNow()
        let evaluationRequest = try CertificateStatusEvaluationRequest(
            material: material,
            operation: request.operation,
            deadline: request.deadline,
            requestedAt: requestedAt
        )
        let evaluated: CertificateStatusEvidence
        do {
            evaluated = try await evaluator.evaluateCertificateStatus(evaluationRequest)
        } catch let failure as Failure where failure.code == .unavailable {
            evaluated = try CertificateStatusEvidence(
                identity: request.identity,
                certificateID: report.certificate.certificateID,
                status: .unavailable,
                evidenceLevel: nil,
                observedAt: nil,
                platformValidUntil: nil,
                nextAction: .retryWhenAvailable
            )
        }
        try checkBoundary(request, phase: .observing)

        let latest = try await identities.inspect(request.identity)
        try checkBoundary(request, phase: .observing)
        try validate(latest, matches: request.identity, operation: request.operation)
        guard evaluated.identity == request.identity,
              evaluated.certificateID == latest.certificate.certificateID else {
            throw IdentityStatusFailure.stale(operation: request.operation, scope: request.identity.scope)
        }

        let checkedAt = wallNow()
        let expiration = try CertificateExpirationStatus(report: latest, at: checkedAt)
        let (revocation, freshUntil) = try normalize(
            evaluated,
            request: request,
            checkedAt: checkedAt
        )
        let snapshot = CertificateStatusSnapshot(
            expiration: expiration,
            revocation: revocation,
            checkedAt: checkedAt,
            evidenceFreshUntil: freshUntil
        )
        try checkBoundary(request, phase: .observing)
        return snapshot
    }

    private func normalize(
        _ evidence: CertificateStatusEvidence,
        request: CertificateStatusRequest,
        checkedAt: Date
    ) throws -> (CertificateStatusEvidence, Date?) {
        switch evidence.status {
        case .good, .revoked:
            guard let observedAt = evidence.observedAt,
                  observedAt <= checkedAt else {
                return (try unknown(evidence, action: .retryWhenAvailable), nil)
            }
            let maximumAge = request.policy.maximumRevocationEvidenceAgeSeconds
                ?? IdentityPolicy.maximumRevocationEvidenceAgeSeconds
            let age = checkedAt.timeIntervalSince(observedAt)
            let ageLimit = TimeInterval(maximumAge)
            guard age.isFinite, age >= 0, age <= ageLimit else {
                return (try unknown(evidence, action: .retryWhenAvailable), nil)
            }
            let ageExpiry = observedAt.addingTimeInterval(ageLimit)
            guard ageExpiry.timeIntervalSince1970.isFinite else {
                return (try unknown(evidence, action: .retryWhenAvailable), nil)
            }
            guard let platformValidUntil = evidence.platformValidUntil,
                  platformValidUntil > checkedAt else {
                return (try unknown(evidence, action: .retryWhenAvailable), nil)
            }
            let freshUntil = min(platformValidUntil, ageExpiry)
            return (evidence, freshUntil)
        case .unknown, .unavailable:
            return (evidence, nil)
        }
    }

    private func unknown(
        _ evidence: CertificateStatusEvidence,
        action: CertificateStatusNextAction
    ) throws -> CertificateStatusEvidence {
        try CertificateStatusEvidence(
            identity: evidence.identity,
            certificateID: evidence.certificateID,
            status: .unknown,
            evidenceLevel: nil,
            observedAt: nil,
            platformValidUntil: nil,
            nextAction: action
        )
    }

    private func validate(
        _ report: IdentityReport,
        matches reference: IdentityReference,
        operation: OperationIdentity
    ) throws {
        guard report.identityID == reference.identityID,
              report.revision == reference.identityRevision,
              report.scope == reference.scope,
              report.generations == reference.generations else {
            throw IdentityStatusFailure.stale(operation: operation, scope: reference.scope)
        }
    }

    private func checkBoundary(_ request: CertificateStatusRequest, phase: FailurePhase) throws {
        if Task.isCancelled {
            throw IdentityStatusFailure.make(
                .cancelled,
                domain: .cancellation,
                phase: phase,
                retry: .newAttempt,
                certainty: .cancelled,
                recovery: .startNewAttempt,
                operation: request.operation,
                scope: request.identity.scope
            )
        }
        // Read the clock once, then recheck cancellation immediately before admitting the
        // boundary. Cancellation can race with the synchronous clock read, including injected
        // clocks used by deterministic tests.
        let now = monotonicNow()
        if Task.isCancelled {
            throw IdentityStatusFailure.make(
                .cancelled,
                domain: .cancellation,
                phase: phase,
                retry: .newAttempt,
                certainty: .cancelled,
                recovery: .startNewAttempt,
                operation: request.operation,
                scope: request.identity.scope
            )
        }
        guard !request.deadline.isExpired(at: now) else {
            throw IdentityStatusFailure.make(
                .deadlineExceeded,
                domain: .cancellation,
                phase: phase,
                retry: .newAttempt,
                recovery: .startNewAttempt,
                operation: request.operation,
                scope: request.identity.scope
            )
        }
    }
}

private enum IdentityStatusFailure {
    static func stale(operation: OperationIdentity, scope: Scope) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            phase: .observing,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func make(
        _ code: FailureCode,
        domain: FailureDomain,
        phase: FailurePhase,
        retry: RetryDisposition = .never,
        certainty: EffectCertainty = .unavailable,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity,
        scope: Scope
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
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: scope
        )
    }
}

/// An immutable temporal assessment bound to the exact M06 identity and certificate revision
/// that supplied the already-parsed validity interval.
public struct CertificateExpirationStatus: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let identityID: IdentityID
    public let certificateID: CertificateID
    public let scope: Scope
    public let generations: ContextGenerations
    public let identityRevision: IdentityRevision
    public let validity: CertificateValidity
    public let evaluatedAt: Date
    public let result: CertificateTemporalValidity

    public init(report: IdentityReport, at now: Date) throws {
        guard now.timeIntervalSince1970.isFinite else {
            throw Self.invalidClock(scope: report.scope)
        }

        identityID = report.identityID
        certificateID = report.certificate.certificateID
        scope = report.scope
        generations = report.generations
        identityRevision = report.revision
        validity = report.certificate.validity
        evaluatedAt = now

        if now < report.certificate.validity.notBefore {
            result = .notYetValid
        } else if now >= report.certificate.validity.notAfter {
            result = .expired
        } else {
            result = .valid
        }
    }

    public var description: String { "CertificateExpirationStatus(<redacted>)" }
    public var debugDescription: String { description }

    private static func invalidClock(scope: Scope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .security,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            scope: scope
        )
    }
}
