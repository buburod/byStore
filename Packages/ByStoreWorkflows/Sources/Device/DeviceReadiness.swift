import ByStoreDomain
import Foundation

/// The current M10 selection. The owner advances its in-memory generation when the route,
/// backend, loaded record, device selection or foreground validity changes.
public struct DeviceReadinessSelection: Hashable, Sendable, CustomDebugStringConvertible {
    public let context: DeviceRequestContext
    public let configuration: ConfigSnapshotID
    public let generation: ScopeGeneration
    public let route: DeviceRouteKind
    public let endpoint: DeviceEndpoint?
    public let backend: DeviceBackendRevision
    public let artifact: SHA256Digest
    public let protocolKind: PairingProtocol
    public let pairingRecord: PairingRecordRef?
    public let loadedPairing: PairingRecordIdentity?
    public let stackStarted: Bool
    public let service: CapabilityRequest?

    public init(context: DeviceRequestContext, configuration: ConfigSnapshotID, generation: ScopeGeneration,
                route: DeviceRouteKind, endpoint: DeviceEndpoint?, backend: DeviceBackendRevision, artifact: SHA256Digest,
                protocolKind: PairingProtocol, pairingRecord: PairingRecordRef?, loadedPairing: PairingRecordIdentity?,
                stackStarted: Bool, service: CapabilityRequest?) {
        self.context = context
        self.configuration = configuration
        self.generation = generation
        self.route = route
        self.endpoint = endpoint
        self.backend = backend
        self.artifact = artifact
        self.protocolKind = protocolKind
        self.pairingRecord = pairingRecord
        self.loadedPairing = loadedPairing
        self.stackStarted = stackStarted
        self.service = service
    }

    public var debugDescription: String { "DeviceReadinessSelection(<redacted>)" }
}

/// An observation only applies to the selected owner generation, route, artifact and attempt.
public struct DeviceReadinessObservation<Value: Sendable>: Sendable, CustomDebugStringConvertible {
    public let selection: DeviceReadinessSelection
    public let value: Value
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(selection: DeviceReadinessSelection, value: Value, observedAt: MonotonicInstant, expiresAt: MonotonicInstant) {
        self.selection = selection
        self.value = value
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var debugDescription: String { "DeviceReadinessObservation(<redacted>)" }
}

public struct DeviceReadinessRouteObservation: Sendable {
    public let vpnConfigured: ReadinessFactState
    public let vpnConnected: ReadinessFactState
    public let route: ReadinessFactState

    public init(vpnConfigured: ReadinessFactState, vpnConnected: ReadinessFactState, route: ReadinessFactState) {
        self.vpnConfigured = vpnConfigured
        self.vpnConnected = vpnConnected
        self.route = route
    }
}

/// The authenticated owner returns only a redacted identity and an opaque correlation ID.
/// Native provider and service lifetimes stay with M10.
public struct DeviceReadinessSession: Sendable, CustomDebugStringConvertible {
    public let id: UUID
    public let pairing: PairingRecordIdentity
    public let identity: DeviceIdentitySnapshot
    /// The authenticated adapter's device family classification for capability lookup.
    public let deviceFamily: String?

    public init(id: UUID, pairing: PairingRecordIdentity, identity: DeviceIdentitySnapshot, deviceFamily: String? = nil) {
        self.id = id
        self.pairing = pairing
        self.identity = identity
        self.deviceFamily = deviceFamily
    }

    public var debugDescription: String { "DeviceReadinessSession(<redacted>)" }
}

public struct DeviceReadinessServiceObservation: Sendable, CustomDebugStringConvertible {
    public let sessionID: UUID
    public let generation: ServiceGenerationReference
    public let state: ReadinessFactState

    public init(sessionID: UUID, generation: ServiceGenerationReference, state: ReadinessFactState) {
        self.sessionID = sessionID
        self.generation = generation
        self.state = state
    }

    public var debugDescription: String { "DeviceReadinessServiceObservation(<redacted>)" }
}

/// The scope-bound result is a short-lived diagnostic. A mutation separately requires a live
/// capability lease and its own authorization.
public struct DeviceReadinessReport: Sendable, CustomDebugStringConvertible {
    public let request: ReadinessRequest
    public let selection: DeviceReadinessSelection
    public let snapshot: ReadinessSnapshot

