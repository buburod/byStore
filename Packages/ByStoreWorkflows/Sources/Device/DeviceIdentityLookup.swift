import ByStoreDomain
import Foundation

/// M10 identity lookup over its selected device, existing protected owner metadata and discovery lease.
public struct DeviceIdentityLookup: Sendable {
    public enum Mode: Sendable {
        case preferRetained
        case requireLive
    }

    /// The ENT-05 row and its stored scope revision from the existing M17 repository.
    public struct RetainedIdentity: Sendable, CustomDebugStringConvertible {
        public let snapshot: DeviceIdentitySnapshot
        public let revision: StoreRevision

        public init(snapshot: DeviceIdentitySnapshot, revision: StoreRevision) {
            self.snapshot = snapshot
            self.revision = revision
        }

        public var debugDescription: String { "RetainedIdentity(<redacted>)" }
    }

    public enum LookupResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case retained(DevicePeerIdentifier)
        case pairingRecordClaim(DevicePeerIdentifier)
        case live(DeviceQueryObservation)

        public var description: String {
            switch self {
            case .retained: return "DeviceIdentityLookup.retained(<redacted>)"
            case .pairingRecordClaim: return "DeviceIdentityLookup.pairingRecordClaim(<redacted>)"
            case .live: return "DeviceIdentityLookup.live(<redacted>)"
            }
        }

