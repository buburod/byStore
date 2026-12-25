import Foundation

private enum ConfigurationContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .configuration,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        context: FrozenContext? = nil,
        scope: SettingScope? = nil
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
            operationID: context?.operationID,
            scope: scope?.identity ?? context?.scope
        )
    }

    static func invalid(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, context: context, scope: scope)
    }

    static func stale(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .configuration,
            retry: .newAttempt,
            recovery: .repairConfiguration,
            context: context,
            scope: scope
        )
    }

    static func expired(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context,
            scope: scope
        )
    }

    static func cancelled(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context,
            scope: scope
        )
    }

    static func unauthorized(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .userRejected,
            domain: .authorization,
            retry: .userAction,
            recovery: .none,
            context: context,
            scope: scope
        )
    }

    static func persistence(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .persistenceFailure,
            domain: .persistence,
            phase: .committing,
            certainty: .unavailable,
            retry: .newAttempt,
            recovery: .repairConfiguration,
            context: context,
            scope: scope
        )
    }
}

/// A stable SET-### key. Concrete setting leaves, defaults and aliases belong to their owner tasks.
public struct SettingID: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumValue = 999

    public let rawValue: String

    public init(_ rawValue: String) throws {
        let suffix = rawValue.dropFirst(4)
        guard rawValue.utf8.count == 7,
              rawValue.hasPrefix("SET-"),
              suffix.count == 3,
              suffix.allSatisfy(\.isNumber),
              let number = Int(suffix),
              (1...Self.maximumValue).contains(number) else {
            throw ConfigurationContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
    public var debugDescription: String { description }
}

/// Owners and writers refer to the accepted M01–M18 module allocation.
public enum ConfigurationModule: String, CaseIterable, Codable, Hashable, Sendable {
    case application = "M01"
    case configuration = "M02"
    case accounts = "M03"
    case anisette = "M04"
    case developerPortal = "M05"
    case signingIdentities = "M06"
    case provisioning = "M07"
    case artifacts = "M08"
    case sourcesAndCatalog = "M09"
    case deviceConnectivity = "M10"
    case operations = "M11"
    case dataTransfer = "M12"
    case jit = "M13"
    case background = "M14"
    case notifications = "M15"
    case widgets = "M16"
    case persistenceSecurity = "M17"
    case diagnostics = "M18"
}

/// Durable setting scope kinds accepted by CON-M02. Session and OS-owned values are excluded.
public enum SettingScopeKind: String, CaseIterable, Codable, Hashable, Sendable {
    case global
    case account
    case accountProvider
    case team
    case device
    case application
    case source
}

/// A configuration key scope. The shared `Scope` remains the identity source; provider identity
/// is an additional qualifier for the accepted account+provider setting family.
public struct SettingScope: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: Scope
    public let providerID: ProviderID?
    public let kind: SettingScopeKind

    public var scope: Scope { identity }

    public init(identity: Scope, providerID: ProviderID? = nil) throws {
        let accountOnly = identity.teamID == nil
            && identity.deviceID == nil
            && identity.appID == nil
            && identity.sourceID == nil

        let kind: SettingScopeKind
        if let providerID {
            let providerName = providerID.rawValue
            guard identity.accountID != nil,
                  accountOnly,
                  !providerName.isEmpty,
                  providerName.utf8.count <= 128,
                  !providerName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ConfigurationContractFailure.invalid()
            }
            kind = .accountProvider
        } else if identity.appID != nil {
            kind = .application
        } else if identity.teamID != nil {
            guard identity.accountID != nil,
                  identity.deviceID == nil,
                  identity.sourceID == nil else {
                throw ConfigurationContractFailure.invalid()
            }
            kind = .team
        } else if identity.deviceID != nil {
            guard identity.accountID == nil, identity.sourceID == nil else {
                throw ConfigurationContractFailure.invalid()
            }
            kind = .device
        } else if identity.sourceID != nil {
            guard identity.accountID == nil, identity.deviceID == nil else {
                throw ConfigurationContractFailure.invalid()
            }
            kind = .source
        } else if identity.accountID != nil {
            kind = .account
        } else {
            kind = .global
        }

        self.identity = identity
        self.providerID = providerID
        self.kind = kind
    }

    public init(
        installationID: InstallationID,
        accountID: AccountID? = nil,
        teamID: AppleTeamID? = nil,
        deviceID: DeviceID? = nil,
        appID: ApplicationScopeID? = nil,
        sourceID: SourceID? = nil,
        providerID: ProviderID? = nil
    ) throws {
        let identity = try Scope(
            installationID: installationID,
            accountID: accountID,
            teamID: teamID,
            deviceID: deviceID,
            appID: appID,
            sourceID: sourceID
        )
        try self.init(identity: identity, providerID: providerID)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let identity = try container.decode(Scope.self, forKey: .identity)
        let providerID = try container.decodeIfPresent(ProviderID.self, forKey: .providerID)
        do {
            try self.init(identity: identity, providerID: providerID)
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .identity,
                in: container,
                debugDescription: "Invalid durable configuration scope."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identity, forKey: .identity)
        try container.encodeIfPresent(providerID, forKey: .providerID)
    }

    private enum CodingKeys: String, CodingKey {
        case identity
        case providerID
    }

    public var description: String { "SettingScope(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingValueKind: String, CaseIterable, Codable, Hashable, Sendable {
    case boolean
    case integer
    case decimal
    case string
    case date
    case stringList
    case stringMap
}

public struct SettingMapEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumKeyBytes = 128
    public static let maximumValueBytes = 4_096

    public let key: String
    public let value: String

    public init(key: String, value: String) throws {
        guard !key.isEmpty,
              key.utf8.count <= Self.maximumKeyBytes,
              key.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).contains($0)
              }),
              value.utf8.count <= Self.maximumValueBytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "SettingMapEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded typed string map used by settings whose accepted schema is map-shaped.
public struct SettingStringMap: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The storage envelope supports the largest accepted settings map. Individual descriptors
    /// retain their narrower contracts (for example M04's 128-entry/64-KiB header allowlist).
    public static let maximumEntries = 4_096
    public static let maximumUTF8Bytes = 512_000

    public let entries: [SettingMapEntry]

    public init(entries: [SettingMapEntry]) throws {
        // Reject oversized input before deriving case-folded keys or other auxiliary data.
        guard entries.count <= Self.maximumEntries else {
            throw ConfigurationContractFailure.invalid()
        }
        let canonicalKeys = entries.map { $0.key.lowercased() }
        let byteCount = entries.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        guard Set(canonicalKeys).count == entries.count,
              byteCount <= Self.maximumUTF8Bytes else {
            throw ConfigurationContractFailure.invalid()
        }
        self.entries = entries.sorted { $0.key < $1.key }
    }

    public var description: String { "SettingStringMap(<redacted>)" }
    public var debugDescription: String { description }
}

