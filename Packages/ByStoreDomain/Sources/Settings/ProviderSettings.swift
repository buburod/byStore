import CoreFoundation
import CryptoKit
import Foundation

private enum ProviderSettingsContractFailure {
    static func invalid() -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            )
        )
    }
}

/// A bounded legacy provider-setting entry. The value is never included in diagnostics or
/// migration metadata; unknown entries are returned by key only for the source owner to retain.
public struct ProviderLegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ProviderSettingsContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "ProviderLegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// SideStore's legacy defaults did not carry a schema marker. Versioned byStore input is accepted
/// only at the current version and is still validated through the complete CFG-v1 schema.
public enum ProviderSettingsSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Validated migration output for the M02-owned provider preference leaves that have an exact
/// scalar CFG-v1 representation. Settings are already bound to the exact global or account+provider
/// scope, but remain a candidate: M02 still validates and commits each immutable snapshot using its
/// current context, generation and revision.
public struct ProviderSettingsMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion = SettingSchema.v1Version

    public let schemaVersion: UInt32
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyKeys: [String]

    fileprivate init(settings: [ConfigurationSetting], unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.settings = settings
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "ProviderSettingsMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M04-owned private Anisette registry state. These values are not M02 preferences and are never
/// registered in the CFG-v1 user-setting schema.
public struct ProviderOwnerState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let importedFileName: String?
    public let lastDailySyncTimestamp: Double
    public let lastDailySyncSuccess: Bool
    public let lastFailureSyncTimestamp: Double

    public init(
        importedFileName: String?,
        lastDailySyncTimestamp: Double,
        lastDailySyncSuccess: Bool,
        lastFailureSyncTimestamp: Double,
        now: Date
    ) throws {
        let nowSeconds = now.timeIntervalSince1970
        guard nowSeconds.isFinite,
              nowSeconds >= 0,
              Self.isValidTimestamp(lastDailySyncTimestamp, noLaterThan: nowSeconds),
              Self.isValidTimestamp(lastFailureSyncTimestamp, noLaterThan: nowSeconds) else {
            throw ProviderSettingsContractFailure.invalid()
        }
        self.importedFileName = importedFileName
        self.lastDailySyncTimestamp = lastDailySyncTimestamp
        self.lastDailySyncSuccess = lastDailySyncSuccess
        self.lastFailureSyncTimestamp = lastFailureSyncTimestamp
    }

    public var description: String { "ProviderOwnerState(<redacted>)" }
    public var debugDescription: String { description }

    private static func isValidTimestamp(_ timestamp: Double, noLaterThan now: Double) -> Bool {
        timestamp.isFinite && timestamp >= 0 && timestamp <= now
    }
}

