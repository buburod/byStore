import Foundation
import ByStoreDomain

enum DeviceSetupIssue: String, Error, Equatable, Sendable {
    case unavailable, invalidRoute, invalidPairingFile, wrongPeer, wrongPIN, stale, expired
    case cancelled, declined, notQualified, connection, storage, cleanup, partial, unknown

    init(_ error: any Error, invalid: Self = .unavailable) {
        if let issue = error as? Self { self = issue; return }
        if error is CancellationError { self = .cancelled; return }
        guard let failure = error as? Failure else { self = .unavailable; return }
        switch failure.code {
        case .invalidInput, .invariantViolation: self = invalid
        case .integrityFailure: self = invalid == .invalidPairingFile ? .invalidPairingFile : .wrongPeer
        case .staleGeneration: self = .stale
        case .deadlineExceeded: self = .expired
        case .cancelled: self = .cancelled
        case .userRejected: self = .declined
        case .persistenceFailure: self = .storage
        case .transportFailure, .backendFailure: self = .connection
        case .partialEffect: self = .partial
        case .unknownOutcome: self = .unknown
        default: self = .unavailable
        }
    }

    var guidance: String {
        switch self {
        case .unavailable: "The device owner could not complete this check. Refresh device setup to try again."
        case .invalidRoute: "Check the address, protocol and port. Use a valid IP address for the selected route."
        case .invalidPairingFile: "Choose an intact pairing file for this device and protocol. The saved pairing record is unchanged."
        case .wrongPeer: "Confirm the selected device and choose its own pairing file or advertisement."
        case .wrongPIN: "Start a new pairing attempt and use the PIN shown for that device."
        case .stale: "The device, settings or connection changed. Refresh before continuing."
        case .expired: "The check expired. Refresh diagnostics or start a fresh pairing attempt."
        case .cancelled: "The request was cancelled."
        case .declined: "Pairing was declined. Confirm on the selected device before starting again."
        case .notQualified: "This backend, protocol and route lack the required qualification. Review the capability status or select an approved route."
        case .connection: "Check the selected endpoint and route. Refresh after the device service becomes reachable."
        case .storage: "The owner could not save the requested change. Read the current device state before trying again."
        case .cleanup: "The owner is retaining a staged input for cleanup. Review device setup before starting again."
        case .partial: "The owner reported a partial result. Verify the earlier operation before attempting another change."
        case .unknown: "The outcome is unconfirmed. Verify the earlier operation before retrying."
        }
    }

    var needsReconciliation: Bool { self == .partial || self == .unknown }
}

/// Settings supplied to the owner for review. Explicit backend and protocol selection cannot
/// implicitly substitute a fallback, and a route preference confers no service authority.
struct DeviceSetupPath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let kind: DeviceRouteKind
    let backend: M10GatewayBackendPreference
    let protocolKind: PairingProtocol
    let addressOverride: M10IPAddress?
    let remotePairingPort: UInt16?

    init(kind: DeviceRouteKind, backend: M10GatewayBackendPreference, protocolKind: PairingProtocol,
         address: String = "", remotePairingPort: String = "", allowsIPv6: Bool) throws {
        guard address.utf8.count <= 64, remotePairingPort.utf8.count <= 16,
              !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !remotePairingPort.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw DeviceSetupIssue.invalidRoute
        }
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = remotePairingPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let ip = address.isEmpty ? nil : try? M10IPAddress(address, allowCIDR: kind == .localNetwork)
        let number = port.isEmpty ? nil : UInt16(port)
        guard address.isEmpty || ip != nil, allowsIPv6 || ip?.isIPv6 != true,
              kind != .usb || (ip == nil && port.isEmpty),
              port.isEmpty || (protocolKind == .remotePairing && number != nil && number != 0
                               && port.utf8.allSatisfy({ (48...57).contains($0) })) else {
            throw DeviceSetupIssue.invalidRoute
        }
        self.kind = kind
        self.backend = backend
        self.protocolKind = protocolKind
        addressOverride = ip
        self.remotePairingPort = number
    }

    var description: String { "DeviceSetupPath(<redacted>)" }
    var debugDescription: String { description }
}

