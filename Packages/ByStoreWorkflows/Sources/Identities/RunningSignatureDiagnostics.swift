import ByStoreDomain
import Foundation

/// M06 readback for the running copy and current selected identity. The result is diagnostic
/// evidence only. Repair, certificate replacement and signing stay with their existing owners.
public struct RunningSignatureDiagnostics: Sendable {
    public struct Binding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let context: FrozenContext
        public let deadline: MonotonicDeadline
        public let runningArtifact: ArtifactID
        public let runningBundle: EffectiveBundleID
        public let selectedIdentity: IdentityReference
        public let verificationPolicyRevision: UInt64

        public init(operation: OperationIdentity, context: FrozenContext, deadline: MonotonicDeadline,
                    runningArtifact: ArtifactID, runningBundle: EffectiveBundleID, selectedIdentity: IdentityReference,
                    verificationPolicyRevision: UInt64) {
            self.operation = operation
            self.context = context
            self.deadline = deadline
            self.runningArtifact = runningArtifact
            self.runningBundle = runningBundle
            self.selectedIdentity = selectedIdentity
            self.verificationPolicyRevision = verificationPolicyRevision
        }

        public var description: String { "RunningSignatureDiagnostics.Binding(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M05 reader may report absence only from a complete, authenticated listing for the
    /// exact current team. Absence provides repair guidance, never revocation evidence.
    public struct PortalVisibility: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Membership: Hashable, Sendable { case listed, absent, unavailable }
        public let team: AccountTeamKey
        public let certificate: CertificateID
        public let program: AppleDeveloperProgram
        public let membership: Membership

        public init(team: AccountTeamKey, certificate: CertificateID, program: AppleDeveloperProgram,
                    membership: Membership) {
            self.team = team
            self.certificate = certificate
            self.program = program
            self.membership = membership
        }

        public var description: String { "RunningSignatureDiagnostics.PortalVisibility(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The running-copy reader returns the exact verified bytes' profile and leaf metadata.
    /// No binary, key, entitlement body or certificate subject crosses into the result.
    public struct RunningObservation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let binding: Binding
        public let profile: ProvisioningProfile?
        public let leaf: CertificateMetadata?
        public let verification: VerificationReport?
        public let portal: PortalVisibility?
        public let status: CertificateStatusEvidence?

        public init(binding: Binding, profile: ProvisioningProfile?, leaf: CertificateMetadata?,
                    verification: VerificationReport?, portal: PortalVisibility? = nil,
                    status: CertificateStatusEvidence? = nil) {
            self.binding = binding
            self.profile = profile
            self.leaf = leaf
            self.verification = verification
            self.portal = portal
            self.status = status
        }

        public var description: String { "RunningSignatureDiagnostics.RunningObservation(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Finding: Hashable, Sendable {
        case missingProfile, missingCertificate, expiredProfile, expiredCertificate
        case differentAccount, differentTeam
        case verificationFailed, verificationUnavailable
        case revoked, freeTeamCertificateAbsent, certificateAbsent
        case probableKeyLoss, externalSigner, keyMissing, keyUnavailable, keyMismatch
        case matchesLocally
    }

    public enum Guidance: Hashable, Sendable {
        case inspectRunningCopy, reviewAccount, reviewTeam, reviewSigningIdentity, reviewCertificates, retryStatus
    }

    public struct Report: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let binding: Binding
        public let finding: Finding
        public let certificateStatus: CertificateRevocationStatus
        public let guidance: Guidance?

        fileprivate init(_ binding: Binding, _ finding: Finding, status: CertificateRevocationStatus = .unknown) {
            self.binding = binding
            self.finding = finding
            self.certificateStatus = status
            switch finding {
            case .missingProfile, .missingCertificate, .verificationFailed, .verificationUnavailable:
                guidance = .inspectRunningCopy
            case .differentAccount:
                guidance = .reviewAccount
            case .differentTeam:
                guidance = .reviewTeam
            case .expiredProfile, .expiredCertificate, .revoked, .freeTeamCertificateAbsent, .certificateAbsent:
                guidance = .reviewCertificates
            case .probableKeyLoss, .externalSigner, .keyMissing, .keyUnavailable, .keyMismatch:
                guidance = .reviewSigningIdentity
            case .matchesLocally:
                guidance = status == .good ? nil : .retryStatus
            }
        }

        public var description: String { "RunningSignatureDiagnostics.Report(\(finding))" }
        public var debugDescription: String { description }
    }

    public typealias Current = @Sendable (OperationIdentity) async throws -> Binding
    public typealias ReadRunning = @Sendable (Binding) async throws -> RunningObservation
    public typealias ReadIdentity = @Sendable (IdentityReference) async throws -> IdentityReport

    private let policy: IdentityPolicy
    private let clock: any MonotonicClock
    private let now: @Sendable () -> Date
    private let current: Current
    private let readRunning: ReadRunning
    private let readIdentity: ReadIdentity

    public init(policy: IdentityPolicy, clock: any MonotonicClock, now: @escaping @Sendable () -> Date,
                current: @escaping Current, readRunning: @escaping ReadRunning, readIdentity: @escaping ReadIdentity) {
        self.policy = policy
        self.clock = clock
        self.now = now
        self.current = current
        self.readRunning = readRunning
        self.readIdentity = readIdentity
    }

    public func inspect(_ binding: Binding) async throws -> Report {
        let scope = binding.context.scope
        let reference = binding.selectedIdentity
        guard binding.context.operationID == binding.operation.operationID,
              scope.installationID == reference.scope.installationID,
              let account = scope.accountID, let team = scope.teamID,
              reference.scope.accountID == account, reference.scope.teamID == team,
              let accountGeneration = binding.context.generations.account,
              let teamGeneration = binding.context.generations.team,
              reference.generations.account == accountGeneration, reference.generations.team == teamGeneration,
              binding.verificationPolicyRevision > 0 else {
            throw failure(.staleGeneration, binding)
        }
        try await verifyCurrent(binding)
        let observation = try await read(binding) { try await readRunning(binding) }
        guard observation.binding == binding else { throw failure(.staleGeneration, binding) }
        if let verifier = observation.verification {
            guard verifier.artifactID == binding.runningArtifact,
                  verifier.policyRevision == binding.verificationPolicyRevision else {
                throw failure(.staleGeneration, binding)
            }
        }
        try await verifyCurrent(binding)
        let identity = try await read(binding) { try await readIdentity(reference) }
        let instant = try check(binding)
        let selectedTeam = AccountTeamKey(accountID: account, appleTeamID: team)
        guard identity.identityID == reference.identityID, identity.revision == reference.identityRevision,
              identity.scope == reference.scope, identity.generations == reference.generations,
              identity.signingKey.accountTeam == selectedTeam, identity.observedAt <= instant else {
            throw failure(.staleGeneration, binding)
        }
        try await verifyCurrent(binding)
        return try evaluate(observation, selected: identity, selectedTeam: selectedTeam, at: check(binding))
    }

    private func evaluate(_ readback: RunningObservation, selected: IdentityReport,
                          selectedTeam: AccountTeamKey, at instant: Date) throws -> Report {
        let binding = readback.binding
        guard let profile = readback.profile else { return Report(binding, .missingProfile) }
        guard let leaf = readback.leaf else { return Report(binding, .missingCertificate) }
        if profile.expiresAt <= instant { return Report(binding, .expiredProfile) }
        if leaf.validity.notAfter <= instant { return Report(binding, .expiredCertificate) }
        guard profile.createdAt <= instant, leaf.validity.contains(instant),
              profile.bundlePattern.matches(binding.runningBundle),
              profile.certificateIDs.contains(leaf.certificateID),
              profile.signatureTrust != .rejected, leaf.issuerTrust != .untrusted,
              readback.verification?.hasFailure != true else { return Report(binding, .verificationFailed) }
        guard readback.verification?.isLocallyVerified == true,
              profile.signatureTrust == .cryptographicallyVerified,
              profile.trustEvidence.map({ $0.verifiedAt <= instant }) == true else {
            return Report(binding, .verificationUnavailable)
        }

        if profile.accountTeam.accountID != selectedTeam.accountID { return Report(binding, .differentAccount) }
        if profile.accountTeam.appleTeamID != selectedTeam.appleTeamID { return Report(binding, .differentTeam) }

        if let status = readback.status, status.certificateID != selected.certificate.certificateID {
            throw failure(.staleGeneration, binding)
        }
        let certificateStatus = try status(readback.status, leaf: leaf, binding: binding, at: instant)
        if certificateStatus == .revoked { return Report(binding, .revoked, status: .revoked) }
        if let portal = readback.portal {
            guard portal.team == selectedTeam, portal.certificate == leaf.certificateID else {
                throw failure(.staleGeneration, binding)
            }
            if portal.membership == .absent {
                let reason: Finding = portal.program == .free ? .freeTeamCertificateAbsent : .certificateAbsent
                return Report(binding, reason, status: certificateStatus)
            }
        }

        guard leaf.certificateID == selected.certificate.certificateID else {
            // Historical name conventions can guide investigation. They never establish
            // key ownership, a hardware restriction or either certificate's trust.
            let name = leaf.subject?.rawValue ?? ""
            let familiar = ["SideStore", "AltStore", "byStore"].contains { name.hasPrefix($0) }
            return Report(binding, familiar ? .probableKeyLoss : .externalSigner, status: certificateStatus)
        }
        if selected.lifecycleStatus == .revoked { return Report(binding, .revoked, status: .revoked) }
        if selected.keyAvailability == .missing { return Report(binding, .keyMissing, status: certificateStatus) }
        guard selected.keyAvailability == .available else { return Report(binding, .keyUnavailable, status: certificateStatus) }
        guard selected.keyCorrespondence == .verified, leaf.publicKeyFingerprint == selected.signingKey.publicKeyFingerprint else {
            return Report(binding, .keyMismatch, status: certificateStatus)
        }
        return Report(binding, .matchesLocally, status: certificateStatus)
    }

    private func status(_ evidence: CertificateStatusEvidence?, leaf: CertificateMetadata,
                        binding: Binding, at instant: Date) throws -> CertificateRevocationStatus {
        guard let evidence else { return .unknown }
        guard evidence.identity == binding.selectedIdentity, evidence.certificateID == leaf.certificateID else {
            throw failure(.staleGeneration, binding)
        }
        guard evidence.status == .good || evidence.status == .revoked else { return evidence.status }
        guard let observed = evidence.observedAt, let validUntil = evidence.platformValidUntil,
              observed <= instant, instant < validUntil else { return .unknown }
        if let maximumAge = policy.maximumRevocationEvidenceAgeSeconds,
           instant.timeIntervalSince(observed) > TimeInterval(maximumAge) { return .unknown }
        return evidence.status
    }

    private func verifyCurrent(_ binding: Binding) async throws {
        guard try await read(binding, using: { try await current(binding.operation) }) == binding else {
            throw failure(.staleGeneration, binding)
        }
    }

    private func read<Value: Sendable>(_ binding: Binding, using work: () async throws -> Value) async throws -> Value {
        _ = try check(binding)
        let value: Value
        do {
            value = try await work()
        } catch {
            _ = try check(binding)
            if let problem = error as? Failure {
                guard problem.scope == nil || problem.scope == binding.context.scope || problem.scope == binding.selectedIdentity.scope,
                      problem.operationID == nil || problem.operationID == binding.operation.operationID,
                      problem.attemptID == nil || problem.attemptID == binding.operation.attemptID else {
                    throw failure(.staleGeneration, binding)
                }
                throw Failure(classification: problem.classification, operationID: binding.operation.operationID,
                              attemptID: binding.operation.attemptID, scope: binding.context.scope)
            }
            throw failure(error is CancellationError ? .cancelled : .unavailable, binding)
        }
        _ = try check(binding)
        return value
    }

    private func check(_ binding: Binding) throws -> Date {
        if Task.isCancelled { throw failure(.cancelled, binding) }
        let instant = now()
        guard instant.timeIntervalSince1970.isFinite, binding.context.deadline.instant.timeIntervalSince1970.isFinite else {
            throw failure(.invalidInput, binding)
        }
        guard !binding.deadline.isExpired(at: clock.now()), !binding.context.isExpired(at: instant) else {
            throw failure(.deadlineExceeded, binding)
        }
        return instant
    }

    private func failure(_ code: FailureCode, _ binding: Binding) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .security,
            code: code, phase: .observing, retry: .newAttempt, effectCertainty: cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: binding.operation.operationID, attemptID: binding.operation.attemptID,
            scope: binding.context.scope)
    }
}