/// Deterministic owner-state reconstruction. It retains unknown key names only; unknown values
/// remain with the source owner and are not copied into the target M04 state.
public struct ProviderOwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let schemaVersion: UInt32
    public let state: ProviderOwnerState
    public let unconsumedLegacyKeys: [String]

    fileprivate init(state: ProviderOwnerState, unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.state = state
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "ProviderOwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M04's exact Anisette-setting allocation. M02-owned durable preferences and M04-owned internal
/// state deliberately have separate registries, writers, scopes, migration policies and effects.
/// SET-111–113 are a typed aggregate, not scalar descriptors; legacy JSON is handled by the
/// dedicated all-or-nothing importer below.
public enum ProviderSettings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let ownerStateSchemaVersion = ProviderOwnerStateMigration.currentSchemaVersion

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    /// M02's CFG-v1 provider preferences. All accepted-byStore override values are explicit;
    /// SET-068 is the ADR-015 safety override that disables local ADI until qualification passes.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let stringMap = try SettingStringMap(entries: [])
        let strings: (String) throws -> ConfigurationDefault = { .value(try SettingValue(string: $0)) }
        let boolean: (Bool) -> ConfigurationDefault = { .value(SettingValue(boolean: $0)) }

        return [
            try descriptor("SET-004", alias: "textServer", kind: .boolean,
                           upstreamDefault: boolean(false), allowedValues: booleans,
                           scope: .accountProvider, effect: .invalidateGeneration, transition: .drain),
            try descriptor("SET-007", alias: "textInputAnisetteURL", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .applyLive, transition: .none, constraint: .anisetteEndpoint, sensitive: true),
            try descriptor("SET-008", alias: "customAnisetteURL", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteEndpoint, sensitive: true),
            try descriptor("SET-009", alias: "menuAnisetteURL", kind: .string,
                           upstreamDefault: strings("https://ani.sidestore.io"), scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteEndpoint, sensitive: true),
            try descriptor("SET-010", alias: "menuAnisetteList", kind: .string,
                           upstreamDefault: strings("https://servers.sidestore.io/servers.json"), scope: .global,
                           effect: .nextOperation, transition: .none,
                           constraint: .anisetteEndpoint, sensitive: true),
            try descriptor("SET-011", alias: "menuAnisetteServersList", kind: .stringList,
                           upstreamDefault: .value(SettingValue(stringList: [])), scope: .accountProvider,
                           effect: .none, transition: .none, sensitive: true),
            try descriptor("SET-012", alias: "customAnisetteClientInfo", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteClientInfo, sensitive: true),
            try descriptor("SET-013", alias: "customAnisetteUserAgent", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteUserAgent, sensitive: true),
            try descriptor("SET-014", alias: "customAnisetteDeviceID", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteDeviceID, sensitive: true),
            try descriptor("SET-015", alias: "customAnisetteLocalUserID", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteLocalUserID, sensitive: true),
            try descriptor("SET-016", alias: "customAnisetteLocale", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteLocale, sensitive: true),
            try descriptor("SET-017", alias: "customAnisetteTimeZone", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteTimeZone, sensitive: true),
            try descriptor("SET-018", alias: "customAnisetteXcodeVersion", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteXcodeVersion, sensitive: true),
            try descriptor("SET-019", alias: "customAnisetteSerialNumber", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteSerialNumber, sensitive: true),
            try descriptor("SET-020", alias: "customAnisetteRoutingInfo", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteRoutingInfo, sensitive: true),
            try descriptor("SET-062", alias: "keepAnisetteDataAfterLogout", kind: .boolean,
                           upstreamDefault: boolean(true), allowedValues: booleans,
                           scope: .accountProvider, effect: .applyLive, transition: .none),
            try descriptor("SET-064", alias: "keepAnisetteHeadersAfterLogout", kind: .boolean,
                           upstreamDefault: boolean(true), allowedValues: booleans,
                           scope: .accountProvider, effect: .applyLive, transition: .none),
            try descriptor("SET-066", alias: "isAnisetteOfflineMode", kind: .boolean,
                           upstreamDefault: boolean(false), allowedValues: booleans,
                           scope: .accountProvider, effect: .none, transition: .none),
            try descriptor("SET-067", alias: "disableAnisetteRotation", kind: .boolean,
                           upstreamDefault: boolean(false), allowedValues: booleans,
                           scope: .accountProvider, effect: .invalidateGeneration, transition: .drain),
            try descriptor("SET-068", alias: "useOnDeviceAnisette", kind: .boolean,
                           upstreamDefault: boolean(true), acceptedOverride: boolean(false),
                           allowedValues: booleans, scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain),
            try descriptor("SET-078", alias: "defaultServerURL", kind: .string,
                           upstreamDefault: .absent, scope: .accountProvider,
                           effect: .applyLive, transition: .none,
                           constraint: .anisetteEndpoint, sensitive: true),
            try descriptor("SET-103", alias: "AnisetteServersManager.isOfflineMode", kind: .boolean,
                           upstreamDefault: boolean(false), allowedValues: booleans, scope: .global,
                           effect: .applyLive, transition: .none),
            try descriptor("SET-114", alias: "anisette-server-headers.json", kind: .stringMap,
                           upstreamDefault: .value(SettingValue(stringMap: stringMap)), scope: .accountProvider,
                           effect: .invalidateGeneration, transition: .drain,
                           constraint: .anisetteServerHeaderMetadata, sensitive: true)
        ]
    }

    /// SET-104..107 are M04 owner DB records, not M02 settings. They cannot be included in
    /// `configurationRegistry()` or changed by a `ConfigDraft`.
    public static func ownerStateDescriptors() throws -> [SettingDescriptor] {
        [
            try descriptor("SET-104", alias: "AnisetteServersManager.importedFileName", kind: .string,
                           upstreamDefault: .absent, scope: .global, migration: .ownerReconstruction,
                           owner: .anisette, writer: .anisette, effect: .none, transition: .none,
                           sensitive: true),
            try descriptor("SET-105", alias: "AnisetteServersManager.lastDailySyncTimestamp", kind: .decimal,
                           upstreamDefault: .value(try SettingValue(decimal: 0)), scope: .global,
                           migration: .ownerReconstruction, owner: .anisette, writer: .anisette,
                           effect: .none, transition: .none),
            try descriptor("SET-106", alias: "AnisetteServersManager.lastDailySyncSuccess", kind: .boolean,
                           upstreamDefault: .value(SettingValue(boolean: false)),
                           allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                           scope: .global, migration: .ownerReconstruction, owner: .anisette,
                           writer: .anisette, effect: .none, transition: .none),
            try descriptor("SET-107", alias: "AnisetteServersManager.lastFailureSyncTimestamp", kind: .decimal,
                           upstreamDefault: .value(try SettingValue(decimal: 0)), scope: .global,
                           migration: .ownerReconstruction, owner: .anisette, writer: .anisette,
                           effect: .none, transition: .none)
        ]
    }

    public static func migrateConfiguration(
        _ entries: [ProviderLegacySettingEntry],
        sourceSchema: ProviderSettingsSourceSchema,
        globalScope: SettingScope,
        accountProviderScope: SettingScope
    ) throws -> ProviderSettingsMigration {
        try validateSourceSchema(sourceSchema)
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries,
              globalScope.kind == .global,
              accountProviderScope.kind == .accountProvider,
              globalScope.identity.installationID == accountProviderScope.identity.installationID else {
            throw ProviderSettingsContractFailure.invalid()
        }

        let descriptors = try configurationDescriptors()
        let descriptorsByExactAlias = Dictionary(uniqueKeysWithValues: descriptors.flatMap { descriptor in
            descriptor.aliases.map { ($0, descriptor) }
        })
        var seenKeys = Set<Data>()
        var seenIDs = Set<SettingID>()
        var migrated: [ConfigurationSetting] = []
        var unknownKeys: [String] = []

        for entry in entries {
            guard seenKeys.insert(Data(entry.key.utf8)).inserted else {
                throw ProviderSettingsContractFailure.invalid()
            }
            guard let descriptor = descriptorsByExactAlias[entry.key] else {
                unknownKeys.append(entry.key)
                continue
            }
            guard seenIDs.insert(descriptor.id).inserted,
                  descriptor.writer == .configuration,
                  descriptor.definition.migration == .explicitAliasMapping else {
                throw ProviderSettingsContractFailure.invalid()
            }

            let targetScope: SettingScope
            if descriptor.scopes.contains(.global) {
                targetScope = globalScope
            } else if descriptor.scopes.contains(.accountProvider) {
                targetScope = accountProviderScope
            } else {
                throw ProviderSettingsContractFailure.invalid()
            }

            guard entry.value.kind == descriptor.valueKind else {
                throw ProviderSettingsContractFailure.invalid()
            }
            let normalized = try descriptor.normalizedValue(entry.value)
            if let allowed = descriptor.definition.allowedValues, !allowed.contains(normalized) {
                throw ProviderSettingsContractFailure.invalid()
            }
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: targetScope),
                value: normalized,
                businessOwner: descriptor.businessOwner
            ))
        }

        let stableSettings = migrated.sorted {
            if $0.identity.scope.kind != $1.identity.scope.kind {
                return $0.identity.scope.kind.rawValue < $1.identity.scope.kind.rawValue
            }
            return $0.identity.id.rawValue < $1.identity.id.rawValue
        }
        return ProviderSettingsMigration(
            settings: stableSettings,
            unconsumedLegacyKeys: Self.stableKeys(unknownKeys)
        )
    }

    /// Reconstructs only SET-104..107 into M04-owned state. Timestamps are Unix seconds, finite,
    /// nonnegative and not in the future; they can never be used as proof of current sync success.
    public static func migrateOwnerState(
        _ entries: [ProviderLegacySettingEntry],
        sourceSchema: ProviderSettingsSourceSchema,
        at now: Date
    ) throws -> ProviderOwnerStateMigration {
        try validateSourceSchema(sourceSchema)
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries,
              now.timeIntervalSince1970.isFinite,
              now.timeIntervalSince1970 >= 0 else {
            throw ProviderSettingsContractFailure.invalid()
        }

        let descriptors = try ownerStateDescriptors()
        let descriptorsByExactAlias = Dictionary(uniqueKeysWithValues: descriptors.flatMap { descriptor in
            descriptor.aliases.map { ($0, descriptor) }
        })
        var seenKeys = Set<Data>()
        var seenIDs = Set<SettingID>()
        var importedFileName: String?
        var dailyTimestamp = 0.0
        var dailySuccess = false
        var failureTimestamp = 0.0
        var unknownKeys: [String] = []

        for entry in entries {
            guard seenKeys.insert(Data(entry.key.utf8)).inserted else {
                throw ProviderSettingsContractFailure.invalid()
            }
            guard let descriptor = descriptorsByExactAlias[entry.key] else {
                unknownKeys.append(entry.key)
                continue
            }
            guard seenIDs.insert(descriptor.id).inserted,
                  descriptor.writer == .anisette,
                  descriptor.definition.migration == .ownerReconstruction,
                  entry.value.kind == descriptor.valueKind else {
                throw ProviderSettingsContractFailure.invalid()
            }

            switch descriptor.id.rawValue {
            case "SET-104":
                importedFileName = entry.value.stringValue
            case "SET-105":
                guard let value = entry.value.decimalValue else { throw ProviderSettingsContractFailure.invalid() }
                dailyTimestamp = value
            case "SET-106":
                guard let value = entry.value.booleanValue else { throw ProviderSettingsContractFailure.invalid() }
                dailySuccess = value
            case "SET-107":
                guard let value = entry.value.decimalValue else { throw ProviderSettingsContractFailure.invalid() }
                failureTimestamp = value
            default:
                throw ProviderSettingsContractFailure.invalid()
            }
        }

        let state = try ProviderOwnerState(
            importedFileName: importedFileName,
            lastDailySyncTimestamp: dailyTimestamp,
            lastDailySyncSuccess: dailySuccess,
            lastFailureSyncTimestamp: failureTimestamp,
            now: now
        )
        return ProviderOwnerStateMigration(
            state: state,
            unconsumedLegacyKeys: Self.stableKeys(unknownKeys)
        )
    }

    /// Validates and retains only documented, non-credential response fields used by the pinned
    /// import UI. Alias groups are exact source strings; two aliases for the same field are
    /// rejected instead of being resolved by input order.
    static func validatedServerHeaderMetadata(_ value: SettingValue) throws -> SettingValue {
        _ = try serverHeaderOverrides(value)
        return value
    }

    /// Converts the same allowlisted SET-114 metadata for an explicit M04 editor action.
    @_spi(ProviderRegistryTransfer) public static func serverHeaderOverrides(
        _ value: SettingValue
    ) throws -> ProviderHeaderOverrides {
        guard let map = value.stringMapValue,
              map.entries.count <= 128 else {
            throw ProviderSettingsContractFailure.invalid()
        }
        var seenFields = Set<ProviderOverrideField>()
        var overrides: [ProviderHeaderOverrides.Entry] = []
        overrides.reserveCapacity(map.entries.count)

        for entry in map.entries {
            guard let field = Self.serverHeaderField(forExactKey: entry.key),
                  seenFields.insert(field).inserted,
                  let headerValue = try? ProviderHeaderValue(rawValue: entry.value) else {
                throw ProviderSettingsContractFailure.invalid()
            }
            overrides.append(ProviderHeaderOverrides.Entry(field: field, value: headerValue))
        }
        guard let result = try? ProviderHeaderOverrides(entries: overrides) else {
            throw ProviderSettingsContractFailure.invalid()
        }
        return result
    }

    private static func serverHeaderField(forExactKey key: String) -> ProviderOverrideField? {
        switch key {
        case "client_info", "clientInfo", "X-Mme-Client-Info": .clientInfo
        case "user_agent", "userAgent", "User-Agent": .userAgent
        case "custom_device_id", "customDeviceID", "X-Mme-Device-Id", "deviceUniqueIdentifier": .customDeviceID
        case "custom_local_user_id", "customLocalUserID", "X-Apple-I-MD-LU", "localUserID": .customLocalUserID
        case "custom_locale", "customLocale", "X-Apple-Locale", "locale": .customLocale
        case "custom_time_zone", "customTimeZone", "X-Apple-I-TimeZone", "timeZone": .customTimeZone
        case "custom_serial_number", "customSerialNumber", "X-Apple-I-SRL-NO", "serialNumber": .customSerialNumber
        case "custom_routing_info", "customRoutingInfo", "X-Apple-I-MD-RINFO", "routingInfo": .customRoutingInfo
        case "custom_xcode_version", "customXcodeVersion", "X-Xcode-Version", "xcodeVersion": .customXcodeVersion
        default: nil
        }
    }

    private static func validateSourceSchema(_ sourceSchema: ProviderSettingsSourceSchema) throws {
        if case .version(let version) = sourceSchema, version != configurationSchemaVersion {
            throw ProviderSettingsContractFailure.invalid()
        }
    }

    private static func stableKeys(_ keys: [String]) -> [String] {
        keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private static func descriptor(
        _ rawID: String,
        alias: String,
        kind: SettingValueKind,
        upstreamDefault: ConfigurationDefault,
        acceptedOverride: ConfigurationDefault = .absent,
        allowedValues: [SettingValue]? = nil,
        scope: SettingScopeKind,
        migration: ConfigurationMigrationPolicy = .explicitAliasMapping,
        owner: ConfigurationModule = .anisette,
        writer: ConfigurationModule = .configuration,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement,
        constraint: SettingValueConstraint = .none,
        sensitive: Bool = false
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: try SettingID(rawID),
            valueKind: kind,
            upstreamDefault: upstreamDefault,
            acceptedOverride: acceptedOverride,
            allowedValues: allowedValues,
            aliases: [alias],
            businessOwner: owner,
            writer: writer,
            scopes: [scope],
            migration: migration,
            effect: effect,
            transition: transition,
            isSensitive: sensitive,
            valueConstraint: constraint
        )
    }
}

