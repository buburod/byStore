import ByStoreDomain
import Foundation

/// M11's read-only profile-refresh gate. M06 supplies current certificate status and key state.
/// This service can leave a refresh blocked. It has no install, sign, revoke or profile-write port.
public struct CertificateValidationBeforeRefresh: Sendable {
    public struct Request: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let command: AppCommand
        public let operation: OperationIdentity
        public let selection: SelectionContext
        public let installed: InstalledApplicationExpectation
        public let identity: IdentityReference
        public let policy: IdentityPolicy

        public init(command: AppCommand, operation: OperationIdentity, selection: SelectionContext,
                    installed: InstalledApplicationExpectation, identity: IdentityReference, policy: IdentityPolicy) {
            self.command = command
            self.operation = operation
            self.selection = selection
            self.installed = installed
            self.identity = identity
            self.policy = policy
        }

        public var description: String { "CertificateValidationBeforeRefresh.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Blocker: Hashable, Sendable {
        case installedCopyUnavailable, signerUnknown, signerChanged
        case keyMissing, keyUnavailable, keyMismatch, identityUnavailable
        case certificateExpired, certificateNotYetValid, certificateRevoked
        case certificateStatusUnknown, certificateStatusUnavailable
    }

    /// An exact readback for the requesting profile-refresh operation. Device and provisioning
    /// admission still apply. The caller revalidates this value before each effectful handoff.
    public struct Admission: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: Request
        public let certificate: CertificateStatusSnapshot

        fileprivate init(request: Request, certificate: CertificateStatusSnapshot) {
            self.request = request
            self.certificate = certificate
        }

        public var description: String { "CertificateValidationBeforeRefresh.Admission(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Result: Hashable, Sendable {
        case ready(Admission)
        case blocked(Blocker)
    }

    public typealias Current = @Sendable (OperationIdentity) async throws -> SelectionContext
    public typealias ReadInstalled = @Sendable (Request) async throws -> InstalledApplicationRecord?

    private let current: Current
    private let installed: ReadInstalled
    private let identities: any IdentitiesPort
    private let certificate: CertificateExpirationStatusService
    private let clock: any MonotonicClock
    private let now: @Sendable () -> Date

    public init(current: @escaping Current, readInstalled: @escaping ReadInstalled, identities: any IdentitiesPort,
                evaluator: any CertificateStatusEvaluationPort, clock: any MonotonicClock, now: @escaping @Sendable () -> Date) {
        self.current = current
        self.installed = readInstalled
        self.identities = identities
        self.certificate = CertificateExpirationStatusService(identities: identities, evaluator: evaluator,
            monotonicNow: { clock.now() }, wallNow: now)
        self.clock = clock
        self.now = now
    }

    public func evaluate(_ request: Request) async throws -> Result {
        try validate(request)
        try await requireCurrent(request)
        guard let before = try await readInstalled(request) else { return .blocked(.installedCopyUnavailable) }
        guard let signer = before.signer else { return .blocked(.signerUnknown) }
        guard signer.identityID == request.identity.identityID else { return .blocked(.signerChanged) }
        let report = try await readIdentity(request)
        try await requireCurrent(request)
        guard report.signingKey == signer.signingKey else { return .blocked(.signerChanged) }
        if let blocked = try classify(report, at: check(request)) { return .blocked(blocked) }

        let statusRequest = CertificateStatusRequest(identity: request.identity, operation: request.operation,
            deadline: request.selection.deadline, policy: request.policy)
        let status = try await read(request) { try await certificate.inspect(statusRequest) }
        try await requireCurrent(request)
        guard let after = try await readInstalled(request), after == before else {
            throw failure(.staleGeneration, request)
        }
        let latest = try await readIdentity(request)
        try await requireCurrent(request)
        guard latest.signingKey == signer.signingKey else { return .blocked(.signerChanged) }
        if let blocked = try classify(latest, at: check(request)) { return .blocked(blocked) }
        if let blocked = try validate(status, report: latest, request: request) { return .blocked(blocked) }
        return .ready(Admission(request: request, certificate: status))
    }

    /// Profile acquisition and each batch injection must use the same validated operation and
    /// slot. A stale readback is rejected and no recovery action is dispatched here.
    public func revalidate(_ admission: Admission, for request: Request) async throws -> Result {
        try validate(request)
        guard admission.request == request else { throw failure(.staleGeneration, request) }
        try await requireCurrent(request)
        guard let record = try await readInstalled(request) else { return .blocked(.installedCopyUnavailable) }
        guard let signer = record.signer else { return .blocked(.signerUnknown) }
        let report = try await readIdentity(request)
        try await requireCurrent(request)
        guard report.signingKey == signer.signingKey else { return .blocked(.signerChanged) }
        if let blocked = try classify(report, at: check(request)) { return .blocked(blocked) }
        if let blocked = try validate(admission.certificate, report: report, request: request) { return .blocked(blocked) }
        return .ready(admission)
    }

    private func validate(_ request: Request) throws {
        _ = try check(request)
        let selection = request.selection
        let scope = selection.scope
        let owner = request.identity.scope
        let target = request.installed
        let revision = InstalledApplicationRevisionBinding(installedApplicationID: target.installedApplicationID,
            key: target.key, revision: target.revision)
        guard case .profileRefresh = request.command, request.policy.use == .appleService,
              request.operation.requestID != nil else { throw failure(.invalidInput, request) }
        guard scope.deviceID == target.key.deviceID,
              selection.expectedInstalledRevisions.contains(revision),
              selection.selectedApplications.contains(.installed(id: target.installedApplicationID, key: target.key, revision: target.revision)),
              owner.installationID == scope.installationID,
              let account = scope.accountID, let team = scope.teamID,
              owner.accountID == account, owner.teamID == team,
              let accountGeneration = selection.generations.account, let teamGeneration = selection.generations.team,
              request.identity.generations.account == accountGeneration,
              request.identity.generations.team == teamGeneration,
              selection.generations.session != nil else { throw failure(.staleGeneration, request) }
    }

