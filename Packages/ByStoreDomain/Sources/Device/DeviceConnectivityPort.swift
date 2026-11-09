import Foundation

private enum DeviceContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .device,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        context: DeviceRequestContext? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: context?.operation.operationID,
            attemptID: context?.operation.attemptID,
            scope: context?.scope
        )
    }

    static func invalid(_ context: DeviceRequestContext? = nil) -> Failure {
        make(.invalidInput, context: context)
    }

    static func stale(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func expired(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func cancelled(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context
        )
    }

    static func unavailable(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .unavailable,
            domain: .userInteraction,
            phase: .awaitingDecision,
            retry: .userAction,
            recovery: .chooseSupportedCapability,
            context: context
        )
    }

    static func rejected(_ context: DeviceRequestContext? = nil) -> Failure {
        make(
            .userRejected,
            domain: .authorization,
            phase: .awaitingDecision,
            certainty: .cancelled,
            retry: .userAction,
            recovery: .none,
            context: context
        )
    }
}

private func deviceTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func deviceIdentifierIsValid(_ value: String, maximumUTF8Count: Int = 255) -> Bool {
    deviceTextIsValid(value, maximumUTF8Count: maximumUTF8Count)
        && value.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
}

private func deviceHostIsValid(_ value: String) -> Bool {
    guard deviceIdentifierIsValid(value, maximumUTF8Count: 253) else { return false }
    if value.contains(":") {
        let address = value.hasPrefix("[") && value.hasSuffix("]")
            ? value.dropFirst().dropLast()[...]
            : value[...]
        return !address.isEmpty && !address.contains("%")
            && address.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }
    let labels = value.split(separator: ".", omittingEmptySubsequences: false)
    let effectiveLabels = labels.last == "" ? labels.dropLast() : labels[...]
    guard !effectiveLabels.isEmpty else { return false }
    return effectiveLabels.allSatisfy { label in
        guard !label.isEmpty, label.utf8.count <= 63,
              let first = label.utf8.first, let last = label.utf8.last,
              first != 45, last != 45 else { return false }
        return label.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }
}

/// Frozen identity for one M10 request. It carries references and authority scope, never a native handle.
public struct DeviceRequestContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline
    ) {
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant,
        expectedDevice: DeviceID? = nil
    ) throws {
        if Task.isCancelled { throw DeviceContractFailure.cancelled(self) }
        guard !deadline.isExpired(at: now) else { throw DeviceContractFailure.expired(self) }
        guard scope == currentScope, generations == currentGenerations,
              expectedDevice.map({ scope.deviceID == $0 }) ?? true else {
            throw DeviceContractFailure.stale(self)
        }
    }

    public var description: String { "DeviceRequestContext(<redacted>)" }
    public var debugDescription: String { description }
}

public enum PairingProtocol: String, CaseIterable, Hashable, Sendable {
    case lockdown
    case remotePairing
}

public enum PairingRole: String, CaseIterable, Hashable, Sendable {
    case active
    case passive
}

public enum DeviceRouteKind: String, CaseIterable, Hashable, Sendable {
    case usb
    case localNetwork
    case remote
}

/// A bounded, untrusted connection address. Descriptions never disclose the host.
public struct DeviceEndpoint: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let host: String
    public let port: UInt16
    public let interface: String?

    public init(host: String, port: UInt16, interface: String? = nil) throws {
        guard deviceHostIsValid(host), port > 0,
              interface.map({ deviceIdentifierIsValid($0, maximumUTF8Count: 64) }) ?? true else {
            throw DeviceContractFailure.invalid()
        }
        self.host = host
        self.port = port
        self.interface = interface
    }

    public var description: String { "DeviceEndpoint(<redacted>)" }
    public var debugDescription: String { description }
}

/// A discovered advertisement is only a candidate. It does not establish peer identity or trust.
public struct DeviceCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumDisplayNameUTF8Count = 128

    public let id: UUID
    public let displayName: String?
    public let endpoint: DeviceEndpoint
    public let route: DeviceRouteKind
    public let protocols: Set<PairingProtocol>

    public init(
        id: UUID,
        displayName: String?,
        endpoint: DeviceEndpoint,
        route: DeviceRouteKind,
        protocols: Set<PairingProtocol>
    ) throws {
        guard !protocols.isEmpty,
              displayName.map({ deviceTextIsValid($0, maximumUTF8Count: Self.maximumDisplayNameUTF8Count) }) ?? true else {
            throw DeviceContractFailure.invalid()
        }
        self.id = id
        self.displayName = displayName
        self.endpoint = endpoint
        self.route = route
        self.protocols = protocols
    }

    public var description: String { "DeviceCandidate(<untrusted, redacted>)" }
    public var debugDescription: String { description }
}

public struct DiscoveryRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumResults = 100

    public let context: DeviceRequestContext
    public let protocols: Set<PairingProtocol>
    public let routeKinds: Set<DeviceRouteKind>
    public let maximumCandidates: Int

    public init(
        context: DeviceRequestContext,
        protocols: Set<PairingProtocol>,
        routeKinds: Set<DeviceRouteKind>,
        maximumCandidates: Int = 20
    ) throws {
        guard !protocols.isEmpty, !routeKinds.isEmpty,
              (1...Self.maximumResults).contains(maximumCandidates) else {
            throw DeviceContractFailure.invalid(context)
        }
        self.context = context
        self.protocols = protocols
        self.routeKinds = routeKinds
        self.maximumCandidates = maximumCandidates
    }

    public var description: String { "DiscoveryRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded live device identifier. It is sensitive metadata and is redacted in descriptions.
public struct DevicePeerIdentifier: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) throws {
        guard deviceIdentifierIsValid(rawValue, maximumUTF8Count: 64) else {
            throw DeviceContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "DevicePeerIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

/// Cryptographic peer binding asserted by the pairing adapter after protocol verification.
/// Construction is not proof by itself; consumers must trust only the verifying adapter.
public struct PairingPeerBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let deviceID: DeviceID
    public let protocolKind: PairingProtocol
    public let liveIdentifier: DevicePeerIdentifier
    public let publicKeyFingerprint: PublicKeyFingerprint

    public init(
        deviceID: DeviceID,
        protocolKind: PairingProtocol,
        liveIdentifier: DevicePeerIdentifier,
        publicKeyFingerprint: PublicKeyFingerprint
    ) {
        self.deviceID = deviceID
        self.protocolKind = protocolKind
        self.liveIdentifier = liveIdentifier
        self.publicKeyFingerprint = publicKeyFingerprint
    }

    public var description: String { "PairingPeerBinding(<redacted>)" }
    public var debugDescription: String { description }
}

/// Consent challenge and selected candidate are bound to one operation attempt and device generation.
public struct PairingRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let candidate: DeviceCandidate
    public let expectedDevice: DeviceID
    public let protocolKind: PairingProtocol
    public let role: PairingRole
    public let context: DeviceRequestContext
    public let decision: DecisionRequest
    public let interaction: InteractionPolicy