/// Canonical, identity-bearing endpoint text for a saved provider. The entire value is sensitive;
/// it must never be included in diagnostics, receipts or user-visible diffs.
public struct ProviderRegistryEndpoint: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumUTF8Bytes = 4_096
    public let canonicalASCII: String

    public init(_ input: String) throws {
        guard let canonical = ProviderRegistryEndpointNormalizer.normalize(input) else {
            throw ProviderSettingsContractFailure.invalid()
        }
        canonicalASCII = canonical
    }

    public var digest: SHA256Digest {
        // Construction guarantees ASCII and the digest constructor accepts exactly SHA-256 bytes.
        try! SHA256Digest(bytes: Data(SHA256.hash(data: Data(canonicalASCII.utf8))))
    }

    public var description: String { "ProviderRegistryEndpoint(<redacted>)" }
    public var debugDescription: String { description }
}

/// One SET-111..113 row. The UUID is stable across edits; the endpoint is not a trust assertion.
public struct ProviderRegistryEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumNameUTF8Bytes = 256

    public let id: UUID
    public let name: String
    public let endpoint: ProviderRegistryEndpoint
    public let isHidden: Bool

    public init(id: UUID, name: String, endpoint: ProviderRegistryEndpoint, isHidden: Bool = false) throws {
        guard Self.validIdentity(id), Self.validName(name) else {
            throw ProviderSettingsContractFailure.invalid()
        }
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.isHidden = isHidden
    }

    /// User-created rows receive a random RFC UUIDv4 once. Subsequent edits should retain `id`.
    public static func new(name: String, endpoint: ProviderRegistryEndpoint, isHidden: Bool = false) throws -> Self {
        let id = UUID()
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        guard bytes.count == 16, bytes[6] >> 4 == 4, bytes[8] & 0xC0 == 0x80 else {
            throw ProviderSettingsContractFailure.invalid()
        }
        return try Self(id: id, name: name, endpoint: endpoint, isHidden: isHidden)
    }

    public var bridgedProviderID: ProviderID {
        ProviderID(rawValue: "registry:" + id.uuidString.lowercased())
    }

    public var description: String { "ProviderRegistryEntry(<redacted>)" }
    public var debugDescription: String { description }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= maximumNameUTF8Bytes
            && name.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// Entry IDs are either generated UUIDv4 values, derived legacy UUIDv5 values, or an
    /// already persisted RFC UUID being restored. Preserve the latter verbatim, but reject the
    /// nil UUID and the reserved/non-RFC variant at every construction and decode boundary.
    private static func validIdentity(_ id: UUID) -> Bool {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        return bytes.count == 16 && bytes.contains(where: { $0 != 0 }) && bytes[8] & 0xC0 == 0x80
    }
}

