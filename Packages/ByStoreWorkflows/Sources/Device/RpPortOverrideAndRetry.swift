import ByStoreDomain
import Foundation

/// One M10 Remote Pairing connection attempt. It can repeat only connection and peer
/// verification. The operation owner separately acquires the required service and submits effects.
public actor RpPortOverrideAndRetry {
    public static let defaultPort: UInt16 = 49_152
    public static let daemonServiceType = "_remotepairing._tcp"
    private static let discoveryTimeoutNanoseconds: UInt64 = 2_000_000_000

    public enum PortSource: Hashable, Sendable {
        case explicit, retainedHint, standard, discovery
    }

    /// SET-027 is owner metadata. A reconstructed value applies only to its recorded
    /// device, pairing generation and logical endpoint. It grants no service authority.
    public struct RetainedHint: Sendable, CustomDebugStringConvertible {
        public let revision: StoreRevision
        public let pairing: PairingRecordIdentity
        public let endpoint: DeviceEndpoint

        public init(revision: StoreRevision, pairing: PairingRecordIdentity, endpoint: DeviceEndpoint) {
            self.revision = revision
            self.pairing = pairing
            self.endpoint = endpoint
        }

        public var debugDescription: String { "RpPortOverrideAndRetry.RetainedHint(<redacted>)" }
    }

    public struct Attempt: Hashable, Sendable, CustomDebugStringConvertible {
        public let selection: DeviceReadinessSelection
        public let endpoint: DeviceEndpoint
        public let source: PortSource

        public var debugDescription: String { "RpPortOverrideAndRetry.Attempt(\(source), <redacted>)" }
    }

    /// Only the selected backend's typed pre-effect outcome can use a recovery port.
    /// Invalid VPN, broken pipe, invalid pairing and uncertain effects use terminal failure.
    public enum PreEffectFailure: Hashable, Sendable {
        case noDevice
        case notReachable
        case identifierUnavailable
    }

    public enum ConnectionResult: Sendable, CustomDebugStringConvertible {
        case authenticated(DeviceIdentitySnapshot, observedAt: MonotonicInstant)
        case failedBeforeEffect(PreEffectFailure, Failure)
        case terminalFailure(Failure)

        public var debugDescription: String { "RpPortOverrideAndRetry.ConnectionResult(<redacted>)" }
    }

    public struct Reply: Sendable, CustomDebugStringConvertible {
        public let attempt: Attempt
        public let result: ConnectionResult

        public init(attempt: Attempt, result: ConnectionResult) {
            self.attempt = attempt
            self.result = result
        }

        public var debugDescription: String { "RpPortOverrideAndRetry.Reply(<redacted>)" }
    }

    public struct Readback: Sendable, CustomDebugStringConvertible {
        public let attempt: Attempt
        public let identity: DeviceIdentitySnapshot
        public let observedAt: MonotonicInstant

        public var debugDescription: String { "RpPortOverrideAndRetry.Readback(<redacted>)" }
    }

    public typealias Select = @Sendable (DeviceRequestContext) async throws -> DeviceReadinessSelection
    public typealias ReadHint = @Sendable (PairingRecordRef) async throws -> RetainedHint?
    public typealias Discover = @Sendable (DeviceRequestContext) async throws -> BonjourServiceObservation?
    public typealias ValidateDiscovery = @Sendable (BonjourServiceObservation, DeviceRequestContext) async throws -> Void
    /// The selected backend opens an independent, bounded pre-effect session and verifies the
    /// expected peer. Neither candidate admission nor acknowledgement may register a mutation.
    public typealias Connect = @Sendable (Attempt) async throws -> Reply

    private let context: DeviceRequestContext
    private let configuration: any ConfigurationPort
    private let clock: any MonotonicClock
    private let select: Select
    private let readHint: ReadHint
    private let discover: Discover
    private let validateDiscovery: ValidateDiscovery
    private let connect: Connect
    private var started = false

    public init(context: DeviceRequestContext, configuration: any ConfigurationPort, clock: any MonotonicClock,
                select: @escaping Select, readHint: @escaping ReadHint, discover: @escaping Discover,
                validateDiscovery: @escaping ValidateDiscovery, connect: @escaping Connect) {
        self.context = context
        self.configuration = configuration
        self.clock = clock
        self.select = select
        self.readHint = readHint
        self.discover = discover
        self.validateDiscovery = validateDiscovery
        self.connect = connect
    }

    public func negotiate() async throws -> Readback {
        guard !started else { throw failure(.staleGeneration) }
        started = true
        let selection = try await current()
        guard let device = context.scope.deviceID, let base = selection.endpoint, let record = selection.pairingRecord,
              selection.protocolKind == .remotePairing, record.status == .authenticated,
              record.peer.protocolKind == .remotePairing, selection.route != .usb else { throw failure(.unavailable) }
        let deviceScope = try Scope(installationID: context.scope.installationID, deviceID: device)
        let deviceGenerations = ContextGenerations(device: context.generations.device, pairing: context.generations.pairing)
        do {
            try record.validate(expectedDevice: device, currentScope: deviceScope, currentGenerations: deviceGenerations)
        } catch {
            throw bound(error, ownerScope: deviceScope, fallback: .integrityFailure)
        }
        let settings = try await preferences(for: selection, deviceScope: deviceScope)
        try await verify(selection)
        let first = try await initialAttempt(selection, base: base, record: record, settings: settings)
        let initial = try await run(first, record: record)
        switch initial {
        case .success(let readback):
            return readback
        case .rejected(let eligibility, let primary):
            guard eligibility, settings.isAutomaticRemotePairingRetryEnabled, settings.remotePairingPortOverride == nil else {
                throw primary
            }
            let candidate = try await retryCandidate(after: first, record: record, primary: primary)
            let retry = try await run(candidate.attempt, record: record, retry: candidate)
            switch retry {
            case .success(let readback): return readback
            case .rejected(_, let failure): throw failure
            }
        }
    }

    private enum RunResult: Sendable {
        case success(Readback)
        case rejected(eligible: Bool, Failure)
    }

    private struct RetryCandidate: Sendable {
        let attempt: Attempt
        let observation: BonjourServiceObservation
        let discovery: DeviceRequestContext
        let primary: Failure
    }

    private func run(_ attempt: Attempt, record: PairingRecordRef, retry: RetryCandidate? = nil) async throws -> RunResult {
        try await verify(attempt.selection)
        if let retry {
            do {
                try await validateDiscovery(retry.observation, retry.discovery)
            } catch {
                try await verify(attempt.selection)
                let issue = bound(error, ownerScope: retry.discovery.scope, fallback: .unavailable)
                throw issue.code == .cancelled ? issue : retry.primary
            }
        }
        _ = try await preferences(for: attempt.selection, deviceScope: record.scope)
        try await verify(attempt.selection)
        if let retry, !isFresh(retry.observation) || retry.discovery.deadline.isExpired(at: clock.now()) {
            throw retry.primary
        }
        let before = clock.now()
        let reply: Reply
        do {
            reply = try await connect(attempt)
        } catch {
            throw try await connectionFailure(error, attempt: attempt)
        }
        guard reply.attempt == attempt else { throw failure(.staleGeneration) }
        switch reply.result {
        case .terminalFailure(let primary):
            throw try await connectionFailure(primary, attempt: attempt)
        case .failedBeforeEffect(let reason, let raw):
            let primary = bound(raw, fallback: .backendFailure)
            if primary.effectCertainty == .unknown || primary.effectCertainty == .partial { throw primary }
            if [.transferring, .submitted, .committing].contains(primary.phase) {
                throw bind(.init(domain: primary.domain, code: primary.code, phase: primary.phase,
                    retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
            }
            try await verify(attempt.selection)
            let eligible: Bool
            switch reason {
            case .noDevice, .identifierUnavailable: eligible = primary.code == .unavailable
            case .notReachable: eligible = primary.code == .transportFailure || primary.code == .unavailable
            }
            let preEffectPhase = [FailurePhase.validating, .acquiring, .observing].contains(primary.phase)
            return .rejected(eligible: eligible && preEffectPhase && primary.effectCertainty == .unavailable
                             && primary.retry == .safeRead, primary)
        case .authenticated(let identity, let observedAt):
            try await verify(attempt.selection)
            _ = try await preferences(for: attempt.selection, deviceScope: record.scope)
            try await verify(attempt.selection)
            guard identity.peer == record.peer, observedAt >= before, observedAt <= clock.now(),
                  identity.evidence.expectedDigest.map({ identity.evidence.actualDigest == $0 }) ?? true else {
                throw failure(.integrityFailure)
            }
            return .success(Readback(attempt: attempt, identity: identity, observedAt: observedAt))
        }
    }

    private func initialAttempt(_ selection: DeviceReadinessSelection, base: DeviceEndpoint, record: PairingRecordRef,
                                settings: M10DeviceConnectivityConfiguration) async throws -> Attempt {
        if let explicit = settings.remotePairingPortOverride {
            return try attempt(selection, base: base, port: explicit, source: .explicit)
        }
        let hint: RetainedHint?
        do {
            hint = try await readHint(record)
        } catch {
            try await verify(selection)
            throw bound(error, ownerScope: record.scope, fallback: .persistenceFailure)
        }
        try await verify(selection)
        if let hint, hint.revision.scope == record.scope, hint.revision.generations == record.generations,
           hint.revision.value > 0, hint.pairing == record.identity, sameHost(hint.endpoint, base) {
            return try attempt(selection, base: base, port: hint.endpoint.port, source: .retainedHint)
        }
        return try attempt(selection, base: base, port: Self.defaultPort, source: .standard)
    }

    private func retryCandidate(after first: Attempt, record: PairingRecordRef, primary: Failure) async throws -> RetryCandidate {
        try await verify(first.selection)
        let now = clock.now()
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: now)
        let remaining = context.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let budget = min(remaining, Self.discoveryTimeoutNanoseconds)
        let discovery = DeviceRequestContext(operation: context.operation, scope: record.scope,
            generations: record.generations, deadline: .init(instant: try now.advanced(byNanoseconds: budget)))
        let observed: BonjourServiceObservation?
        do {
            observed = try await discover(discovery)
        } catch {
            try await verify(first.selection)
            let issue = bound(error, ownerScope: discovery.scope, fallback: .unavailable)
            throw issue.code == .cancelled ? issue : primary
        }
        try await verify(first.selection)
        guard let observed, observed.type.value == Self.daemonServiceType, sameHost(observed.endpoint, first.endpoint),
              observed.endpoint.port != first.endpoint.port, isFresh(observed) else { throw primary }
        let settings = try await preferences(for: first.selection, deviceScope: record.scope)
        guard settings.remotePairingPortOverride == nil, settings.isAutomaticRemotePairingRetryEnabled, isFresh(observed) else {
            throw primary
        }
        let retry = try attempt(first.selection, base: first.endpoint, port: observed.endpoint.port, source: .discovery)
        return RetryCandidate(attempt: retry, observation: observed, discovery: discovery, primary: primary)
    }

    private func attempt(_ selection: DeviceReadinessSelection, base: DeviceEndpoint, port: UInt16, source: PortSource) throws -> Attempt {
        let endpoint = try DeviceEndpoint(host: base.host, port: port, interface: base.interface)
        return Attempt(selection: selection, endpoint: endpoint, source: source)
    }

    private func sameHost(_ lhs: DeviceEndpoint, _ rhs: DeviceEndpoint) -> Bool {
        guard lhs.interface == rhs.interface, let left = try? M10IPAddress(lhs.host),
              let right = try? M10IPAddress(rhs.host) else { return false }
        return left == right
    }

    private func isFresh(_ observation: BonjourServiceObservation) -> Bool {
        let now = clock.now()
        return observation.observedAt <= now && now < observation.expiresAt
    }

    private func current() async throws -> DeviceReadinessSelection {
        try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
        let value: DeviceReadinessSelection
        do {
            value = try await select(context)
        } catch {
            try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
            throw bound(error, fallback: .unavailable)
        }
        try context.validate(currentScope: value.context.scope, currentGenerations: value.context.generations, at: clock.now())
        guard value.context == context, value.generation.rawValue > 0 else { throw failure(.staleGeneration) }
        return value
    }

    private func verify(_ expected: DeviceReadinessSelection) async throws {
        guard try await current() == expected else { throw failure(.staleGeneration) }
    }

    private func preferences(for selection: DeviceReadinessSelection, deviceScope: Scope) async throws
        -> M10DeviceConnectivityConfiguration {
        let scope = try SettingScope(identity: deviceScope)
        guard selection.configuration.scope == deviceScope, scope.kind == .device else { throw failure(.staleGeneration) }
        do {
            let snapshot = try await configuration.snapshot(scope)
            try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
            guard snapshot.id == selection.configuration else { throw failure(.staleGeneration) }
            let settings = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: scope,
                                                                   expectedRevision: selection.configuration.revision)
            let route: DeviceRouteKind = settings.prefersLocalVPNPath ? .localNetwork : .remote
            guard selection.backend.identifier == settings.gatewayBackendPreference.rawValue,
                  selection.route == route else { throw failure(.staleGeneration) }
            guard let endpoint = selection.endpoint, let host = try? M10IPAddress(endpoint.host),
                  settings.acceptsIPv6ConnectionConfiguration || !host.isIPv6 else { throw failure(.invalidInput) }
            return settings
        } catch {
            try context.validate(currentScope: context.scope, currentGenerations: context.generations, at: clock.now())
            throw bound(error, ownerScope: deviceScope, fallback: .persistenceFailure)
        }
    }

    private func connectionFailure(_ error: any Error, attempt: Attempt) async throws -> Failure {
        let primary = bound(error, fallback: .backendFailure)
        // Uncertain work keeps its original owner classification even after the route moves.
        if primary.effectCertainty != .unknown && primary.effectCertainty != .partial {
            try await verify(attempt.selection)
        }
        return primary
    }

    private func failure(_ code: FailureCode) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return bind(.init(domain: terminal ? .cancellation : .device, code: code, phase: .acquiring,
                          retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                          recoveryAction: .none))
    }

    private func bound(_ error: any Error, ownerScope: Scope? = nil, fallback: FailureCode) -> Failure {
        guard let primary = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback) }
        guard primary.scope.map({ $0 == context.scope || $0 == ownerScope }) ?? true,
              primary.operationID.map({ $0 == context.operation.operationID }) ?? true,
              primary.attemptID.map({ $0 == context.operation.attemptID }) ?? true else { return failure(.staleGeneration) }
        return bind(primary.classification)
    }

    private func bind(_ classification: FailureClassification) -> Failure {
        Failure(classification: classification, operationID: context.operation.operationID,
                attemptID: context.operation.attemptID, scope: context.scope)
    }
}