    public init(
        candidate: DeviceCandidate,
        expectedDevice: DeviceID,
        protocolKind: PairingProtocol,
        role: PairingRole,
        context: DeviceRequestContext,
        decision: DecisionRequest,
        interaction: InteractionPolicy
    ) throws {
        guard candidate.protocols.contains(protocolKind),
              context.scope.deviceID == expectedDevice,
              context.generations.device != nil,
              context.generations.pairing != nil,
              interaction == .foreground,
              decision.operationID == context.operation.operationID,
              decision.attemptID == context.operation.attemptID,
              decision.generations == context.generations,
              decision.deadline.instant <= context.deadline.instant,
              decision.choices.contains(.approve) else {
            throw DeviceContractFailure.invalid(context)
        }
        self.candidate = candidate
        self.expectedDevice = expectedDevice
        self.protocolKind = protocolKind
        self.role = role
        self.context = context
        self.decision = decision
        self.interaction = interaction
    }

    /// Pure post-await validation. The owner still atomically records the decision ID as consumed.
    public func validateConsent(
        _ answer: DecisionAnswer,
        in liveContext: DecisionValidationContext,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: expectedDevice
        )
        guard interaction == .foreground else { throw DeviceContractFailure.unavailable(context) }
        let choice = try decision.validate(answer, in: liveContext, at: now)
        guard choice == .approve else { throw DeviceContractFailure.rejected(context) }
    }

    public var description: String { "PairingRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Transient request for a pairing PIN after the peer is known. It contains no PIN or UI state.
public struct PairingPINChallenge: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let peer: PairingPeerBinding
    public let context: DeviceRequestContext

    public init(peer: PairingPeerBinding, context: DeviceRequestContext) throws {
        guard context.scope.deviceID == peer.deviceID,
              context.generations.device != nil,
              context.generations.pairing != nil else {
            throw DeviceContractFailure.invalid(context)
        }
        self.peer = peer
        self.context = context
    }

    /// Checks the returned protected input against the exact peer and operation before its one-use claim.
    public func validate(
        _ input: SecretInput,
        currentPeer: PairingPeerBinding,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: peer.deviceID
        )
        guard currentPeer == peer else { throw DeviceContractFailure.stale(context) }
        try input.validate(
            issuer: .appPresentation,
            consumer: .pairing,
            purpose: .pairingChallenge,
            operation: context.operation,
            scope: context.scope,
            generations: context.generations,
            at: now
        )
        guard input.deadline.instant == context.deadline.instant else {
            throw DeviceContractFailure.expired(context)
        }
    }

    public var description: String { "PairingPINChallenge(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol PairingPINPort: Sendable {
    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput
}

public enum PairingRecordStatus: String, CaseIterable, Hashable, Sendable {
    case unverified
    case authenticated
    case inactive
    case invalid
}

/// Opaque owner reference to a pairing credential. It contains only protected metadata, never record bytes.
public struct PairingRecordRef: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: PairingRecordIdentity
    public let peer: PairingPeerBinding
    public let revision: UInt64
    public let formatVersion: UInt16
    public let credential: SecretRef
    public let scope: Scope
    public let generations: ContextGenerations
    public let status: PairingRecordStatus

    public init(
        identity: PairingRecordIdentity,
        peer: PairingPeerBinding,
        revision: UInt64,
        formatVersion: UInt16,
        credential: SecretRef,
        scope: Scope,
        generations: ContextGenerations,
        status: PairingRecordStatus
    ) throws {
        guard revision > 0, formatVersion > 0,
              scope.deviceID == peer.deviceID,
              credential.owner == .pairing,
              credential.purpose == .pairingCredential,
              credential.protectionClass == .pairingCredential,
              credential.scope == scope,
              credential.generations == generations else {
            throw DeviceContractFailure.invalid()
        }
        self.identity = identity
        self.peer = peer
        self.revision = revision
        self.formatVersion = formatVersion
        self.credential = credential
        self.scope = scope
        self.generations = generations
        self.status = status
    }

    public func validate(
        expectedDevice: DeviceID,
        currentScope: Scope,
        currentGenerations: ContextGenerations
    ) throws {
        guard peer.deviceID == expectedDevice,
              scope == currentScope,
              generations == currentGenerations else {
            throw DeviceContractFailure.stale()
        }
        try credential.validate(
            owner: .pairing,
            purpose: .pairingCredential,
            scope: currentScope,
            generations: currentGenerations,
            protectionClass: .pairingCredential
        )
    }

    public var description: String { "PairingRecordRef(<redacted>)" }
    public var debugDescription: String { description }
}

/// Copied pairing material is held by a protected-input adapter and remains untrusted until parsed and authenticated.
public struct PairingInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let input: SecretInput
    public let expectedPeer: DeviceID
    public let protocolKind: PairingProtocol
    public let formatVersion: UInt16
    public let claimedDigest: PairingRecordContentDigest
    public let context: DeviceRequestContext

    public init(
        input: SecretInput,
        expectedPeer: DeviceID,
        protocolKind: PairingProtocol,
        formatVersion: UInt16,
        claimedDigest: PairingRecordContentDigest,
        context: DeviceRequestContext
    ) throws {
        guard formatVersion > 0, context.scope.deviceID == expectedPeer else {
            throw DeviceContractFailure.invalid(context)
        }
        self.input = input
        self.expectedPeer = expectedPeer
        self.protocolKind = protocolKind
        self.formatVersion = formatVersion
        self.claimedDigest = claimedDigest
        self.context = context
    }

    public func validate(
        expectedDevice: DeviceID,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: expectedDevice
        )
        guard expectedPeer == expectedDevice else { throw DeviceContractFailure.stale(context) }
        try input.validate(
            issuer: .appPresentation,
            consumer: .pairing,
            purpose: .pairingCredential,
            operation: context.operation,
            scope: context.scope,
            generations: context.generations,
            at: now
        )
        guard input.deadline.instant == context.deadline.instant else {
            throw DeviceContractFailure.expired(context)
        }
    }

    public var description: String { "PairingInput(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ReadinessFactName: String, CaseIterable, Hashable, Sendable {
    case vpnConfigured
    case vpnConnected
    case deviceRoute
    case pairingRecord
    case authenticatedProtocol
    case requiredService
    case operationPrerequisites
}