        public var debugDescription: String { description }
    }

    public typealias Select = @Sendable (DeviceRequestContext) async throws -> DeviceReadinessSelection
    public typealias ReadRetained = @Sendable (PairingRecordRef) async throws -> RetainedIdentity?
    public typealias Observe = @Sendable (DeviceQuery, DeviceLease) async throws -> DeviceObservation

    private let clock: any MonotonicClock
    private let select: Select
    private let readRetained: ReadRetained
    private let observe: Observe

    public init(clock: any MonotonicClock, select: @escaping Select, readRetained: @escaping ReadRetained,
                observe: @escaping Observe) {
        self.clock = clock
        self.select = select
        self.readRetained = readRetained
        self.observe = observe
    }

    /// The caller retains the discovery lease. Only the live query can return authenticated evidence.
    /// This read does not publish an ENT-05 update or change the device, route, or backend.
    public func lookup(_ context: DeviceRequestContext, mode: Mode = .preferRetained,
                       lease: DeviceLease? = nil) async throws -> LookupResult {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard let device = context.scope.deviceID, context.generations.device != nil,
              context.generations.pairing != nil else { throw failure(.invalidInput, context) }
        let deviceScope = try Scope(installationID: context.scope.installationID, deviceID: device)
        let selection = try await current(context, deviceScope: deviceScope)
        guard let pairing = selection.pairingRecord, pairing.status == .authenticated else {
            throw failure(.unavailable, context)
        }

        if mode == .preferRetained {
            let retained: RetainedIdentity?
            do {
                retained = try await readRetained(pairing)
            } catch {
                try await verify(selection, deviceScope: deviceScope)
                throw bound(error, context, ownerScope: deviceScope, fallback: .persistenceFailure)
            }
            try await verify(selection, deviceScope: deviceScope)
            if let retained {
                guard retained.revision.scope == pairing.scope,
                      retained.revision.generations == pairing.generations,
                      retained.revision.value > 0 else { throw failure(.staleGeneration, context) }
                guard retained.snapshot.peer == pairing.peer,
                      digestMatches(retained.snapshot.evidence) else { throw failure(.integrityFailure, context) }
                return .retained(retained.snapshot.peer.liveIdentifier)
            }
        }

        guard let lease, selection.stackStarted, selection.loadedPairing == pairing.identity else {
            throw failure(.unavailable, context)
        }
        let query = DeviceQuery.deviceIdentity
        guard let service = selection.service, service.capability == query.requiredCapability,
              service.context == context, service.target == device,
              service.key.backend == selection.backend, service.key.artifactDigest == selection.artifact,
              service.key.protocolKind == selection.protocolKind, service.key.route == selection.route,
              service.key.service == lease.serviceGeneration.serviceID else {
            throw failure(.staleGeneration, context)
        }
        let before = clock.now()
        try validate(lease, for: context, target: device, at: before)
        let result: DeviceObservation
        do {
            result = try await observe(query, lease)
        } catch {
            try await verify(selection, deviceScope: deviceScope)
            try validate(lease, for: context, target: device, at: clock.now())
            let primary = bound(error, context, fallback: .backendFailure)
            return try unavailable(primary, mode: mode, selection: selection, pairing: pairing)
        }
        try await verify(selection, deviceScope: deviceScope)
        let now = clock.now()
        try validate(lease, for: context, target: device, at: now)
        if case .unavailable(let error) = result.result {
            guard result.observedSubjects.isEmpty || result.observedSubjects == [.device(device)] else {
                throw failure(.staleGeneration, context)
            }
            return try unavailable(bound(error, context, fallback: .backendFailure), mode: mode,
                                   selection: selection, pairing: pairing)
        }

        do {
            try result.validate(for: query, lease: lease, currentScope: context.scope,
                                currentGenerations: context.generations, at: now)
        } catch {
            throw bound(error, context, fallback: .integrityFailure)
        }
        guard case .query(let observation) = result.result, case .identity(let identity) = observation.value,
              observation.subjectIDs == [.device(device)], observation.observedAt >= before,
              identity.peer == pairing.peer, digestMatches(identity.evidence), digestMatches(observation.evidence) else {
            throw failure(.integrityFailure, context)
        }
        return .live(observation)
    }

    private func current(_ context: DeviceRequestContext, deviceScope: Scope) async throws -> DeviceReadinessSelection {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let value: DeviceReadinessSelection
        do {
            value = try await select(context)
        } catch {
            try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
            throw bound(error, context, fallback: .backendFailure)
        }
        try context.validate(currentScope: value.context.scope, currentGenerations: value.context.generations, at: clock.now())
        guard value.context == context, value.configuration.scope == deviceScope, value.generation.rawValue > 0 else {
            throw failure(.staleGeneration, context)
        }
        if let record = value.pairingRecord {
            let expected = ContextGenerations(device: context.generations.device, pairing: context.generations.pairing)
            guard record.scope == deviceScope, record.generations == expected, record.peer.deviceID == deviceScope.deviceID,
                  record.peer.protocolKind == value.protocolKind else { throw failure(.staleGeneration, context) }
        }
        return value
    }

    private func verify(_ selection: DeviceReadinessSelection, deviceScope: Scope) async throws {
        guard try await current(selection.context, deviceScope: deviceScope) == selection else {
            throw failure(.staleGeneration, selection.context)
        }
    }

    private func validate(_ lease: DeviceLease, for context: DeviceRequestContext, target: DeviceID,
                          at now: MonotonicInstant) throws {
        do {
            try lease.validate(target: target, capability: .discovery, operation: context.operation,
                               scope: context.scope, generations: context.generations, at: now)
        } catch {
            throw bound(error, context, fallback: .integrityFailure)
        }
    }

    private func unavailable(_ primary: Failure, mode: Mode, selection: DeviceReadinessSelection,
                             pairing: PairingRecordRef) throws -> LookupResult {
        guard mode == .preferRetained, selection.backend.identifier == M10GatewayBackendPreference.libimobiledevice.rawValue,
              primary.effectCertainty == .unavailable,
              [.unavailable, .transportFailure].contains(primary.code) else { throw primary }
        return .pairingRecordClaim(pairing.peer.liveIdentifier)
    }

    private func digestMatches(_ evidence: RedactedEvidence) -> Bool {
        evidence.expectedDigest.map { evidence.actualDigest == $0 } ?? true
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelled ? .cancellation : .device, code: code,
            phase: .observing, retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: context.operation.operationID, attemptID: context.operation.attemptID,
            scope: context.scope)
    }

    private func bound(_ error: any Error, _ context: DeviceRequestContext, ownerScope: Scope? = nil,
                       fallback: FailureCode) -> Failure {
        guard let primary = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback, context) }
        guard primary.scope.map({ $0 == context.scope || $0 == ownerScope }) ?? true,
              primary.operationID.map({ $0 == context.operation.operationID }) ?? true,
              primary.attemptID.map({ $0 == context.operation.attemptID }) ?? true else {
            return failure(.staleGeneration, context)
        }
        return Failure(classification: primary.classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope)
    }
}
