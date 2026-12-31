import ByStoreDomain
import Foundation

/// Revalidates one previously selected M06 identity using the current M03 signing authority.
/// Retention, discovery and serial-number hints alone cannot issue a signing lease.
public struct CertificateReuse: Sendable {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let retained: IdentityReference
        public let signingKey: SigningIdentityKey
        public let expectedPortalResource: AppleResourceID?
        public let owner: AccountTeamScope
        public let operation: OperationIdentity
        public let context: FrozenContext
        public let policy: IdentityPolicy
        public let deadline: MonotonicDeadline

        public init(retained: IdentityReference, signingKey: SigningIdentityKey, expectedPortalResource: AppleResourceID? = nil,
                    owner: AccountTeamScope, operation: OperationIdentity, context: FrozenContext, policy: IdentityPolicy,
                    deadline: MonotonicDeadline) {
            self.retained = retained
            self.signingKey = signingKey
            self.expectedPortalResource = expectedPortalResource
            self.owner = owner
            self.operation = operation
            self.context = context
            self.policy = policy
            self.deadline = deadline
        }

        public var debugDescription: String { "CertificateReuse.Request(<redacted>)" }
    }

    /// The M03 owner supplies both views of its current verified state at the same authority boundary.
    public struct Authority: Sendable, CustomDebugStringConvertible {
        public let account: AccountSnapshot
        public let session: SessionLease

        public init(account: AccountSnapshot, session: SessionLease) {
            self.account = account
            self.session = session
        }

        public var debugDescription: String { "CertificateReuse.Authority(<redacted>)" }
    }

    /// Created by the M06 owner from the exact retained binding, verified historical M03 account
    /// identity, and current protected-material and policy observations. The current report carries
    /// observed key availability, correspondence and applicable service eligibility. A new
    /// generation requires an M17-validated projection over the same protected key reference.
    public struct Observation: Sendable, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let session: SessionLease
        public let retained: IdentityReference
        public let retainedBinding: IdentityKeyBindingRecord
        public let retainedAccount: VerifiedAppleAccountIdentity
        public let current: IdentityReference
        public let currentReport: IdentityReport
        public let currentKey: SecretRef
        public let statusEvidence: CertificateStatusEvidence?
        public let deadline: MonotonicDeadline

        public init(operation: OperationIdentity, session: SessionLease, retained: IdentityReference,
                    retainedBinding: IdentityKeyBindingRecord, retainedAccount: VerifiedAppleAccountIdentity,
                    current: IdentityReference, currentReport: IdentityReport, currentKey: SecretRef,
                    statusEvidence: CertificateStatusEvidence? = nil, deadline: MonotonicDeadline) {
            self.operation = operation
            self.session = session
            self.retained = retained
            self.retainedBinding = retainedBinding
            self.retainedAccount = retainedAccount
            self.current = current
            self.currentReport = currentReport
            self.currentKey = currentKey
            self.statusEvidence = statusEvidence
            self.deadline = deadline
        }

        public var debugDescription: String { "CertificateReuse.Observation(<redacted>)" }
    }

    public struct Revalidated: Sendable, CustomDebugStringConvertible {
        public let retained: IdentityReference
        public let current: IdentityReference
        public let report: IdentityReport
        public let lease: SigningLease

        public var debugDescription: String { "CertificateReuse.Revalidated(<redacted>)" }
    }

    public typealias ReadAuthority = @Sendable (AccountTeamScope) async throws -> Authority
    public typealias InspectProtectedMaterial = @Sendable (Request, SessionLease) async throws -> Observation
    /// Recheck the exact M03 session, owner revisions, generations, policy and projected M17
    /// reference at the final issuance boundary. M06 retains ownership of any scoped borrows.
    public typealias ConfirmCurrent = @Sendable (Request, Observation) async throws -> Authority

    private let clock: any MonotonicClock
    private let wallNow: @Sendable () -> Date
    private let readAuthority: ReadAuthority
    private let inspectProtectedMaterial: InspectProtectedMaterial
    private let confirmCurrent: ConfirmCurrent

    public init(clock: any MonotonicClock, wallNow: @escaping @Sendable () -> Date = { Date() },
                readAuthority: @escaping ReadAuthority, inspectProtectedMaterial: @escaping InspectProtectedMaterial,
                confirmCurrent: @escaping ConfirmCurrent) {
        self.clock = clock
        self.wallNow = wallNow
        self.readAuthority = readAuthority
        self.inspectProtectedMaterial = inspectProtectedMaterial
        self.confirmCurrent = confirmCurrent
    }

    public func resolve(_ request: Request) async throws -> Revalidated {
        do {
            try checkBoundary(request)
            try validateScope(request)
            let authority = try await readAuthority(request.owner)
            try checkBoundary(request)
            try validateAuthority(authority, request: request)
            let startedAt = wallNow()
            let observation = try await inspectProtectedMaterial(request, authority.session)
            try checkBoundary(request)
            try validate(observation, authority: authority, request: request, startedAt: startedAt, at: wallNow())

            let confirmed = try await confirmCurrent(request, observation)
            try checkBoundary(request)
            try validateAuthority(confirmed, request: request)
            guard confirmed.session == authority.session,
                  confirmed.account.reference == authority.account.reference,
                  confirmed.account.verifiedIdentity == authority.account.verifiedIdentity,
                  confirmed.account.selectedMembership == authority.account.selectedMembership else {
                throw failure(.staleGeneration, request)
            }
            let now = clock.now()
            let wall = wallNow()
            try validate(observation, authority: confirmed, request: request, startedAt: startedAt, at: wall)

            let report = observation.currentReport
            let selection = try IdentitySelection(identityID: report.identityID, signingKey: report.signingKey,
                                                  keyOwner: report.keyOwner, keyGenerations: report.generations,
                                                  policy: request.policy)
            let deadline = try leaseDeadline(for: observation, request: request, now: now, wall: wall)
            let lease = try SigningLease(selection: selection, keyReference: observation.currentKey, operation: request.operation,
                                         context: request.context, deadline: deadline, issuedAt: now)
            return Revalidated(retained: observation.retained, current: observation.current, report: report, lease: lease)
        } catch {
            if let value = error as? Failure {
                let operation = request.operation
                guard value.operationID.map({ $0 == operation.operationID }) ?? true,
                      value.attemptID.map({ $0 == operation.attemptID }) ?? true,
                      value.scope.map({ $0 == request.owner.scope || $0 == request.context.scope }) ?? true else {
                    throw failure(.staleGeneration, request)
                }
                throw Failure(classification: value.classification, operationID: operation.operationID,
                              attemptID: operation.attemptID, scope: request.owner.scope, backendCode: value.backendCode)
            }
            throw failure(error is CancellationError ? .cancelled : .persistenceFailure, request)
        }
    }

    private func checkBoundary(_ request: Request) throws {
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !request.context.isExpired(at: wallNow()), !request.deadline.isExpired(at: clock.now()) else {
            throw failure(.deadlineExceeded, request)
        }
    }

    private func validateScope(_ request: Request) throws {
        let owner = request.owner
        let context = request.context
        guard request.operation.operationID == context.operationID,
              request.retained.scope == owner.scope,
              context.scope.installationID == owner.installationID,
              context.scope.accountID == owner.accountID,
              context.scope.teamID == owner.teamID,
              context.generations.account == owner.generations.account,
              context.generations.session == owner.generations.session,
              context.generations.team == owner.generations.team,
              let retainedAccount = request.retained.generations.account, let currentAccount = owner.generations.account,
              retainedAccount.rawValue <= currentAccount.rawValue else {
            throw failure(.staleGeneration, request)
        }
        let expectedTeam = owner.teamID.map { AccountTeamKey(accountID: owner.accountID, appleTeamID: $0) }
        guard request.signingKey.accountTeam == expectedTeam,
              request.policy.use != .appleService || expectedTeam != nil else {
            throw failure(.staleGeneration, request)
        }
    }

    private func validateAuthority(_ authority: Authority, request: Request) throws {
        try authority.session.validate(scope: request.owner, purpose: .signingIdentity, at: clock.now())
        let owner = request.owner
        let account = authority.account
        guard account.status == .verified, account.verifiedIdentity != nil,
              account.reference.accountID == owner.accountID, account.reference.generation == owner.generations.account else {
            throw failure(.staleGeneration, request)
        }
        if let team = owner.teamID {
            guard let membership = account.selectedMembership,
                  membership.accountTeam == AccountTeamKey(accountID: owner.accountID, appleTeamID: team),
                  account.memberships.contains(where: { $0.reference == membership }) else {
                throw failure(.staleGeneration, request)
            }
        }
    }

    private func validate(_ observation: Observation, authority: Authority, request: Request,
                          startedAt: Date, at wall: Date) throws {
        let prior = observation.retainedBinding.identity
        let current = observation.currentReport
        let owner = request.owner
        let expectedGenerations = ContextGenerations(account: owner.generations.account, team: owner.generations.team)

        guard observation.operation == request.operation, observation.session == authority.session,
              observation.retained == request.retained, observation.retainedAccount == authority.account.verifiedIdentity,
              matches(prior, reference: request.retained), prior.signingKey == request.signingKey,
              matches(current, reference: observation.current), current.identityID == prior.identityID,
              current.revision == prior.revision, current.scope == prior.scope, current.generations == expectedGenerations,
              current.signingKey == prior.signingKey, current.keyOwner == prior.keyOwner,
              observation.currentKey.id == observation.retainedBinding.keyReference.id,
              observation.currentKey.scope == observation.retainedBinding.keyReference.scope else {
            throw failure(.staleGeneration, request)
        }
        try observation.currentKey.validate(owner: .identities, purpose: .signingKey, scope: prior.scope,
                                           generations: expectedGenerations, protectionClass: .signingKey)
        guard !observation.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, request) }

        guard current.observedAt >= startedAt, current.lifecycleStatus == prior.lifecycleStatus,
              current.certificate.validity == prior.certificate.validity,
              prior.certificate.revocation.status != .revoked,
              request.expectedPortalResource.map({ $0 == current.certificate.remoteCertificateID }) ?? true,
              prior.certificate.remoteCertificateID.map({ $0 == current.certificate.remoteCertificateID }) ?? true,
              observation.statusEvidence.map({ $0.identity == observation.current }) ?? true else {
            throw failure(.staleGeneration, request)
        }
        try request.policy.validate(current, at: wall, statusEvidence: observation.statusEvidence)
    }

    private func leaseDeadline(for observation: Observation, request: Request,
                               now: MonotonicInstant, wall: Date) throws -> MonotonicDeadline {
        let until = min(request.deadline.instant, observation.session.deadline.instant, observation.deadline.instant)
        guard now < until else { throw failure(.deadlineExceeded, request) }

        let certificate = observation.currentReport.certificate
        var latest = min(request.context.deadline.instant, certificate.validity.notAfter)
        if observation.statusEvidence?.status == .good, let validUntil = observation.statusEvidence?.platformValidUntil {
            latest = min(latest, validUntil)
        }
        if let age = request.policy.maximumRevocationEvidenceAgeSeconds {
            let when = observation.statusEvidence?.observedAt ?? certificate.revocation.observedAt
            if let when { latest = min(latest, when.addingTimeInterval(TimeInterval(age))) }
        }
        let wallNanoseconds = (latest.timeIntervalSince(wall) * 1_000_000_000).rounded(.down)
        guard wallNanoseconds >= 1 else { throw failure(.deadlineExceeded, request) }
        let available = until.uptimeNanoseconds - now.uptimeNanoseconds
        if wallNanoseconds < Double(available) {
            return MonotonicDeadline(instant: try now.advanced(byNanoseconds: UInt64(wallNanoseconds)))
        }
        return MonotonicDeadline(instant: until)
    }

    private func matches(_ report: IdentityReport, reference: IdentityReference) -> Bool {
        report.identityID == reference.identityID && report.scope == reference.scope
            && report.generations == reference.generations && report.revision == reference.identityRevision
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        let domain: FailureDomain = switch code {
        case .cancelled, .deadlineExceeded: .cancellation
        case .persistenceFailure: .persistence
        default: .authorization
        }
        return Failure(classification: .init(domain: domain, code: code, phase: .validating, retry: .never,
                    effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
                    operationID: request.operation.operationID, attemptID: request.operation.attemptID,
                    scope: request.owner.scope)
    }
}