public enum ReadinessNotApplicableReason: String, CaseIterable, Hashable, Sendable {
    case remoteRoute
    case externalConfiguration
    case featureNotRequired
}

public enum ReadinessFactSource: String, CaseIterable, Hashable, Sendable {
    case systemObservation
    case externalApplicationObservation
    case routeProbe
    case pairingOwner
    case authenticatedSession
    case serviceProbe
    case operationPlanner
}

public enum ReadinessFactState: Hashable, Sendable {
    case unknown
    case notApplicable(ReadinessNotApplicableReason)
    case unavailable(FailureCode)
    case observed(RedactedEvidence)
}

public struct ReadinessFact: Hashable, Sendable {
    public let state: ReadinessFactState
    public let source: ReadinessFactSource
    public let generations: ContextGenerations
    public let observedAt: MonotonicInstant?
    public let expiresAt: MonotonicInstant?

    public init(
        state: ReadinessFactState,
        source: ReadinessFactSource,
        generations: ContextGenerations,
        observedAt: MonotonicInstant? = nil,
        expiresAt: MonotonicInstant? = nil
    ) throws {
        switch state {
        case .observed:
            guard let observedAt, let expiresAt, observedAt < expiresAt else {
                throw DeviceContractFailure.invalid()
            }
        case .unknown, .notApplicable, .unavailable:
            guard observedAt == nil, expiresAt == nil else { throw DeviceContractFailure.invalid() }
        }
        self.state = state
        self.source = source
        self.generations = generations
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public static func unknown(source: ReadinessFactSource, generations: ContextGenerations) throws -> Self {
        try Self(state: .unknown, source: source, generations: generations)
    }
}

public struct ReadinessRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let expectedDevice: DeviceID
    public let context: DeviceRequestContext
    public let requiredFacts: Set<ReadinessFactName>

    public init(expectedDevice: DeviceID, context: DeviceRequestContext, requiredFacts: Set<ReadinessFactName>) throws {
        guard context.scope.deviceID == expectedDevice,
              context.generations.device != nil,
              !requiredFacts.isEmpty else {
            throw DeviceContractFailure.invalid(context)
        }
        self.expectedDevice = expectedDevice
        self.context = context
        self.requiredFacts = requiredFacts
    }

    public var description: String { "ReadinessRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Fresh, generation-bound facts. VPN facts may be notApplicable for a remote route.
public struct ReadinessSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumCacheAgeNanoseconds: UInt64 = 5_000_000_000

    public let expectedDevice: DeviceID
    public let generations: ContextGenerations
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant
    public let vpnConfigured: ReadinessFact
    public let vpnConnected: ReadinessFact
    public let deviceRoute: ReadinessFact
    public let pairingRecord: ReadinessFact
    public let authenticatedProtocol: ReadinessFact
    public let requiredService: ReadinessFact
    public let operationPrerequisites: ReadinessFact

    public init(
        expectedDevice: DeviceID,
        generations: ContextGenerations,
        observedAt: MonotonicInstant,
        expiresAt: MonotonicInstant,
        vpnConfigured: ReadinessFact,
        vpnConnected: ReadinessFact,
        deviceRoute: ReadinessFact,
        pairingRecord: ReadinessFact,
        authenticatedProtocol: ReadinessFact,
        requiredService: ReadinessFact,
        operationPrerequisites: ReadinessFact
    ) throws {
        let facts = [vpnConfigured, vpnConnected, deviceRoute, pairingRecord, authenticatedProtocol,
                     requiredService, operationPrerequisites]
        let (maximumExpiry, overflow) = observedAt.uptimeNanoseconds.addingReportingOverflow(Self.maximumCacheAgeNanoseconds)
        guard !overflow, observedAt < expiresAt, expiresAt.uptimeNanoseconds <= maximumExpiry,
              generations.device != nil,
              facts.allSatisfy({ fact in
                  fact.generations == generations
                      && (fact.expiresAt.map { $0 <= expiresAt } ?? true)
                      && (fact.observedAt.map { $0 <= observedAt } ?? true)
                      && (fact.expiresAt.map { $0 > observedAt } ?? true)
              }),
              Self.observedFactsHaveValidEvidence([
                  .vpnConfigured: vpnConfigured,
                  .vpnConnected: vpnConnected,
                  .deviceRoute: deviceRoute,
                  .pairingRecord: pairingRecord,
                  .authenticatedProtocol: authenticatedProtocol,
                  .requiredService: requiredService,
                  .operationPrerequisites: operationPrerequisites
              ]) else {
            throw DeviceContractFailure.invalid()
        }
        self.expectedDevice = expectedDevice
        self.generations = generations
        self.observedAt = observedAt
        self.expiresAt = expiresAt
        self.vpnConfigured = vpnConfigured
        self.vpnConnected = vpnConnected
        self.deviceRoute = deviceRoute
        self.pairingRecord = pairingRecord
        self.authenticatedProtocol = authenticatedProtocol
        self.requiredService = requiredService
        self.operationPrerequisites = operationPrerequisites
    }

    public func validate(
        for request: ReadinessRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try request.context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: request.expectedDevice
        )
        guard expectedDevice == request.expectedDevice, generations == request.context.generations else {
            throw DeviceContractFailure.stale(request.context)
        }
        guard observedAt <= now, now < expiresAt, expiresAt <= request.context.deadline.instant else {
            throw DeviceContractFailure.expired(request.context)
        }
    }

    private static func observedFactsHaveValidEvidence(
        _ facts: [ReadinessFactName: ReadinessFact]
    ) -> Bool {
        for (name, fact) in facts {
            guard case .observed(let evidence) = fact.state else { continue }
            let valid: Bool
            switch name {
            case .vpnConfigured:
                valid = [.systemObservation, .externalApplicationObservation].contains(fact.source)
            case .vpnConnected:
                valid = [.systemObservation, .externalApplicationObservation].contains(fact.source)
                    && evidence.level != .claim
            case .deviceRoute:
                valid = fact.source == .routeProbe && evidence.level != .claim
            case .pairingRecord:
                valid = fact.source == .pairingOwner && evidence.level != .claim
            case .authenticatedProtocol:
                valid = fact.source == .authenticatedSession
                    && evidence.level == .cryptographicallyVerified
            case .requiredService:
                valid = fact.source == .serviceProbe && evidence.level != .claim
            case .operationPrerequisites:
                valid = fact.source == .operationPlanner
            }
            if !valid { return false }
        }
        return true
    }