/// SET-111..113 are one installation-global, revision-bound aggregate.
public struct ProviderRegistrySnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = 256
    public let entries: [ProviderRegistryEntry]

    public init(entries: [ProviderRegistryEntry]) throws {
        guard entries.count <= Self.maximumEntries,
              Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.endpoint)).count == entries.count else {
            throw ProviderSettingsContractFailure.invalid()
        }
        self.entries = entries
    }

    public static var empty: Self { try! Self(entries: []) }

    public func entry(id: UUID) -> ProviderRegistryEntry? { entries.first { $0.id == id } }

    public func entry(endpoint: ProviderRegistryEndpoint) -> ProviderRegistryEntry? {
        entries.first { $0.endpoint == endpoint }
    }

    /// Existing M04 identities may use the bridge only when the owner can prove that exact UUID
    /// mapping. A string collision without that mapping is rejected, never adopted by inference.
    public func validateBridgeCollisions(
        existingProviderIDs: Set<ProviderID>,
        exactRegistryMappings: [ProviderID: UUID]
    ) throws {
        for entry in entries {
            let bridge = entry.bridgedProviderID
            guard existingProviderIDs.contains(bridge) else { continue }
            guard exactRegistryMappings[bridge] == entry.id else {
                throw ProviderSettingsContractFailure.invalid()
            }
        }
    }

    public var description: String { "ProviderRegistrySnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProviderRegistryDiffKind: String, Hashable, Sendable {
    case inserted, removed, changed
}