    public func satisfiesRequest(at now: MonotonicInstant) -> Bool {
        guard snapshot.observedAt <= now, now < snapshot.expiresAt, !request.context.deadline.isExpired(at: now) else { return false }
        var required = request.requiredFacts.union([.deviceRoute, .pairingRecord, .authenticatedProtocol])
        if selection.route == .localNetwork { required.formUnion([.vpnConfigured, .vpnConnected]) }
        return required.allSatisfy { name in
            let fact = DeviceReadiness.fact(name, in: snapshot)
            switch fact.state {
            case .observed(let proof):
                return proof.level != .claim && fact.observedAt.map { $0 <= now } == true && fact.expiresAt.map { $0 > now } == true
            case .notApplicable(let reason):
                let vpn = name == .vpnConfigured || name == .vpnConnected
                return vpn && ((selection.route == .remote && reason == .remoteRoute)
                               || (selection.route == .usb && reason == .featureNotRequired))
            case .unknown, .unavailable:
                return false
            }
        }
    }

    public var debugDescription: String { "DeviceReadinessReport(<redacted>)" }
}

/// M10 observes routing, authenticated identity and the requested service separately. The route
/// adapter bounds its TCP read and retains native resources until their own borrowers drain.
public struct DeviceReadiness: Sendable {
    public typealias Select = @Sendable (ReadinessRequest) async throws -> DeviceReadinessSelection
    public typealias ProbeRoute = @Sendable (DeviceReadinessSelection, Bool, MonotonicDeadline)
        async throws -> DeviceReadinessObservation<DeviceReadinessRouteObservation>
    public typealias Authenticate = @Sendable (DeviceReadinessSelection) async throws -> DeviceReadinessObservation<DeviceReadinessSession>
    public typealias Qualify = @Sendable (CapabilityRequest) async throws -> CapabilitySnapshot
    public typealias ProbeService = @Sendable (CapabilityRequest, DeviceReadinessSession, DeviceReadinessSelection)
        async throws -> DeviceReadinessObservation<DeviceReadinessServiceObservation>
    public typealias CheckPrerequisites = @Sendable (ReadinessRequest, DeviceReadinessSelection)
        async throws -> DeviceReadinessObservation<ReadinessFactState>

    private let configuration: any ConfigurationPort
    private let select: Select
    private let probeRoute: ProbeRoute
    private let authenticate: Authenticate
    private let qualify: Qualify
    private let probeService: ProbeService
    private let checkPrerequisites: CheckPrerequisites
    private let clock: any MonotonicClock

    public init(configuration: any ConfigurationPort, clock: any MonotonicClock, select: @escaping Select,
                probeRoute: @escaping ProbeRoute, authenticate: @escaping Authenticate, qualify: @escaping Qualify,
                probeService: @escaping ProbeService, checkPrerequisites: @escaping CheckPrerequisites) {
        self.configuration = configuration
        self.clock = clock
        self.select = select
        self.probeRoute = probeRoute
        self.authenticate = authenticate
        self.qualify = qualify
        self.probeService = probeService
        self.checkPrerequisites = checkPrerequisites
    }

    public func readiness(_ request: ReadinessRequest) async throws -> ReadinessSnapshot {
        try await inspect(request).snapshot
    }

    public func inspect(_ request: ReadinessRequest) async throws -> DeviceReadinessReport {
        let context = request.context
        let deviceScope = try Scope(installationID: context.scope.installationID, deviceID: request.expectedDevice)
        let settingScope = try SettingScope(identity: deviceScope)
        let selection = try await current(request, deviceScope: deviceScope)
        let settings = try await settings(for: selection, scope: settingScope)
        try await verify(selection, request: request, deviceScope: deviceScope)
        var facts = try initialFacts(selection, at: clock.now())
        try await observeRoute(selection, settings: settings, request: request, deviceScope: deviceScope, facts: &facts)
        if let routeFact = facts[.deviceRoute], ready(routeFact, at: clock.now()),
           let record = selection.pairingRecord, record.status == .authenticated,
           selection.loadedPairing == record.identity, selection.stackStarted {
            try await observeSession(selection, record: record, request: request, deviceScope: deviceScope, facts: &facts)
        }

        if request.requiredFacts.contains(.operationPrerequisites) {
            do {
                let observation = try await checkPrerequisites(request, selection)
                try await verify(selection, request: request, deviceScope: deviceScope)
                facts[.operationPrerequisites] = try observed(
                    observation.value, from: .operationPlanner, through: observation, expected: selection)
            } catch {
                facts[.operationPrerequisites] = try unavailable(error, source: .operationPlanner, context: context)
            }
        }
        try await verify(selection, request: request, deviceScope: deviceScope)
        _ = try await self.settings(for: selection, scope: settingScope)
        try await verify(selection, request: request, deviceScope: deviceScope)
        let snapshot = try snapshot(request, facts: facts, now: clock.now())
        return DeviceReadinessReport(request: request, selection: selection, snapshot: snapshot)
    }

