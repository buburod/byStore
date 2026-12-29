import ByStoreDomain
import Foundation

/// M18 presents current owner evidence for each requested probe independently.
public struct HealthDiagnostics: Sendable {
    public struct Authority: Sendable, Equatable, CustomDebugStringConvertible {
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision
        public let revision: DiagnosticRevision

        public init(scope: Scope, generations: ContextGenerations, configurationRevision: ConfigurationRevision,
                    revision: DiagnosticRevision) {
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
            self.revision = revision
        }

        public var debugDescription: String { "HealthDiagnostics.Authority(<redacted>)" }
    }

    public struct OwnerReading: Sendable, CustomDebugStringConvertible {
        public enum Evidence: Sendable {
            case live(DiagnosticObservation)
            case cached
        }

        public let request: HealthScope
        public let revision: DiagnosticRevision
        public let evidence: Evidence

        public init(request: HealthScope, revision: DiagnosticRevision, evidence: Evidence) {
            self.request = request
            self.revision = revision
            self.evidence = evidence
        }

        public var debugDescription: String { "HealthDiagnostics.OwnerReading(<redacted>)" }
    }

    struct DeviceEvidence: Sendable {
        let read: @Sendable (ReadinessRequest) async throws -> DeviceReadinessReport
        let validate: @Sendable (DeviceReadinessReport) async throws -> Void
    }

    public typealias Current = @Sendable (HealthScope) async throws -> Authority
    public typealias Observe = @Sendable (HealthProbe, HealthScope, DiagnosticRevision) async throws -> OwnerReading

    private let current: Current
    private let observe: Observe
    private let device: DeviceEvidence?
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(current: @escaping Current, observe: @escaping Observe, device: DeviceReadiness? = nil,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date = Date.init) {
        self.init(current: current, observe: observe,
            deviceEvidence: device.map { owner in
                .init(read: { try await owner.inspect($0) }, validate: { try await owner.validate($0) })
            }, clock: clock, wallClock: wallClock)
    }

    init(current: @escaping Current, observe: @escaping Observe, deviceEvidence: DeviceEvidence?,
         clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.current = current
        self.observe = observe
        self.device = deviceEvidence
        self.clock = clock
        self.wallClock = wallClock
    }

    public func health(_ request: HealthScope) async throws -> HealthReport {
        let baseline = try await validateAuthority(request)
        var readings: [HealthProbe: DiagnosticObservation] = [:]
        for probe in request.probes where !Self.isDeviceProbe(probe) {
            _ = try await validateAuthority(request, expected: baseline)
            let reading: OwnerReading
            do {
                reading = try await observe(probe, request, baseline.revision)
            } catch {
                _ = try await validateAuthority(request, expected: baseline)
                readings[probe] = try fromFailure(error, probe: probe, request: request)
                continue
            }
            _ = try await validateAuthority(request, expected: baseline)
            guard reading.request == request, reading.revision == baseline.revision else {
                throw failure(.staleGeneration, request)
            }
            switch reading.evidence {
            case .cached:
                readings[probe] = try .init(probe: probe, outcome: .stale(nil, failure(.staleGeneration, request)))
            case .live(let observation):
                guard observation.probe == probe else { throw failure(.integrityFailure, request) }
                readings[probe] = observation
            }
        }
        let deviceProbes = request.probes.filter(Self.isDeviceProbe)
        var report: DeviceReadinessReport?
        if !deviceProbes.isEmpty, let device, let expectedDevice = request.context.scope.deviceID {
            var required: Set<ReadinessFactName> = [.deviceRoute]
            if deviceProbes.contains(.device) { required.insert(.authenticatedProtocol) }
            if deviceProbes.contains(.backend) { required.formUnion([.requiredService, .operationPrerequisites]) }
            let query = try ReadinessRequest(expectedDevice: expectedDevice,
                context: .init(operation: request.operation, scope: request.context.scope, generations: request.context.generations,
                    deadline: request.deadline), requiredFacts: required)
            do {
                let read = try await device.read(query)
                guard read.request == query, read.selection.context == query.context else { throw failure(.staleGeneration, request) }
                _ = try await validateAuthority(request, expected: baseline)
                try await device.validate(read)
                report = read
            } catch {
                _ = try await validateAuthority(request, expected: baseline)
                for probe in deviceProbes {
                    readings[probe] = try fromFailure(error, probe: probe, request: request)
                }
            }
        }
        _ = try await validateAuthority(request, expected: baseline)
        let now = clock.now()
        let wall = wallClock()
        try request.validate(currentScope: baseline.scope, currentGenerations: baseline.generations, wallClockNow: wall, monotonicNow: now)
        let observations = try request.probes.map { probe in
            if let reading = readings[probe] { return try fresh(reading, for: request, at: wall) }
            if let report { return try project(probe, report: report.snapshot, request: request, now: now, wall: wall) }
            return try DiagnosticObservation(probe: probe, outcome: .unavailable(failure(.unavailable, request)))
        }
        let result = try HealthReport(request: request, revision: baseline.revision, observations: observations)
        try result.validate(currentScope: baseline.scope, currentGenerations: baseline.generations, wallClockNow: wall, monotonicNow: now)
        return result
    }