/// The current configuration and path come independently from the composed owners. Any change
/// of target, generation, configuration revision, backend, protocol or endpoint retires old data.
struct DeviceSetupTarget: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let device: DeviceID
    let scope: Scope
    let configuration: ConfigSnapshotID
    let generations: ContextGenerations
    let path: DeviceSetupPath
    let acceptsIPv6: Bool
    let peer: PairingPeerBinding?
    let primaryCapability: DeviceCapability
    let capabilities: [DeviceCapability: CapabilityKey]
    let requiredFacts: Set<ReadinessFactName>

    init(scope: Scope, configuration: ConfigSnapshotID, generations: ContextGenerations,
         path: DeviceSetupPath, acceptsIPv6: Bool, peer: PairingPeerBinding? = nil, primaryCapability: DeviceCapability,
         capabilities: [DeviceCapability: CapabilityKey], requiredFacts: Set<ReadinessFactName>) throws {
        guard let device = scope.deviceID, generations.device != nil, generations.pairing != nil,
              scope.appID == nil, scope.sourceID == nil,
              configuration.scope.installationID == scope.installationID,
              configuration.scope.deviceID == device, configuration.schemaVersion == SettingSchema.v1Version,
              try SettingScope(identity: configuration.scope).kind == .device,
              acceptsIPv6 || path.addressOverride?.isIPv6 != true,
              peer.map({ $0.deviceID == device && $0.protocolKind == path.protocolKind }) ?? true,
              !requiredFacts.isEmpty, capabilities[primaryCapability] != nil,
              capabilities.values.allSatisfy({
                  $0.route == path.kind && $0.protocolKind == path.protocolKind
                      && $0.backend.identifier == path.backend.rawValue
              }) else { throw DeviceSetupIssue.stale }
        self.device = device
        self.scope = scope
        self.configuration = configuration
        self.generations = generations
        self.path = path
        self.acceptsIPv6 = acceptsIPv6
        self.peer = peer
        self.primaryCapability = primaryCapability
        self.capabilities = capabilities
        self.requiredFacts = requiredFacts
    }

    var description: String { "DeviceSetupTarget(<redacted>)" }
    var debugDescription: String { description }
}

struct DeviceSetupRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let target: DeviceSetupTarget
    let context: DeviceRequestContext
    let scene: IdentityDecisionScene

    init(target: DeviceSetupTarget, scene: IdentityDecisionScene, deadline: MonotonicDeadline,
         operation: OperationIdentity) {
        self.target = target
        self.scene = scene
        context = DeviceRequestContext(operation: operation, scope: target.scope,
                                       generations: target.generations, deadline: deadline)
    }

    var description: String { "DeviceSetupRequest(<redacted>)" }
    var debugDescription: String { description }
}

enum DeviceSetupVPN: Sendable, Hashable {
    case unobserved, missingApplication, competingTunnel, canOpenSetup, remotePath
    // Owner observations of the selected companion and network, never inferred from UDP traffic.
    case wireGuardWiFi, wireGuardWithoutWiFi

    var title: String {
        switch self {
        case .unobserved: "Check which local VPN is available"
        case .missingApplication: "Set up WireGuard on Wi-Fi for the local route"
        case .competingTunnel: "Disconnect the other VPN before checking the local route"
        case .canOpenSetup: "LocalDevVPN setup is available"
        case .wireGuardWiFi: "WireGuard selected on Wi-Fi"
        case .wireGuardWithoutWiFi: "Connect to Wi-Fi and check WireGuard again"
        case .remotePath: "The selected remote route does not use a local VPN"
        }
    }
}

enum DeviceSetupProxy: Sendable, Hashable {
    case disabled, unavailable, qualificationPending, datagramsObserved

    var title: String {
        switch self {
        case .disabled: "WireGuard compatibility proxy is disabled"
        case .unavailable: "Proxy status is unavailable"
        case .qualificationPending: "Proxy qualification is pending"
        case .datagramsObserved: "UDP datagrams observed. Check the device service separately."
        }
    }
}