/// A diff contains row identity and change kind only. It never carries endpoint, name or source JSON.
public struct ProviderRegistryDiffEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let kind: ProviderRegistryDiffKind
    public let endpointChanged: Bool
    public let nameChanged: Bool
    public let visibilityChanged: Bool

    public var description: String { "ProviderRegistryDiffEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProviderRegistryDiff: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let entries: [ProviderRegistryDiffEntry]

    public init(from old: ProviderRegistrySnapshot, to new: ProviderRegistrySnapshot) {
        let oldByID = Dictionary(uniqueKeysWithValues: old.entries.map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: new.entries.map { ($0.id, $0) })
        var result: [ProviderRegistryDiffEntry] = []
        for id in Set(oldByID.keys).union(newByID.keys).sorted(by: { $0.uuidString < $1.uuidString }) {
            switch (oldByID[id], newByID[id]) {
            case (nil, .some):
                result.append(.init(id: id, kind: .inserted, endpointChanged: false, nameChanged: false, visibilityChanged: false))
            case (.some, nil):
                result.append(.init(id: id, kind: .removed, endpointChanged: false, nameChanged: false, visibilityChanged: false))
            case let (.some(before), .some(after)):
                let endpointChanged = before.endpoint != after.endpoint
                let nameChanged = before.name != after.name
                let visibilityChanged = before.isHidden != after.isHidden
                if endpointChanged || nameChanged || visibilityChanged {
                    result.append(.init(id: id, kind: .changed, endpointChanged: endpointChanged,
                                        nameChanged: nameChanged, visibilityChanged: visibilityChanged))
                }
            case (nil, nil): break
            }
        }
        entries = result
    }

    public var description: String { "ProviderRegistryDiff(<redacted>)" }
    public var debugDescription: String { description }
}

