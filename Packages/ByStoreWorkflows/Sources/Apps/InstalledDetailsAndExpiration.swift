import ByStoreDomain
import Foundation

/// Read-only M11 projection of one committed installed slot and its scoped owner observations.
public struct InstalledDetailsAndExpiration: Sendable {
    public struct ProfileDates: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let path: BundleRelativePath
        public let profileID: ProfileID
        public let createdAt: Date
        public let expiresAt: Date
        public let retired: Bool

        public var description: String { "InstalledDetailsAndExpiration.ProfileDates(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Completeness describes the recorded per-target profile dates. These dates carry no
    /// device, Portal or launch authorization.
    public enum ProfileExpiration: Hashable, Sendable {
        case complete(earliest: Date)
        case incomplete(earliestKnown: Date?)
    }

    public struct CertificateDetails: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let expiration: CertificateExpirationStatus
        public let lifecycleStatus: IdentityLifecycleStatus
        public let issuerTrust: IdentityIssuerTrust
        public let recordedRevocation: CertificateRevocationEvidence

        public var description: String { "InstalledDetailsAndExpiration.CertificateDetails(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Details: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let record: InstalledApplicationRecord
        public let presence: InstalledApplicationPresence
        public let deviceReadback: DeviceQueryObservation?
        public let certificate: CertificateDetails?
        public let profileDates: [ProfileDates]
        public let profileExpiration: ProfileExpiration
        public let operation: OperationSnapshot?
        public let legacyPatchedAppMarker: Bool?

        public var description: String { "InstalledDetailsAndExpiration.Details(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadProfile = @Sendable (
        ProfileID, AccountTeamScope, MonotonicDeadline
    ) async throws -> (profile: ProvisioningProfile, retired: Bool)?
    public typealias ReadIdentity = @Sendable (
        IdentityID, Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> IdentityReport?
    public typealias ReadOperation = @Sendable (
        OperationID, Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> OperationSnapshot

    private let detection: InstalledAppDetection
    private let generations: any ConfigurationGenerationFence
    private let readProfile: ReadProfile
    private let readIdentity: ReadIdentity
    private let readOperation: ReadOperation
    private let clock: any MonotonicClock
    private let wallNow: @Sendable () -> Date

    public init(
        detection: InstalledAppDetection, generations: any ConfigurationGenerationFence, clock: any MonotonicClock,
        readProfile: @escaping ReadProfile, readIdentity: @escaping ReadIdentity, readOperation: @escaping ReadOperation,
        wallNow: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.detection = detection
        self.generations = generations
        self.clock = clock
        self.readProfile = readProfile
        self.readIdentity = readIdentity
        self.readOperation = readOperation
        self.wallNow = wallNow
    }

    public func inspect(
        _ expected: InstalledApplicationRevisionBinding, context: DeviceRequestContext, lease: DeviceLease? = nil,
        operationID: OperationID? = nil, legacyState: M11DeviceOwnerState? = nil
    ) async throws -> Details? {
        try await check(context)
        guard context.scope.appID == .installed(expected.key) else { throw Self.failure(.staleGeneration, context) }
        if let legacyState {
            let expectedScope = try Scope(installationID: context.scope.installationID, deviceID: expected.key.deviceID)
            guard legacyState.scope == expectedScope else { throw Self.failure(.staleGeneration, context) }
        }
        let retained = try await detection.detect(expected.installedApplicationID, context: context, lease: nil)
        try await check(context)
        guard let record = retained.retainedRecord else { return nil }
        guard record.revision == expected.revision else { throw Self.failure(.staleGeneration, context) }

        let certificate = try await certificateDetails(record.signer, context: context)
        var dates: [ProfileDates] = []
        for binding in record.profileBindings {
            if let value = try await profileDates(binding, signer: record.signer, context: context) {
                dates.append(value)
            }
        }
        let progress: OperationSnapshot?
        if let operationID {
            let snapshot = try await ownerRead(context, scope: context.scope, operationID: operationID) {
                try await readOperation(operationID, context.scope, context.generations, context.deadline)
            }
            guard snapshot.operationID == operationID, snapshot.scope == context.scope,
                  snapshot.generations == context.generations,
                  OperationOwner.owner(for: snapshot.plan.kind) == .appManagement else {
                throw Self.failure(.staleGeneration, context)
            }
            progress = snapshot
        } else {
            progress = nil
        }

        // Read device presence last and verify that none of the owner reads spanned an
        // installed-record replacement. A live result is explicitly separate from P08 dates.
        let current = try await detection.detect(expected.installedApplicationID, context: context, lease: lease)
        try await check(context)
        guard current.retainedRecord == record else { throw Self.failure(.staleGeneration, context) }
        let earliest = dates.map(\.expiresAt).min()
        let expiration: ProfileExpiration
        if let earliest, dates.count == record.extensions.count + 1 {
            expiration = .complete(earliest: earliest)
        } else {
            expiration = .incomplete(earliestKnown: earliest)
        }
        let patched = legacyState?.patchedApps?.contains { $0.rawValue == record.originalMainBundleID.rawValue }
        return Details(record: record, presence: current.presence, deviceReadback: current.readback, certificate: certificate,
                       profileDates: dates, profileExpiration: expiration, operation: progress, legacyPatchedAppMarker: patched)
    }

    private func profileDates(
        _ binding: InstalledProfileBinding, signer: InstalledSignerReference?, context: DeviceRequestContext
    ) async throws -> ProfileDates? {
        let assigned = binding.scope.generations
        let current = context.generations
        // M07 retains its original scope. A newly selected M10 transport does not add
        // a pairing generation to a historical profile assignment.
        guard assigned.account == current.account, assigned.session == current.session, assigned.team == current.team,
              assigned.device.map({ $0 == current.device }) ?? true,
              assigned.pairing.map({ $0 == current.pairing }) ?? true,
              binding.scope.scope.sourceID.map({ $0 == context.scope.sourceID }) ?? true else {
            throw Self.failure(.staleGeneration, context)
        }
        if let signer {
            guard binding.identity.identityID == signer.identityID, binding.identity.signingKey == signer.signingKey else {
                throw Self.failure(.integrityFailure, context)
            }
        }
        guard let observed = try await ownerRead(context, scope: binding.scope.scope, {
            try await readProfile(binding.profileID, binding.scope, context.deadline)
        }) else { return nil }
        let profile = observed.profile
        let now = wallNow()
        guard now.timeIntervalSince1970.isFinite else { throw Self.failure(.invalidInput, context) }
        guard profile.profileID == binding.profileID, profile.profileUUID == binding.profileUUID,
              profile.accountTeam == binding.identity.signingKey.accountTeam,
              profile.bundlePattern.matches(binding.target.effectiveBundleID),
              profile.certificateIDs.contains(binding.certificateID), profile.deviceIdentifiers.contains(binding.device),
              profile.signatureTrust == .cryptographicallyVerified, let trust = profile.trustEvidence,
              trust.profileID == profile.profileID, trust.verifiedAt <= now, profile.createdAt <= now else {
            throw Self.failure(.integrityFailure, context)
        }
        return ProfileDates(path: binding.target.path, profileID: profile.profileID, createdAt: profile.createdAt,
                            expiresAt: profile.expiresAt, retired: observed.retired)
    }

    private func certificateDetails(_ signer: InstalledSignerReference?, context: DeviceRequestContext) async throws -> CertificateDetails? {
        guard let signer else { return nil }
        let scope = try Scope(installationID: context.scope.installationID, accountID: context.scope.accountID, teamID: context.scope.teamID)
        let identityGenerations = ContextGenerations(account: context.generations.account, team: context.generations.team)
        guard let report = try await ownerRead(context, scope: scope, {
            try await readIdentity(signer.identityID, scope, identityGenerations, context.deadline)
        }) else { return nil }
        guard report.identityID == signer.identityID, report.signingKey == signer.signingKey,
              report.scope == scope, report.generations == identityGenerations else {
            throw Self.failure(.staleGeneration, context)
        }
        let now = wallNow()
        let expiration = try CertificateExpirationStatus(report: report, at: now)
        guard report.observedAt <= now, report.certificate.revocation.observedAt.map({ $0 <= now }) ?? true else {
            throw Self.failure(.staleGeneration, context)
        }
        return CertificateDetails(expiration: expiration, lifecycleStatus: report.lifecycleStatus,
                                  issuerTrust: report.certificate.issuerTrust, recordedRevocation: report.certificate.revocation)
    }

    private func check(_ context: DeviceRequestContext) async throws {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let current: ContextGenerations
        do {
            current = try await generations.currentGenerations(for: context.scope)
        } catch {
            throw Self.bound(error, context, scope: context.scope, operationID: context.operation.operationID)
        }
        try context.validate(currentScope: context.scope, currentGenerations: current, at: clock.now())
    }

    private func ownerRead<T: Sendable>(
        _ context: DeviceRequestContext, scope: Scope, operationID: OperationID? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let value: T
        do {
            value = try await body()
        } catch {
            try await check(context)
            throw Self.bound(error, context, scope: scope, operationID: operationID ?? context.operation.operationID)
        }
        try await check(context)
        return value
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    private static func bound(_ error: any Error, _ context: DeviceRequestContext, scope: Scope, operationID: OperationID) -> Failure {
        let normalized = Failure.normalized(error, as: failure(.persistenceFailure, context).classification,
            operationID: operationID, attemptID: nil, scope: scope)
        guard normalized.scope.map({ $0 == scope }) ?? true,
              normalized.operationID.map({ $0 == operationID }) ?? true,
              operationID != context.operation.operationID
                || (normalized.attemptID.map { $0 == context.operation.attemptID } ?? true) else {
            return failure(.staleGeneration, context)
        }
        return normalized
    }
}