    /// Verify a report before using it as current UI evidence after an independent suspension.
    public func validate(_ report: DeviceReadinessReport) async throws {
        let request = report.request
        let scope = try Scope(installationID: request.context.scope.installationID, deviceID: request.expectedDevice)
        _ = try await settings(for: report.selection, scope: SettingScope(identity: scope))
        try await verify(report.selection, request: request, deviceScope: scope)
        try report.snapshot.validate(for: request, currentScope: report.selection.context.scope,
                                     currentGenerations: report.selection.context.generations, at: clock.now())
    }

    private func current(_ request: ReadinessRequest, deviceScope: Scope) async throws -> DeviceReadinessSelection {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now(),
                             expectedDevice: request.expectedDevice)
        let selected: DeviceReadinessSelection
        do { selected = try await select(request) }
        catch { throw DeviceReadinessFailure.bound(error, context) }
        try context.validate(currentScope: selected.context.scope, currentGenerations: selected.context.generations, at: clock.now(),
                             expectedDevice: request.expectedDevice)
        guard context == selected.context, selected.configuration.scope == deviceScope,
              selected.route != .usb || selected.endpoint == nil else {
            throw DeviceReadinessFailure.make(.staleGeneration, context)
        }
        if let record = selected.pairingRecord {
            let deviceGenerations = ContextGenerations(device: context.generations.device, pairing: context.generations.pairing)
            guard record.peer.protocolKind == selected.protocolKind,
                  (try? record.validate(expectedDevice: request.expectedDevice, currentScope: deviceScope,
                                        currentGenerations: deviceGenerations)) != nil else {
                throw DeviceReadinessFailure.make(.staleGeneration, context)
            }
        }
        if let service = selected.service {
            guard service.context == context, service.target == request.expectedDevice,
                  service.key.backend == selected.backend, service.key.artifactDigest == selected.artifact,
                  service.key.route == selected.route, service.key.protocolKind == selected.protocolKind else {
                throw DeviceReadinessFailure.make(.staleGeneration, context)
            }
        }
        return selected
    }

    private func verify(_ selection: DeviceReadinessSelection, request: ReadinessRequest, deviceScope: Scope) async throws {
        guard try await current(request, deviceScope: deviceScope) == selection else {
            throw DeviceReadinessFailure.make(.staleGeneration, request.context)
        }
    }