    public var description: String { "ReadinessSnapshot(<evidence-bound>)" }
    public var debugDescription: String { description }
}

public enum DeviceCapability: String, CaseIterable, Hashable, Sendable {
    case discovery
    case pairActive
    case pairPassive
    case recordImport
    case profileList
    case profileInstall
    case profileRemove
    case artifactTransfer
    case ipaInstall
    case bundleInstall
    case appRemove
    case installedAppQuery
    case appContainerRead
    case appContainerWrite
    case developerImageQuery
    case mountLegacyImage
    case mountPersonalizedImage
    case debugLaunch
    case debugAttach
    case processQuery
    case detach
    case diagnostics
    case heartbeat
    case helperTransfer
}

public struct DeviceBackendRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identifier: String
    public let revision: String

    public init(identifier: String, revision: String) throws {
        guard deviceIdentifierIsValid(identifier), deviceIdentifierIsValid(revision) else {
            throw DeviceContractFailure.invalid()
        }
        self.identifier = identifier
        self.revision = revision
    }

    public var description: String { "DeviceBackendRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact capability qualification key; no wildcard or backend-name-only match is supported.
public struct CapabilityKey: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let backend: DeviceBackendRevision
    public let artifactDigest: SHA256Digest
    public let osBuild: String
    public let deviceFamily: String
    public let protocolKind: PairingProtocol
    public let route: DeviceRouteKind
    public let service: DeviceServiceID
    public let featureVariant: String

    public init(
        backend: DeviceBackendRevision,
        artifactDigest: SHA256Digest,
        osBuild: String,
        deviceFamily: String,
        protocolKind: PairingProtocol,
        route: DeviceRouteKind,
        service: DeviceServiceID,
        featureVariant: String
    ) throws {
        guard deviceIdentifierIsValid(osBuild), deviceIdentifierIsValid(deviceFamily),
              deviceIdentifierIsValid(service.rawValue), deviceIdentifierIsValid(featureVariant) else {
            throw DeviceContractFailure.invalid()
        }
        self.backend = backend
        self.artifactDigest = artifactDigest
        self.osBuild = osBuild
        self.deviceFamily = deviceFamily
        self.protocolKind = protocolKind
        self.route = route
        self.service = service
        self.featureVariant = featureVariant
    }

    public var description: String { "CapabilityKey(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CapabilityQualificationGate: String, CaseIterable, Hashable, Sendable {
    case sourceReview
    case artifactProvenance
    case abiOwnership
    case peerAuthentication
    case serviceCompletion
    case readback
    case deviceRuntime
}

public enum CapabilityUnavailableReason: String, CaseIterable, Hashable, Sendable {
    case noAdapter
    case unsupportedProtocol
    case unsupportedOS
    case missingService
    case staleEvidence
    case notQualified
}

public enum CapabilityStatus: Hashable, Sendable {
    case unsupported(CapabilityUnavailableReason)
    case sourceAvailable
    case qualificationPending(Set<CapabilityQualificationGate>)
    case qualified(ObservationID)
    case temporarilyUnavailable(FailureCode)
}

public struct CapabilityRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let target: DeviceID
    public let capability: DeviceCapability
    public let key: CapabilityKey
    public let context: DeviceRequestContext

    public init(target: DeviceID, capability: DeviceCapability, key: CapabilityKey, context: DeviceRequestContext) throws {
        guard context.scope.deviceID == target, context.generations.device != nil else {
            throw DeviceContractFailure.invalid(context)
        }
        self.target = target
        self.capability = capability
        self.key = key
        self.context = context
    }

    public var description: String { "CapabilityRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CapabilitySnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let target: DeviceID
    public let capability: DeviceCapability
    public let key: CapabilityKey
    public let status: CapabilityStatus
    public let generations: ContextGenerations
    public let observedAt: MonotonicInstant
    public let expiresAt: MonotonicInstant

    public init(
        target: DeviceID,
        capability: DeviceCapability,
        key: CapabilityKey,
        status: CapabilityStatus,
        generations: ContextGenerations,
        observedAt: MonotonicInstant,
        expiresAt: MonotonicInstant
    ) throws {
        guard generations.device != nil, observedAt < expiresAt else { throw DeviceContractFailure.invalid() }
        if case .qualificationPending(let gates) = status, gates.isEmpty {
            throw DeviceContractFailure.invalid()
        }
        self.target = target
        self.capability = capability
        self.key = key
        self.status = status
        self.generations = generations
        self.observedAt = observedAt
        self.expiresAt = expiresAt
    }

    public func validate(
        for request: CapabilityRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try request.context.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now,
            expectedDevice: request.target
        )
        guard target == request.target, capability == request.capability,
              key == request.key, generations == request.context.generations else {
            throw DeviceContractFailure.stale(request.context)
        }
        guard now < expiresAt else { throw DeviceContractFailure.expired(request.context) }
    }

    public var description: String { "CapabilitySnapshot(<qualification-bound>)" }
    public var debugDescription: String { description }
}

/// Opaque capability lease. It has no native pointer and cannot be serialized or extended by callers.
public struct DeviceLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let target: DeviceID
    public let capability: DeviceCapability
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let serviceGeneration: ServiceGenerationReference
    public let expiresAt: MonotonicInstant

    public init(
        id: UUID,
        request: CapabilityRequest,
        capability: CapabilitySnapshot,
        serviceGeneration: ServiceGenerationReference,
        expiresAt: MonotonicInstant,
        now: MonotonicInstant
    ) throws {
        try capability.validate(
            for: request,
            currentScope: request.context.scope,
            currentGenerations: request.context.generations,
            at: now
        )
        guard case .qualified = capability.status,
              expiresAt <= request.context.deadline.instant,
              expiresAt <= capability.expiresAt,
              expiresAt > now,
              serviceGeneration.serviceID == request.key.service else {
            throw DeviceContractFailure.invalid(request.context)
        }
        self.id = id
        self.target = request.target
        self.capability = request.capability
        self.operation = request.context.operation
        self.scope = request.context.scope
        self.generations = request.context.generations
        self.serviceGeneration = serviceGeneration
        self.expiresAt = expiresAt
    }

    public func validate(
        target expectedTarget: DeviceID,
        capability expectedCapability: DeviceCapability,
        operation expectedOperation: OperationIdentity,
        scope expectedScope: Scope,
        generations expectedGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard now < expiresAt else { throw DeviceContractFailure.expired() }
        guard target == expectedTarget, capability == expectedCapability,
              operation == expectedOperation, scope == expectedScope,
              generations == expectedGenerations else {
            throw DeviceContractFailure.stale()
        }
        if Task.isCancelled { throw DeviceContractFailure.cancelled() }
    }

    public var description: String { "DeviceLease(<opaque>)" }
    public var debugDescription: String { description }
}