/// Typed configuration data. It intentionally is not Codable: secrets and unvalidated imported
/// payloads cannot cross this public value boundary through synthesized serialization.
public struct SettingValue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumStringBytes = 4_096
    public static let maximumListCount = 256

    private enum Storage: Hashable, Sendable {
        case boolean(Bool)
        case integer(Int64)
        case decimal(Double)
        case string(String)
        case date(Date)
        case stringList([String])
        case stringMap(SettingStringMap)
    }

    private let storage: Storage

    public var kind: SettingValueKind {
        switch storage {
        case .boolean: .boolean
        case .integer: .integer
        case .decimal: .decimal
        case .string: .string
        case .date: .date
        case .stringList: .stringList
        case .stringMap: .stringMap
        }
    }

    public init(boolean: Bool) { storage = .boolean(boolean) }
    public init(integer: Int64) { storage = .integer(integer) }

    public init(decimal: Double) throws {
        guard decimal.isFinite else { throw ConfigurationContractFailure.invalid() }
        storage = .decimal(decimal)
    }

    public init(string: String) throws {
        guard string.utf8.count <= Self.maximumStringBytes,
              !string.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationContractFailure.invalid()
        }
        storage = .string(string)
    }

    public init(date: Date) throws {
        guard date.timeIntervalSinceReferenceDate.isFinite else {
            throw ConfigurationContractFailure.invalid()
        }
        storage = .date(date)
    }

    public init(stringList: [String]) throws {
        guard stringList.count <= Self.maximumListCount,
              stringList.allSatisfy({
                  $0.utf8.count <= Self.maximumStringBytes
                      && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else {
            throw ConfigurationContractFailure.invalid()
        }
        storage = .stringList(stringList)
    }

    public init(stringMap: SettingStringMap) { storage = .stringMap(stringMap) }

    public var booleanValue: Bool? {
        guard case .boolean(let value) = storage else { return nil }
        return value
    }

    public var integerValue: Int64? {
        guard case .integer(let value) = storage else { return nil }
        return value
    }

    public var decimalValue: Double? {
        guard case .decimal(let value) = storage else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case .string(let value) = storage else { return nil }
        return value
    }

    public var dateValue: Date? {
        guard case .date(let value) = storage else { return nil }
        return value
    }

    public var stringListValue: [String]? {
        guard case .stringList(let value) = storage else { return nil }
        return value
    }

    public var stringMapValue: SettingStringMap? {
        guard case .stringMap(let value) = storage else { return nil }
        return value
    }

    var boundedUTF8ByteCount: Int {
        switch storage {
        case .boolean:
            1
        case .integer, .decimal, .date:
            MemoryLayout<UInt64>.size
        case .string(let value):
            value.utf8.count
        case .stringList(let values):
            values.reduce(0) { $0 + $1.utf8.count }
        case .stringMap(let map):
            map.entries.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        }
    }

    public var description: String { "SettingValue(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationDefault: Hashable, Sendable {
    case absent
    case value(SettingValue)
}

public enum ConfigurationMigrationPolicy: String, CaseIterable, Codable, Hashable, Sendable {
    case none
    case versionedRevalidation
    case explicitAliasMapping
    case ownerReconstruction
    case quarantineUnknown
}

public enum ConfigurationEffect: String, CaseIterable, Codable, Hashable, Sendable {
    case none
    case nextOperation
    case invalidateGeneration
    case applyLive
    case drainOwnerWork
    case restartOwnerService
    case reprobeReadiness
    case ownerManaged
}

public enum ConfigurationTransitionRequirement: String, CaseIterable, Codable, Hashable, Sendable {
    case none
    case drain
    case restart
    case reprobe
    case drainRestartReprobe
}

/// Generic schema contract for future owner-registered SET leaves; it contains no concrete setting.
public struct SettingDefinition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumAllowedValues = 256

    public let id: SettingID
    public let valueKind: SettingValueKind
    public let defaultValue: ConfigurationDefault
    public let allowedValues: [SettingValue]?
    public let businessOwner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scopes: Set<SettingScopeKind>
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let transition: ConfigurationTransitionRequirement
    public let requiresExplicitAuthorization: Bool
    /// Scopes where adding or removing an explicit row changes consumer semantics even when its
    /// value equals the descriptor default (for example an override that otherwise inherits).
    public let presenceSensitiveScopes: Set<SettingScopeKind>

    public init(
        id: SettingID,
        valueKind: SettingValueKind,
        defaultValue: ConfigurationDefault = .absent,
        allowedValues: [SettingValue]? = nil,
        businessOwner: ConfigurationModule,
        writer: ConfigurationModule = .configuration,
        scopes: Set<SettingScopeKind>,
        migration: ConfigurationMigrationPolicy,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement,
        requiresExplicitAuthorization: Bool = true,
        presenceSensitiveScopes: Set<SettingScopeKind> = []
    ) throws {
        let defaultMatches: Bool
        switch defaultValue {
        case .absent:
            defaultMatches = true
        case .value(let value):
            defaultMatches = value.kind == valueKind
                && (allowedValues == nil || allowedValues?.contains(value) == true)
        }
        let allowedValuesMatch = allowedValues.map { values in
            values.count <= Self.maximumAllowedValues
                && !values.isEmpty
                && Set(values).count == values.count
                && values.allSatisfy { $0.kind == valueKind }
        } ?? true

        guard !scopes.isEmpty,
              scopes.count <= SettingScopeKind.allCases.count,
              presenceSensitiveScopes.isSubset(of: scopes),
              defaultMatches,
              allowedValuesMatch else {
            throw ConfigurationContractFailure.invalid()
        }
        self.id = id
        self.valueKind = valueKind
        self.defaultValue = defaultValue
        self.allowedValues = allowedValues
        self.businessOwner = businessOwner
        self.writer = writer
        self.scopes = scopes
        self.migration = migration
        self.effect = effect
        self.transition = transition
        self.requiresExplicitAuthorization = requiresExplicitAuthorization
        self.presenceSensitiveScopes = presenceSensitiveScopes
    }

    public func accepts(_ change: SettingChange) -> ConfigurationValidationIssueCode? {
        guard change.identity.id == id else { return .unknownSetting }
        guard writer == .configuration else { return .wrongWriter }
        guard scopes.contains(change.identity.scope.kind) else { return .wrongScope }
        if case .set(let value) = change.action {
            guard value.kind == valueKind else { return .wrongValueType }
            if let allowedValues, !allowedValues.contains(value) { return .valueNotAllowed }
        }
        return nil
    }

    public var description: String { "SettingDefinition(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SettingIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: SettingID
    public let scope: SettingScope

    public init(id: SettingID, scope: SettingScope) {
        self.id = id
        self.scope = scope
    }

    public var description: String { "SettingIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ConfigurationSetting: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: SettingIdentity
    public let value: SettingValue
    public let businessOwner: ConfigurationModule

    public init(identity: SettingIdentity, value: SettingValue, businessOwner: ConfigurationModule) {
        self.identity = identity
        self.value = value
        self.businessOwner = businessOwner
    }

    public var description: String { "ConfigurationSetting(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ConfigurationCompatibilityEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumKeyBytes = 256

    public let legacyKey: String
    public let value: SettingValue

    public init(legacyKey: String, value: SettingValue) throws {
        guard !legacyKey.isEmpty,
              legacyKey.utf8.count <= Self.maximumKeyBytes,
              !legacyKey.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ConfigurationContractFailure.invalid()
        }
        self.legacyKey = legacyKey
        self.value = value
    }

    public var description: String { "ConfigurationCompatibilityEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable validated settings at one scoped schema revision. Compatibility values are inert
/// and never participate in normal setting lookup or change application.
public struct ConfigSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumSettings = 512
    public static let maximumCompatibilityEntries = 256
    /// Aggregate byte budget for inert legacy compatibility data retained with a snapshot or
    /// reconstructed by an owner migration.
    static let maximumCompatibilityBytes = 65_536

    public let id: ConfigSnapshotID
    public let scope: SettingScope
    public let settings: [ConfigurationSetting]
    public let compatibilityEntries: [ConfigurationCompatibilityEntry]
    /// M01-owned P01 launch/restoration metadata. It is carried only by the installation-global
    /// snapshot and is never part of preference lookup, CFG import/export, or setting effects.
    public let applicationLaunchState: M01LaunchState?
    /// Installation-global typed M04 provider preference rows. A non-global snapshot exposes none.
    public let providerRegistry: ProviderRegistrySnapshot?

    public var schemaVersion: UInt32 { id.schemaVersion }
    public var revision: ConfigurationRevision { id.revision }

    public init(
        id: ConfigSnapshotID,
        scope: SettingScope,
        settings: [ConfigurationSetting],
        compatibilityEntries: [ConfigurationCompatibilityEntry] = [],
        applicationLaunchState: M01LaunchState? = nil,
        providerRegistry: ProviderRegistrySnapshot? = nil
    ) throws {
        // Collection limits precede maps, sets and aggregate reductions over caller-provided rows.
        guard settings.count <= Self.maximumSettings,
              compatibilityEntries.count <= Self.maximumCompatibilityEntries else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        let settingIDs = settings.map(\.identity)
        let compatibilityKeys = compatibilityEntries.map { $0.legacyKey.lowercased() }
        let compatibilityBytes = compatibilityEntries.reduce(0) {
            $0 + $1.legacyKey.utf8.count + $1.value.boundedUTF8ByteCount
        }
        let settingBytes = settings.reduce(0) { $0 + $1.value.boundedUTF8ByteCount }
        let launchStateFitsScope = applicationLaunchState.map { state in
            scope.kind == .global
                && (state.lastGoodScope == nil
                    || state.lastGoodScope?.settingScope.identity.installationID == scope.identity.installationID)
        } ?? true
        guard id.schemaVersion > 0,
              id.scope == scope.identity,
              settingBytes <= 1_048_576,
              Set(settingIDs).count == settingIDs.count,
              settings.allSatisfy({ $0.identity.scope == scope }),
              Set(compatibilityKeys).count == compatibilityKeys.count,
              compatibilityBytes <= Self.maximumCompatibilityBytes,
              launchStateFitsScope,
              (scope.kind == .global || providerRegistry == nil) else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        self.id = id
        self.scope = scope
        self.settings = settings
        self.compatibilityEntries = compatibilityEntries
        self.applicationLaunchState = applicationLaunchState
        self.providerRegistry = scope.kind == .global ? (providerRegistry ?? .empty) : nil
    }

    public func setting(_ id: SettingID) -> ConfigurationSetting? {
        settings.first { $0.identity.id == id }
    }

    public var description: String { "ConfigSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingChangeAction: Hashable, Sendable {
    case set(SettingValue)
    /// Removing an override requests its accepted default; it does not assign a guessed value.
    case reset
}

public struct SettingChange: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: SettingIdentity
    public let action: SettingChangeAction

    public init(identity: SettingIdentity, action: SettingChangeAction) {
        self.identity = identity
        self.action = action
    }

    public static func set(_ value: SettingValue, for identity: SettingIdentity) -> Self {
        Self(identity: identity, action: .set(value))
    }

    public static func reset(_ identity: SettingIdentity) -> Self {
        Self(identity: identity, action: .reset)
    }

    public var description: String { "SettingChange(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationValidationIssueCode: String, CaseIterable, Codable, Hashable, Sendable {
    case unknownSetting
    case wrongWriter
    case wrongOwner
    case wrongScope
    case wrongValueType
    case valueNotAllowed
}

public struct ConfigurationValidationIssue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: ConfigurationValidationIssueCode
    public let settingID: SettingID

    public init(code: ConfigurationValidationIssueCode, settingID: SettingID) {
        self.code = code
        self.settingID = settingID
    }

    public var description: String { "ConfigurationValidationIssue(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationValidationStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case valid
    case invalid
}

/// A validation result is evidence about a candidate only; it is not a persistence receipt or
/// proof that a service adopted the candidate.
public struct ConfigurationValidation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let status: ConfigurationValidationStatus
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let proposedSnapshotID: ConfigSnapshotID?
    public let context: FrozenContext
    public let changes: [SettingChange]
    /// Candidate setting IDs whose validated effective value differs from the base snapshot.
    /// No-op edits may still advance the transaction revision without requiring an owner effect.
    public let effectiveChangeIDs: Set<SettingID>
    public let providerRegistryCandidate: ProviderRegistrySnapshot?
    /// A separately typed M01 P01 state candidate. It carries no setting effect and is committed
    /// atomically with the same installation-global immutable configuration revision.
    public let applicationLaunchStateCandidate: M01LaunchState?
    public let providerRegistryDiff: ProviderRegistryDiff?
    public let affectedOwners: Set<ConfigurationModule>
    public let effects: Set<ConfigurationEffect>
    public let transitions: Set<ConfigurationTransitionRequirement>
    public let requiresExplicitAuthorization: Bool
    public let issues: [ConfigurationValidationIssue]
    public let validatedAt: Date

    public var isValid: Bool { status == .valid && proposedSnapshotID != nil && issues.isEmpty }

    fileprivate init(
        status: ConfigurationValidationStatus,
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        proposedSnapshotID: ConfigSnapshotID?,
        context: FrozenContext,
        changes: [SettingChange],
        effectiveChangeIDs: Set<SettingID>,
        providerRegistryCandidate: ProviderRegistrySnapshot?,
        applicationLaunchStateCandidate: M01LaunchState?,
        providerRegistryDiff: ProviderRegistryDiff?,
        affectedOwners: Set<ConfigurationModule>,
        effects: Set<ConfigurationEffect>,
        transitions: Set<ConfigurationTransitionRequirement>,
        requiresExplicitAuthorization: Bool,
        issues: [ConfigurationValidationIssue],
        validatedAt: Date
    ) {
        self.status = status
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.proposedSnapshotID = proposedSnapshotID
        self.context = context
        self.changes = changes
        self.effectiveChangeIDs = effectiveChangeIDs
        self.providerRegistryCandidate = providerRegistryCandidate
        self.applicationLaunchStateCandidate = applicationLaunchStateCandidate
        self.providerRegistryDiff = providerRegistryDiff
        self.affectedOwners = affectedOwners
        self.effects = effects
        self.transitions = transitions
        self.requiresExplicitAuthorization = requiresExplicitAuthorization
        self.issues = issues
        self.validatedAt = validatedAt
    }

    public var description: String { "ConfigurationValidation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Candidate values are immutable and tied to the exact snapshot and frozen context they edit.
public struct ConfigDraft: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumChanges = 512

    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let context: FrozenContext
    public let changes: [SettingChange]
    /// `nil` means leave the registry unchanged; an explicit empty snapshot clears it.
    public let providerRegistry: ProviderRegistrySnapshot?
    /// `nil` means leave M01's private P01 launch state unchanged. This value is separate from
    /// SET-ID preferences and can be changed only in the installation-global configuration CAS.
    public let applicationLaunchState: M01LaunchState?

    public init(
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        context: FrozenContext,
        changes: [SettingChange],
        providerRegistry: ProviderRegistrySnapshot? = nil,
        applicationLaunchState: M01LaunchState? = nil
    ) throws {
        let identities = changes.map(\.identity)
        let launchStateFitsScope = applicationLaunchState.map { state in
            scope.kind == .global
                && (state.lastGoodScope == nil
                    || state.lastGoodScope?.settingScope.identity.installationID == scope.identity.installationID)
        } ?? true
        guard baseSnapshotID.schemaVersion > 0,
              baseSnapshotID.scope == scope.identity,
              context.scope == scope.identity,
              context.configurationRevision == baseSnapshotID.revision,
              (!changes.isEmpty || providerRegistry != nil || applicationLaunchState != nil),
              changes.count <= Self.maximumChanges,
              changes.allSatisfy({ $0.identity.scope == scope }),
              Set(identities).count == identities.count,
              providerRegistry == nil || scope.kind == .global,
              launchStateFitsScope else {
            throw ConfigurationContractFailure.invalid(context: context, scope: scope)
        }
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.context = context
        self.changes = changes
        self.providerRegistry = providerRegistry
        self.applicationLaunchState = applicationLaunchState
    }

    /// Pure whole-candidate validation. No active snapshot or revision is mutated on any path.
    public func validate(
        against current: ConfigSnapshot,
        definitions: [SettingID: SettingDefinition],
        expectedRevision: UInt64,
        currentGenerations: ContextGenerations,
        at now: Date
    ) throws -> ConfigurationValidation {
        if Task.isCancelled {
            throw ConfigurationContractFailure.cancelled(context: context, scope: scope)
        }
        guard !context.isExpired(at: now) else {
            throw ConfigurationContractFailure.expired(context: context, scope: scope)
        }
        guard current.scope == scope,
              current.id == baseSnapshotID,
              current.id.revision.rawValue == expectedRevision,
              context.scope == scope.identity,
              context.configurationRevision == current.id.revision,
              context.hasCurrentGenerations(currentGenerations) else {
            throw ConfigurationContractFailure.stale(context: context, scope: scope)
        }
        guard applicationLaunchState == nil
                || (scope.kind == .global && current.scope.kind == .global) else {
            throw ConfigurationContractFailure.invalid(context: context, scope: scope)
        }

        var issues: [ConfigurationValidationIssue] = []
        var owners: Set<ConfigurationModule> = []
        var effectiveChangeIDs: Set<SettingID> = []
        var effects: Set<ConfigurationEffect> = []
        var transitions: Set<ConfigurationTransitionRequirement> = []
        var authorizationRequired = false
        let registryDiff = providerRegistry.map {
            ProviderRegistryDiff(from: current.providerRegistry ?? .empty, to: $0)
        }

        if providerRegistry != nil {
            guard scope.kind == .global, current.scope.kind == .global,
                  current.providerRegistry != nil else {
                throw ConfigurationContractFailure.invalid(context: context, scope: scope)
            }
            if registryDiff?.entries.isEmpty == false {
                owners.insert(.anisette)
                effects.insert(.applyLive)
                transitions.insert(.none)
            }
        }

        for change in changes {
            guard let definition = definitions[change.identity.id] else {
                issues.append(ConfigurationValidationIssue(code: .unknownSetting, settingID: change.identity.id))
                continue
            }
            if let issue = definition.accepts(change) {
                issues.append(ConfigurationValidationIssue(code: issue, settingID: change.identity.id))
                continue
            }
            if let existing = current.setting(change.identity.id),
               existing.businessOwner != definition.businessOwner {
                issues.append(ConfigurationValidationIssue(code: .wrongOwner, settingID: change.identity.id))
                continue
            }
            let defaultValue: SettingValue?
            if case .value(let value) = definition.defaultValue {
                defaultValue = value
            } else {
                defaultValue = nil
            }
            let currentSetting = current.setting(change.identity.id)
            let currentValue = currentSetting?.value ?? defaultValue
            let requestedValue: SettingValue?
            let requestedIsExplicit: Bool
            switch change.action {
            case .set(let value):
                requestedValue = value
                requestedIsExplicit = true
            case .reset:
                requestedValue = defaultValue
                requestedIsExplicit = false
            }
            let presenceChanged = definition.presenceSensitiveScopes.contains(scope.kind)
                && (currentSetting != nil) != requestedIsExplicit
            if currentValue != requestedValue || presenceChanged {
                effectiveChangeIDs.insert(change.identity.id)
                owners.insert(definition.businessOwner)
                effects.insert(definition.effect)
                transitions.insert(definition.transition)
            }
            authorizationRequired = authorizationRequired || definition.requiresExplicitAuthorization
        }

        guard issues.isEmpty else {
            return ConfigurationValidation(
                status: .invalid,
                scope: scope,
                baseSnapshotID: baseSnapshotID,
                proposedSnapshotID: nil,
                context: context,
                changes: changes,
                effectiveChangeIDs: effectiveChangeIDs,
                providerRegistryCandidate: nil,
                applicationLaunchStateCandidate: nil,
                providerRegistryDiff: nil,
                affectedOwners: owners,
                effects: effects,
                transitions: transitions,
                requiresExplicitAuthorization: authorizationRequired,
                issues: issues,
                validatedAt: now
            )
        }

        let nextRevision: ConfigurationRevision
        do {
            nextRevision = try current.id.revision.successor()
        } catch {
            throw ConfigurationContractFailure.make(
                .invariantViolation,
                context: context,
                scope: scope
            )
        }
        let proposedSnapshotID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: current.id.schemaVersion,
            revision: nextRevision
        )
        return ConfigurationValidation(
            status: .valid,
            scope: scope,
            baseSnapshotID: current.id,
            proposedSnapshotID: proposedSnapshotID,
            context: context,
            changes: changes,
            effectiveChangeIDs: effectiveChangeIDs,
            providerRegistryCandidate: providerRegistry,
            applicationLaunchStateCandidate: applicationLaunchState,
            providerRegistryDiff: registryDiff,
            affectedOwners: owners,
            effects: effects,
            transitions: transitions,
            requiresExplicitAuthorization: authorizationRequired,
            issues: [],
            validatedAt: now
        )
    }

    public var description: String { "ConfigDraft(<redacted>)" }
    public var debugDescription: String { description }
}

/// Untrusted import metadata. An artifact reference identifies bytes; it proves neither archive
/// verification nor installation, Apple trust, or safe configuration contents.
public struct ConfigurationImportCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let artifact: ArtifactRef
    public let targetScope: SettingScope
    public let registryFileName: String?
    public let coalescedRegistryRows: Int?

    public init(
        artifact: ArtifactRef, targetScope: SettingScope, registryFileName: String? = nil, coalescedRegistryRows: Int = 0
    ) throws {
        guard artifact.byteCount > 0, coalescedRegistryRows >= 0,
              registryFileName != nil || coalescedRegistryRows == 0 else {
            throw ConfigurationContractFailure.invalid(scope: targetScope)
        }
        if let registryFileName {
            guard targetScope.kind == .global, Self.validRegistryFileName(registryFileName) else {
                throw ConfigurationContractFailure.invalid(scope: targetScope)
            }
        }
        self.registryFileName = registryFileName
        self.coalescedRegistryRows = registryFileName == nil ? nil : coalescedRegistryRows
        self.artifact = artifact
        self.targetScope = targetScope
    }

    fileprivate static func validRegistryFileName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\\")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public var description: String { "ConfigurationImportCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded request to borrow an immutable configuration artifact from its original owner.
/// The request carries no path or bytes; the artifact owner remains responsible for proving the
/// protected backing resource and issuing a lease.
public struct ConfigurationArtifactReadRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumCandidateBytes: UInt64 = 1_048_576

    public let artifact: ArtifactRef
    public let operation: OperationIdentity
    public let scope: SettingScope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let maximumBytes: UInt64

    public init(
        artifact: ArtifactRef,
        operation: OperationIdentity,
        scope: SettingScope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        maximumBytes: UInt64 = Self.maximumCandidateBytes
    ) throws {
        guard artifact.byteCount > 0,
              artifact.byteCount <= Self.maximumCandidateBytes,
              maximumBytes > 0,
              maximumBytes <= Self.maximumCandidateBytes,
              artifact.byteCount <= maximumBytes else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        self.artifact = artifact
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
        self.maximumBytes = maximumBytes
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled {
            throw ConfigurationContractFailure.cancelled(scope: scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw ConfigurationContractFailure.expired(scope: scope)
        }
    }

    public var description: String { "ConfigurationArtifactReadRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// An owner-issued, bounded read lease. The protected file reference is the exact physical
/// identity that M17 can fence; it is never a path and does not expose bytes.
public struct ConfigurationArtifactLease: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let id: UUID
    public let artifact: ArtifactRef
    public let protectedFile: ProtectedFileReference
    public let operation: OperationIdentity
    public let scope: SettingScope
    public let generations: ContextGenerations
    public let artifactRevision: UInt64
    public let holderRevision: UInt64
    public let schemaVersion: UInt32
    public let deadline: MonotonicDeadline

    public init(
        id: UUID,
        artifact: ArtifactRef,
        protectedFile: ProtectedFileReference,
        operation: OperationIdentity,
        scope: SettingScope,
        generations: ContextGenerations,
        artifactRevision: UInt64,
        holderRevision: UInt64,
        schemaVersion: UInt32 = Self.currentSchemaVersion,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        guard id.uuidString != "00000000-0000-0000-0000-000000000000",
              artifact.byteCount == protectedFile.byteCount,
              artifact.id.digest.digest == protectedFile.digest,
              protectedFile.owner == .artifacts,
              protectedFile.scope == scope.identity,
              protectedFile.generations == generations,
              artifactRevision > 0,
              holderRevision > 0,
              schemaVersion == Self.currentSchemaVersion,
              !deadline.isExpired(at: now) else {
            throw ConfigurationContractFailure.invalid(context: nil, scope: scope)
        }
        self.id = id
        self.artifact = artifact
        self.protectedFile = protectedFile
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.artifactRevision = artifactRevision
        self.holderRevision = holderRevision
        self.schemaVersion = schemaVersion
        self.deadline = deadline
    }

    public func validate(
        request: ConfigurationArtifactReadRequest,
        at now: MonotonicInstant
    ) throws {
        try request.validate(at: now)
        guard artifact == request.artifact,
              operation == request.operation,
              scope == request.scope,
              generations == request.generations,
              artifact.byteCount <= request.maximumBytes,
              !deadline.isExpired(at: now) else {
            throw ConfigurationContractFailure.stale(scope: request.scope)
        }
    }

    public var description: String { "ConfigurationArtifactLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// The original artifact owner remains the authority for durable retention. A read lease or a
/// successful parse is not an implicit retention grant.
public enum ConfigurationRetentionAction: String, CaseIterable, Codable, Hashable, Sendable {
    case retain
    case release
}

public struct ConfigurationRetentionRequest: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let lease: ConfigurationArtifactLease
    public let action: ConfigurationRetentionAction
    public let operation: OperationIdentity
    public let scope: SettingScope
    public let generations: ContextGenerations

    public init(
        lease: ConfigurationArtifactLease,
        action: ConfigurationRetentionAction,
        operation: OperationIdentity,
        scope: SettingScope,
        generations: ContextGenerations
    ) throws {
        guard lease.operation == operation,
              lease.scope == scope,
              lease.generations == generations else {
            throw ConfigurationContractFailure.stale(scope: scope)
        }
        self.lease = lease
        self.action = action
        self.operation = operation
        self.scope = scope
        self.generations = generations
    }

    public var description: String { "ConfigurationRetentionRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// A durable, replay-resistant decision from the original artifact owner. Registration and
/// holder revisions make replacing an owner invalidate old decisions without deleting history.
public struct ConfigurationRetentionApproval: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: UUID
    public let action: ConfigurationRetentionAction
    public let artifactID: ArtifactID
    public let protectedFile: ProtectedFileReference
    public let operation: OperationIdentity
    public let scope: SettingScope
    public let generations: ContextGenerations
    public let artifactRevision: UInt64
    public let holderRevision: UInt64
    public let authorityRegistrationID: UUID
    public let authorityInstanceID: UUID
    public let authorityRevision: UInt64
    public let expiresAt: Date

    public init(
        id: UUID,
        request: ConfigurationRetentionRequest,
        authorityRegistrationID: UUID,
        authorityInstanceID: UUID,
        authorityRevision: UInt64,
        expiresAt: Date
    ) throws {
        guard id.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityRegistrationID.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityInstanceID.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityRevision > 0,
              expiresAt.timeIntervalSinceReferenceDate.isFinite,
              request.lease.deadline.instant.uptimeNanoseconds > 0 else {
            throw ConfigurationContractFailure.invalid(scope: request.scope)
        }
        self.id = id
        self.action = request.action
        self.artifactID = request.lease.artifact.id
        self.protectedFile = request.lease.protectedFile
        self.operation = request.operation
        self.scope = request.scope
        self.generations = request.generations
        self.artifactRevision = request.lease.artifactRevision
        self.holderRevision = request.lease.holderRevision
        self.authorityRegistrationID = authorityRegistrationID
        self.authorityInstanceID = authorityInstanceID
        self.authorityRevision = authorityRevision
        self.expiresAt = expiresAt
    }

    public func validate(
        for request: ConfigurationRetentionRequest,
        at now: Date
    ) throws {
        guard now < expiresAt,
              action == request.action,
              artifactID == request.lease.artifact.id,
              protectedFile == request.lease.protectedFile,
              operation == request.operation,
              scope == request.scope,
              generations == request.generations,
              artifactRevision == request.lease.artifactRevision,
              holderRevision == request.lease.holderRevision else {
            throw ConfigurationContractFailure.stale(scope: request.scope)
        }
    }

    public var description: String { "ConfigurationRetentionApproval(<redacted>)" }
    public var debugDescription: String { description }
}

/// Durable metadata retained by Configuration after an accepted import. It is a reference and
/// approval receipt only; protected bytes remain in the original owner's store.
public struct ConfigurationRetainedReference: Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public enum State: String, Codable, CaseIterable, Hashable, Sendable {
        case retained
        case released
    }

    public let id: UUID
    public let artifact: ArtifactRef
    public let protectedFile: ProtectedFileReference
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let artifactRevision: UInt64
    public let holderRevision: UInt64
    public let approvalID: UUID
    public let authorityRegistrationID: UUID
    public let authorityInstanceID: UUID
    public let authorityRevision: UInt64
    public let state: State
    public let registryFileName: String?

    private struct ArtifactCodingPayload: Codable {
        let id: ArtifactID
        let byteCount: UInt64
        let manifestID: ManifestID?
        let storageReferenceID: UUID
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case artifact
        case protectedFile
        case operation
        case scope
        case generations
        case artifactRevision
        case holderRevision
        case approvalID
        case authorityRegistrationID
        case authorityInstanceID
        case authorityRevision
        case state
        case registryFileName
    }

    private enum ArtifactCodingKeys: String, CodingKey {
        case id
        case byteCount
        case manifestID
        case storageReferenceID
    }

    public init(
        id: UUID,
        artifact: ArtifactRef,
        approval: ConfigurationRetentionApproval,
        scope: Scope,
        state: State = .retained,
        registryFileName: String? = nil
    ) throws {
        guard id.uuidString != "00000000-0000-0000-0000-000000000000",
              approval.action == .retain,
              approval.artifactID == artifact.id,
              approval.protectedFile.scope == scope,
              approval.scope.identity == scope,
              approval.generations == approval.protectedFile.generations else {
            throw ConfigurationContractFailure.make(.invalidInput)
        }
        if let registryFileName {
            guard try SettingScope(identity: scope).kind == .global,
                  ConfigurationImportCandidate.validRegistryFileName(registryFileName) else {
                throw ConfigurationContractFailure.make(.invalidInput)
            }
        }
        self.registryFileName = registryFileName
        self.id = id
        self.artifact = artifact
        self.protectedFile = approval.protectedFile
        self.operation = approval.operation
        self.scope = scope
        self.generations = approval.generations
        self.artifactRevision = approval.artifactRevision
        self.holderRevision = approval.holderRevision
        self.approvalID = approval.id
        self.authorityRegistrationID = approval.authorityRegistrationID
        self.authorityInstanceID = approval.authorityInstanceID
        self.authorityRevision = approval.authorityRevision
        self.state = state
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let artifactContainer = try container.nestedContainer(keyedBy: ArtifactCodingKeys.self, forKey: .artifact)
        let artifact = try ArtifactRef(
            id: artifactContainer.decode(ArtifactID.self, forKey: .id),
            byteCount: artifactContainer.decode(UInt64.self, forKey: .byteCount),
            manifestID: artifactContainer.decodeIfPresent(ManifestID.self, forKey: .manifestID),
            storageReferenceID: artifactContainer.decode(UUID.self, forKey: .storageReferenceID)
        )
        let id = try container.decode(UUID.self, forKey: .id)
        let protectedFile = try container.decode(ProtectedFileReference.self, forKey: .protectedFile)
        let operation = try container.decode(OperationIdentity.self, forKey: .operation)
        let scope = try container.decode(Scope.self, forKey: .scope)
        let generations = try container.decode(ContextGenerations.self, forKey: .generations)
        let artifactRevision = try container.decode(UInt64.self, forKey: .artifactRevision)
        let holderRevision = try container.decode(UInt64.self, forKey: .holderRevision)
        let approvalID = try container.decode(UUID.self, forKey: .approvalID)
        let authorityRegistrationID = try container.decode(UUID.self, forKey: .authorityRegistrationID)
        let authorityInstanceID = try container.decode(UUID.self, forKey: .authorityInstanceID)
        let authorityRevision = try container.decode(UInt64.self, forKey: .authorityRevision)
        let state = try container.decode(State.self, forKey: .state)
        let registryFileName = try container.decodeIfPresent(String.self, forKey: .registryFileName)
        if let registryFileName {
            guard try SettingScope(identity: scope).kind == .global,
                  ConfigurationImportCandidate.validRegistryFileName(registryFileName) else {
                throw ConfigurationContractFailure.make(.integrityFailure)
            }
        }
        self.registryFileName = registryFileName
        guard id.uuidString != "00000000-0000-0000-0000-000000000000",
              approvalID.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityRegistrationID.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityInstanceID.uuidString != "00000000-0000-0000-0000-000000000000",
              authorityRevision > 0,
              artifactRevision > 0,
              holderRevision > 0,
              protectedFile.owner == .artifacts,
              protectedFile.scope == scope,
              protectedFile.generations == generations,
              protectedFile.digest == artifact.id.digest.digest,
              protectedFile.byteCount == artifact.byteCount,
              operation == protectedFile.operation,
              generations == protectedFile.generations else {
            throw ConfigurationContractFailure.make(.integrityFailure)
        }
        self.id = id
        self.artifact = artifact
        self.protectedFile = protectedFile
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.artifactRevision = artifactRevision
        self.holderRevision = holderRevision
        self.approvalID = approvalID
        self.authorityRegistrationID = authorityRegistrationID
        self.authorityInstanceID = authorityInstanceID
        self.authorityRevision = authorityRevision
        self.state = state
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var artifactContainer = container.nestedContainer(keyedBy: ArtifactCodingKeys.self, forKey: .artifact)
        try artifactContainer.encode(artifact.id, forKey: .id)
        try artifactContainer.encode(artifact.byteCount, forKey: .byteCount)
        try artifactContainer.encodeIfPresent(artifact.manifestID, forKey: .manifestID)
        try artifactContainer.encode(artifact.storageReferenceID, forKey: .storageReferenceID)
        try container.encode(id, forKey: .id)
        try container.encode(protectedFile, forKey: .protectedFile)
        try container.encode(operation, forKey: .operation)
        try container.encode(scope, forKey: .scope)
        try container.encode(generations, forKey: .generations)
        try container.encode(artifactRevision, forKey: .artifactRevision)
        try container.encode(holderRevision, forKey: .holderRevision)
        try container.encode(approvalID, forKey: .approvalID)
        try container.encode(authorityRegistrationID, forKey: .authorityRegistrationID)
        try container.encode(authorityInstanceID, forKey: .authorityInstanceID)
        try container.encode(authorityRevision, forKey: .authorityRevision)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(registryFileName, forKey: .registryFileName)
    }

    public var description: String { "ConfigurationRetainedReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// The M08 artifact owner implements bounded protected reads. Configuration never receives a
/// path, descriptor or raw protected-file handle through this protocol.
public protocol ConfigurationArtifactReader: Sendable {
    func acquire(_ request: ConfigurationArtifactReadRequest) async throws -> ConfigurationArtifactLease
    func readCandidate(_ lease: ConfigurationArtifactLease) async throws -> ConfigurationCandidate
    /// Releases the temporary read lease. Failures are observable so the owner can retain and
    /// recover an expiring lease rather than silently leaking a borrow.
    func release(_ lease: ConfigurationArtifactLease) async throws
}

/// M08's bounded registry file capability. M02 verifies the exact digest and length before
/// parsing. Existing general configuration artifact readers remain independent.
public protocol ProviderRegistryArtifactReader: ConfigurationArtifactReader {
    func readProviderRegistryFile(_ lease: ConfigurationArtifactLease) async throws -> Data
}

/// Scoped extension of the existing M02 writer, including the selected M08 retention receipt.
public protocol ProviderRegistryConfigurationImporting: ConfigurationPort {
    func previewProviderRegistryFile(
        _ file: ArtifactRef, fileName: String, expected: ConfigSnapshotID,
        context: FrozenContext, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ChangePlan

    func selectedProviderRegistryFile(_ scope: SettingScope) async throws -> ConfigurationRetainedReference?
}

/// The original owner authorizes durable retention/release independently from parsing or read
/// acknowledgement. A missing authority is a typed unavailable result, never an approval.
public protocol ConfigurationRetentionAuthority: Sendable {
    func authorize(_ request: ConfigurationRetentionRequest) async throws -> ConfigurationRetentionApproval
    /// Abandons an approval only after the consumer has established that its mutation did not
    /// commit. Implementations must make this idempotent and report unresolved cleanup failures.
    func abandon(_ approval: ConfigurationRetentionApproval) async throws
}

/// Explicit, expiring approval bound to one preview plan and its exact scope/revisions/generations.
public struct ConfigurationChangeAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let planID: UUID
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let proposedSnapshotID: ConfigSnapshotID
    public let operationID: OperationID
    public let generations: ContextGenerations
    public let decisionID: DecisionID
    public let attemptID: AttemptID
    public let expiresAt: Date

    public init(
        plan: ChangePlan,
        request: DecisionRequest,
        answer: DecisionAnswer,
        validationContext: DecisionValidationContext,
        at now: MonotonicInstant,
        expiresAt: Date
    ) throws {
        guard plan.requiresExplicitAuthorization,
              expiresAt.timeIntervalSinceReferenceDate.isFinite,
              expiresAt <= plan.validation.context.deadline.instant,
              request.operationID == plan.validation.context.operationID,
              request.generations == plan.validation.context.generations,
              answer.choice == .approve else {
            throw ConfigurationContractFailure.unauthorized(
                context: plan.validation.context,
                scope: plan.scope
            )
        }
        do {
            guard try request.validate(answer, in: validationContext, at: now) == .approve else {
                throw ConfigurationContractFailure.unauthorized(
                    context: plan.validation.context,
                    scope: plan.scope
                )
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw ConfigurationContractFailure.unauthorized(
                context: plan.validation.context,
                scope: plan.scope
            )
        }

        planID = plan.id
        scope = plan.scope
        baseSnapshotID = plan.baseSnapshotID
        proposedSnapshotID = plan.proposedSnapshotID
        operationID = plan.validation.context.operationID
        generations = plan.validation.context.generations
        decisionID = request.id
        attemptID = answer.attemptID
        self.expiresAt = expiresAt
    }

    public func validate(for plan: ChangePlan, at now: Date) throws {
        guard !Task.isCancelled else {
            throw ConfigurationContractFailure.cancelled(context: plan.validation.context, scope: plan.scope)
        }
        guard now < expiresAt else {
            throw ConfigurationContractFailure.expired(context: plan.validation.context, scope: plan.scope)
        }
        guard plan.requiresExplicitAuthorization,
              plan.id == planID,
              plan.scope == scope,
              plan.baseSnapshotID == baseSnapshotID,
              plan.proposedSnapshotID == proposedSnapshotID,
              plan.validation.context.operationID == operationID,
              plan.validation.context.generations == generations else {
            throw ConfigurationContractFailure.stale(context: plan.validation.context, scope: plan.scope)
        }
    }

    public var description: String { "ConfigurationChangeAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// A validated preview. Committing it persists the saved snapshot; it does not execute the
/// listed owner effects or assert that affected services adopted the new revision.
public struct ChangePlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let proposedSnapshotID: ConfigSnapshotID
    public let validation: ConfigurationValidation
    public let importCandidate: ConfigurationImportCandidate?
    public let authorization: ConfigurationChangeAuthorization?

    public var providerRegistryCandidate: ProviderRegistrySnapshot? {
        validation.providerRegistryCandidate
    }

    public var providerRegistryDiff: ProviderRegistryDiff? {
        validation.providerRegistryDiff
    }

    public var scope: SettingScope { validation.scope }
    public var baseSnapshotID: ConfigSnapshotID { validation.baseSnapshotID }
    public var requiresExplicitAuthorization: Bool { validation.requiresExplicitAuthorization }
    public var isAuthorized: Bool { authorization != nil }

    public init(
        id: UUID,
        validation: ConfigurationValidation,
        importCandidate: ConfigurationImportCandidate? = nil
    ) throws {
        guard validation.isValid,
              let proposedSnapshotID = validation.proposedSnapshotID,
              importCandidate == nil || importCandidate?.targetScope == validation.scope else {
            throw ConfigurationContractFailure.invalid(context: validation.context, scope: validation.scope)
        }
        self.id = id
        self.proposedSnapshotID = proposedSnapshotID
        self.validation = validation
        self.importCandidate = importCandidate
        authorization = nil
    }

    private init(
        id: UUID,
        proposedSnapshotID: ConfigSnapshotID,
        validation: ConfigurationValidation,
        importCandidate: ConfigurationImportCandidate?,
        authorization: ConfigurationChangeAuthorization?
    ) {
        self.id = id
        self.proposedSnapshotID = proposedSnapshotID
        self.validation = validation
        self.importCandidate = importCandidate
        self.authorization = authorization
    }

    public func authorizing(
        _ authorization: ConfigurationChangeAuthorization,
        at now: Date
    ) throws -> ChangePlan {
        guard requiresExplicitAuthorization else {
            throw ConfigurationContractFailure.invalid(context: validation.context, scope: scope)
        }
        try authorization.validate(for: self, at: now)
        return ChangePlan(
            id: id,
            proposedSnapshotID: proposedSnapshotID,
            validation: validation,
            importCandidate: importCandidate,
            authorization: authorization
        )
    }

    public func validateForCommit(
        current: ConfigSnapshot,
        currentGenerations: ContextGenerations,
        at now: Date
    ) throws {
        if Task.isCancelled {
            throw ConfigurationContractFailure.cancelled(context: validation.context, scope: scope)
        }
        guard !validation.context.isExpired(at: now) else {
            throw ConfigurationContractFailure.expired(context: validation.context, scope: scope)
        }
        guard current.scope == scope,
              current.id == baseSnapshotID,
              currentGenerations == validation.context.generations else {
            throw ConfigurationContractFailure.stale(context: validation.context, scope: scope)
        }
        if requiresExplicitAuthorization {
            guard let authorization else {
                throw ConfigurationContractFailure.unauthorized(context: validation.context, scope: scope)
            }
            try authorization.validate(for: self, at: now)
        }
    }

    public var description: String { "ChangePlan(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationObservationPhase: String, CaseIterable, Codable, Hashable, Sendable {
    case saved
    case effectsPending
    case active
    case partiallyApplied
    case unknown
}

/// Owner observation distinguishes a durable saved revision from adoption by dependent services.
public struct ConfigurationObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: SettingScope
    public let snapshotID: ConfigSnapshotID
    public let sequence: EventSequence
    public let phase: ConfigurationObservationPhase
    public let activeRevision: ConfigurationRevision?
    public let effectCertainty: EffectCertainty

    public init(
        scope: SettingScope,
        snapshotID: ConfigSnapshotID,
        sequence: EventSequence,
        phase: ConfigurationObservationPhase,
        activeRevision: ConfigurationRevision? = nil,
        effectCertainty: EffectCertainty
    ) throws {
        let certaintyMatchesPhase: Bool
        switch phase {
        case .saved, .effectsPending, .active:
            certaintyMatchesPhase = effectCertainty == .confirmed
        case .partiallyApplied:
            certaintyMatchesPhase = effectCertainty == .partial
        case .unknown:
            certaintyMatchesPhase = effectCertainty == .unknown
        }
        let activeRevisionMatchesPhase: Bool
        switch phase {
        case .active:
            activeRevisionMatchesPhase = activeRevision == snapshotID.revision
        case .saved, .effectsPending, .partiallyApplied:
            activeRevisionMatchesPhase = activeRevision.map { $0.rawValue < snapshotID.revision.rawValue } ?? true
        case .unknown:
            activeRevisionMatchesPhase = activeRevision.map { $0.rawValue <= snapshotID.revision.rawValue } ?? true
        }
        guard snapshotID.scope == scope.identity,
              certaintyMatchesPhase,
              activeRevisionMatchesPhase else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.snapshotID = snapshotID
        self.sequence = sequence
        self.phase = phase
        self.activeRevision = activeRevision
        self.effectCertainty = effectCertainty
    }

    public var description: String { "ConfigurationObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Monotonic observation cursor. Duplicate, stale, cross-scope or regressing events are rejected.
public struct ConfigurationObservationCursor: Hashable, Sendable {
    public let scope: SettingScope
    public let snapshotID: ConfigSnapshotID
    public let sequence: EventSequence

    public init(scope: SettingScope, snapshotID: ConfigSnapshotID, sequence: EventSequence) throws {
        guard snapshotID.scope == scope.identity else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.snapshotID = snapshotID
        self.sequence = sequence
    }

    public func advancing(to observation: ConfigurationObservation) throws -> ConfigurationObservationCursor {
        guard observation.scope == scope,
              observation.snapshotID.revision.rawValue >= snapshotID.revision.rawValue,
              observation.snapshotID.schemaVersion >= snapshotID.schemaVersion,
              observation.sequence.rawValue > sequence.rawValue else {
            throw ConfigurationContractFailure.stale(scope: scope)
        }
        return try ConfigurationObservationCursor(
            scope: observation.scope,
            snapshotID: observation.snapshotID,
            sequence: observation.sequence
        )
    }
}

public enum ConfigurationMigrationOutcome: String, CaseIterable, Codable, Hashable, Sendable {
    case unchanged
    case migrated
    case defaultsApplied
    case valuesQuarantined
    case failed
}

/// Migration evidence carries counts and stable IDs only; invalid payloads remain inert/quarantined.
public struct ConfigurationMigrationEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let sourceSchemaVersion: UInt32
    public let targetSchemaVersion: UInt32
    public let outcome: ConfigurationMigrationOutcome
    public let migratedSettingIDs: [SettingID]
    public let defaultedCount: Int
    public let quarantinedCount: Int
    public let failureCode: FailureCode?

    public init(
        sourceSchemaVersion: UInt32,
        targetSchemaVersion: UInt32,
        outcome: ConfigurationMigrationOutcome,
        migratedSettingIDs: [SettingID] = [],
        defaultedCount: Int = 0,
        quarantinedCount: Int = 0,
        failureCode: FailureCode? = nil
    ) throws {
        let validVersions: Bool
        switch outcome {
        case .unchanged:
            validVersions = sourceSchemaVersion == targetSchemaVersion
        case .failed:
            validVersions = targetSchemaVersion > 0 && failureCode != nil
        default:
            validVersions = targetSchemaVersion > sourceSchemaVersion && targetSchemaVersion > 0
        }
        guard validVersions,
              migratedSettingIDs.count <= ConfigSnapshot.maximumSettings,
              Set(migratedSettingIDs).count == migratedSettingIDs.count,
              (0...ConfigSnapshot.maximumSettings).contains(defaultedCount),
              (0...ConfigSnapshot.maximumCompatibilityEntries).contains(quarantinedCount),
              (outcome == .failed) == (failureCode != nil) else {
            throw ConfigurationContractFailure.invalid()
        }
        self.sourceSchemaVersion = sourceSchemaVersion
        self.targetSchemaVersion = targetSchemaVersion
        self.outcome = outcome
        self.migratedSettingIDs = migratedSettingIDs
        self.defaultedCount = defaultedCount
        self.quarantinedCount = quarantinedCount
        self.failureCode = failureCode
    }

    public var description: String { "ConfigurationMigrationEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// Recovery retains the last-good revision and keeps cleanup failure distinct from the primary error.
public struct ConfigurationRecoveryEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: SettingScope
    public let lastGoodSnapshotID: ConfigSnapshotID
    public let candidateSnapshotID: ConfigSnapshotID?
    public let primaryFailure: Failure
    public let cleanupFailure: Failure?
    public let effectCertainty: EffectCertainty

    public init(
        scope: SettingScope,
        lastGoodSnapshotID: ConfigSnapshotID,
        candidateSnapshotID: ConfigSnapshotID? = nil,
        primaryFailure: Failure,
        cleanupFailure: Failure? = nil,
        effectCertainty: EffectCertainty
    ) throws {
        guard lastGoodSnapshotID.scope == scope.identity,
              candidateSnapshotID.map({ $0.scope == scope.identity }) ?? true,
              primaryFailure.domain == .configuration || primaryFailure.domain == .persistence else {
            throw ConfigurationContractFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.lastGoodSnapshotID = lastGoodSnapshotID
        self.candidateSnapshotID = candidateSnapshotID
        self.primaryFailure = primaryFailure
        self.cleanupFailure = cleanupFailure
        self.effectCertainty = effectCertainty
    }

    public var description: String { "ConfigurationRecoveryEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// Public M02 boundary. This port owns durable preference snapshots and revisions only; it does
/// not execute owner effects, import secrets, or treat ArtifactRef as verification/trust evidence.
/// Business-owner configuration boundary. Implementations serialize durable commits and retain
/// M17 storage mechanics behind this port. A commit persists the validated snapshot only; it does
/// not execute owner effects or claim that consumers adopted the new revision.
public protocol ConfigurationPort: Sendable {
    /// Returns an immutable snapshot for exactly this installation/account/team/device/app/source scope.
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot

    /// Observes the M02-authoritative sequence of fully validated, committed snapshots for one
    /// exact scope. The stream yields the current snapshot before later commits and never yields
    /// a candidate or an owner-effect result. Implementations without durable observation must
    /// fail closed rather than emulate it with polling.
    func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error>

    /// Validates a whole candidate against the expected revision and freezes a change plan.
    /// Preview never changes persisted or active configuration.
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan

    /// Persists an authorized plan with compare-and-swap semantics. Cancellation before durable
    /// commit must leave the last-good snapshot unchanged; after commit, return the committed
    /// snapshot even if observation is cancelled. Required owner effects remain separately observed.
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot

    /// Parses an untrusted artifact reference into a scoped preview plan. This operation does not
    /// imply byte verification, trust, persistence or activation.
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan
}

/// Older or read-only ConfigurationPort adapters remain source-compatible but cannot claim
/// continuous M02 observation unless they implement the authoritative stream.
public extension ConfigurationPort {
    func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        throw ConfigurationContractFailure.make(.unavailable, scope: scope)
    }
}
