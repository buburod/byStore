import ByStoreDomain
import Foundation

/// M10's manual control of the optional IPv4 WireGuard reflector. The injected transport
/// keeps its own single native worker and treats successful start as a local UDP bind.
public struct EmproxyWireguardCompatibility<Worker: Sendable>: Sendable {
    public struct PublicKey: Hashable, Sendable, CustomDebugStringConvertible {
        public let base64: String

        public init?(_ base64: String) {
            guard base64.utf8.prefix(45).count == 44,
                  let bytes = Data(base64Encoded: base64), bytes.count == 32,
                  bytes.contains(where: { $0 != 0 }), bytes.base64EncodedString() == base64 else { return nil }
            self.base64 = base64
        }

        public var debugDescription: String { "WireGuard.PublicKey(<redacted>)" }
    }

    /// Public projection of the current protected installation key. The native owner
    /// uses the reference and generation to borrow only the matching proxy private key.
    public struct ProxyIdentity: Hashable, Sendable, CustomDebugStringConvertible {
        public let installation: InstallationID
        public let generation: ScopeGeneration
        public let reference: UUID
        public let publicKey: PublicKey

        public init(installation: InstallationID, generation: ScopeGeneration, reference: UUID, publicKey: PublicKey) {
            self.installation = installation
            self.generation = generation
            self.reference = reference
            self.publicKey = publicKey
        }

        public var debugDescription: String { "WireGuard.ProxyIdentity(<redacted>)" }
    }

    public struct Peer: Hashable, Sendable, CustomDebugStringConvertible {
        public let wireGuardPublicKey: PublicKey
        public let proxy: ProxyIdentity

        public var debugDescription: String { "WireGuard.Peer(<redacted>)" }
    }

    /// Fields for WireGuard's tunnel editor. WireGuard generates its own key pair.
    public struct GuidedSetup: Sendable, CustomDebugStringConvertible {
        public var proxyPublicKey: PublicKey { peer.proxy.publicKey }
        public let endpoint: DeviceEndpoint
        public let interfaceAddress = "10.7.0.10/24"
        public let allowedIP = "10.7.0.1/32"
        fileprivate let peer: Peer
        fileprivate let context: DeviceRequestContext
        fileprivate let expected: ConfigSnapshotID
        fileprivate let owner: UUID

        public var debugDescription: String { "WireGuard.GuidedSetup(<redacted>)" }
    }

    public struct Admission: Sendable, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let settings: M10DeviceConnectivityConfiguration
        public let route: LocalRouteOwnerView
        public let guidedPeer: Peer?

