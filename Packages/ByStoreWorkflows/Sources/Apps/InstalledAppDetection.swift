import ByStoreDomain

/// M11 checks the exact tracked application slot through the current M10 read-only service.
public struct InstalledAppDetection: Sendable {
    public struct Result: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let retainedRecord: InstalledApplicationRecord?
        public let presence: InstalledApplicationPresence
        public let readback: DeviceQueryObservation?

        fileprivate init(record: InstalledApplicationRecord?, presence: InstalledApplicationPresence,
                         readback: DeviceQueryObservation? = nil) {
            retainedRecord = record
            self.presence = presence
            self.readback = readback
        }

        public var description: String { "InstalledAppDetection.Result(presence: \(presence.rawValue), <redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadRecord = @Sendable (
        InstalledAppID, Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> InstalledApplicationRecord?
    public typealias CurrentLease = @Sendable (DeviceRequestContext) async throws -> DeviceLease
    public typealias Observe = @Sendable (DeviceQuery, DeviceLease) async throws -> DeviceObservation

    private let clock: any MonotonicClock
    private let readRecord: ReadRecord
    private let currentLease: CurrentLease
    private let observe: Observe

    public init(clock: any MonotonicClock, readRecord: @escaping ReadRecord,
                currentLease: @escaping CurrentLease, observe: @escaping Observe) {
        self.clock = clock
        self.readRecord = readRecord
        self.currentLease = currentLease
        self.observe = observe
    }

    /// The caller retains the service lease. A live result binds the exact readback and the
    /// unchanged committed metadata, so its consumer can compare the same revision before acting.
    public func detect(
        _ id: InstalledAppID, context: DeviceRequestContext, lease: DeviceLease?
    ) async throws -> Result {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard case .installed(let key) = context.scope.appID, key.deviceID == context.scope.deviceID,
              context.generations.device != nil else {
            throw Self.failure(.invalidInput, context)
        }

        guard let record = try await trackedRecord(id, key: key, context: context), record.activity != .tombstone else {
            return Result(record: nil, presence: .unknown)
        }
        guard let lease else { return Result(record: record, presence: .unknown) }
        try await requireCurrent(lease, key: key, context: context)

        let query = DeviceQuery.installedApplications(try InstalledApplicationsQuery(keys: [key]))
        let started = clock.now()
        let response: DeviceObservation
        do {
            response = try await observe(query, lease)
        } catch {
            throw Self.bound(error, context, fallback: .unavailable)
        }
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        if case .unavailable(let failure) = response.result { throw Self.bound(failure, context, fallback: .unavailable) }
        try response.validate(for: query, lease: lease, currentScope: context.scope,
                              currentGenerations: context.generations, at: now)
        guard case .query(let readback) = response.result, case .installedApplications(let apps) = readback.value,
              Self.independent(readback.evidence), apps.allSatisfy({ Self.independent($0.evidence) }) else {
            throw Self.failure(.integrityFailure, context)
        }
        guard readback.observedAt >= started else { throw Self.failure(.staleGeneration, context) }
        let subjects = Set([EvidenceSubjectID.device(key.deviceID)] + apps.map { .installedApplication($0.key) })
        guard Set(readback.subjectIDs) == subjects else { throw Self.failure(.integrityFailure, context) }

        guard try await trackedRecord(id, key: key, context: context) == record else {
            throw Self.failure(.staleGeneration, context)
        }
        try await requireCurrent(lease, key: key, context: context)
        return Result(record: record, presence: apps.isEmpty ? .absent : .present, readback: readback)
    }

    private func trackedRecord(
        _ id: InstalledAppID, key: InstalledApplicationKey, context: DeviceRequestContext
    ) async throws -> InstalledApplicationRecord? {
        let value: InstalledApplicationRecord?
        do {
            value = try await readRecord(id, context.scope, context.generations, context.deadline)
        } catch {
            throw Self.bound(error, context, fallback: .persistenceFailure)
        }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        if let value {
            guard value.installedApplicationID == id, value.key == key, value.scope == context.scope else {
                throw Self.failure(.staleGeneration, context)
            }
        }
        return value
    }

    private func requireCurrent(_ lease: DeviceLease, key: InstalledApplicationKey, context: DeviceRequestContext) async throws {
        try validate(lease, key: key, context: context)
        let current: DeviceLease
        do {
            current = try await currentLease(context)
        } catch {
            throw Self.bound(error, context, fallback: .unavailable)
        }
        try validate(current, key: key, context: context)
        guard current == lease else { throw Self.failure(.staleGeneration, context) }
    }

    private func validate(_ lease: DeviceLease, key: InstalledApplicationKey, context: DeviceRequestContext) throws {
        let now = clock.now()
        try context.validate(currentScope: lease.scope, currentGenerations: lease.generations, at: now)
        try lease.validate(target: key.deviceID, capability: .installedAppQuery, operation: context.operation,
                           scope: context.scope, generations: context.generations, at: now)
    }

    private static func independent(_ evidence: RedactedEvidence) -> Bool {
        (evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified)
            && (evidence.expectedDigest == nil || evidence.expectedDigest == evidence.actualDigest)
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }

    private static func bound(_ error: any Error, _ context: DeviceRequestContext, fallback: FailureCode) -> Failure {
        let normalized = Failure.normalized(error, as: failure(fallback, context).classification,
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        guard normalized.operationID.map({ $0 == context.operation.operationID }) ?? true,
              normalized.attemptID.map({ $0 == context.operation.attemptID }) ?? true,
              normalized.scope.map({ $0 == context.scope }) ?? true else {
            return failure(.staleGeneration, context)
        }
        return Failure(classification: normalized.classification, operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope, backendCode: normalized.backendCode)
    }
}
