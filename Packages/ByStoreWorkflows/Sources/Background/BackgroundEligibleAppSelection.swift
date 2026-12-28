import ByStoreDomain
import Foundation

/// Selects P08 records for M14. A selection does not schedule or authorize refresh.
public struct BackgroundEligibleAppSelection: Sendable {
    public struct Snapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let scope: Scope
        public let generations: ContextGenerations
        public let configuration: M14BackgroundConfiguration
        public let applications: [InstalledApplicationRecord]
        public let selfApplication: InstalledAppID?

        public init(scope: Scope, generations: ContextGenerations, configuration: M14BackgroundConfiguration,
                    applications: [InstalledApplicationRecord], selfApplication: InstalledAppID?) {
            self.scope = scope
            self.generations = generations
            self.configuration = configuration
            self.applications = applications
            self.selfApplication = selfApplication
        }

        public var description: String { "BackgroundEligibleAppSelection.Snapshot(count: \(applications.count))" }
        public var debugDescription: String { description }
    }

    public enum ProcessState: Sendable {
        case running
        case notRunning
    }

    /// The process observer combines current device facts for exactly one P08 binding.
    /// A cooperative acknowledgement or an omitted observation cannot prove a stopped process.
    public struct RuntimeObservation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let application: InstalledApplicationRevisionBinding
        public let scope: Scope
        public let generations: ContextGenerations
        public let observedAt: MonotonicInstant
        public let presence: InstalledApplicationPresence
        public let process: ProcessState
        public let evidence: RedactedEvidence

        public init(application: InstalledApplicationRevisionBinding, scope: Scope, generations: ContextGenerations,
                    observedAt: MonotonicInstant, presence: InstalledApplicationPresence, process: ProcessState,
                    evidence: RedactedEvidence) {
            self.application = application
            self.scope = scope
            self.generations = generations
            self.observedAt = observedAt
            self.presence = presence
            self.process = process
            self.evidence = evidence
        }

        public var description: String { "RuntimeObservation(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Read = @Sendable (BackgroundTrigger) async throws -> Snapshot
    public typealias Observe = @Sendable (
        [InstalledApplicationRevisionBinding], Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> [RuntimeObservation]

    private let read: Read
    private let observe: Observe
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date,
                read: @escaping Read, observe: @escaping Observe) {
        self.clock = clock
        self.wallClock = wallClock
        self.read = read
        self.observe = observe
    }

    public func select(_ trigger: BackgroundTrigger, configurationRevision: ConfigurationRevision,
                       interactionPolicy: InteractionPolicy) async throws -> BackgroundRefreshSelection {
        guard let deviceID = trigger.scope.deviceID, trigger.generations.device != nil else {
            throw Self.failure(.invalidInput, trigger.scope)
        }
        if let app = trigger.scope.appID {
            guard case .installed(let key) = app, key.deviceID == deviceID else {
                throw Self.failure(.invalidInput, trigger.scope)
            }
        }
        let start = try await readCurrent(trigger, configurationRevision: configurationRevision, deviceID: deviceID)
        let wallTime = wallClock()
        guard wallTime.timeIntervalSinceReferenceDate.isFinite else { throw Self.failure(.invalidInput, trigger.scope) }
        let candidates = ordered(start).map { record in
            let age = record.lastRefreshAt.map { wallTime.timeIntervalSince($0) }
            let reason: BackgroundEligibilityReason
            if !start.configuration.isBackgroundRefreshEnabled {
                reason = .policyDisabled
            } else if record.activity != .active {
                reason = .notDue
            } else if let age {
                reason = age > 6 * 60 * 60 ? .eligible : .notDue
            } else {
                reason = .requiresForeground
            }
            return BackgroundRefreshCandidate(
                application: InstalledApplicationRevisionBinding(installedApplicationID: record.installedApplicationID,
                    key: record.key, revision: record.revision),
                reason: reason, lastRefreshAgeNanoseconds: age.flatMap(Self.elapsedNanoseconds), expiresAt: record.expiresAt)
        }
        let requests = candidates.filter { $0.reason == .eligible }.map(\.application)
        var results = candidates
        if !requests.isEmpty {
            let reasons = try await observedReasons(for: requests, trigger: trigger)
            let current = try await readCurrent(trigger, configurationRevision: configurationRevision, deviceID: deviceID)
            guard current.configuration == start.configuration, current.selfApplication == start.selfApplication,
                  ordered(current) == ordered(start) else {
                throw Self.failure(.staleGeneration, trigger.scope)
            }
            results = candidates.map { candidate in
                guard candidate.reason == .eligible else { return candidate }
                return BackgroundRefreshCandidate(application: candidate.application,
                    reason: reasons[candidate.application] ?? .requiresForeground,
                    lastRefreshAgeNanoseconds: candidate.lastRefreshAgeNanoseconds, expiresAt: candidate.expiresAt)
            }
        }
        try trigger.validate(currentScope: start.scope, currentGenerations: start.generations, at: clock.now())
        return try BackgroundRefreshSelection(scope: trigger.scope, generations: trigger.generations,
            interactionPolicy: interactionPolicy, deadline: trigger.deadline, candidates: results)
    }

    private func readCurrent(_ trigger: BackgroundTrigger, configurationRevision: ConfigurationRevision,
                             deviceID: DeviceID) async throws -> Snapshot {
        try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: clock.now())
        let value: Snapshot
        do { value = try await read(trigger) }
        catch {
            throw Self.bound(error, scope: trigger.scope, fallback: .persistenceFailure)
        }
        try trigger.validate(currentScope: value.scope, currentGenerations: value.generations, at: clock.now())
        guard value.configuration.scope.identity.installationID == trigger.scope.installationID,
              value.configuration.revision == configurationRevision else {
            throw Self.failure(.staleGeneration, trigger.scope)
        }
        let records = value.applications
        guard records.count <= BackgroundRefreshSelection.maximumCandidates,
              Set(records.map(\.installedApplicationID)).count == records.count,
              Set(records.map(\.key)).count == records.count else {
            throw Self.failure(.invalidInput, trigger.scope)
        }
        guard records.allSatisfy({ record in
            record.key.deviceID == deviceID
                && record.scope.installationID == trigger.scope.installationID
                && record.scope.accountID == trigger.scope.accountID && record.scope.teamID == trigger.scope.teamID
                && (trigger.scope.appID.map { $0 == .installed(record.key) } ?? true)
        }) else {
            throw Self.failure(.staleGeneration, trigger.scope)
        }
        return value
    }

    private func observedReasons(for requests: [InstalledApplicationRevisionBinding], trigger: BackgroundTrigger) async throws
        -> [InstalledApplicationRevisionBinding: BackgroundEligibilityReason] {
        let started = clock.now()
        try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: started)
        let (oneSecondLater, overflow) = started.uptimeNanoseconds.addingReportingOverflow(1_000_000_000)
        let cutoff = MonotonicDeadline(instant: min(trigger.deadline.instant,
            MonotonicInstant(uptimeNanoseconds: overflow ? UInt64.max : oneSecondLater)))
        let values: [RuntimeObservation]
        do { values = try await observe(requests, trigger.scope, trigger.generations, cutoff) }
        catch {
            let failure = Self.bound(error, scope: trigger.scope, fallback: .unavailable)
            try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: clock.now())
            if failure.code == .deadlineExceeded || failure.code == .unavailable { return [:] }
            throw failure
        }
        let now = clock.now()
        try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: now)
        guard !cutoff.isExpired(at: now) else { return [:] }
        let expected = Set(requests)
        guard values.count <= requests.count, Set(values.map(\.application)).count == values.count else {
            throw Self.failure(.invalidInput, trigger.scope)
        }
        var result: [InstalledApplicationRevisionBinding: BackgroundEligibilityReason] = [:]
        for value in values {
            guard expected.contains(value.application), value.scope == trigger.scope, value.generations == trigger.generations,
                  value.observedAt >= started, value.observedAt <= now else {
                throw Self.failure(.staleGeneration, trigger.scope)
            }
            let evidence = value.evidence
            guard evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified,
                  evidence.expectedDigest == nil || evidence.expectedDigest == evidence.actualDigest else { continue }
            switch value.process {
            case .running: result[value.application] = .alreadyRunning
            case .notRunning:
                if value.presence == .present { result[value.application] = .eligible }
            }
        }
        return result
    }

    private func ordered(_ snapshot: Snapshot) -> [InstalledApplicationRecord] {
        snapshot.applications.sorted { lhs, rhs in
            let leftIsSelf = lhs.installedApplicationID == snapshot.selfApplication
            let rightIsSelf = rhs.installedApplicationID == snapshot.selfApplication
            if leftIsSelf != rightIsSelf { return !leftIsSelf }
            if lhs.expiresAt != rhs.expiresAt {
                guard let leftExpiry = lhs.expiresAt else { return false }
                guard let rightExpiry = rhs.expiresAt else { return true }
                return leftExpiry < rightExpiry
            }
            return lhs.installedApplicationID.rawValue.uuidString < rhs.installedApplicationID.rawValue.uuidString
        }
    }

    private static func elapsedNanoseconds(_ age: TimeInterval) -> UInt64? {
        guard age >= 0 else { return nil }
        let nanoseconds = age * 1_000_000_000
        return nanoseconds < Double(UInt64.max) ? UInt64(nanoseconds) : UInt64.max
    }

    private static func bound(_ error: any Error, scope: Scope, fallback: FailureCode) -> Failure {
        let typed = Failure.normalized(error, as: failure(fallback, scope).classification, scope: scope)
        guard typed.scope.map({ $0 == scope }) ?? true else { return failure(.staleGeneration, scope) }
        return Failure(classification: typed.classification, scope: scope, backendCode: typed.backendCode)
    }

    private static func failure(_ code: FailureCode, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .persistenceFailure ? .persistence : .application,
            code: code, phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }
}
