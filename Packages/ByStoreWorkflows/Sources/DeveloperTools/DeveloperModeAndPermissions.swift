import ByStoreDomain

/// M13 assembles independent development prerequisites for one frozen application attempt.
/// Permission comes from the current OS-authorized owner. An observation never grants or
/// changes permissions, enables Developer Mode, unlocks a device, launches an app or starts JIT.
public struct DeveloperModeAndPermissions: Sendable {
    public struct AppPermission: Sendable, CustomDebugStringConvertible {
        public let request: JITRequest
        public let state: DeveloperPrerequisiteState
        public let evidence: RedactedEvidence
        public let observedAt: MonotonicInstant
        public let expiresAt: MonotonicInstant

        public init(
            request: JITRequest, state: DeveloperPrerequisiteState, evidence: RedactedEvidence,
            observedAt: MonotonicInstant, expiresAt: MonotonicInstant
        ) {
            self.request = request
            self.state = state
            self.evidence = evidence
            self.observedAt = observedAt
            self.expiresAt = expiresAt
        }

        public var debugDescription: String { "DeveloperModeAndPermissions.AppPermission(<redacted>)" }
    }

    /// The process proof comes from the selected M10 query lease. The remaining typed facts
    /// retain their own observers and expiry. Process readiness is derived only from the readback.
    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let capability: CapabilitySnapshot
        public let facts: [DeveloperPrerequisiteFact]
        public let permission: AppPermission
        public let processLease: DeviceLease
        public let processObservation: DeviceObservation

        public init(
            capability: CapabilitySnapshot, facts: [DeveloperPrerequisiteFact], permission: AppPermission,
            processLease: DeviceLease, processObservation: DeviceObservation
        ) {
            self.capability = capability
            self.facts = facts
            self.permission = permission
            self.processLease = processLease
            self.processObservation = processObservation
        }