enum DeviceSetupFactDisplay: Equatable {
    case unknown, stale, observed, notApplicable(ReadinessNotApplicableReason), unavailable(FailureCode)
}

/// A local presentation envelope over M10 answers. DeviceConnectivityPort has separate
/// readiness and capability calls, so composition must preserve their request identity here.
struct DeviceSetupDiagnostics: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: DeviceSetupRequest
    let readiness: ReadinessSnapshot
    let capabilities: [CapabilitySnapshot]
    let vpn: DeviceSetupVPN
    let proxy: DeviceSetupProxy
    let record: PairingRecordRef?
    /// Owner-issued listener choices carry the currently usable interface for passive pairing.
    let listeners: [DeviceCandidate]

    func validate(for expected: DeviceSetupRequest, current: DeviceSetupTarget, at now: MonotonicInstant) throws {
        guard request == expected, current == expected.target else { throw DeviceSetupIssue.stale }
        let target = expected.target
        let query = try ReadinessRequest(expectedDevice: target.device, context: expected.context,
                                         requiredFacts: target.requiredFacts)
        try readiness.validate(for: query, currentScope: current.scope, currentGenerations: current.generations, at: now)
        guard capabilities.count <= target.capabilities.count,
              Set(capabilities.map(\.capability)).count == capabilities.count,
              listeners.count <= DiscoveryRequest.maximumResults, Set(listeners.map(\.id)).count == listeners.count,
              listeners.allSatisfy({ $0.route == target.path.kind && $0.endpoint.interface != nil
                  && $0.protocols.contains(target.path.protocolKind) }) else { throw DeviceSetupIssue.stale }
        for item in capabilities {
            guard let key = target.capabilities[item.capability],
                  item.observedAt <= now, now < item.expiresAt else { throw DeviceSetupIssue.stale }
            let capability = try CapabilityRequest(target: target.device, capability: item.capability,
                                                   key: key, context: expected.context)
            try item.validate(for: capability, currentScope: current.scope, currentGenerations: current.generations, at: now)
        }
        if let record {
            try record.validate(expectedDevice: target.device, currentScope: current.scope, currentGenerations: current.generations)
            guard record.peer.protocolKind == target.path.protocolKind,
                  target.peer.map({ record.peer == $0 }) ?? (record.status != .authenticated) else {
                throw DeviceSetupIssue.wrongPeer
            }
        }
        for fact in [readiness.vpnConfigured, readiness.vpnConnected] {
            if case .notApplicable(.remoteRoute) = fact.state, target.path.kind != .remote {
                throw DeviceSetupIssue.invalidRoute
            }
        }
    }

    func fact(_ name: ReadinessFactName, at now: MonotonicInstant) -> DeviceSetupFactDisplay {
        guard readiness.observedAt <= now, now < readiness.expiresAt else { return .stale }
        let fact: ReadinessFact
        switch name {
        case .vpnConfigured: fact = readiness.vpnConfigured
        case .vpnConnected: fact = readiness.vpnConnected
        case .deviceRoute: fact = readiness.deviceRoute
        case .pairingRecord: fact = readiness.pairingRecord
        case .authenticatedProtocol: fact = readiness.authenticatedProtocol
        case .requiredService: fact = readiness.requiredService
        case .operationPrerequisites: fact = readiness.operationPrerequisites
        }
        switch fact.state {
        case .unknown: return .unknown
        case .unavailable(let code): return .unavailable(code)
        case .notApplicable(let reason): return .notApplicable(reason)
        case .observed(let proof):
            guard let start = fact.observedAt, let end = fact.expiresAt, start <= now, now < end else { return .stale }
            return proof.level == .claim ? .unknown : .observed
        }
    }

    func capability(_ name: DeviceCapability, at now: MonotonicInstant) -> CapabilityStatus? {
        guard now < readiness.expiresAt else { return nil }
        return capabilities.first { $0.capability == name && $0.observedAt <= now && now < $0.expiresAt }?.status
    }

    func operationChecksSatisfied(at now: MonotonicInstant) -> Bool {
        guard record?.status == .authenticated,
              case .qualified = capability(request.target.primaryCapability, at: now) else { return false }
        var required = request.target.requiredFacts.union([.deviceRoute, .pairingRecord, .authenticatedProtocol,
                                                          .requiredService, .operationPrerequisites])
        if request.target.path.kind == .localNetwork {
            switch vpn {
            case .canOpenSetup: break
            case .wireGuardWiFi:
                guard proxy == .datagramsObserved else { return false }
            case .unobserved, .missingApplication, .competingTunnel, .remotePath, .wireGuardWithoutWiFi:
                return false
            }
            required.formUnion([.vpnConfigured, .vpnConnected])
        }
        return required.allSatisfy { name in
            switch fact(name, at: now) {
            case .observed: return true
            case .notApplicable(.remoteRoute):
                return request.target.path.kind == .remote && (name == .vpnConfigured || name == .vpnConnected)
            default: return false
            }
        }
    }

    var description: String { "DeviceSetupDiagnostics(<redacted>)" }
    var debugDescription: String { description }
}