    private func settings(for selection: DeviceReadinessSelection, scope: SettingScope) async throws
        -> M10DeviceConnectivityConfiguration {
        let context = selection.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(scope)
        } catch let failure as Failure where failure.scope == scope.identity && failure.operationID == nil && failure.attemptID == nil {
            throw Failure(classification: failure.classification, operationID: context.operation.operationID,
                          attemptID: context.operation.attemptID, scope: context.scope, backendCode: failure.backendCode)
        } catch {
            throw DeviceReadinessFailure.bound(error, context)
        }
        guard snapshot.id == selection.configuration else {
            throw DeviceReadinessFailure.make(.staleGeneration, selection.context)
        }
        return try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                       expectedRevision: selection.configuration.revision)
    }

    private func initialFacts(_ selection: DeviceReadinessSelection, at now: MonotonicInstant) throws
        -> [ReadinessFactName: ReadinessFact] {
        let context = selection.context
        let generations = context.generations
        try context.validate(currentScope: context.scope, currentGenerations: generations, at: now)
        var facts: [ReadinessFactName: ReadinessFact] = [:]
        if selection.route != .localNetwork {
            let reason: ReadinessNotApplicableReason = selection.route == .remote ? .remoteRoute : .featureNotRequired
            facts[.vpnConfigured] = try ReadinessFact(state: .notApplicable(reason), source: .externalApplicationObservation,
                                                       generations: generations)
            facts[.vpnConnected] = facts[.vpnConfigured]
        }
        if let record = selection.pairingRecord, record.status != .invalid {
            let expires = try now.advanced(byNanoseconds: min(ReadinessSnapshot.maximumCacheAgeNanoseconds,
                selection.context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds))
            facts[.pairingRecord] = try ReadinessFact(state: .observed(RedactedEvidence(level: .independentlyObserved)),
                source: .pairingOwner, generations: generations, observedAt: now, expiresAt: expires)
        }
        return facts
    }

    private func observeRoute(_ selection: DeviceReadinessSelection, settings: M10DeviceConnectivityConfiguration,
                              request: ReadinessRequest, deviceScope: Scope, facts: inout [ReadinessFactName: ReadinessFact]) async throws {
        let context = request.context
        if let endpoint = selection.endpoint, endpoint.host.contains(":"), !settings.acceptsIPv6ConnectionConfiguration {
            facts[.deviceRoute] = try ReadinessFact(state: .unavailable(.invalidInput), source: .routeProbe, generations: context.generations)
            return
        }
        guard selection.route == .usb || selection.endpoint != nil else {
            facts[.deviceRoute] = try ReadinessFact(state: .unavailable(.unavailable), source: .routeProbe, generations: context.generations)
            return
        }
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        let remaining = context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let budget = min(UInt64(settings.deviceProbeTimeoutMilliseconds) * 1_000_000, remaining)
        let deadline = MonotonicDeadline(instant: try now.advanced(byNanoseconds: budget))
        do {
            let observation = try await probeRoute(selection, settings.prefersLocalVPNPath, deadline)
            let receivedAt = clock.now()
            try await verify(selection, request: request, deviceScope: deviceScope)
            guard observation.selection == selection else { throw DeviceReadinessFailure.make(.staleGeneration, context) }
            guard !deadline.isExpired(at: receivedAt), observation.observedAt < deadline.instant else {
                facts[.deviceRoute] = try ReadinessFact(state: .unavailable(.deadlineExceeded), source: .routeProbe,
                                                        generations: context.generations)
                return
            }
            if selection.route == .localNetwork {
                facts[.vpnConfigured] = try observed(observation.value.vpnConfigured, from: .externalApplicationObservation,
                                                     through: observation, expected: selection, allowClaim: true)
                facts[.vpnConnected] = try observed(observation.value.vpnConnected, from: .externalApplicationObservation,
                                                    through: observation, expected: selection)
            }
            facts[.deviceRoute] = try observed(observation.value.route, from: .routeProbe, through: observation, expected: selection)
        } catch {
            facts[.deviceRoute] = try unavailable(error, source: .routeProbe, context: context)
        }
    }

    private func observeSession(_ selection: DeviceReadinessSelection, record: PairingRecordRef, request: ReadinessRequest,
                                deviceScope: Scope, facts: inout [ReadinessFactName: ReadinessFact]) async throws {
        let context = request.context
        let session: DeviceReadinessObservation<DeviceReadinessSession>
        do {
            session = try await authenticate(selection)
            try await verify(selection, request: request, deviceScope: deviceScope)
            guard session.value.pairing == record.identity, session.value.identity.peer == record.peer else {
                throw DeviceReadinessFailure.make(.integrityFailure, context)
            }
            facts[.authenticatedProtocol] = try observed(.observed(session.value.identity.evidence), from: .authenticatedSession,
                                                           through: session, expected: selection)
        } catch {
            facts[.authenticatedProtocol] = try unavailable(error, source: .authenticatedSession, context: context)
            return
        }
        guard request.requiredFacts.contains(.requiredService), let required = selection.service,
              let authenticated = facts[.authenticatedProtocol], ready(authenticated, at: clock.now()) else { return }
        do {
            let qualification = try await qualify(required)
            try await verify(selection, request: request, deviceScope: deviceScope)
            let now = clock.now()
            try qualification.validate(for: required, currentScope: context.scope, currentGenerations: context.generations, at: now)
            guard qualification.observedAt <= now, case .qualified = qualification.status,
                  session.value.identity.operatingSystemBuild == required.key.osBuild,
                  session.value.deviceFamily == required.key.deviceFamily,
                  ready(authenticated, at: now) else {
                throw DeviceReadinessFailure.make(.unavailable, context)
            }
            let service = try await probeService(required, session.value, selection)
            try await verify(selection, request: request, deviceScope: deviceScope)
            guard service.value.sessionID == session.value.id, service.value.generation.serviceID == required.key.service,
                  service.observedAt >= session.observedAt else {
                throw DeviceReadinessFailure.make(.staleGeneration, context)
            }
            let serviceExpiry = min(qualification.expiresAt, authenticated.expiresAt ?? now)
            facts[.requiredService] = try observed(service.value.state, from: .serviceProbe, through: service, expected: selection,
                                                  validUntil: serviceExpiry)
        } catch {
            facts[.requiredService] = try unavailable(error, source: .serviceProbe, context: context)
        }
    }

    private func observed<Value>(_ state: ReadinessFactState, from source: ReadinessFactSource,
                                 through observation: DeviceReadinessObservation<Value>, expected: DeviceReadinessSelection,
                                 allowClaim: Bool = false, validUntil: MonotonicInstant? = nil) throws -> ReadinessFact {
        let context = expected.context
        let now = clock.now()
        guard observation.selection == expected, observation.observedAt <= now,
              observation.observedAt < observation.expiresAt else { throw DeviceReadinessFailure.make(.staleGeneration, context) }
        guard case .observed(let evidence) = state else {
            if case .unavailable(let code) = state {
                return try ReadinessFact(state: .unavailable(code), source: source, generations: context.generations)
            }
            return try .unknown(source: source, generations: context.generations)
        }
        let ageLimit = try observation.observedAt.advanced(byNanoseconds: min(ReadinessSnapshot.maximumCacheAgeNanoseconds,
            observation.expiresAt.uptimeNanoseconds - observation.observedAt.uptimeNanoseconds))
        let expires = min(ageLimit, validUntil ?? ageLimit)
        guard now < expires else {
            return try ReadinessFact(state: .unavailable(.deadlineExceeded), source: source, generations: context.generations)
        }
        guard allowClaim || evidence.level != .claim,
              evidence.expectedDigest.map({ expectedDigest in evidence.actualDigest == expectedDigest }) ?? true else {
            return try ReadinessFact(state: .unavailable(.unavailable), source: source, generations: context.generations)
        }
        return try ReadinessFact(state: state, source: source, generations: context.generations,
                                 observedAt: observation.observedAt, expiresAt: expires)
    }

    private func unavailable(_ error: Error, source: ReadinessFactSource, context: DeviceRequestContext) throws -> ReadinessFact {
        let failure = DeviceReadinessFailure.bound(error, context)
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        if failure.code == .staleGeneration || failure.code == .cancelled { throw failure }
        return try ReadinessFact(state: .unavailable(failure.code), source: source, generations: context.generations)
    }

    private func ready(_ fact: ReadinessFact, at now: MonotonicInstant) -> Bool {
        guard case .observed(let evidence) = fact.state else { return false }
        return evidence.level != .claim && fact.expiresAt.map { $0 > now } == true
    }

    private func snapshot(_ request: ReadinessRequest, facts: [ReadinessFactName: ReadinessFact], now: MonotonicInstant)
        throws -> ReadinessSnapshot {
        let context = request.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        let remaining = context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let maximum = try now.advanced(byNanoseconds: min(ReadinessSnapshot.maximumCacheAgeNanoseconds, remaining))
        let possibleExpiry = facts.values.compactMap(\.expiresAt).filter { $0 > now }.min() ?? maximum
        let expires = min(maximum, possibleExpiry)

        func value(_ name: ReadinessFactName, _ source: ReadinessFactSource) throws -> ReadinessFact {
            guard let fact = facts[name] else { return try .unknown(source: source, generations: context.generations) }
            guard let start = fact.observedAt, let end = fact.expiresAt else { return fact }
            guard now < end else {
                return try ReadinessFact(state: .unavailable(.deadlineExceeded), source: source, generations: context.generations)
            }
            return try ReadinessFact(state: fact.state, source: source, generations: context.generations,
                                     observedAt: start, expiresAt: min(expires, end))
        }

        return try ReadinessSnapshot(expectedDevice: request.expectedDevice, generations: context.generations, observedAt: now,
            expiresAt: expires, vpnConfigured: value(.vpnConfigured, .externalApplicationObservation),
            vpnConnected: value(.vpnConnected, .externalApplicationObservation), deviceRoute: value(.deviceRoute, .routeProbe),
            pairingRecord: value(.pairingRecord, .pairingOwner), authenticatedProtocol: value(.authenticatedProtocol, .authenticatedSession),
            requiredService: value(.requiredService, .serviceProbe), operationPrerequisites: value(.operationPrerequisites, .operationPlanner))
    }

    fileprivate static func fact(_ name: ReadinessFactName, in snapshot: ReadinessSnapshot) -> ReadinessFact {
        switch name {
        case .vpnConfigured: snapshot.vpnConfigured
        case .vpnConnected: snapshot.vpnConnected
        case .deviceRoute: snapshot.deviceRoute
        case .pairingRecord: snapshot.pairingRecord
        case .authenticatedProtocol: snapshot.authenticatedProtocol
        case .requiredService: snapshot.requiredService
        case .operationPrerequisites: snapshot.operationPrerequisites
        }
    }
}

private enum DeviceReadinessFailure {
    static func make(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let cancelled = code == .cancelled
        return Failure(classification: .init(domain: cancelled ? .cancellation : .device, code: code, phase: .observing,
            retry: .safeRead, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    static func bound(_ error: Error, _ context: DeviceRequestContext) -> Failure {
        if let failure = error as? Failure, failure.operationID == context.operation.operationID,
           failure.attemptID == context.operation.attemptID, failure.scope == context.scope { return failure }
        return make(error is CancellationError ? .cancelled : .unavailable, context)
    }
}