public enum DeviceExpectedPriorState: Hashable, Sendable {
    case absent
    case present(revision: UInt64, digest: SHA256Digest?)

    public var digest: SHA256Digest? {
        if case .present(_, let digest) = self { return digest }
        return nil
    }
}

/// Exact generated remote leaf name. Directory paths remain owner-internal.
public struct DeviceStagingName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init(_ value: String) throws {
        guard deviceIdentifierIsValid(value, maximumUTF8Count: 128), value != ".", value != "..",
              value.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 95
              }) else {
            throw DeviceContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "DeviceStagingName(<redacted>)" }
    public var debugDescription: String { description }
}

public struct DeviceVersionTarget: Hashable, Sendable {
    public let version: String
    public let build: String?

    public init(version: String, build: String?) throws {
        guard deviceIdentifierIsValid(version, maximumUTF8Count: 128),
              build.map({ deviceIdentifierIsValid($0, maximumUTF8Count: 128) }) ?? true else {
            throw DeviceContractFailure.invalid()
        }
        self.version = version
        self.build = build
    }
}

/// Typed mutation payloads. Every case names the operation-specific inputs; execution remains outside Domain.
public enum DeviceCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case installProfile(target: DeviceID, profile: ProfileID, expectedPriorState: DeviceExpectedPriorState)
    case removeProfile(target: DeviceID, profile: ProfileID, expectedPriorState: DeviceExpectedPriorState)
    case transferArtifact(
        target: DeviceID, artifact: ArtifactID, remoteStagingName: DeviceStagingName, expectedByteCount: UInt64
    )
    case installIPA(
        application: InstalledApplicationKey, artifact: ArtifactID, expectedPriorState: DeviceExpectedPriorState,
        remoteStagingName: DeviceStagingName, expectedByteCount: UInt64, desiredVersion: DeviceVersionTarget
    )
    case installBundle(
        application: InstalledApplicationKey, artifact: ArtifactID, expectedPriorState: DeviceExpectedPriorState,
        remoteStagingName: DeviceStagingName, expectedByteCount: UInt64, desiredVersion: DeviceVersionTarget
    )
    case removeApplication(application: InstalledApplicationKey, expectedPriorState: DeviceExpectedPriorState)
    case writeApplicationContainer(
        application: InstalledApplicationKey, path: DeviceRelativePath,
        expectedPriorState: DeviceExpectedPriorState, desiredDigest: SHA256Digest, expectedByteCount: UInt64
    )
    case mountLegacyDeveloperImage(
        target: DeviceID, artifact: ArtifactID, expectedPriorState: DeviceExpectedPriorState
    )
    case mountPersonalizedDeveloperImage(
        target: DeviceID, artifact: ArtifactID, expectedPriorState: DeviceExpectedPriorState,
        manifestDigest: SHA256Digest
    )
    case launchDebug(application: InstalledApplicationKey, processGeneration: DeviceGeneration)
    case attachDebug(
        application: InstalledApplicationKey, processID: UInt32, processGeneration: DeviceGeneration
    )
    case detachDebug(
        application: InstalledApplicationKey, processID: UInt32, processGeneration: DeviceGeneration
    )
    case transferHelper(
        target: DeviceID, artifact: ArtifactID, remoteStagingName: DeviceStagingName, expectedByteCount: UInt64
    )

    public var target: DeviceID {
        switch self {
        case .installProfile(let target, _, _), .removeProfile(let target, _, _),
             .transferArtifact(let target, _, _, _), .mountLegacyDeveloperImage(let target, _, _),
             .mountPersonalizedDeveloperImage(let target, _, _, _), .transferHelper(let target, _, _, _):
            target
        case .installIPA(let application, _, _, _, _, _), .installBundle(let application, _, _, _, _, _),
             .removeApplication(let application, _), .writeApplicationContainer(let application, _, _, _, _),
             .launchDebug(let application, _), .attachDebug(let application, _, _),
             .detachDebug(let application, _, _):
            application.deviceID
        }
    }

    public var requiredCapability: DeviceCapability {
        switch self {
        case .installProfile: .profileInstall
        case .removeProfile: .profileRemove
        case .transferArtifact: .artifactTransfer
        case .installIPA: .ipaInstall
        case .installBundle: .bundleInstall
        case .removeApplication: .appRemove
        case .writeApplicationContainer: .appContainerWrite
        case .mountLegacyDeveloperImage: .mountLegacyImage
        case .mountPersonalizedDeveloperImage: .mountPersonalizedImage
        case .launchDebug: .debugLaunch
        case .attachDebug: .debugAttach
        case .detachDebug: .detach
        case .transferHelper: .helperTransfer
        }
    }

    public var expectedPriorDigest: SHA256Digest? {
        switch self {
        case .installProfile(_, _, let state), .removeProfile(_, _, let state),
             .installIPA(_, _, let state, _, _, _), .installBundle(_, _, let state, _, _, _),
             .removeApplication(_, let state), .writeApplicationContainer(_, _, let state, _, _),
             .mountLegacyDeveloperImage(_, _, let state), .mountPersonalizedDeveloperImage(_, _, let state, _):
            state.digest
        case .transferArtifact, .launchDebug, .attachDebug, .detachDebug, .transferHelper:
            nil
        }
    }

    public var desiredDigest: SHA256Digest? {
        switch self {
        case .installProfile(_, let profile, _): profile.digest
        case .removeProfile, .removeApplication, .launchDebug, .attachDebug, .detachDebug: nil
        case .transferArtifact(_, let artifact, _, _), .installIPA(_, let artifact, _, _, _, _),
             .installBundle(_, let artifact, _, _, _, _), .mountLegacyDeveloperImage(_, let artifact, _),
             .mountPersonalizedDeveloperImage(_, let artifact, _, _), .transferHelper(_, let artifact, _, _):
            artifact.digest.digest
        case .writeApplicationContainer(_, _, _, let digest, _): digest
        }
    }

    public var subjectIDs: [EvidenceSubjectID] {
        switch self {
        case .installProfile(let target, let profile, _), .removeProfile(let target, let profile, _):
            [.device(target), .profile(profile)]
        case .transferArtifact(let target, let artifact, _, _),
             .mountLegacyDeveloperImage(let target, let artifact, _),
             .mountPersonalizedDeveloperImage(let target, let artifact, _, _),
             .transferHelper(let target, let artifact, _, _):
            [.device(target), .artifact(artifact)]
        case .installIPA(let application, let artifact, _, _, _, _),
             .installBundle(let application, let artifact, _, _, _, _):
            [.device(application.deviceID), .artifact(artifact), .installedApplication(application)]
        case .removeApplication(let application, _), .writeApplicationContainer(let application, _, _, _, _),
             .launchDebug(let application, _), .attachDebug(let application, _, _),
             .detachDebug(let application, _, _):
            [.device(application.deviceID), .installedApplication(application)]
        }
    }

    public func validate(
        lease: DeviceLease,
        effect: EffectIntent,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try validatePayload()
        try lease.validate(
            target: target,
            capability: requiredCapability,
            operation: lease.operation,
            scope: currentScope,
            generations: currentGenerations,
            at: now
        )
        guard effect.kind == requiredEffectKind,
              lease.operation.operationID == effect.operationID,
              lease.operation.attemptID == effect.attemptID,
              effect.scope == currentScope,
              effect.generations == currentGenerations,
              effect.subjectIDs == subjectIDs,
              effect.priorDigest == expectedPriorDigest,
              effect.desiredDigest == desiredDigest,
              effect.deadline.instant <= lease.expiresAt,
              !effect.deadline.isExpired(at: now),
              effect.requiresObservation else {
            throw DeviceContractFailure.stale()
        }
    }

    private var requiredEffectKind: OperationEffectKind {
        switch self {
        case .installProfile, .removeProfile: .profileMutation
        case .transferArtifact: .artifactWrite
        case .installIPA, .installBundle: .deviceInstall
        case .removeApplication: .deviceRemove
        case .transferHelper: .backupTransfer
        case .writeApplicationContainer, .mountLegacyDeveloperImage,
             .mountPersonalizedDeveloperImage, .launchDebug, .attachDebug, .detachDebug: .other
        }
    }

    private func validatePayload() throws {
        func validPrior(_ state: DeviceExpectedPriorState, requiresExistingValue: Bool) -> Bool {
            switch state {
            case .absent:
                !requiresExistingValue
            case .present(let revision, let digest):
                revision > 0 && digest != nil
            }
        }
        func validByteCount(_ count: UInt64) -> Bool {
            (1...ArchivePolicy.maximumCompressedInputBytes).contains(count)
        }

        let valid: Bool
        switch self {
        case .installProfile(_, _, let prior), .mountLegacyDeveloperImage(_, _, let prior),
             .mountPersonalizedDeveloperImage(_, _, let prior, _):
            valid = validPrior(prior, requiresExistingValue: false)
        case .installIPA(_, _, let prior, _, let count, _), .installBundle(_, _, let prior, _, let count, _):
            valid = validPrior(prior, requiresExistingValue: false) && validByteCount(count)
        case .removeProfile(_, _, let prior), .removeApplication(_, let prior):
            valid = validPrior(prior, requiresExistingValue: true)
        case .writeApplicationContainer(_, _, let prior, _, let count):
            valid = validPrior(prior, requiresExistingValue: true) && validByteCount(count)
        case .transferArtifact(_, _, _, let count), .transferHelper(_, _, _, let count):
            valid = validByteCount(count)
        case .launchDebug(_, let generation):
            valid = generation.rawValue > 0
        case .attachDebug(_, let processID, let generation), .detachDebug(_, let processID, let generation):
            valid = processID > 0 && generation.rawValue > 0
        }
        guard valid else { throw DeviceContractFailure.invalid() }
    }

    public var description: String { "DeviceCommand(<redacted>)" }
    public var debugDescription: String { description }
}