    private func validateAuthority(_ request: HealthScope, expected: Authority? = nil) async throws -> Authority {
        try request.validate(currentScope: request.context.scope, currentGenerations: request.context.generations,
            wallClockNow: wallClock(), monotonicNow: clock.now())
        let state: Authority
        do {
            state = try await current(request)
        } catch {
            if Task.isCancelled || error is CancellationError { throw failure(.cancelled, request) }
            if let source = error as? Failure, [.staleGeneration, .deadlineExceeded, .cancelled].contains(source.code) {
                throw failure(source.code, request)
            }
            throw failure(.unavailable, request)
        }
        try request.validate(currentScope: state.scope, currentGenerations: state.generations,
            wallClockNow: wallClock(), monotonicNow: clock.now())
        guard state.configurationRevision == request.context.configurationRevision,
              request.expectedRevision.map({ $0 == state.revision }) ?? true,
              expected.map({ $0 == state }) ?? true else { throw failure(.staleGeneration, request) }
        return state
    }

    private func fresh(_ reading: DiagnosticObservation, for request: HealthScope, at wall: Date) throws -> DiagnosticObservation {
        if case .confirmed(_, let observation, let expiry) = reading.outcome, expiry <= wall {
            // Validate the binding before carrying an expired observation forward.
            let stale = try DiagnosticObservation(probe: reading.probe, outcome: .stale(observation, failure(.staleGeneration, request)))
            try stale.validate(operation: request.operation, context: request.context, at: wall)
            return stale
        }
        try reading.validate(operation: request.operation, context: request.context, at: wall)
        return reading
    }

    private func project(_ probe: HealthProbe, report: ReadinessSnapshot, request: HealthScope,
                         now: MonotonicInstant, wall: Date) throws -> DiagnosticObservation {
        guard report.expectedDevice == request.context.scope.deviceID, report.generations == request.context.generations else {
            throw failure(.staleGeneration, request)
        }
        guard report.observedAt <= now, now < report.expiresAt else {
            return try .init(probe: probe, outcome: .stale(nil, failure(.staleGeneration, request)))
        }
        let fact: ReadinessFact
        switch probe {
        case .route: fact = report.deviceRoute
        case .device: fact = report.authenticatedProtocol
        case .backend:
            guard independent(report.authenticatedProtocol, at: now), independent(report.operationPrerequisites, at: now) else {
                return try .init(probe: probe, outcome: .unavailable(failure(.unavailable, request)))
            }
            fact = report.requiredService
        default:
            throw failure(.integrityFailure, request)
        }
        guard case .observed(let proof) = fact.state, independent(fact, at: now),
              let observed = fact.observedAt, let expiry = fact.expiresAt else {
            if case .unavailable(.staleGeneration) = fact.state {
                return try .init(probe: probe, outcome: .stale(nil, failure(.staleGeneration, request)))
            }
            return try .init(probe: probe, outcome: .unavailable(failure(.unavailable, request)))
        }
        let evidence = Observation(id: .init(rawValue: UUID()), operationID: request.operation.operationID,
            scope: request.context.scope, generations: request.context.generations, subjectIDs: [.device(report.expectedDevice)],
            observedAt: wall.addingTimeInterval(-Double(now.uptimeNanoseconds - observed.uptimeNanoseconds) / 1e9),
            evidence: .init(level: proof.level))
        var limit = min(expiry, report.expiresAt, request.deadline.instant)
        if probe == .backend {
            limit = min(limit, report.authenticatedProtocol.expiresAt ?? now, report.operationPrerequisites.expiresAt ?? now)
        }
        let validUntil = min(wall.addingTimeInterval(Double(limit.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9),
                             request.context.deadline.instant)
        return try .init(probe: probe, outcome: .confirmed(.satisfied, observation: evidence,
            validUntil: validUntil))
    }

    private func independent(_ fact: ReadinessFact, at now: MonotonicInstant) -> Bool {
        guard case .observed(let proof) = fact.state, let observed = fact.observedAt, let expiry = fact.expiresAt else { return false }
        return (proof.level == .independentlyObserved || proof.level == .cryptographicallyVerified) && observed <= now && now < expiry
    }

    private static func isDeviceProbe(_ probe: HealthProbe) -> Bool {
        probe == .device || probe == .route || probe == .backend
    }

    private func fromFailure(_ error: any Error, probe: HealthProbe, request: HealthScope) throws -> DiagnosticObservation {
        if Task.isCancelled || error is CancellationError { throw failure(.cancelled, request) }
        if let source = error as? Failure {
            guard source.operationID.map({ $0 == request.operation.operationID }) ?? true,
                  source.attemptID.map({ $0 == request.operation.attemptID }) ?? true,
                  source.scope.map({ $0 == request.context.scope }) ?? true else { throw failure(.staleGeneration, request) }
            switch source.code {
            case .cancelled: throw failure(.cancelled, request)
            case .staleGeneration, .deadlineExceeded:
                return try .init(probe: probe, outcome: .stale(nil, failure(.staleGeneration, request)))
            case .partialEffect, .unknownOutcome:
                let bound = Failure(classification: source.classification, operationID: request.operation.operationID,
                    attemptID: request.operation.attemptID, scope: request.context.scope)
                return try .init(probe: probe, outcome: source.code == .partialEffect ? .partial(bound) : .unknown(bound))
            default: break
            }
        }
        return try .init(probe: probe, outcome: .unavailable(failure(.unavailable, request)))
    }

    private func failure(_ code: FailureCode, _ request: HealthScope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application, code: code, phase: .observing,
            retry: .safeRead, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .retrySafeRead),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.context.scope)
    }
}