        public var debugDescription: String { "EmproxyWireguardCompatibility.Admission(<redacted>)" }
    }

    public struct Activation: Sendable, CustomDebugStringConvertible {
        public let admission: Admission
        fileprivate let owner: UUID
        fileprivate let worker: Worker

        public var debugDescription: String { "EmproxyWireguardCompatibility.Activation(<redacted>)" }
    }

    public enum StartOutcome: Sendable, CustomDebugStringConvertible {
        case listening(Activation)
        case cleanupUnverified(Activation, primary: Failure, cleanup: Failure)

        public var debugDescription: String { "EmproxyWireguardCompatibility.StartOutcome(<redacted>)" }
    }

    public typealias Start = @Sendable (Admission) async throws -> Worker
    public typealias Stop = @Sendable (Worker) async throws -> Void
    public typealias ReadProxyIdentity = @Sendable (Admission) async throws -> ProxyIdentity

    private let owner = UUID()
    private let configuration: any ConfigurationPort
    private let clock: any MonotonicClock
    private let observe: ExternalLocaldevvpnSetup.ObserveOwner
    private let readProxyIdentity: ReadProxyIdentity?
    private let startWorker: Start
    private let stopWorker: Stop

    /// The transport validates the exact admission at bind. Given a guided peer, it checks
    /// the protected proxy reference and generation and uses the selected WireGuard public
    /// key. Stop drains the original worker even during cancellation.
    public init(configuration: any ConfigurationPort, clock: any MonotonicClock,
                observe: @escaping ExternalLocaldevvpnSetup.ObserveOwner,
                readProxyIdentity: ReadProxyIdentity? = nil,
                start: @escaping Start, stop: @escaping Stop) {
        self.configuration = configuration
        self.clock = clock
        self.observe = observe
        self.readProxyIdentity = readProxyIdentity
        startWorker = start
        stopWorker = stop
    }

    /// Prepare a local split tunnel from the Public Key copied from WireGuard's tunnel editor.
    /// Preparing the fields reads current owners and leaves the worker and saved settings alone.
    public func prepareGuidedSetup(wireGuardPublicKey input: String, in context: DeviceRequestContext,
                                   expected: ConfigSnapshotID) async throws -> GuidedSetup {
        guard let publicKey = PublicKey(input) else { throw failure(.invalidInput, context) }
        let admission = try await current(context, expected: expected)
        let proxy = try await currentProxyIdentity(admission)
        try await verifyUnchanged(admission, expected: expected)
        guard proxy.publicKey != publicKey else { throw failure(.invalidInput, context) }
        let peer = Peer(wireGuardPublicKey: publicKey, proxy: proxy)
        let endpoint = try DeviceEndpoint(host: admission.settings.effectiveWireGuardServerHost.value,
                                          port: admission.settings.effectiveWireGuardServerPort)
        return GuidedSetup(endpoint: endpoint, peer: peer, context: context, expected: expected, owner: owner)
    }

    /// Start for the exact public peer selected by this workflow's guided setup.
    public func start(_ setup: GuidedSetup) async throws -> StartOutcome {
        guard setup.owner == owner else { throw failure(.staleGeneration, setup.context) }
        return try await start(in: setup.context, expected: setup.expected, peer: setup.peer)
    }

    /// Start the owner's already-configured peer. SET-089 only controls visibility in M01.
    /// A successful bind still requires independent route and service checks.
    public func start(in context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> StartOutcome {
        try await start(in: context, expected: expected, peer: nil)
    }

    private func start(in context: DeviceRequestContext, expected: ConfigSnapshotID, peer: Peer?) async throws -> StartOutcome {
        let admission = try await current(context, expected: expected)
        if let peer {
            guard try await currentProxyIdentity(admission) == peer.proxy else { throw failure(.staleGeneration, context) }
            try await verifyUnchanged(admission, expected: expected)
        }
        let selection = Admission(context: context, settings: admission.settings, route: admission.route, guidedPeer: peer)
        let worker: Worker
        do {
            worker = try await startWorker(selection)
        } catch {
            throw bound(error, context)
        }

        let activation = Activation(admission: selection, owner: owner, worker: worker)
        do {
            if let peer, try await currentProxyIdentity(selection) != peer.proxy {
                throw failure(.staleGeneration, context)
            }
            try await verifyUnchanged(selection, expected: expected)
        } catch {
            let primary = bound(error, context)
            do {
                try await stopWorker(worker)
            } catch {
                return .cleanupUnverified(activation, primary: primary, cleanup: bound(error, context))
            }
            throw primary
        }
        return .listening(activation)
    }

    private func verifyUnchanged(_ admission: Admission, expected: ConfigSnapshotID) async throws {
        let latest = try await current(admission.context, expected: expected)
        guard latest.route == admission.route, latest.settings == admission.settings else {
            throw failure(.staleGeneration, admission.context)
        }
    }

    private func currentProxyIdentity(_ admission: Admission) async throws -> ProxyIdentity {
        let context = admission.context
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard let readProxyIdentity else { throw failure(.unavailable, context) }
        let identity: ProxyIdentity
        do {
            identity = try await readProxyIdentity(admission)
        } catch {
            throw bound(error, context)
        }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard identity.installation == context.scope.installationID, identity.generation.rawValue > 0 else {
            throw failure(.staleGeneration, context)
        }
        return identity
    }

    /// Release only the retained original worker. Preference, route and deadline changes never
    /// make the original handle ineligible for cleanup or authorize another worker.
    public func stop(_ activation: Activation) async throws {
        let context = activation.admission.context
        guard activation.owner == owner else { throw failure(.staleGeneration, context) }
        do {
            try await stopWorker(activation.worker)
        } catch {
            throw bound(error, context)
        }
    }

    private func current(_ context: DeviceRequestContext, expected: ConfigSnapshotID) async throws -> Admission {
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        guard let device = context.scope.deviceID, context.generations.device != nil else {
            throw failure(.invalidInput, context)
        }
        let scope = try SettingScope(identity: Scope(installationID: context.scope.installationID, deviceID: device))
        guard expected.scope == scope.identity else { throw failure(.staleGeneration, context) }

        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(scope)
        } catch {
            throw bound(error, context, allowedScope: scope.identity, fallback: .persistenceFailure)
        }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        guard snapshot.id == expected, snapshot.scope == scope else { throw failure(.staleGeneration, context) }
        let settings: M10DeviceConnectivityConfiguration
        do {
            settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                               expectedRevision: expected.revision)
        } catch {
            throw bound(error, context, allowedScope: scope.identity)
        }
        guard settings.isEMPForWireGuardEnabled, settings.prefersLocalVPNPath else {
            throw failure(.unavailable, context)
        }

        let bind = settings.effectiveWireGuardServerHost
        guard !bind.isIPv6, bind.isLoopback, bind.cidrPrefixLength == nil,
              settings.effectiveWireGuardServerPort > 0 else {
            throw failure(.invalidInput, context)
        }
        let observed: ExternalLocaldevvpnSetup.OwnerObservation
        do {
            observed = try await observe(context)
        } catch {
            throw bound(error, context)
        }
        let route = observed.route
        try context.validate(currentScope: route.context.scope, currentGenerations: route.context.generations, at: clock.now())
        guard route.context == context, route.routeGeneration.rawValue > 0, route.activeConfiguration == expected else {
            throw failure(.staleGeneration, context)
        }
        guard observed.network == .wiFi, observed.competingTunnel != .detected,
              route.tunnel.map({ $0.provider == .wireGuardWiFi }) ?? (observed.competingTunnel == .noneObserved) else {
            throw failure(.unavailable, context)
        }
        return Admission(context: context, settings: settings, route: route, guidedPeer: nil)
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: terminal ? .cancellation : .device, code: code, phase: .observing,
                    retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
                    operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    private func bound(_ error: any Error, _ context: DeviceRequestContext, allowedScope: Scope? = nil,
                       fallback: FailureCode = .unavailable) -> Failure {
        guard let original = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback, context) }
        guard original.operationID.map({ $0 == context.operation.operationID }) ?? true,
              original.attemptID.map({ $0 == context.operation.attemptID }) ?? true,
              original.scope.map({ $0 == context.scope || $0 == allowedScope }) ?? true else {
            if original.effectCertainty == .unknown || original.effectCertainty == .partial { return original }
            return failure(.staleGeneration, context)
        }
        return Failure(classification: original.classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope)
    }
}