public struct DeviceRelativePath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init(_ value: String) throws {
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard deviceTextIsValid(value, maximumUTF8Count: 1_024),
              !value.hasPrefix("/"), !value.contains("\\"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw DeviceContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "DeviceRelativePath(<redacted>)" }
    public var debugDescription: String { description }
}

public struct InstalledApplicationsQuery: Hashable, Sendable {
    public static let maximumItems = 1_024
    public let keys: Set<InstalledApplicationKey>

    public init(keys: Set<InstalledApplicationKey>) throws {
        guard keys.count <= Self.maximumItems else { throw DeviceContractFailure.invalid() }
        self.keys = keys
    }
}

public enum DeviceQuery: Hashable, Sendable {
    case deviceIdentity
    case profiles
    case installedApplications(InstalledApplicationsQuery)
    case process(ProcessQuery)
    case developerImage
    case applicationContainerRead(InstalledApplicationKey, DeviceRelativePath)
    case diagnostics
    case heartbeat

    public var requiredCapability: DeviceCapability {
        switch self {
        case .deviceIdentity: .discovery
        case .profiles: .profileList
        case .installedApplications: .installedAppQuery
        case .process: .processQuery
        case .developerImage: .developerImageQuery
        case .applicationContainerRead: .appContainerRead
        case .diagnostics: .diagnostics
        case .heartbeat: .heartbeat
        }
    }
}

public struct ProcessQuery: Hashable, Sendable {
    public let bundleID: EffectiveBundleID
    public let processGeneration: DeviceGeneration

    public init(bundleID: EffectiveBundleID, processGeneration: DeviceGeneration) throws {
        guard deviceIdentifierIsValid(bundleID.rawValue, maximumUTF8Count: 255), processGeneration.rawValue > 0 else {
            throw DeviceContractFailure.invalid()
        }
        self.bundleID = bundleID
        self.processGeneration = processGeneration
    }
}

