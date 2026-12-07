import Foundation

/// Generation for M04 provider state. It is separate from configuration revision so invalidating
/// an in-flight exchange does not pretend that the configuration itself changed.
public enum AnisetteGenerationTag: Sendable {}
public typealias ProviderGeneration = Generation<AnisetteGenerationTag>

/// Revision of one provider configuration. Provider identity is carried with the revision so a
/// revision from another provider cannot be substituted accidentally.
public struct ProviderRevision: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let providerID: ProviderID
    public let configurationRevision: ProviderConfigurationRevision
    public let generation: ProviderGeneration

    public init(
        providerID: ProviderID,
        configurationRevision: ProviderConfigurationRevision,
        generation: ProviderGeneration
    ) {
        self.providerID = providerID
        self.configurationRevision = configurationRevision
        self.generation = generation
    }

    public var description: String { "ProviderRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// The identity boundary for provider settings and ADI state. It deliberately has no team field:
/// ADI belongs to an installation plus an account or isolated login attempt and provider revision.
public struct ProviderScope: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installationID: InstallationID
    public let owner: ProviderStateOwner
    public let revision: ProviderRevision

    public init(
        installationID: InstallationID,
        owner: ProviderStateOwner,
        revision: ProviderRevision
    ) {
        self.installationID = installationID
        self.owner = owner
        self.revision = revision
    }

    public var providerID: ProviderID { revision.providerID }

    public var stateKey: ProviderStateKey {
        ProviderStateKey(
            installationID: installationID,
            owner: owner,
            providerID: revision.providerID,
            configurationRevision: revision.configurationRevision
        )
    }

    /// The M17 SecretRef scope is the protected-storage projection of this richer M04 identity.
    /// Login-attempt and provider identity remain in the M04 record key and are rechecked by M04.
    public func protectedStorageScope() throws -> Scope {
        switch owner {
        case .account(let accountID):
            return try Scope(installationID: installationID, accountID: accountID)
        case .loginAttempt:
            return try Scope(installationID: installationID)
        }
    }

    public func validate(operation: OperationIdentity) throws {
        guard case .loginAttempt(let attemptID) = owner else { return }
        guard attemptID == operation.attemptID else {
            throw AnisetteContractFailure.stale(operation: operation, scope: self)
        }
    }

    public func validate(currentScope: ProviderScope, operation: OperationIdentity? = nil) throws {
        if let operation { try validate(operation: operation) }
        guard self == currentScope else {
            throw AnisetteContractFailure.stale(operation: operation, scope: self)
        }
    }

    /// Validates a protected reference against the storage projection. The M04 owner must also
    /// resolve the reference under this exact provider key and generation before borrowing it.
    public func validate(
        _ reference: SecretRef,
        generations: ContextGenerations
    ) throws {
        try reference.validate(
            owner: .anisette,
            purpose: .providerState,
            scope: protectedStorageScope(),
            generations: generations,
            protectionClass: .providerState
        )
    }

    public var description: String { "ProviderScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque purpose label attached to one Apple exchange. It is descriptive metadata, not authority.
public struct AnisettePurpose: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        let bytes = Array(rawValue.utf8)
        guard (1...64).contains(bytes.count), bytes.allSatisfy(Self.isPurposeByte) else {
            throw AnisetteContractFailure.invalidInput()
        }
        self.rawValue = rawValue
    }

    private static func isPurposeByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 45 || byte == 46 || byte == 95
    }

    public var description: String { "AnisettePurpose(\(rawValue))" }
    public var debugDescription: String { description }
}