enum DeviceSetupChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case file(PairingRecordContentDigest, formatVersion: UInt16)
    case wireless(PairingRole, DeviceCandidate)
    case route(DeviceSetupPath)

    var description: String { "DeviceSetupChange(<redacted>)" }
    var debugDescription: String { description }
}

struct DeviceSetupPending: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let request: DeviceSetupRequest
    let change: DeviceSetupChange
    var description: String { "DeviceSetupPending(<redacted>)" }
    var debugDescription: String { description }
}

enum DeviceSetupOutcome: Sendable {
    case pairingSaved(PairingRecordRef)
    case routeSaved(ConfigSnapshotID, DeviceSetupPath)
    case rejected(DeviceSetupIssue)
    case unresolved(DeviceSetupIssue)
}

struct DeviceSetupReceipt: Sendable {
    let pending: DeviceSetupPending
    let outcome: DeviceSetupOutcome
}

struct DeviceSetupOwnerState {
    let target: DeviceSetupTarget
    var interrupted: DeviceSetupPending? = nil
}

/// M01 receives the current observation and invokes the composed owner. M17 copies and validates
/// protected input under an exact attempt and discards unclaimed slots. M10 performs device/peer
/// authentication and revalidates qualification at admission. Route settings use the M02 writer.
/// Once an owner accepts a request it owns the associated staging and recovery evidence.
struct DeviceSetupAccess {
    let clock: any MonotonicClock
    let deadline: @MainActor () throws -> MonotonicDeadline
    let current: @MainActor () -> DeviceSetupOwnerState?
    let diagnostics: @MainActor (DeviceSetupRequest) async throws -> DeviceSetupDiagnostics
    let discover: @MainActor (DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error>
    let stageFile: @MainActor (URL, DeviceSetupRequest) async throws -> PairingInput
    let sealPIN: @MainActor (String, PairingPINChallenge) throws -> SecretInput
    let livePeer: @MainActor (DeviceRequestContext) -> PairingPeerBinding?
    let discardInput: @MainActor (SecretInput, DeviceRequestContext) async throws -> Void
    let importRecord: @MainActor (PairingInput, DeviceSetupPending) async throws -> DeviceSetupReceipt
    let pair: @MainActor (PairingRequest, any DecisionPort, any PairingPINPort, DeviceSetupPending) async throws -> DeviceSetupReceipt
    let applyRoute: @MainActor (DeviceSetupPath, DeviceSetupPending) async throws -> DeviceSetupReceipt
    let reconcile: @MainActor (DeviceSetupPending, DeviceSetupRequest) async throws -> DeviceSetupReceipt
    let openVPNSetup: @MainActor () -> Bool
}

extension DeviceRequestContext {
    /// Cleanup checks ownership even when the input's deadline has elapsed.
    func owns(_ input: SecretInput, for purpose: ProtectedValuePurpose) -> Bool {
        input.issuer == .appPresentation && input.intendedConsumer == .pairing && input.purpose == purpose
            && input.operation == operation && input.scope == scope && input.generations == generations
    }
}