public struct DeviceIdentitySnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let peer: PairingPeerBinding
    public let model: String?
    public let productType: String?
    public let operatingSystemBuild: String
    public let evidence: RedactedEvidence

    public init(
        peer: PairingPeerBinding,
        model: String?,
        productType: String?,
        operatingSystemBuild: String,
        evidence: RedactedEvidence
    ) throws {
        guard evidence.level == .cryptographicallyVerified,
              deviceIdentifierIsValid(operatingSystemBuild),
              model.map({ deviceTextIsValid($0, maximumUTF8Count: 128) }) ?? true,
              productType.map({ deviceIdentifierIsValid($0, maximumUTF8Count: 128) }) ?? true else {
            throw DeviceContractFailure.invalid()
        }
        self.peer = peer
        self.model = model
        self.productType = productType
        self.operatingSystemBuild = operatingSystemBuild
        self.evidence = evidence
    }

    public var description: String { "DeviceIdentitySnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public struct InstalledApplicationSnapshot: Hashable, Sendable {
    public let key: InstalledApplicationKey
    public let version: String
    public let build: String?
    public let evidence: RedactedEvidence

    public init(key: InstalledApplicationKey, version: String, build: String?, evidence: RedactedEvidence) throws {
        guard deviceIdentifierIsValid(version, maximumUTF8Count: 128),
              build.map({ deviceIdentifierIsValid($0, maximumUTF8Count: 128) }) ?? true else {
            throw DeviceContractFailure.invalid()
        }
        self.key = key
        self.version = version
        self.build = build
        self.evidence = evidence
    }
}

public struct ProcessSnapshot: Hashable, Sendable {
    public let bundleID: EffectiveBundleID
    public let processID: UInt32
    public let generation: DeviceGeneration
    public let evidence: RedactedEvidence

    public init(bundleID: EffectiveBundleID, processID: UInt32, generation: DeviceGeneration, evidence: RedactedEvidence) throws {
        guard processID > 0, generation.rawValue > 0,
              deviceIdentifierIsValid(bundleID.rawValue, maximumUTF8Count: 255) else {
            throw DeviceContractFailure.invalid()
        }
        self.bundleID = bundleID
        self.processID = processID
        self.generation = generation
        self.evidence = evidence
    }
}

public enum DeveloperImageState: Hashable, Sendable {
    case notMounted
    case legacyMounted(SHA256Digest)
    case personalizedMounted(SHA256Digest)
}

public struct DeveloperImageSnapshot: Hashable, Sendable {
    public let state: DeveloperImageState
    public let evidence: RedactedEvidence

    public init(state: DeveloperImageState, evidence: RedactedEvidence) {
        self.state = state
        self.evidence = evidence
    }
}

public struct ContainerReadSnapshot: Hashable, Sendable {
    public let application: InstalledApplicationKey
    public let path: DeviceRelativePath
    public let byteCount: UInt64
    public let digest: SHA256Digest
    public let evidence: RedactedEvidence

    public init(
        application: InstalledApplicationKey,
        path: DeviceRelativePath,
        byteCount: UInt64,
        digest: SHA256Digest,
        evidence: RedactedEvidence
    ) throws {
        guard (1...ArchivePolicy.maximumEntryExpandedBytes).contains(byteCount) else {
            throw DeviceContractFailure.invalid()
        }
        self.application = application
        self.path = path
        self.byteCount = byteCount
        self.digest = digest
        self.evidence = evidence
    }
}

public enum DeviceDiagnosticCode: String, CaseIterable, Hashable, Sendable {
    case serviceUnavailable
    case routeChanged
    case authenticationRequired
    case capabilityPending
    case readbackUnavailable
}

public struct DeviceDiagnosticsSnapshot: Hashable, Sendable {
    public let codes: [DeviceDiagnosticCode]
    public let evidence: RedactedEvidence

    public init(codes: [DeviceDiagnosticCode], evidence: RedactedEvidence) throws {
        guard codes.count <= 64, Set(codes).count == codes.count else { throw DeviceContractFailure.invalid() }
        self.codes = codes
        self.evidence = evidence
    }
}

public struct DeviceHeartbeatSnapshot: Hashable, Sendable {
    public let checkedAt: MonotonicInstant
    public let intervalNanoseconds: UInt64
    public let reachable: Bool
    public let evidence: RedactedEvidence

    public init(
        checkedAt: MonotonicInstant,
        intervalNanoseconds: UInt64,
        reachable: Bool,
        evidence: RedactedEvidence
    ) throws {
        guard (100_000_000...60_000_000_000).contains(intervalNanoseconds) else {
            throw DeviceContractFailure.invalid()
        }
        self.checkedAt = checkedAt
        self.intervalNanoseconds = intervalNanoseconds
        self.reachable = reachable
        self.evidence = evidence
    }
}

public enum DeviceObservedValue: Hashable, Sendable {
    case identity(DeviceIdentitySnapshot)
    case profiles([ProfileID])
    case installedApplications([InstalledApplicationSnapshot])
    case process(ProcessSnapshot?)
    case developerImage(DeveloperImageSnapshot)
    case applicationContainer(ContainerReadSnapshot)
    case diagnostics(DeviceDiagnosticsSnapshot)
    case heartbeat(DeviceHeartbeatSnapshot)
}