private enum ProviderRegistryEndpointNormalizer {
    static func normalize(_ input: String) -> String? {
        let bytes = Array(input.utf8)
        guard !bytes.isEmpty, bytes.count <= ProviderRegistryEndpoint.maximumUTF8Bytes,
              bytes.allSatisfy({ $0 < 0x80 && $0 > 0x20 && $0 != 0x7f && $0 != 0x5c }),
              !bytes.contains(0x23), // any fragment delimiter, including an empty fragment
              let schemeEnd = find(bytes, sequence: [0x3a, 0x2f, 0x2f]), schemeEnd > 0 else { return nil }
        let schemeBytes = bytes[0..<schemeEnd]
        guard schemeBytes.allSatisfy(isAlpha),
              let scheme = String(bytes: schemeBytes, encoding: .ascii)?.lowercased(),
              scheme == "https" || scheme == "wss" else { return nil }

        let authorityStart = schemeEnd + 3
        var authorityEnd = authorityStart
        while authorityEnd < bytes.count && bytes[authorityEnd] != 0x2f && bytes[authorityEnd] != 0x3f {
            authorityEnd += 1
        }
        guard authorityEnd > authorityStart else { return nil }
        let authority = Array(bytes[authorityStart..<authorityEnd])
        guard !authority.contains(0x40), // userinfo is unsupported
              let (host, port) = parseAuthority(authority) else { return nil }

        var suffix = Array(bytes[authorityEnd...])
        var queryPresent = false
        var query: [UInt8] = []
        if let q = suffix.firstIndex(of: 0x3f) {
            queryPresent = true
            query = Array(suffix[(q + 1)...])
            suffix = Array(suffix[..<q])
        }
        let path: [UInt8] = suffix.isEmpty ? [0x2f] : suffix
        guard path.first == 0x2f,
              let canonicalPath = normalizeComponent(path, query: false),
              !hasDotSegment(canonicalPath) else { return nil }
        let canonicalQuery: String
        if queryPresent {
            guard let normalized = normalizeComponent(query, query: true) else { return nil }
            canonicalQuery = "?" + normalized
        } else {
            canonicalQuery = ""
        }
        let result = "\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")\(canonicalPath)\(canonicalQuery)"
        guard result.utf8.count <= ProviderRegistryEndpoint.maximumUTF8Bytes else { return nil }
        return result
    }

    private static func parseAuthority(_ bytes: [UInt8]) -> (String, String?)? {
        if bytes.first == 0x5b {
            guard let closing = bytes.firstIndex(of: 0x5d), closing > 1,
                  let canonicalIPv6 = canonicalIPv6(Array(bytes[1..<closing])) else { return nil }
            let rest = Array(bytes[(closing + 1)...])
            if rest.isEmpty { return ("[\(canonicalIPv6)]", nil) }
            guard rest.first == 0x3a, let port = parsePort(Array(rest.dropFirst())) else { return nil }
            return ("[\(canonicalIPv6)]", port == "443" ? nil : port)
        }
        guard bytes.filter({ $0 == 0x3a }).count <= 1 else { return nil }
        let colon = bytes.firstIndex(of: 0x3a)
        let hostBytes = colon.map { Array(bytes[..<$0]) } ?? bytes
        let port: String?
        if let colon {
            guard let parsed = parsePort(Array(bytes[(colon + 1)...])) else { return nil }
            port = parsed == "443" ? nil : parsed
        } else { port = nil }
        guard let host = canonicalHost(hostBytes) else { return nil }
        return (host, port)
    }

    private static func parsePort(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, bytes.allSatisfy(isDigit) else { return nil }
        var value: UInt32 = 0
        for byte in bytes {
            let (next, overflow) = value.multipliedReportingOverflow(by: 10)
            let (sum, addOverflow) = next.addingReportingOverflow(UInt32(byte - 48))
            guard !overflow, !addOverflow, sum <= 65_535 else { return nil }
            value = sum
        }
        guard value > 0 else { return nil }
        return String(value)
    }

    private static func canonicalHost(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, bytes.last != 0x2e else { return nil }
        let parts = split(bytes, on: 0x2e)
        let numericCandidate = !parts.isEmpty && parts.allSatisfy(isNumericAddressComponent)
        if numericCandidate { return canonicalIPv4(bytes) }
        guard bytes.count <= 253 else { return nil }
        var labels: [String] = []
        for part in parts {
            let normalizedPart = part.map { byte in
                (65...90).contains(byte) ? byte + 0x20 : byte
            }
            guard !part.isEmpty, part.count <= 63, part.first != 0x2d, part.last != 0x2d,
                  !normalizedPart.starts(with: Array("xn--".utf8)),
                  part.allSatisfy({ isAlpha($0) || isDigit($0) || $0 == 0x2d }),
                  let value = String(bytes: normalizedPart, encoding: .ascii) else { return nil }
            labels.append(value)
        }
        return labels.joined(separator: ".")
    }

    private static func isNumericAddressComponent(_ bytes: [UInt8]) -> Bool {
        !bytes.isEmpty && (bytes.allSatisfy(isDigit)
            || (bytes.count > 2 && bytes[0] == 0x30 && (bytes[1] == 0x78 || bytes[1] == 0x58)
                && bytes.dropFirst(2).allSatisfy(isHex)))
    }

    private static func canonicalIPv4(_ bytes: [UInt8]) -> String? {
        let octets = split(bytes, on: 0x2e)
        guard octets.count == 4 else { return nil }
        var canonical: [String] = []
        for octet in octets {
            guard !octet.isEmpty, octet.allSatisfy(isDigit), octet.count == 1 || octet[0] != 0x30 else { return nil }
            var value = 0
            for byte in octet {
                value = value * 10 + Int(byte - 48)
                guard value <= 255 else { return nil }
            }
            canonical.append(String(value))
        }
        return canonical.joined(separator: ".")
    }

    private static func canonicalIPv6(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, !bytes.contains(0x25), !bytes.contains(0x2e),
              let text = String(bytes: bytes, encoding: .ascii) else { return nil }
        let doubleColon = text.range(of: "::")
        if let doubleColon, text[doubleColon.upperBound...].contains("::") { return nil }
        let halves: ([String], [String], Bool)
        if let range = doubleColon {
            let left = String(text[..<range.lowerBound])
            let right = String(text[range.upperBound...])
            let lhs = left.isEmpty ? [] : left.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let rhs = right.isEmpty ? [] : right.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard lhs.count + rhs.count < 8 else { return nil }
            halves = (lhs, rhs, true)
        } else {
            halves = (text.split(separator: ":", omittingEmptySubsequences: false).map(String.init), [], false)
        }
        var groups: [UInt16] = []
        for component in halves.0 + halves.1 {
            let hex = Array(component.utf8)
            guard !hex.isEmpty, hex.count <= 4, hex.allSatisfy(isHex) else { return nil }
            var value: UInt16 = 0
            for byte in hex {
                value = (value << 4) | UInt16(hexValue(byte))
            }
            groups.append(value)
        }
        if halves.2 {
            let zeroCount = 8 - groups.count
            groups = Array(groups.prefix(halves.0.count)) + Array(repeating: 0, count: zeroCount) + Array(groups.suffix(halves.1.count))
        }
        guard groups.count == 8 else { return nil }
        var bestStart: Int?
        var bestLength = 1
        var index = 0
        while index < 8 {
            guard groups[index] == 0 else { index += 1; continue }
            var end = index
            while end < 8 && groups[end] == 0 { end += 1 }
            if end - index > bestLength { bestStart = index; bestLength = end - index }
            index = end
        }
        let rendered = groups.map { String($0, radix: 16) }
        if let start = bestStart {
            let left = rendered[..<start].joined(separator: ":")
            let right = rendered[(start + bestLength)...].joined(separator: ":")
            if left.isEmpty && right.isEmpty { return "::" }
            if left.isEmpty { return "::" + right }
            if right.isEmpty { return left + "::" }
            return left + "::" + right
        }
        return rendered.joined(separator: ":")
    }

    private static func normalizeComponent(_ bytes: [UInt8], query: Bool) -> String? {
        var output: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x25 {
                var escaped: [UInt8] = []
                while index < bytes.count && bytes[index] == 0x25 {
                    guard index + 2 < bytes.count, isHex(bytes[index + 1]), isHex(bytes[index + 2]) else { return nil }
                    let decoded = UInt8(hexValue(bytes[index + 1]) * 16 + hexValue(bytes[index + 2]))
                    guard decoded >= 0x20, decoded != 0x7f, decoded != 0x5c else { return nil }
                    escaped.append(decoded)
                    if isUnreserved(decoded) { output.append(decoded) }
                    else {
                        output.append(0x25); output.append(hexDigit(decoded >> 4)); output.append(hexDigit(decoded & 0x0f))
                    }
                    index += 3
                }
                if escaped.contains(where: { $0 >= 0x80 }), String(bytes: escaped, encoding: .utf8) == nil { return nil }
                continue
            }
            let valid = isUnreserved(byte) || isSubDelimiter(byte) || byte == 0x3a || byte == 0x40
                || byte == 0x2f || (query && (byte == 0x3f || byte == 0x2b))
            guard valid else { return nil }
            output.append(byte)
            index += 1
        }
        return String(bytes: output, encoding: .ascii)
    }

    private static func hasDotSegment(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == "." || $0 == ".." }
    }
    private static func isUnreserved(_ b: UInt8) -> Bool { isAlpha(b) || isDigit(b) || [0x2d, 0x2e, 0x5f, 0x7e].contains(b) }
    private static func isSubDelimiter(_ b: UInt8) -> Bool { [0x21,0x24,0x26,0x27,0x28,0x29,0x2a,0x2b,0x2c,0x3b,0x3d].contains(b) }
    private static func isAlpha(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    private static func isDigit(_ b: UInt8) -> Bool { (48...57).contains(b) }
    private static func isHex(_ b: UInt8) -> Bool { isDigit(b) || (65...70).contains(b) || (97...102).contains(b) }
    private static func hexValue(_ b: UInt8) -> Int { if isDigit(b) { Int(b - 48) } else if b <= 70 { Int(b - 55) } else { Int(b - 87) } }
    private static func hexDigit(_ n: UInt8) -> UInt8 { n < 10 ? 48 + n : 55 + n }
    private static func split(_ bytes: [UInt8], on separator: UInt8) -> [[UInt8]] {
        var result: [[UInt8]] = [[]]
        for byte in bytes { if byte == separator { result.append([]) } else { result[result.count - 1].append(byte) } }
        return result
    }
    private static func find(_ bytes: [UInt8], sequence: [UInt8]) -> Int? {
        guard bytes.count >= sequence.count else { return nil }
        return (0...(bytes.count - sequence.count)).first { Array(bytes[$0..<$0 + sequence.count]) == sequence }
    }
}

/// Bounds source parsing separately from the retained registry size. Legacy files may contain
/// identical duplicate rows that the importer deterministically coalesces; the final snapshot
/// remains limited to 256 distinct entries.
private enum ProviderRegistryImportLimits {
    static let maximumSourceRows = 1_024
}

