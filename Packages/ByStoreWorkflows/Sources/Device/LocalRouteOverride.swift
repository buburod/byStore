import ByStoreDomain
import Foundation

/// M10 independently authorizes one external tunnel lifetime on one specific interface.
public struct LocalRouteTunnel: Hashable, Sendable, CustomDebugStringConvertible {
    public enum Provider: Hashable, Sendable { case localDevVPN, wireGuardWiFi }

    public let id: UUID
    public let provider: Provider
    public let interface: M10ServerInterfaceID
    public let ipv6Qualified: Bool

    public init(id: UUID, provider: Provider, interface: M10ServerInterfaceID, ipv6Qualified: Bool) {
        self.id = id
        self.provider = provider
        self.interface = interface
        self.ipv6Qualified = ipv6Qualified
    }

    public var debugDescription: String { "LocalRouteTunnel(<redacted>)" }
}

public struct LocalRouteOwnerView: Hashable, Sendable, CustomDebugStringConvertible {
    public let context: DeviceRequestContext
    public let activeConfiguration: ConfigSnapshotID?
    public let routeGeneration: ScopeGeneration
    public let tunnel: LocalRouteTunnel?

    public init(context: DeviceRequestContext, activeConfiguration: ConfigSnapshotID?, routeGeneration: ScopeGeneration,
                tunnel: LocalRouteTunnel?) {
        self.context = context
        self.activeConfiguration = activeConfiguration
        self.routeGeneration = routeGeneration
        self.tunnel = tunnel
    }

    public var debugDescription: String { "LocalRouteOwnerView(<redacted>)" }
}

/// The override's prefix remains preference metadata. The transport must independently prove
/// that the literal host is routed by the selected external tunnel.
public struct LocalRouteProbeRequest: Hashable, Sendable, CustomDebugStringConvertible {
    public enum Purpose: Hashable, Sendable { case connectivity, wirelessPairing }

    public let purpose: Purpose
    public let owner: LocalRouteOwnerView
    public let tunnel: LocalRouteTunnel
    public let overrideAddress: M10IPAddress?

    public var debugDescription: String { "LocalRouteProbeRequest(<redacted>)" }
}

public struct LocalRouteProbeObservation: Sendable, CustomDebugStringConvertible {
    public let request: LocalRouteProbeRequest
    public let observedTunnel: LocalRouteTunnel
    public let endpoint: DeviceEndpoint
    public let evidence: RedactedEvidence
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(request: LocalRouteProbeRequest, observedTunnel: LocalRouteTunnel, endpoint: DeviceEndpoint,
                evidence: RedactedEvidence, observedAt: MonotonicInstant, expiresAt: MonotonicInstant) {
        self.request = request
        self.observedTunnel = observedTunnel
        self.endpoint = endpoint
        self.evidence = evidence
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public var debugDescription: String { "LocalRouteProbeObservation(<redacted>)" }
}

public struct LocalRouteCandidate: Hashable, Sendable, CustomDebugStringConvertible {
    public let request: LocalRouteProbeRequest
    public let endpoint: DeviceEndpoint
    public let expiresAt: MonotonicInstant

    public var debugDescription: String { "LocalRouteCandidate(<redacted>)" }
}

public struct LocalRouteReview: Sendable, CustomDebugStringConvertible {
    public enum Status: Hashable, Sendable {
        case awaitingActivation
        case remoteMode
        case unavailable
        case candidate(LocalRouteCandidate)
    }

    public let savedConfiguration: ConfigSnapshotID
    public let activeConfiguration: ConfigSnapshotID?
    public let settings: M10DeviceConnectivityConfiguration
    public let status: Status

    public var debugDescription: String { "LocalRouteReview(<redacted>)" }
}

public enum LocalRoutePairingTarget: Sendable, CustomDebugStringConvertible {
    case listener(M10ServerInterfaceID)
    case client(DeviceEndpoint, M10WirelessEndpointOption)

    public var debugDescription: String { "LocalRoutePairingTarget(<redacted>)" }
}

/// Scoped editor and readback for M10's external tunnel. M02 remains the sole preference writer.
/// M10 supplies active revision, tunnel authorization, and independent route observation.
public struct LocalRouteOverride: Sendable {
    public typealias ReadOwner = @Sendable (DeviceRequestContext) async throws -> LocalRouteOwnerView
    public typealias Probe = @Sendable (LocalRouteProbeRequest) async throws -> LocalRouteProbeObservation
    public typealias ValidateDiscovery = @Sendable (DeviceCandidate, DeviceRequestContext) async throws -> Void