/// The closed set of editable Anisette configuration leaves. Raw values match the pinned
/// SideStore JSON keys, so a configuration adapter cannot introduce arbitrary HTTP headers.
public enum ProviderOverrideField: String, CaseIterable, Hashable, Sendable, Comparable {
    case clientInfo
    case userAgent
    case customDeviceID
    case customLocalUserID
    case customLocale
    case customTimeZone
    case customXcodeVersion
    case customSerialNumber
    case customRoutingInfo

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Apple anisette exchange headers accepted from a provider. This allowlist excludes arbitrary
/// authorization, cookie, and token headers. Values exist only in the current exchange lease.
public enum AnisetteHeaderKey: String, CaseIterable, Hashable, Sendable, Comparable {
    case oneTimePassword = "X-Apple-I-MD"
    case machineID = "X-Apple-I-MD-M"
    case deviceID = "X-Mme-Device-Id"
    case localUserID = "X-Apple-I-MD-LU"
    case routingInfo = "X-Apple-I-MD-RINFO"
    case serialNumber = "X-Apple-I-SRL-NO"
    case clientTime = "X-Apple-I-Client-Time"
    case timeZone = "X-Apple-I-TimeZone"
    case locale = "X-Apple-Locale"

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Header values can contain exchange identifiers and are never Codable or printable.
public struct ProviderHeaderValue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        let bytes = Array(rawValue.utf8)
        guard (1...4096).contains(bytes.count),
              !bytes.contains(where: { $0 < 32 || $0 == 127 }) else {
            throw AnisetteContractFailure.invalidInput()
        }
        self.rawValue = rawValue
    }