public struct ProviderRegistryImportResult: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let snapshot: ProviderRegistrySnapshot
    public let coalescedIdenticalRows: Int

    fileprivate init(snapshot: ProviderRegistrySnapshot, coalescedIdenticalRows: Int) {
        self.snapshot = snapshot
        self.coalescedIdenticalRows = coalescedIdenticalRows
    }

    public var description: String { "ProviderRegistryImportResult(<redacted>)" }
    public var debugDescription: String { description }
}

public extension ProviderSettings {
    /// UUIDv5 used only for stable migration of address-keyed legacy rows.
    static func legacyProviderID(for endpoint: ProviderRegistryEndpoint) -> UUID {
        let namespace = UUID(uuidString: "8424e292-8276-52fe-9f12-d368d602b699")!
        var input = uuidBytes(namespace)
        input.append(contentsOf: ("v1:" + endpoint.canonicalASCII).utf8)
        var bytes = Array(Insecure.SHA1.hash(data: Data(input)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return uuid(from: bytes)!
    }

    /// Strictly parses the accepted SideSign array/object envelope. Unknown keys (including `oda`)
    /// are ignored and never copied; the caller must retain the original artifact with its owner.
    /// Import is bounded, atomic and never selects or activates a provider.
    static func importRegistryJSON(
        _ data: Data,
        existing: ProviderRegistrySnapshot = .empty
    ) throws -> ProviderRegistryImportResult {
        var scanner = JSONDuplicateMemberScanner(data: data)
        guard !data.isEmpty, data.count <= 1_048_576, try scanner.validate() else {
            throw ProviderSettingsContractFailure.invalid()
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ProviderSettingsContractFailure.invalid()
        }
        let rawRows: [Any]
        if let array = object as? [Any] {
            rawRows = array
        } else if let envelope = object as? [String: Any],
                  let rows = envelope["servers"] as? [Any] {
            rawRows = rows
        } else {
            throw ProviderSettingsContractFailure.invalid()
        }
        guard rawRows.count <= ProviderRegistryImportLimits.maximumSourceRows else {
            throw ProviderSettingsContractFailure.invalid()
        }

        var entries: [ProviderRegistryEntry] = []
        var byEndpoint: [ProviderRegistryEndpoint: Int] = [:]
        var coalesced = 0
        for raw in rawRows {
            guard let row = raw as? [String: Any],
                  let name = row["name"] as? String,
                  ProviderRegistryEntry.validName(name) else {
                throw ProviderSettingsContractFailure.invalid()
            }
            let address = row["address"] as? String
            let legacyURL = row["url"] as? String
            guard (row["address"] == nil || address != nil), (row["url"] == nil || legacyURL != nil) else {
                throw ProviderSettingsContractFailure.invalid()
            }
            guard address != nil || legacyURL != nil else { throw ProviderSettingsContractFailure.invalid() }
            let endpoint: ProviderRegistryEndpoint
            if let address {
                endpoint = try ProviderRegistryEndpoint(address)
                if let legacyURL, try ProviderRegistryEndpoint(legacyURL) != endpoint {
                    throw ProviderSettingsContractFailure.invalid()
                }
            } else if let legacyURL {
                endpoint = try ProviderRegistryEndpoint(legacyURL)
            } else {
                throw ProviderSettingsContractFailure.invalid()
            }
            let hidden: Bool
            if let rawHidden = row["isHidden"] {
                guard let number = rawHidden as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw ProviderSettingsContractFailure.invalid()
                }
                hidden = number.boolValue
            } else {
                hidden = false
            }

            if let index = byEndpoint[endpoint] {
                let prior = entries[index]
                guard prior.name == name, prior.isHidden == hidden else {
                    throw ProviderSettingsContractFailure.invalid()
                }
                coalesced += 1
                continue
            }
            let stableID = existing.entry(endpoint: endpoint)?.id ?? legacyProviderID(for: endpoint)
            let entry = try ProviderRegistryEntry(id: stableID, name: name, endpoint: endpoint, isHidden: hidden)
            byEndpoint[endpoint] = entries.count
            entries.append(entry)
            guard entries.count <= ProviderRegistrySnapshot.maximumEntries else {
                throw ProviderSettingsContractFailure.invalid()
            }
        }
        return ProviderRegistryImportResult(
            snapshot: try ProviderRegistrySnapshot(entries: entries),
            coalescedIdenticalRows: coalesced
        )
    }

    private static func uuidBytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }

    private static func uuid(from bytes: [UInt8]) -> UUID? {
        guard bytes.count == 16 else { return nil }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Structural checking is independent of provider semantics. Callers still decode their own
/// schema and use their own bound on bytes, collection size and total members.
@_spi(BoundedInput)
public enum BoundedJSONMembers {
    public static func accepts(
        _ data: Data, maximumBytes: Int, maximumArrayCount: Int, maximumMembers: Int, allowsJSON5: Bool = false
    ) -> Bool {
        guard data.count <= maximumBytes, maximumArrayCount > 0, maximumMembers > 0 else { return false }
        var scanner = JSONDuplicateMemberScanner(data: data, maximumArrayCount: maximumArrayCount,
            maximumMembers: maximumMembers, allowsJSON5: allowsJSON5)
        return (try? scanner.validate()) == true
    }
}

/// A bounded structural pass checks member names before Foundation can collapse duplicates.
/// Foundation still verifies the selected wire grammar and the caller's typed schema.
private struct JSONDuplicateMemberScanner {
    private let bytes: [UInt8]
    private var index = 0
    private var memberCount = 0
    private let maximumArrayCount: Int
    private let maximumMembers: Int
    private let allowsJSON5: Bool
    private let stringDecoder: JSONDecoder

    init(data: Data, maximumArrayCount: Int = ProviderRegistryImportLimits.maximumSourceRows,
         maximumMembers: Int = 16_384, allowsJSON5: Bool = false) {
        bytes = Array(data)
        self.maximumArrayCount = maximumArrayCount
        self.maximumMembers = maximumMembers
        self.allowsJSON5 = allowsJSON5
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = allowsJSON5
        stringDecoder = decoder
    }

    mutating func validate() throws -> Bool {
        try skipWhitespace()
        try scanValue(depth: 0)
        try skipWhitespace()
        return index == bytes.count
    }

    private mutating func scanValue(depth: Int) throws {
        guard depth <= 32, index < bytes.count else { throw ProviderSettingsContractFailure.invalid() }
        switch bytes[index] {
        case 0x7b: try scanObject(depth: depth + 1)
        case 0x5b: try scanArray(depth: depth + 1)
        case 0x22: _ = try scanString()
        case 0x27 where allowsJSON5: _ = try scanString()
        default:
            let start = index
            while index < bytes.count, whitespaceLength() == 0,
                  ![0x2c, 0x5d, 0x7d].contains(bytes[index]), !(allowsJSON5 && bytes[index] == 0x2f) {
                index += 1
            }
            guard index > start else { throw ProviderSettingsContractFailure.invalid() }
        }
    }

    private mutating func scanObject(depth: Int) throws {
        index += 1
        try skipWhitespace()
        if consume(0x7d) { return }
        var names = Set<String>()
        while true {
            try skipWhitespace()
            guard index < bytes.count else { throw ProviderSettingsContractFailure.invalid() }
            let name = try scanName()
            try countMember()
            guard names.insert(name).inserted else { throw ProviderSettingsContractFailure.invalid() }
            try skipWhitespace()
            guard consume(0x3a) else { throw ProviderSettingsContractFailure.invalid() }
            try skipWhitespace()
            try scanValue(depth: depth)
            try skipWhitespace()
            if consume(0x7d) { return }
            guard consume(0x2c) else { throw ProviderSettingsContractFailure.invalid() }
            if allowsJSON5 {
                try skipWhitespace()
                if consume(0x7d) { return }
            }
        }
    }

    private mutating func scanArray(depth: Int) throws {
        index += 1
        try skipWhitespace()
        if consume(0x5d) { return }
        var count = 0
        while true {
            count += 1
            guard count <= maximumArrayCount else { throw ProviderSettingsContractFailure.invalid() }
            // Catalog documents can contain nested arrays of optional metadata.
            if allowsJSON5 { try countMember() }
            try scanValue(depth: depth)
            try skipWhitespace()
            if consume(0x5d) { return }
            guard consume(0x2c) else { throw ProviderSettingsContractFailure.invalid() }
            try skipWhitespace()
            if allowsJSON5, consume(0x5d) { return }
        }
    }

    private mutating func countMember() throws {
        guard memberCount < maximumMembers else { throw ProviderSettingsContractFailure.invalid() }
        memberCount += 1
    }

    private mutating func scanName() throws -> String {
        if bytes[index] == 0x22 || (allowsJSON5 && bytes[index] == 0x27) { return try scanString() }
        guard allowsJSON5 else { throw ProviderSettingsContractFailure.invalid() }
        let start = index
        while index < bytes.count, whitespaceLength() == 0, ![0x3a, 0x2f].contains(bytes[index]) { index += 1 }
        guard index > start else { throw ProviderSettingsContractFailure.invalid() }
        let token = bytes[start..<index]
        if token.contains(0x5c) {
            var quoted = Data([0x22])
            quoted.append(contentsOf: token)
            quoted.append(0x22)
            return try stringDecoder.decode(String.self, from: quoted)
        }
        guard let name = String(bytes: token, encoding: .utf8) else { throw ProviderSettingsContractFailure.invalid() }
        return name
    }

    private mutating func scanString() throws -> String {
        let start = index
        let quote = bytes[index]
        index += 1
        var escaped = false
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if escaped { escaped = false; continue }
            if byte == 0x5c { escaped = true; continue }
            if byte == quote {
                let encoded = Data(bytes[start..<index])
                guard let name = try? stringDecoder.decode(String.self, from: encoded) else {
                    throw ProviderSettingsContractFailure.invalid()
                }
                return name
            }
        }
        throw ProviderSettingsContractFailure.invalid()
    }

    private func whitespaceLength() -> Int {
        guard index < bytes.count else { return 0 }
        let byte = bytes[index]
        if [0x20, 0x09, 0x0a, 0x0d].contains(byte) { return 1 }
        guard allowsJSON5 else { return 0 }
        if byte == 0x0b || byte == 0x0c { return 1 }
        let width: Int
        switch byte {
        case 0xc2...0xdf: width = 2
        case 0xe0...0xef: width = 3
        default: return 0
        }
        guard index + width <= bytes.count,
              let scalar = String(bytes: bytes[index..<(index + width)], encoding: .utf8)?.unicodeScalars.first,
              scalar.value == 0xfeff || CharacterSet.whitespacesAndNewlines.contains(scalar) else { return 0 }
        return width
    }

    private mutating func skipWhitespace() throws {
        while index < bytes.count {
            let length = whitespaceLength()
            if length > 0 {
                index += length
            } else if allowsJSON5 && index + 1 < bytes.count && bytes[index] == 0x2f {
                switch bytes[index + 1] {
                case 0x2f:
                    index += 2
                    while index < bytes.count, !isLineEnd() { index += 1 }
                case 0x2a:
                    index += 2
                    while index + 1 < bytes.count && !(bytes[index] == 0x2a && bytes[index + 1] == 0x2f) { index += 1 }
                    guard index + 1 < bytes.count else { throw ProviderSettingsContractFailure.invalid() }
                    index += 2
                default: return
                }
            } else {
                return
            }
        }
    }

    private func isLineEnd() -> Bool {
        if bytes[index] == 0x0a || bytes[index] == 0x0d { return true }
        return index + 2 < bytes.count && bytes[index] == 0xe2 && bytes[index + 1] == 0x80
            && (bytes[index + 2] == 0xa8 || bytes[index + 2] == 0xa9)
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }
}