    private let configuration: ConfigurationService
    private let readOwner: ReadOwner
    private let probe: Probe
    private let validateDiscovery: ValidateDiscovery
    private let clock: any MonotonicClock
    private let wall: any ConfigurationWorkflowClock

    private static let editable = Set([
        M10Settings.acceptIPv6ConnectionSettingID, M10Settings.tunnelOverridePeerSettingID,
        M10Settings.remoteServerAddressSettingID, M10Settings.wireGuardServerHostSettingID, M10Settings.wireGuardServerPortSettingID,
    ])

    public init(configuration: ConfigurationService, clock: any MonotonicClock,
                wall: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock(),
                readOwner: @escaping ReadOwner, probe: @escaping Probe,
                validateDiscovery: @escaping ValidateDiscovery) {
        self.configuration = configuration
        self.clock = clock
        self.wall = wall
        self.readOwner = readOwner
        self.probe = probe
        self.validateDiscovery = validateDiscovery
    }

    /// The editor applies only the route fields it owns. The route mode and pairing-session
    /// preferences retain their existing owners and revision lifetimes.
    public func preview(_ changes: [SettingChange], expected: ConfigSnapshotID, context: FrozenContext) async throws -> ChangePlan {
        let scope = try editorScope(context, expected: expected)
        try validateEdits(changes, scope: scope, context: context)
        let registry = try M10Settings.configurationRegistry()
        let normalized = try changes.map { change in
            guard case .set(let value) = change.action else { return change }
            guard let descriptor = registry.descriptor(for: change.identity.id),
                  let accepted = try? descriptor.normalizedValue(value) else {
                throw LocalRouteFailure.configuration(.invalidInput, context)
            }
            return SettingChange.set(accepted, for: change.identity)
        }
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: expected, context: context, changes: normalized)
        let plan = try await configuration.preview(draft, expectedRevision: expected.revision.rawValue)
        _ = try editorScope(context, expected: expected)
        try validatePlan(plan)
        guard plan.baseSnapshotID == expected, plan.validation.context == context, plan.validation.changes == normalized else {
            throw LocalRouteFailure.configuration(.staleGeneration, context)
        }
        return plan
    }

    public func save(_ plan: ChangePlan) async throws -> ConfigurationPlanApplyResult {
        try validatePlan(plan)
        let context = plan.validation.context
        guard let authorization = plan.authorization else {
            throw LocalRouteFailure.configuration(.userRejected, context)
        }
        try authorization.validate(for: plan, at: wall.now())
        let snapshot = try await configuration.snapshot(plan.scope)
        _ = try editorScope(context, expected: plan.baseSnapshotID)
        guard snapshot.id == plan.baseSnapshotID else { throw LocalRouteFailure.configuration(.staleGeneration, context) }
        return try await configuration.apply(plan)
    }