        public var debugDescription: String { "DeveloperModeAndPermissions.Readback(<redacted>)" }
    }

    public typealias Read = @Sendable (JITRequest) async throws -> Readback
    /// Supplies the current selection, installation revision, process binding and service generations.
    public typealias Current = @Sendable (DeviceRequestContext) async throws -> JITRequest

    private let read: Read
    private let current: Current
    private let clock: any MonotonicClock

    public init(clock: any MonotonicClock, read: @escaping Read, current: @escaping Current) {
        self.read = read
        self.current = current
        self.clock = clock
    }

    public func prerequisites(_ request: JITRequest) async throws -> DeveloperPrerequisites {
        do {
            try await requireCurrent(request)
            let sample = try await read(request)
            try await requireCurrent(request)
            let now = clock.now()
            try verifyPermission(sample.permission, for: request, now: now)
            try sample.capability.validate(for: request.capabilityRequest, currentScope: request.context.scope,
                                          currentGenerations: request.context.generations, at: now)
            guard sample.capability.observedAt <= now, sample.facts.count < DeveloperPrerequisites.maximumFacts,
                  !sample.facts.contains(where: { $0.kind == .applicationRunning }) else {
                throw failure(.invalidInput, request)
            }

            let process = try processFact(sample, for: request, now: now)
            let facts = try (sample.facts + [process]).map {
                try boundFact($0, to: sample.permission.expiresAt, request: request, now: now)
            }
            let result = try DeveloperPrerequisites(request: request, capability: sample.capability, facts: facts)
            let completedAt = clock.now()
            try request.context.validate(currentScope: request.context.scope,
                currentGenerations: request.context.generations, at: completedAt)
            guard completedAt < result.capability.expiresAt,
                  result.facts.allSatisfy({ completedAt < $0.expiresAt }) else {
                throw failure(.deadlineExceeded, request)
            }
            return result
        } catch {
            if let issue = error as? Failure {
                let context = request.context
                throw Failure(classification: issue.classification, operationID: context.operation.operationID,
                              attemptID: context.operation.attemptID, scope: context.scope, backendCode: issue.backendCode)
            }
            throw failure(error is CancellationError ? .cancelled : .backendFailure, request)
        }
    }

    private func requireCurrent(_ request: JITRequest) async throws {
        let expected = request.context
        try expected.validate(currentScope: expected.scope, currentGenerations: expected.generations, at: clock.now())
        let live = try await current(expected)
        try request.validateFrozenContext(currentScope: live.context.scope, currentGenerations: live.context.generations,
            currentProcess: live.process, currentServices: live.requiredServices, at: clock.now())
        guard live == request else { throw failure(.staleGeneration, request) }
    }

    private func verifyPermission(_ permission: AppPermission, for request: JITRequest, now: MonotonicInstant) throws {
        guard permission.request == request, permission.observedAt <= now,
              permission.expiresAt <= request.context.deadline.instant else {
            throw failure(.staleGeneration, request)
        }
        guard permission.observedAt < permission.expiresAt else { throw failure(.invalidInput, request) }
        guard now < permission.expiresAt else { throw failure(.deadlineExceeded, request) }

        if permission.state == .unknown { throw failure(.unavailable, request) }
        guard independent(permission.evidence) else { throw failure(.integrityFailure, request) }
        guard permission.state == .satisfied else { throw failure(.userRejected, request) }
    }

    private func processFact(
        _ sample: Readback, for request: JITRequest, now: MonotonicInstant
    ) throws -> DeveloperPrerequisiteFact {
        let expected = request.context
        let lease = sample.processLease
        guard request.requiredServices.contains(lease.serviceGeneration),
              lease.operation == expected.operation, lease.target == request.deviceID, lease.capability == .processQuery else {
            throw failure(.staleGeneration, request)
        }
        let query = try ProcessQuery(bundleID: request.application.key.effectiveBundleID,
                                     processGeneration: request.process.deviceGeneration)

        if case .unavailable(let issue) = sample.processObservation.result { throw issue }
        try sample.processObservation.validate(for: .process(query), lease: lease, currentScope: expected.scope,
                                               currentGenerations: expected.generations, at: now)
        guard case .query(let read) = sample.processObservation.result, case .process(let value) = read.value,
              independent(read.evidence),
              read.subjectIDs.contains(.installedApplication(request.application.key)) else {
            throw failure(.integrityFailure, request)
        }
        if let value {
            guard value.processID == request.process.processID, independent(value.evidence) else {
                throw failure(.staleGeneration, request)
            }
        }

        return try DeveloperPrerequisiteFact(kind: .applicationRunning, state: value == nil ? .notSatisfied : .satisfied,
            observationID: read.id, evidence: read.evidence, generations: read.generations, process: request.process,
            observedAt: read.observedAt, expiresAt: lease.expiresAt)
    }

    private func boundFact(
        _ fact: DeveloperPrerequisiteFact, to permissionExpiry: MonotonicInstant, request: JITRequest, now: MonotonicInstant
    ) throws -> DeveloperPrerequisiteFact {
        guard fact.observedAt <= now, fact.generations == request.context.generations else {
            throw failure(.staleGeneration, request)
        }
        let expiresAt = min(permissionExpiry, min(fact.expiresAt, request.context.deadline.instant))
        guard now < expiresAt else { throw failure(.deadlineExceeded, request) }
        return try DeveloperPrerequisiteFact(kind: fact.kind, state: fact.state, observationID: fact.observationID,
            evidence: fact.evidence, generations: fact.generations, process: fact.process, service: fact.service,
            observedAt: fact.observedAt, expiresAt: expiresAt)
    }

    private func independent(_ evidence: RedactedEvidence) -> Bool {
        evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified
    }

    private func failure(_ code: FailureCode, _ request: JITRequest) -> Failure {
        let context = request.context
        let domain: FailureDomain = switch code {
        case .cancelled: .cancellation
        case .userRejected, .integrityFailure: .authorization
        default: .device
        }
        return Failure(classification: FailureClassification(domain: domain, code: code, phase: .acquiring,
            retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .startNewAttempt),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