    private func requireCurrent(_ request: Request) async throws {
        guard try await read(request, using: { try await current(request.operation) }) == request.selection else {
            throw failure(.staleGeneration, request)
        }
    }

    private func readInstalled(_ request: Request) async throws -> InstalledApplicationRecord? {
        guard let record = try await read(request, using: { try await installed(request) }) else { return nil }
        let expected = request.installed
        let scope = request.selection.scope
        guard record.installedApplicationID == expected.installedApplicationID, record.key == expected.key,
              record.revision == expected.revision, record.originalMainBundleID == expected.originalMainBundleID,
              record.signer == expected.signer,
              Set(record.extensions.map(\.effectiveBundleID)) == Set(expected.extensionBundleIDs),
              record.scope.installationID == scope.installationID, record.scope.deviceID == scope.deviceID,
              record.scope.accountID == scope.accountID, record.scope.teamID == scope.teamID,
              scope.sourceID.map({ $0 == record.scope.sourceID }) ?? true else { throw failure(.staleGeneration, request) }
        guard record.activity == .active,
              record.evidence.level == .independentlyObserved || record.evidence.level == .cryptographicallyVerified,
              record.evidence.expectedDigest == nil || record.evidence.expectedDigest == record.evidence.actualDigest else {
            return nil
        }
        return record
    }

    private func readIdentity(_ request: Request) async throws -> IdentityReport {
        let reference = request.identity
        let report = try await read(request) { try await identities.inspect(reference) }
        let instant = try check(request)
        guard report.identityID == reference.identityID, report.revision == reference.identityRevision,
              report.scope == reference.scope, report.generations == reference.generations,
              report.observedAt <= instant else { throw failure(.staleGeneration, request) }
        return report
    }

    private func classify(_ report: IdentityReport, at instant: Date) throws -> Blocker? {
        let expiration = try CertificateExpirationStatus(report: report, at: instant)
        switch expiration.result {
        case .expired: return .certificateExpired
        case .notYetValid: return .certificateNotYetValid
        case .valid: break
        }
        if report.lifecycleStatus == .revoked { return .certificateRevoked }
        if report.certificate.revocation.status == .revoked {
            return report.certificate.revocation.evidenceLevel == .cryptographicallyVerified
                ? .certificateRevoked : .certificateStatusUnknown
        }
        guard report.lifecycleStatus == .active else { return .identityUnavailable }
        if report.keyAvailability == .missing { return .keyMissing }
        guard report.keyAvailability == .available else { return .keyUnavailable }
        guard report.keyCorrespondence == .verified else { return .keyMismatch }
        return nil
    }

    private func validate(_ status: CertificateStatusSnapshot, report: IdentityReport, request: Request) throws -> Blocker? {
        let now = try check(request)
        let evidence = status.revocation
        guard evidence.identity == request.identity, evidence.certificateID == report.certificate.certificateID,
              status.expiration.identityID == report.identityID, status.expiration.identityRevision == report.revision,
              status.expiration.certificateID == report.certificate.certificateID, status.expiration.scope == report.scope,
              status.expiration.generations == report.generations, status.expiration.validity == report.certificate.validity,
              status.checkedAt <= now else { throw failure(.staleGeneration, request) }
        guard status.expiration.result == .valid else {
            return status.expiration.result == .expired ? .certificateExpired : .certificateNotYetValid
        }
        if evidence.status == .unavailable { return .certificateStatusUnavailable }
        guard evidence.status == .good || evidence.status == .revoked,
              let observed = evidence.observedAt, observed <= now,
              let until = evidence.platformValidUntil, now < until,
              let freshUntil = status.evidenceFreshUntil, now <= freshUntil,
              evidence.evidenceLevel == .cryptographicallyVerified else { return .certificateStatusUnknown }
        if evidence.status == .revoked { return .certificateRevoked }
        do {
            try request.policy.validate(report, at: now, statusEvidence: evidence)
        } catch {
            return .identityUnavailable
        }
        return nil
    }

    private func read<Value: Sendable>(_ request: Request, using work: () async throws -> Value) async throws -> Value {
        _ = try check(request)
        let value: Value
        do {
            value = try await work()
        } catch {
            _ = try check(request)
            if let problem = error as? Failure {
                guard problem.scope == nil || problem.scope == request.selection.scope || problem.scope == request.identity.scope,
                      problem.operationID == nil || problem.operationID == request.operation.operationID,
                      problem.attemptID == nil || problem.attemptID == request.operation.attemptID else {
                    throw failure(.staleGeneration, request)
                }
                throw Failure(classification: problem.classification, operationID: request.operation.operationID,
                              attemptID: request.operation.attemptID, scope: request.selection.scope)
            }
            throw failure(error is CancellationError ? .cancelled : .unavailable, request)
        }
        _ = try check(request)
        return value
    }

    private func check(_ request: Request) throws -> Date {
        if Task.isCancelled { throw failure(.cancelled, request) }
        guard !request.selection.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, request) }
        let instant = now()
        guard instant.timeIntervalSince1970.isFinite else { throw failure(.invalidInput, request) }
        return instant
    }

    private func failure(_ code: FailureCode, _ request: Request) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .validating, retry: .newAttempt, effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: request.operation.operationID, attemptID: request.operation.attemptID,
            scope: request.selection.scope)
    }
}