    public var description: String { "ProviderHeaderValue(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable, bounded configuration overrides. Keys are the nine typed JSON leaves and cannot
/// represent a user-supplied HTTP header name.
public struct ProviderHeaderOverrides: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public struct Entry: Hashable, Sendable {
        public let field: ProviderOverrideField
        public let value: ProviderHeaderValue

        public init(field: ProviderOverrideField, value: ProviderHeaderValue) {
            self.field = field
            self.value = value
        }
    }

    public static let maximumOverrideCount = ProviderOverrideField.allCases.count
    public static let maximumAggregateUTF8Bytes = 64 * 1024
    public let entries: [Entry]

    public init(entries: [Entry] = []) throws {
        guard entries.count <= Self.maximumOverrideCount else {
            throw AnisetteContractFailure.invalidInput()
        }
        var seen = Set<ProviderOverrideField>()
        var aggregateBytes = 0
        for entry in entries {
            guard seen.insert(entry.field).inserted,
                  Self.isSupported(entry.value, for: entry.field) else {
                throw AnisetteContractFailure.invalidInput()
            }
            aggregateBytes += entry.field.rawValue.utf8.count + entry.value.rawValue.utf8.count
            guard aggregateBytes <= Self.maximumAggregateUTF8Bytes else {
                throw AnisetteContractFailure.invalidInput()
            }
        }
        self.entries = entries.sorted { $0.field < $1.field }
    }

    public func value(for field: ProviderOverrideField) -> ProviderHeaderValue? {
        entries.first { $0.field == field }?.value
    }

    private static func isSupported(_ value: ProviderHeaderValue, for field: ProviderOverrideField) -> Bool {
        switch field {
        case .customDeviceID:
            return UUID(uuidString: value.rawValue) != nil
        case .customLocalUserID:
            let bytes = value.rawValue.utf8
            return bytes.count == 64 && bytes.allSatisfy(Self.isHexDigit)
        case .customLocale:
            return Locale.availableIdentifiers.contains {
                $0.caseInsensitiveCompare(value.rawValue) == .orderedSame
            }
        case .customTimeZone:
            return TimeZone(identifier: value.rawValue) != nil
        case .customRoutingInfo:
            let bytes = value.rawValue.utf8
            return bytes.count <= 10
                && bytes.allSatisfy { (48...57).contains($0) }
                && UInt32(value.rawValue) != nil
        case .clientInfo, .userAgent, .customXcodeVersion, .customSerialNumber:
            return true
        }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    public var description: String { "ProviderHeaderOverrides(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable response material for one Apple exchange. It uses an independent allowlist from
/// configuration overrides and is neither Codable nor durable state.
public struct AnisetteHeaders: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public struct Entry: Hashable, Sendable {
        public let key: AnisetteHeaderKey
        public let value: ProviderHeaderValue

        public init(key: AnisetteHeaderKey, value: ProviderHeaderValue) {
            self.key = key
            self.value = value
        }
    }

    public static let maximumHeaderCount = AnisetteHeaderKey.allCases.count
    public static let maximumAggregateUTF8Bytes = 64 * 1024
    public let entries: [Entry]

    public init(entries: [Entry] = []) throws {
        guard entries.count <= Self.maximumHeaderCount else {
            throw AnisetteContractFailure.invalidInput()
        }
        var seen = Set<AnisetteHeaderKey>()
        var aggregateBytes = 0
        for entry in entries {
            guard seen.insert(entry.key).inserted else {
                throw AnisetteContractFailure.invalidInput()
            }
            aggregateBytes += entry.key.rawValue.utf8.count + entry.value.rawValue.utf8.count
            guard aggregateBytes <= Self.maximumAggregateUTF8Bytes else {
                throw AnisetteContractFailure.invalidInput()
            }
        }
        self.entries = entries.sorted { $0.key < $1.key }
    }

    public func value(for key: AnisetteHeaderKey) -> ProviderHeaderValue? {
        entries.first { $0.key == key }?.value
    }

    public var description: String { "AnisetteHeaders(<redacted>)" }
    public var debugDescription: String { description }
}

public enum AnisetteProviderMode: String, Hashable, Codable, Sendable {
    case remote
    /// This value describes the selected mode; it does not qualify or authorize native execution.
    case local
}

/// Current accepted policy: provider metadata must be authenticated before it is used.
public enum ProviderMetadataPolicy: String, Hashable, Codable, Sendable {
    case authenticatedOnly
}

/// A provider URL accepted by the Domain contract. It does not establish trust in the operator.
public struct ProviderEndpoint: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let url: URL

    public init(url: URL) throws {
        guard let components = URLComponents(string: url.absoluteString),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "wss",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil else {
            throw AnisetteContractFailure.invalidInput()
        }
        self.url = url
    }

    public var description: String { "ProviderEndpoint(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderConsent: Hashable, Sendable {
    case notGranted
    /// The decision identifier is an audit reference; the M04 owner still validates its live,
    /// attempt-bound decision record before committing a configuration change.
    case approved(DecisionID)
}

/// A configuration candidate is tied to the exact active scope/revision. It is a value only;
/// configure implementations perform the compare-and-swap, commit and invalidation effects.
public struct ProviderConfiguration: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: ProviderScope
    public let mode: AnisetteProviderMode
    public let endpoint: ProviderEndpoint
    public let metadataPolicy: ProviderMetadataPolicy
    public let headerOverrides: ProviderHeaderOverrides
    public let consent: ProviderConsent
    public let deadline: MonotonicDeadline

    public init(
        scope: ProviderScope,
        mode: AnisetteProviderMode,
        endpoint: ProviderEndpoint,
        metadataPolicy: ProviderMetadataPolicy,
        headerOverrides: ProviderHeaderOverrides,
        consent: ProviderConsent,
        deadline: MonotonicDeadline
    ) throws {
        guard case .approved = consent else {
            throw AnisetteContractFailure.userRejected(scope: scope)
        }
        self.scope = scope
        self.mode = mode
        self.endpoint = endpoint
        self.metadataPolicy = metadataPolicy
        self.headerOverrides = headerOverrides
        self.consent = consent
        self.deadline = deadline
    }

    public func validate(currentScope: ProviderScope, at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AnisetteContractFailure.expired(scope: scope)
        }
        try scope.validate(currentScope: currentScope)
    }

    public var description: String { "ProviderConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Requested Anisette material for one account or login attempt and one provider revision.
public struct AnisetteRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: ProviderScope
    public let purpose: AnisettePurpose
    public let deadline: MonotonicDeadline

    public init(
        operation: OperationIdentity,
        scope: ProviderScope,
        purpose: AnisettePurpose,
        deadline: MonotonicDeadline
    ) throws {
        try scope.validate(operation: operation)
        self.operation = operation
        self.scope = scope
        self.purpose = purpose
        self.deadline = deadline
    }

    public func validate(currentScope: ProviderScope, at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AnisetteContractFailure.expired(operation: operation, scope: scope)
        }
        try scope.validate(currentScope: currentScope, operation: operation)
    }

    public var description: String { "AnisetteRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// In-memory lease for exactly one Apple exchange. Implementations must drain borrowers before
/// clearing native or transport resources and must not serialize or cache the headers.
public struct AnisetteLease: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Opaque capability identity used only by the owning runtime to release this exact lease.
    /// It is not a provider identity, operation identity, or persistence key.
    public let leaseID: UUID
    public let operation: OperationIdentity
    public let scope: ProviderScope
    public let purpose: AnisettePurpose
    public let headers: AnisetteHeaders
    public let acquiredAt: MonotonicInstant
    public let deadline: MonotonicDeadline

    public init(
        request: AnisetteRequest,
        headers: AnisetteHeaders,
        acquiredAt: MonotonicInstant
    ) throws {
        try request.validate(currentScope: request.scope, at: acquiredAt)
        self.leaseID = UUID()
        self.operation = request.operation
        self.scope = request.scope
        self.purpose = request.purpose
        self.headers = headers
        self.acquiredAt = acquiredAt
        self.deadline = request.deadline
    }

    public func validate(
        request: AnisetteRequest,
        currentScope: ProviderScope,
        at now: MonotonicInstant
    ) throws {
        try request.validate(currentScope: currentScope, at: now)
        guard operation == request.operation,
              scope == request.scope,
              purpose == request.purpose,
              deadline == request.deadline,
              acquiredAt <= now else {
            throw AnisetteContractFailure.stale(operation: operation, scope: scope)
        }
    }

    public var description: String { "AnisetteLease(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderInvalidation: String, Hashable, Codable, Sendable {
    case providerChanged
    case configurationChanged
    case headersChanged
    case libraryChanged
    case accountChanged
    case sessionExpired
    case corruptState
    case explicitReset
}

/// Explicit reset policy. Retention choices never authorize reuse across provider scopes.
public enum ADIRetention: String, Hashable, Codable, Sendable {
    case removeADIAndIdentifierKeepConfiguration
    case removeAllProviderState
    case retainLastGoodADIUntilReplacement
}

public struct ProviderStateRevision: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

public struct ProviderTransferCandidateRevision: Hashable, Codable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

public enum ADIProvisioningStatus: String, Hashable, Codable, Sendable {
    case unprovisioned
    case provisioning
    case ready
    case quarantined
}

/// Read-only ENT-04 state projection. Secret material is represented only by M17 references;
/// OTP/MID exchange headers are intentionally absent and cannot become durable snapshot fields.
public struct ProviderStateSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let stateID: ProviderStateID
    public let scope: ProviderScope
    public let revision: ProviderStateRevision
    public let provisioningStatus: ADIProvisioningStatus
    public let adiIdentifierReference: SecretRef?
    public let adiBlobReference: SecretRef?
    public let libraryManifestDigest: SHA256Digest?
    public let protectedGenerations: ContextGenerations

    public init(
        stateID: ProviderStateID,
        scope: ProviderScope,
        revision: ProviderStateRevision,
        provisioningStatus: ADIProvisioningStatus,
        adiIdentifierReference: SecretRef?,
        adiBlobReference: SecretRef?,
        libraryManifestDigest: SHA256Digest?,
        protectedGenerations: ContextGenerations
    ) throws {
        if let adiIdentifierReference {
            try scope.validate(adiIdentifierReference, generations: protectedGenerations)
        }
        if let adiBlobReference {
            try scope.validate(adiBlobReference, generations: protectedGenerations)
        }
        if provisioningStatus == .ready && adiBlobReference == nil {
            throw AnisetteContractFailure.invalidInput(scope: scope)
        }
        self.stateID = stateID
        self.scope = scope
        self.revision = revision
        self.provisioningStatus = provisioningStatus
        self.adiIdentifierReference = adiIdentifierReference
        self.adiBlobReference = adiBlobReference
        self.libraryManifestDigest = libraryManifestDigest
        self.protectedGenerations = protectedGenerations
    }

    /// Quarantined or in-progress bytes remain metadata only and are never offered as usable ADI.
    public var usableADIReference: SecretRef? {
        provisioningStatus == .ready ? adiBlobReference : nil
    }

    public func validate(currentScope: ProviderScope) throws {
        try scope.validate(currentScope: currentScope)
    }

    public var description: String { "ProviderStateSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// A scoped transfer proposal with opaque source references and destination CAS state. It has no
/// decoded ADI bytes, headers, endpoint credentials, or authority to commit the transfer.
public struct AnisetteTransferCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let revision: ProviderTransferCandidateRevision
    public let operation: OperationIdentity
    public let source: ProviderStateSnapshot
    public let destinationScope: ProviderScope
    public let expectedDestinationRevision: ProviderStateRevision?
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        revision: ProviderTransferCandidateRevision,
        operation: OperationIdentity,
        source: ProviderStateSnapshot,
        destinationScope: ProviderScope,
        expectedDestinationRevision: ProviderStateRevision?,
        deadline: MonotonicDeadline
    ) throws {
        try source.scope.validate(operation: operation)
        try destinationScope.validate(operation: operation)
        guard source.usableADIReference != nil else {
            throw AnisetteContractFailure.invalidInput(operation: operation, scope: source.scope)
        }
        self.id = id
        self.revision = revision
        self.operation = operation
        self.source = source
        self.destinationScope = destinationScope
        self.expectedDestinationRevision = expectedDestinationRevision
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        guard !deadline.isExpired(at: now) else {
            throw AnisetteContractFailure.expired(operation: operation, scope: source.scope)
        }
        try source.scope.validate(operation: operation)
        try destinationScope.validate(operation: operation)
        guard source.usableADIReference != nil else {
            throw AnisetteContractFailure.stale(operation: operation, scope: source.scope)
        }
    }

    public var description: String { "AnisetteTransferCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// M04-authorized, staged provider metadata for M17 compare-and-swap persistence. This value holds
/// references and expected revisions only; possession alone is not storage or transfer authority.
public struct OwnerApprovedProviderBatch: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let approvalID: DecisionID
    public let candidateID: UUID
    public let candidateRevision: ProviderTransferCandidateRevision
    public let operation: OperationIdentity
    public let source: ProviderStateSnapshot
    /// Exact M04-issued state that will become visible for the destination provider scope.
    public let destinationState: ProviderStateSnapshot
    public let destinationScope: ProviderScope
    public let expectedDestinationRevision: ProviderStateRevision?
    public let stagedAt: MonotonicInstant
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        approvalID: DecisionID,
        candidate: AnisetteTransferCandidate,
        destinationState: ProviderStateSnapshot,
        stagedAt: MonotonicInstant
    ) throws {
        try candidate.validate(at: stagedAt)
        try Self.validateDestinationState(
            destinationState,
            scope: candidate.destinationScope,
            expectedRevision: candidate.expectedDestinationRevision,
            operation: candidate.operation
        )
        self.id = id
        self.approvalID = approvalID
        self.candidateID = candidate.id
        self.candidateRevision = candidate.revision
        self.operation = candidate.operation
        self.source = candidate.source
        self.destinationState = destinationState
        self.destinationScope = candidate.destinationScope
        self.expectedDestinationRevision = candidate.expectedDestinationRevision
        self.stagedAt = stagedAt
        self.deadline = candidate.deadline
    }

    public func validate(candidate: AnisetteTransferCandidate, at now: MonotonicInstant) throws {
        try candidate.validate(at: now)
        try validate(at: now)
        guard candidateID == candidate.id,
              candidateRevision == candidate.revision,
              operation == candidate.operation,
              source == candidate.source,
              destinationState.scope == candidate.destinationScope,
              destinationScope == candidate.destinationScope,
              expectedDestinationRevision == candidate.expectedDestinationRevision,
              deadline == candidate.deadline,
              stagedAt <= now else {
            throw AnisetteContractFailure.stale(operation: operation, scope: source.scope)
        }
    }

    /// Revalidates the owner-issued destination projection at the M17 promotion boundary.
    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw AnisetteContractFailure.cancelled(operation: operation, scope: source.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw AnisetteContractFailure.expired(operation: operation, scope: source.scope)
        }
        guard stagedAt <= now else {
            throw AnisetteContractFailure.stale(operation: operation, scope: source.scope)
        }
        try source.scope.validate(operation: operation)
        try destinationScope.validate(operation: operation)
        try Self.validateDestinationState(
            destinationState,
            scope: destinationScope,
            expectedRevision: expectedDestinationRevision,
            operation: operation
        )
    }

    private static func validateDestinationState(
        _ state: ProviderStateSnapshot,
        scope: ProviderScope,
        expectedRevision: ProviderStateRevision?,
        operation: OperationIdentity
    ) throws {
        let (nextRevision, overflow) = (expectedRevision?.rawValue ?? 0).addingReportingOverflow(1)
        guard !overflow,
              state.scope == scope,
              state.revision.rawValue == nextRevision else {
            throw AnisetteContractFailure.stale(operation: operation, scope: scope)
        }
    }

    public var description: String { "OwnerApprovedProviderBatch(<redacted>)" }
    public var debugDescription: String { description }
}

/// M04's Domain boundary. Implementations are injected; this contract performs no networking,
/// persistence, user interaction, native calls, or provider selection. Implementations must check
/// cancellation and the frozen scope/revision/generation before each effect and after each await.
/// Domain failures cross the boundary as redacted Failure values; raw transport and native errors
/// are normalized by the owning adapter.
public protocol AnisettePort: AnisettePreparationPort {
    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease
    func configure(_ candidate: ProviderConfiguration) async throws -> ProviderRevision
    func invalidate(_ scope: ProviderScope, reason: ProviderInvalidation) async
    func stageTransfer(_ candidate: AnisetteTransferCandidate) async throws -> OwnerApprovedProviderBatch
    func reset(_ scope: ProviderScope, retention: ADIRetention) async throws
}

/// Existing acquisition/transfer adapters without the M04 preparation authority fail closed.
public extension AnisettePort {
    func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        throw AnisetteContractFailure.unavailable()
    }