    public func review(_ context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> LocalRouteReview {
        let (settings, owner) = try await checkedState(context, expected: expected)
        let status: LocalRouteReview.Status
        if owner.activeConfiguration != expected {
            status = .awaitingActivation
        } else if !settings.prefersLocalVPNPath {
            status = .remoteMode
        } else if let tunnel = owner.tunnel {
            status = .candidate(try await observeRoute(.connectivity, owner: owner, tunnel: tunnel,
                                                       settings: settings, expected: expected))
        } else {
            status = .unavailable
        }
        return LocalRouteReview(savedConfiguration: expected, activeConfiguration: owner.activeConfiguration,
                                settings: settings, status: status)
    }

    /// Session choices select only a current local target. Pairing still uses the separate M10
    /// consent and peer-authentication workflow.
    public func pairingTarget(_ options: M10WirelessPairingSessionOptions, discovery: DeviceCandidate? = nil,
                              context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> LocalRoutePairingTarget {
        let (settings, owner) = try await checkedState(context, expected: expected)
        guard owner.activeConfiguration == expected, settings.prefersLocalVPNPath, let tunnel = owner.tunnel else {
            throw LocalRouteFailure.device(.unavailable, context)
        }
        switch options.dialogMode {
        case .server:
            guard options.selectedServerInterfaceID == tunnel.interface else {
                throw LocalRouteFailure.device(.staleGeneration, context)
            }
            return .listener(tunnel.interface)
        case .client:
            switch options.selectedEndpointOption {
            case .discovered:
                guard let discovery, discovery.route == .localNetwork, discovery.protocols.contains(.remotePairing),
                      discovery.endpoint.interface == tunnel.interface.value else {
                    throw LocalRouteFailure.device(.staleGeneration, context)
                }
                _ = try endpointAddress(discovery.endpoint, settings: settings, tunnel: tunnel, context: context)
                try await readForRequest(context) { try await validateDiscovery(discovery, context) }
                try await ensureCurrent(owner, context: context, expected: expected)
                return .client(discovery.endpoint, .discovered)
            case .configuredFallback:
                let route = try await observeRoute(.wirelessPairing, owner: owner, tunnel: tunnel,
                                                   settings: settings, expected: expected)
                return .client(route.endpoint, .configuredFallback)
            }
        }
    }

    public func validate(_ candidate: LocalRouteCandidate, in context: DeviceRequestContext) async throws {
        let (settings, owner) = try await checkedState(context, expected: candidate.request.owner.activeConfiguration)
        guard candidate.request.owner == owner, owner.tunnel == candidate.request.tunnel,
              settings.prefersLocalVPNPath, candidate.expiresAt > clock.now() else {
            throw LocalRouteFailure.device(.staleGeneration, context)
        }
    }

    private func checkedState(_ context: DeviceRequestContext, expected: ConfigSnapshotID?) async throws
        -> (M10DeviceConnectivityConfiguration, LocalRouteOwnerView) {
        let scope = try deviceScope(context)
        let owner = try await readForRequest(context) { try await readOwner(context) }
        guard owner.context == context, owner.activeConfiguration.map({ $0.scope == context.scope }) ?? true else {
            throw LocalRouteFailure.device(.staleGeneration, context)
        }

        // Re-read M02 after the owner lookup. The saved revision can change while the
        // active owner is still reporting the previous configuration.
        let snapshot = try await configuration.snapshot(scope)
        _ = try deviceScope(context)
        guard snapshot.id == expected, snapshot.scope == scope else {
            throw LocalRouteFailure.device(.staleGeneration, context)
        }
        let settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope, expectedRevision: snapshot.revision)
        return (settings, owner)
    }

    private func readForRequest<Value: Sendable>(_ context: DeviceRequestContext,
                                                  _ read: () async throws -> Value) async throws -> Value {
        _ = try deviceScope(context)
        let result: Value
        do {
            result = try await read()
        } catch {
            _ = try deviceScope(context)
            if let failure = error as? Failure, failure.operationID == context.operation.operationID,
               failure.attemptID == context.operation.attemptID, failure.scope == context.scope {
                throw failure
            }
            throw LocalRouteFailure.device(error is CancellationError ? .cancelled : .unavailable, context)
        }
        _ = try deviceScope(context)
        return result
    }

    private func ensureCurrent(_ owner: LocalRouteOwnerView, context: DeviceRequestContext, expected: ConfigSnapshotID) async throws {
        let (_, updated) = try await checkedState(context, expected: expected)
        guard owner == updated else { throw LocalRouteFailure.device(.staleGeneration, context) }
    }

    private func observeRoute(_ purpose: LocalRouteProbeRequest.Purpose, owner: LocalRouteOwnerView, tunnel: LocalRouteTunnel,
                              settings: M10DeviceConnectivityConfiguration, expected: ConfigSnapshotID) async throws -> LocalRouteCandidate {
        let context = owner.context
        if settings.tunnelOverridePeerAddress?.isIPv6 == true && !tunnel.ipv6Qualified {
            throw LocalRouteFailure.device(.unavailable, context)
        }
        let request = LocalRouteProbeRequest(purpose: purpose, owner: owner, tunnel: tunnel,
                                             overrideAddress: settings.tunnelOverridePeerAddress)
        let observation = try await readForRequest(context) { try await probe(request) }
        try await ensureCurrent(owner, context: context, expected: expected)
        return try candidate(from: observation, for: request, settings: settings)
    }

    private func candidate(from observation: LocalRouteProbeObservation, for request: LocalRouteProbeRequest,
                           settings: M10DeviceConnectivityConfiguration) throws -> LocalRouteCandidate {
        let context = request.owner.context
        let now = clock.now()
        guard observation.request == request, observation.observedTunnel == request.tunnel,
              observation.endpoint.interface == request.tunnel.interface.value else {
            throw LocalRouteFailure.device(.staleGeneration, context)
        }
        let end = min(observation.expiresAt, context.deadline.instant)
        guard observation.observedAt <= now, now < end else {
            throw LocalRouteFailure.device(.deadlineExceeded, context)
        }
        let maximumAge = min(ReadinessSnapshot.maximumCacheAgeNanoseconds,
                             end.uptimeNanoseconds - observation.observedAt.uptimeNanoseconds)
        let expiry = try observation.observedAt.advanced(byNanoseconds: maximumAge)
        guard now < expiry else { throw LocalRouteFailure.device(.deadlineExceeded, context) }
        if let expectedDigest = observation.evidence.expectedDigest, observation.evidence.actualDigest != expectedDigest {
            throw LocalRouteFailure.device(.integrityFailure, context)
        }
        guard observation.evidence.level == .independentlyObserved || observation.evidence.level == .cryptographicallyVerified else {
            throw LocalRouteFailure.device(.unavailable, context)
        }
        let actual = try endpointAddress(observation.endpoint, settings: settings, tunnel: request.tunnel, context: context)
        if let configured = request.overrideAddress {
            let host = configured.value.split(separator: "/", maxSplits: 1).first
            guard host == actual.value[...] else { throw LocalRouteFailure.device(.staleGeneration, context) }
        }
        return LocalRouteCandidate(request: request, endpoint: observation.endpoint, expiresAt: expiry)
    }

    private func endpointAddress(_ endpoint: DeviceEndpoint, settings: M10DeviceConnectivityConfiguration,
                                 tunnel: LocalRouteTunnel, context: DeviceRequestContext) throws -> M10IPAddress {
        guard let address = try? M10IPAddress(endpoint.host), endpoint.interface == tunnel.interface.value else {
            throw LocalRouteFailure.device(.invalidInput, context)
        }
        guard !address.isIPv6 || (settings.acceptsIPv6ConnectionConfiguration && tunnel.ipv6Qualified) else {
            throw LocalRouteFailure.device(.unavailable, context)
        }
        return address
    }

    private func deviceScope(_ context: DeviceRequestContext) throws -> SettingScope {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let scope = try SettingScope(identity: context.scope)
        let generations = context.generations
        guard scope.kind == .device, generations.device != nil, generations.pairing != nil,
              generations.account == nil, generations.team == nil, generations.session == nil else {
            throw LocalRouteFailure.device(.invalidInput, context)
        }
        return scope
    }

    private func editorScope(_ context: FrozenContext, expected: ConfigSnapshotID) throws -> SettingScope {
        if Task.isCancelled { throw LocalRouteFailure.configuration(.cancelled, context) }
        guard !context.deadline.isExpired(at: wall.now()) else { throw LocalRouteFailure.configuration(.deadlineExceeded, context) }
        let scope = try SettingScope(identity: context.scope)
        guard scope.kind == .device, context.scope == expected.scope, context.configurationRevision == expected.revision,
              context.generations.device != nil, context.generations.pairing != nil, context.interactionPolicy == .foreground else {
            throw LocalRouteFailure.configuration(.staleGeneration, context)
        }
        return scope
    }

    private func validateEdits(_ changes: [SettingChange], scope: SettingScope, context: FrozenContext) throws {
        guard !changes.isEmpty, changes.count <= Self.editable.count,
              changes.allSatisfy({ $0.identity.scope == scope && Self.editable.contains($0.identity.id.rawValue) }) else {
            throw LocalRouteFailure.configuration(.invalidInput, context)
        }
    }

    private func validatePlan(_ plan: ChangePlan) throws {
        let context = plan.validation.context
        let scope = try editorScope(context, expected: plan.baseSnapshotID)
        try validateEdits(plan.validation.changes, scope: scope, context: context)
        let hasChanges = !plan.validation.effectiveChangeIDs.isEmpty
        guard plan.validation.isValid, plan.scope == scope, plan.importCandidate == nil,
              plan.validation.providerRegistryCandidate == nil, plan.validation.applicationLaunchStateCandidate == nil,
              plan.validation.affectedOwners == (hasChanges ? [.deviceConnectivity] : []),
              plan.validation.effects == (hasChanges ? [.ownerManaged] : []),
              plan.validation.transitions == (hasChanges ? [.drain] : []), plan.requiresExplicitAuthorization else {
            throw LocalRouteFailure.configuration(.invalidInput, context)
        }
    }
}

private enum LocalRouteFailure {
    static func device(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: classification(code, domain: .device), operationID: context.operation.operationID,
                attemptID: context.operation.attemptID, scope: context.scope)
    }

    static func configuration(_ code: FailureCode, _ context: FrozenContext) -> Failure {
        Failure(classification: classification(code, domain: .configuration), operationID: context.operationID, scope: context.scope)
    }

    private static func classification(_ code: FailureCode, domain: FailureDomain) -> FailureClassification {
        .init(domain: code == .cancelled ? .cancellation : domain, code: code, phase: .validating, retry: .never,
              effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none)
    }
}