public struct DeviceQueryObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumCollectionItems = 1_024

    public let id: ObservationID
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let observedAt: MonotonicInstant
    public let subjectIDs: [EvidenceSubjectID]
    public let value: DeviceObservedValue
    public let evidence: RedactedEvidence

    public init(
        id: ObservationID,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        observedAt: MonotonicInstant,
        subjectIDs: [EvidenceSubjectID],
        value: DeviceObservedValue,
        evidence: RedactedEvidence
    ) throws {
        guard let deviceID = scope.deviceID, generations.device != nil,
              subjectIDs.count <= Self.maximumCollectionItems + 1,
              subjectIDs.contains(.device(deviceID)),
              Set(subjectIDs).count == subjectIDs.count else {
            throw DeviceContractFailure.invalid()
        }
        switch value {
        case .profiles(let profiles):
            guard profiles.count <= Self.maximumCollectionItems, Set(profiles).count == profiles.count else {
                throw DeviceContractFailure.invalid()
            }
        case .installedApplications(let applications):
            guard applications.count <= Self.maximumCollectionItems,
                  Set(applications.map(\.key)).count == applications.count,
                  applications.allSatisfy({ $0.key.deviceID == deviceID }) else {
                throw DeviceContractFailure.invalid()
            }
        case .identity(let identity):
            guard identity.peer.deviceID == deviceID,
                  evidence.level == .cryptographicallyVerified,
                  identity.evidence.level == .cryptographicallyVerified else {
                throw DeviceContractFailure.invalid()
            }
        case .applicationContainer(let container):
            guard container.application.deviceID == deviceID else { throw DeviceContractFailure.invalid() }
        case .process, .developerImage, .diagnostics, .heartbeat:
            break
        }
        self.id = id
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.observedAt = observedAt
        self.subjectIDs = subjectIDs
        self.value = value
        self.evidence = evidence
    }

    public func validate(
        lease: DeviceLease,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try lease.validate(
            target: lease.target,
            capability: lease.capability,
            operation: operation,
            scope: currentScope,
            generations: currentGenerations,
            at: now
        )
        guard scope == currentScope, generations == currentGenerations, observedAt <= now else {
            throw DeviceContractFailure.stale()
        }
    }

    public func validate(
        for query: DeviceQuery,
        lease: DeviceLease,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        try validate(lease: lease, currentScope: currentScope, currentGenerations: currentGenerations, at: now)
        guard lease.capability == query.requiredCapability,
              let target = currentScope.deviceID,
              lease.target == target else {
            throw DeviceContractFailure.stale()
        }
        let valueMatches: Bool
        switch (query, value) {
        case (.deviceIdentity, .identity(let identity)):
            valueMatches = identity.peer.deviceID == target
        case (.profiles, .profiles):
            valueMatches = true
        case (.installedApplications(let requested), .installedApplications(let values)):
            valueMatches = requested.keys.isEmpty || Set(values.map(\.key)).isSubset(of: requested.keys)
        case (.process(let request), .process(let value)):
            valueMatches = value.map {
                $0.bundleID == request.bundleID && $0.generation == request.processGeneration
            } ?? true
        case (.developerImage, .developerImage):
            valueMatches = true
        case (.applicationContainerRead(let application, let path), .applicationContainer(let value)):
            valueMatches = application == value.application && path == value.path
                && application.deviceID == target
        case (.diagnostics, .diagnostics), (.heartbeat, .heartbeat):
            valueMatches = true
        default:
            valueMatches = false
        }
        guard valueMatches else { throw DeviceContractFailure.invalid() }
    }

    public var description: String { "DeviceQueryObservation(<redacted>)" }
    public var debugDescription: String { description }
}

public enum DeviceObservationEvidence: String, CaseIterable, Hashable, Sendable {
    case transportAcknowledged
    case serviceCompleted
    case readBackVerified
    case unavailable
}

public enum DeviceObservationResult: Hashable, Sendable {
    case effect(EffectReceipt)
    case query(DeviceQueryObservation)
    case unavailable(Failure)
}

/// Sanitized tagged result; backend messages and raw response payloads cannot cross this boundary.
public struct DeviceObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let result: DeviceObservationResult
    public let observedSubjects: [EvidenceSubjectID]
    public let backendCode: Int?
    public let evidence: DeviceObservationEvidence

    public init(
        result: DeviceObservationResult,
        observedSubjects: [EvidenceSubjectID],
        backendCode: Int?,
        evidence: DeviceObservationEvidence
    ) throws {
        guard Set(observedSubjects).count == observedSubjects.count else { throw DeviceContractFailure.invalid() }
        switch (result, evidence) {
        case (.effect, .unavailable), (.query, .transportAcknowledged),
             (.query, .serviceCompleted), (.unavailable, .transportAcknowledged), (.unavailable, .serviceCompleted),
             (.unavailable, .readBackVerified):
            throw DeviceContractFailure.invalid()
        case (.effect(let receipt), _):
            guard receipt.subjectIDs == observedSubjects else { throw DeviceContractFailure.invalid() }
            if evidence == .readBackVerified {
                guard receipt.certainty == .confirmed else { throw DeviceContractFailure.invalid() }
            }
        case (.query(let observation), _):
            guard observation.subjectIDs == observedSubjects,
                  evidence != .unavailable else { throw DeviceContractFailure.invalid() }
        case (.unavailable(let failure), .unavailable):
            guard failure.code == .unavailable || failure.code == .backendFailure
                  || failure.code == .transportFailure || failure.code == .unknownOutcome else {
                throw DeviceContractFailure.invalid()
            }
        }
        self.result = result
        self.observedSubjects = observedSubjects
        self.backendCode = backendCode
        self.evidence = evidence
    }

    public func validate(
        for effect: EffectIntent,
        currentScope: Scope,
        currentGenerations: ContextGenerations
    ) throws {
        guard case .effect(let receipt) = result,
              receipt.operationID == effect.operationID,
              receipt.effectID == effect.effectID,
              receipt.scope == currentScope,
              receipt.generations == currentGenerations,
              receipt.subjectIDs == effect.subjectIDs else {
            throw DeviceContractFailure.stale()
        }
        if evidence == .readBackVerified && receipt.certainty != .confirmed {
            throw DeviceContractFailure.invalid()
        }
        if effect.requiresObservation && receipt.certainty == .confirmed && evidence != .readBackVerified {
            throw DeviceContractFailure.invalid()
        }
    }

    public func validate(
        for query: DeviceQuery,
        lease: DeviceLease,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        guard case .query(let observation) = result,
              observedSubjects == observation.subjectIDs,
              evidence == .readBackVerified else {
            throw DeviceContractFailure.invalid()
        }
        try observation.validate(
            for: query,
            lease: lease,
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            at: now
        )
    }

    public var description: String { "DeviceObservation(<redacted>)" }
    public var debugDescription: String { description }
}

public protocol DeviceConnectivityPort: Sendable {
    func discover(_ request: DiscoveryRequest) async throws -> AsyncThrowingStream<DeviceCandidate, Error>
    func pair(_ request: PairingRequest, decisions: DecisionPort) async throws -> PairingRecordRef
    func importRecord(_ input: PairingInput, expected: DeviceID) async throws -> PairingRecordRef
    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) async throws -> ExportLease
    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws
    func readiness(_ request: ReadinessRequest) async throws -> ReadinessSnapshot
    func capabilities(_ target: DeviceID) async throws -> CapabilitySnapshot
    func acquire(_ request: CapabilityRequest) async throws -> DeviceLease
    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation
    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation
    func close(_ lease: DeviceLease) async
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) async throws
}