    func refreshRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryObservation {
        throw AnisetteContractFailure.unavailable()
    }

    func providerStatus(for scope: ProviderScope, selection: AnisetteSelection) async throws -> ProviderRuntimeStatus? {
        nil
    }

    func previewTransition(_ intent: ProviderTransitionIntent) async throws -> ProviderTransitionPreview {
        throw AnisetteContractFailure.unavailable(operation: intent.operation, scope: intent.scope)
    }

    func submitTransition(_ preview: ProviderTransitionPreview, interaction: InteractionPolicy) async throws -> ProviderTransitionState {
        throw AnisetteContractFailure.unavailable(operation: preview.intent.operation, scope: preview.intent.scope)
    }

    func transitionState(id: UUID) async -> ProviderTransitionState? { nil }

    func release(_ lease: AnisetteLease) async throws {
        throw AnisetteContractFailure.unavailable(operation: lease.operation, scope: lease.scope)
    }

    func reconcileLeaseRelease(_ leaseID: UUID) async throws {
        throw AnisetteContractFailure.unavailable()
    }

    func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        throw AnisetteContractFailure.unavailable(operation: request.operation, scope: request.scope)
    }
}

enum AnisetteContractFailure {
    static func unavailable(operation: OperationIdentity? = nil, scope: ProviderScope? = nil) -> Failure {
        make(code: .unavailable, retry: .newAttempt, recovery: .none, operation: operation, scope: scope)
    }

    static func invalidInput(
        operation: OperationIdentity? = nil,
        scope: ProviderScope? = nil
    ) -> Failure {
        make(
            code: .invalidInput,
            retry: .never,
            recovery: .none,
            operation: operation,
            scope: scope
        )
    }

    static func stale(
        operation: OperationIdentity? = nil,
        scope: ProviderScope? = nil
    ) -> Failure {
        make(
            code: .staleGeneration,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(
        operation: OperationIdentity? = nil,
        scope: ProviderScope? = nil
    ) -> Failure {
        make(
            code: .deadlineExceeded,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(
        operation: OperationIdentity? = nil,
        scope: ProviderScope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .cancellation,
                code: .cancelled,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: try? scope?.protectedStorageScope()
        )
    }

    static func userRejected(scope: ProviderScope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .userInteraction,
                code: .userRejected,
                phase: .awaitingDecision,
                retry: .userAction,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            scope: try? scope.protectedStorageScope()
        )
    }

    private static func make(
        code: FailureCode,
        retry: RetryDisposition,
        recovery: RecoveryAction,
        operation: OperationIdentity?,
        scope: ProviderScope?
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authentication,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: recovery
            ),
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope.flatMap { try? $0.protectedStorageScope() }
        )
    }
}
