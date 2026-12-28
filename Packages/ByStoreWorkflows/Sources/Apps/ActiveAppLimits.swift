import ByStoreDomain

/// M11's read-only slot estimate over the selected device's known and tracked apps.
/// The estimate cannot admit an install, activate an app, or establish device capability.
public struct ActiveAppLimits: Sendable {
    public enum Proposal: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case install(key: InstalledApplicationKey, manifest: BundleManifest)
        case reuse(InstalledApplicationRevisionBinding)

        var key: InstalledApplicationKey {
            switch self {
            case .install(let key, _): key
            case .reuse(let binding): binding.key
            }
        }

        public var description: String { "ActiveAppLimits.Proposal(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Request: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let configurationRevision: ConfigurationRevision
        public let proposal: Proposal?

        public init(context: DeviceRequestContext, configurationRevision: ConfigurationRevision, proposal: Proposal? = nil) throws {
            guard let device = context.scope.deviceID, context.generations.device != nil,
                  context.scope.accountID != nil, context.scope.teamID != nil,
                  context.scope.appID == nil, context.scope.sourceID == nil,
                  proposal.map({ $0.key.deviceID == device }) ?? true else {
                throw ActiveAppLimits.failure(.invalidInput, context)
            }
            _ = try AccountTeamScope(scope: context.scope, generations: context.generations)
            self.context = context
            self.configurationRevision = configurationRevision
            self.proposal = proposal
        }

        public var description: String { "ActiveAppLimits.Request(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The M11 owner provides the account program and any exact result from installed-app
    /// detection. A retained active record without current readback still reserves its slot.
    public struct TrackedSlot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let record: InstalledApplicationRecord
        public let program: AppleDeveloperProgram
        public let detection: InstalledAppDetection.Result?

        public init(record: InstalledApplicationRecord, program: AppleDeveloperProgram,
                    detection: InstalledAppDetection.Result? = nil) {
            self.record = record
            self.program = program
            self.detection = detection
        }

        public var description: String { "ActiveAppLimits.TrackedSlot(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// A positive report already provided by the owning observation boundary. This value
    /// carries evidence about a legacy local estimate and never starts a device operation.
    public struct ExternalReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let observedAt: MonotonicInstant
        public let evidence: RedactedEvidence

        public init(context: DeviceRequestContext, observedAt: MonotonicInstant, evidence: RedactedEvidence) {
            self.context = context
            self.observedAt = observedAt
            self.evidence = evidence
        }

        public var description: String { "ActiveAppLimits.ExternalReport(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct OwnerRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let inventory: StoreRevision

        public init(context: DeviceRequestContext, inventory: StoreRevision) {
            self.context = context
            self.inventory = inventory
        }

        public var description: String { "ActiveAppLimits.OwnerRevision(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct OwnerSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let revision: OwnerRevision
        public let operatingSystem: M11OperatingSystemVersion
        public let membership: TeamMembershipSnapshot?
        public let byStoreSlot: InstalledApplicationKey
        public let slots: [TrackedSlot]
        public let configurationActivation: ConfigurationObservation?
        public let externalReport: ExternalReport?

        public init(revision: OwnerRevision, operatingSystem: M11OperatingSystemVersion,
                    membership: TeamMembershipSnapshot?, byStoreSlot: InstalledApplicationKey, slots: [TrackedSlot],
                    configurationActivation: ConfigurationObservation? = nil, externalReport: ExternalReport? = nil) {
            self.revision = revision
            self.operatingSystem = operatingSystem
            self.membership = membership
            self.byStoreSlot = byStoreSlot
            self.slots = slots
            self.configurationActivation = configurationActivation
            self.externalReport = externalReport
        }

        public var description: String { "ActiveAppLimits.OwnerSnapshot(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Compatibility: Hashable, Sendable {
        case notRequested
        case unavailableOnOperatingSystem
        case awaitingActivation
        case unconfirmed
        case independentlyReported(referenceLimit: Int64)
    }

    public enum Eligibility: String, Hashable, Sendable {
        case summary
        case membershipUnknown
        case unsupportedOperatingSystem
        case noFreeAccountLimit
        case withinStandardLimit
        case deactivationRequired
        case insufficientKnownSlots
    }

    public struct Assessment: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: Request
        public let revision: OwnerRevision
        public let savedConfiguration: ConfigSnapshotID
        public let program: AppleDeveloperProgram
        public let standardLimit: M11TeamDeviceActiveAppsLimit
        public let includesExtensions: Bool
        public let reservedSlots: Int64
        public let requiredAdditionalSlots: Int64
        public let eligibility: Eligibility
        public let compatibility: Compatibility
        public let deactivationCandidates: [InstalledApplicationRevisionBinding]

        public var description: String { "ActiveAppLimits.Assessment(\(eligibility.rawValue), <redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadOwnerSnapshot = @Sendable (DeviceRequestContext) async throws -> OwnerSnapshot
    public typealias CurrentOwnerRevision = @Sendable (DeviceRequestContext) async throws -> OwnerRevision

    private let configuration: any ConfigurationPort
    private let clock: any MonotonicClock
    private let read: ReadOwnerSnapshot
    private let current: CurrentOwnerRevision

    public init(configuration: any ConfigurationPort, clock: any MonotonicClock,
                read: @escaping ReadOwnerSnapshot, current: @escaping CurrentOwnerRevision) {
        self.configuration = configuration
        self.clock = clock
        self.read = read
        self.current = current
    }

    public func evaluate(_ request: Request) async throws -> Assessment {
        let context = request.context
        do {
            let started = try check(context)
            let deviceScope = try SettingScope(installationID: context.scope.installationID, deviceID: context.scope.deviceID)
            let saved = try await configuration.snapshot(deviceScope)
            _ = try check(context)
            let profile = try M11DeviceConfiguration(snapshot: saved, expectedScope: deviceScope,
                                                     expectedRevision: request.configurationRevision)
            let input = try await read(context)
            let observed = try check(context)
            let assessment = try assess(request, input, saved: saved.id, profile: profile, started: started, at: observed)
            let latest = try await configuration.snapshot(deviceScope)
            _ = try check(context)
            guard latest == saved else { throw Self.failure(.staleGeneration, context) }
            let revisions = try await current(context)
            _ = try check(context)
            guard revisions == input.revision else { throw Self.failure(.staleGeneration, context) }
            return assessment
        } catch is CancellationError {
            throw Self.failure(.cancelled, context)
        } catch {
            let normalized = Failure.normalized(error, as: Self.failure(.unavailable, context).classification)
            guard normalized.operationID.map({ $0 == context.operation.operationID }) ?? true,
                  normalized.attemptID.map({ $0 == context.operation.attemptID }) ?? true else {
                throw Self.failure(.staleGeneration, context)
            }
            throw Failure(classification: normalized.classification, operationID: context.operation.operationID,
                          attemptID: context.operation.attemptID, scope: context.scope, backendCode: normalized.backendCode)
        }
    }

    private func assess(_ request: Request, _ input: OwnerSnapshot, saved: ConfigSnapshotID,
                        profile: M11DeviceConfiguration, started: MonotonicInstant, at now: MonotonicInstant) throws -> Assessment {
        let context = request.context
        let scope = context.scope
        let inventory = input.revision.inventory
        guard input.revision.context == context, inventory.scope == (try Scope(installationID: scope.installationID)),
              inventory.generations == ContextGenerations(), input.byStoreSlot.deviceID == scope.deviceID else {
            throw Self.failure(.staleGeneration, context)
        }
        guard input.slots.count <= DeviceQueryObservation.maximumCollectionItems else {
            throw Self.failure(.invalidInput, context)
        }
        let records = input.slots.map(\.record)
        guard Set(records.map(\.key)).count == records.count,
              Set(records.map(\.installedApplicationID)).count == records.count else {
            throw Self.failure(.conflictingIdentity, context)
        }
        if let membership = input.membership {
            guard membership.reference.accountTeam.accountID == scope.accountID,
                  membership.reference.accountTeam.appleTeamID == scope.teamID else {
                throw Self.failure(.staleGeneration, context)
            }
        }
        let program = input.membership?.program ?? .unknown
        let includesExtensions = input.operatingSystem.activeAppLimitIncludesExtensions
        let target = try proposedSlots(request, records: records, byStoreSlot: input.byStoreSlot,
                                       includesExtensions: includesExtensions)
        var reserved: [InstalledApplicationKey: Int64] = [:]
        var eligible: [InstalledApplicationRevisionBinding] = []
        var selfExempt = false
        for slot in input.slots {
            let record = slot.record
            guard record.scope.installationID == scope.installationID, record.key.deviceID == scope.deviceID else {
                throw Self.failure(.staleGeneration, context)
            }
            let sameTeam = record.scope.accountID == scope.accountID && record.scope.teamID == scope.teamID
            if sameTeam, program != .unknown, slot.program != .unknown, slot.program != program {
                throw Self.failure(.integrityFailure, context)
            }
            let ownerProgram = sameTeam && program != .unknown ? program : slot.program
            let absent = try verifiedAbsence(slot, context: context, sameTeam: sameTeam, started: started, at: now)
            if record.key == input.byStoreSlot {
                selfExempt = ownerProgram == .paid || absent
            }
            guard record.activity == .active, ownerProgram != .paid, !absent else { continue }
            reserved[record.key] = slots(extensions: record.extensions.count, countExtensions: includesExtensions)
            if record.key != input.byStoreSlot, sameTeam, ownerProgram == .free, record.key != request.proposal?.key {
                eligible.append(.init(installedApplicationID: record.installedApplicationID, key: record.key, revision: record.revision))
            }
        }
        if !selfExempt, reserved[input.byStoreSlot] == nil {
            // The product itself consumes one known slot even before its history is restored.
            reserved[input.byStoreSlot] = 1
        }
        // Both the observation and every retained record's extension count are bounded above.
        let usage = reserved.values.reduce(Int64(0), +)
        let payingForTarget = request.proposal.flatMap { reserved[$0.key] } ?? 0
        let extra = max(target - payingForTarget, 0)
        let limit = try M11TeamDeviceActiveAppsLimit(scope: scope, value: program == .free ? 3 : nil)
        let compatibility = try compatibility(input, enabled: profile.isAppLimitDisabled, saved: saved,
                                              started: started, at: now, context: context)
        let eligibility: Eligibility
        if input.operatingSystem.major < 15 {
            eligibility = .unsupportedOperatingSystem
        } else if program == .unknown {
            eligibility = .membershipUnknown
        } else if request.proposal == nil {
            eligibility = .summary
        } else if let cap = limit.value {
            let required = max(usage - payingForTarget + target - cap, 0)
            let releasable = eligible.reduce(Int64(0)) { $0 + reserved[$1.key, default: 0] }
            if required == 0 { eligibility = .withinStandardLimit }
            else if releasable >= required { eligibility = .deactivationRequired }
            else { eligibility = .insufficientKnownSlots }
        } else {
            eligibility = .noFreeAccountLimit
        }
        let candidates = eligibility == .deactivationRequired
            ? eligible.sorted { $0.key.effectiveBundleID.rawValue < $1.key.effectiveBundleID.rawValue } : []
        return Assessment(request: request, revision: input.revision, savedConfiguration: saved,
            program: program, standardLimit: limit, includesExtensions: includesExtensions, reservedSlots: usage,
            requiredAdditionalSlots: extra, eligibility: eligibility, compatibility: compatibility,
            deactivationCandidates: candidates)
    }

    private func proposedSlots(_ request: Request, records: [InstalledApplicationRecord],
                               byStoreSlot: InstalledApplicationKey, includesExtensions: Bool) throws -> Int64 {
        guard let proposal = request.proposal else { return 0 }
        let context = request.context
        let record = records.first { $0.key == proposal.key }
        switch proposal {
        case .install(_, let manifest):
            guard record == nil, proposal.key != byStoreSlot else { throw Self.failure(.staleGeneration, context) }
            guard manifest.platform.rawValue == "ios" else { throw Self.failure(.invalidInput, context) }
            return slots(extensions: manifest.targets.filter { $0.kind == .appExtension }.count, countExtensions: includesExtensions)
        case .reuse(let binding):
            guard let record, record.installedApplicationID == binding.installedApplicationID,
                  record.revision == binding.revision, record.activity != .tombstone,
                  record.scope.accountID == context.scope.accountID, record.scope.teamID == context.scope.teamID else {
                throw Self.failure(.staleGeneration, context)
            }
            return slots(extensions: record.extensions.count, countExtensions: includesExtensions)
        }
    }

    private func verifiedAbsence(_ slot: TrackedSlot, context: DeviceRequestContext, sameTeam: Bool,
                                 started: MonotonicInstant, at now: MonotonicInstant) throws -> Bool {
        guard let detection = slot.detection else { return false }
        guard detection.retainedRecord == slot.record else { throw Self.failure(.staleGeneration, context) }
        guard let readback = detection.readback else { return false }
        guard readback.scope == slot.record.scope, readback.operation == context.operation,
              readback.generations.device == context.generations.device,
              readback.generations.pairing == context.generations.pairing,
              !sameTeam || readback.generations == context.generations,
              readback.observedAt >= started, readback.observedAt <= now else {
            throw Self.failure(.staleGeneration, context)
        }
        return detection.presence == .absent
    }

    private func compatibility(_ input: OwnerSnapshot, enabled: Bool, saved: ConfigSnapshotID,
                               started: MonotonicInstant, at now: MonotonicInstant, context: DeviceRequestContext) throws -> Compatibility {
        guard enabled else { return .notRequested }
        guard input.operatingSystem.major >= 15, input.operatingSystem.cowExploitCompatibilityWindow else {
            return .unavailableOnOperatingSystem
        }
        if let activation = input.configurationActivation, activation.scope.identity != saved.scope {
            throw Self.failure(.staleGeneration, context)
        }
        guard input.configurationActivation?.snapshotID == saved,
              input.configurationActivation?.phase == .active else { return .awaitingActivation }
        guard let report = input.externalReport else { return .unconfirmed }
        guard report.context == context, report.observedAt >= started, report.observedAt <= now else {
            throw Self.failure(.staleGeneration, context)
        }
        guard report.evidence.level == .independentlyObserved || report.evidence.level == .cryptographicallyVerified,
              report.evidence.expectedDigest.map({ $0 == report.evidence.actualDigest }) ?? true else {
            return .unconfirmed
        }
        // The historical cap is useful for displaying the reported compatibility state.
        // Normal slot eligibility above remains tied to the standard account-derived cap.
        return .independentlyReported(referenceLimit: 10)
    }

    private func slots(extensions: Int, countExtensions: Bool) -> Int64 {
        countExtensions ? 1 + Int64(extensions) : 1
    }

    private func check(_ context: DeviceRequestContext) throws -> MonotonicInstant {
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        return now
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
