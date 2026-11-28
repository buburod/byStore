import Foundation

private enum M18SettingsFailure {
    static func invalid(scope: SettingScope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope?.identity
        )
    }

    static func stale(scope: SettingScope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .staleGeneration,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope.identity
        )
    }
}

/// Bounded legacy setting data supplied to M02's CFG-v1 migration boundary.
/// Values remain inert until M02 validates and commits the complete candidate.
public struct M18LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M18SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M18LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M18ConfigurationSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Deterministic, side-effect-free migration output. Unknown entries are retained only as
/// bounded compatibility data; they are not applied as settings by this value.
public struct M18ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M18LegacySettingEntry]

    public var migratedSettingIDs: [SettingID] { settings.map(\.identity.id) }
    public var unconsumedLegacyKeys: [String] { unconsumedLegacyEntries.map(\.key) }

    fileprivate init(settings: [ConfigurationSetting], unconsumedLegacyEntries: [M18LegacySettingEntry]) {
        schemaVersion = SettingSchema.v1Version
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M18ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M18 projection of one committed installation-global CFG-v1 snapshot.
/// It carries no logger, framework, session or persistence handle; adapters consume it only
/// after M02 has committed and delivered the matching revision.
public struct M18GlobalConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isRotateLogsOnStartupEnabled: Bool
    public let isVerboseOperationsLoggingEnabled: Bool
    public let isAltSignVerboseLoggingEnabled: Bool
    public let isSideStoreVerboseLoggingEnabled: Bool
    public let isMinimuxerVerboseLoggingEnabled: Bool
    public let isDebugModeEnabled: Bool
    public let isAltWidgetVerboseLoggingEnabled: Bool
    public let operationLogging: M18OperationLoggingConfiguration

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .global else {
            throw M18SettingsFailure.invalid(scope: expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M18Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M18SettingsFailure.stale(scope: expectedScope)
        }

        let registry = try M18Settings.configurationRegistry()
        func boolean(_ rawID: String) throws -> Bool {
            let id = try SettingID(rawID)
            guard let descriptor = registry.descriptor(for: id) else {
                throw M18SettingsFailure.invalid(scope: expectedScope)
            }
            guard let row = snapshot.setting(id) else {
                guard case .value(let defaultValue) = descriptor.effectiveDefault,
                      let value = defaultValue.booleanValue else {
                    throw M18SettingsFailure.invalid(scope: expectedScope)
                }
                return value
            }
            guard row.identity.scope == expectedScope,
                  row.businessOwner == .diagnostics,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues?.contains(row.value) ?? true,
                  (try? descriptor.normalizedValue(row.value)) == row.value,
                  let value = row.value.booleanValue else {
                throw M18SettingsFailure.invalid(scope: expectedScope)
            }
            return value
        }

        scope = expectedScope
        revision = snapshot.revision
        isRotateLogsOnStartupEnabled = try boolean(M18Settings.rotateLogsOnStartupSettingID)
        let operationLoggingMaster = try boolean(M18Settings.verboseOperationsLoggingSettingID)
        isVerboseOperationsLoggingEnabled = operationLoggingMaster
        isAltSignVerboseLoggingEnabled = try boolean(M18Settings.altSignVerboseLoggingSettingID)
        isSideStoreVerboseLoggingEnabled = try boolean(M18Settings.sideStoreVerboseLoggingSettingID)
        isMinimuxerVerboseLoggingEnabled = try boolean(M18Settings.minimuxerVerboseLoggingSettingID)
        isDebugModeEnabled = try boolean(M18Settings.debugModeSettingID)
        isAltWidgetVerboseLoggingEnabled = try boolean(M18Settings.altWidgetVerboseLoggingSettingID)
        var enabledSteps = Set<M18OperationLoggingStep>()
        for (step, settingNumber) in LoggingSettings.stepSettingPairs {
            if try boolean("SET-\(settingNumber)") {
                enabledSteps.insert(step)
            }
        }
        operationLogging = M18OperationLoggingConfiguration(
            masterSwitchEnabled: operationLoggingMaster,
            enabledSteps: enabledSteps
        )
    }

    public var description: String { "M18GlobalConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M18's durable diagnostic preferences. M02 is the only writer; M18 consumes the immutable
/// global projection. All effects apply live without a service restart, while redaction remains
/// mandatory regardless of verbosity. This contract does not implement logging adapters.
public enum M18Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version

    public static let rotateLogsOnStartupSettingID = "SET-036"
    public static let verboseOperationsLoggingSettingID = "SET-053"
    public static let altSignVerboseLoggingSettingID = "SET-054"
    public static let sideStoreVerboseLoggingSettingID = "SET-055"
    public static let minimuxerVerboseLoggingSettingID = "SET-056"
    public static let debugModeSettingID = "SET-071"
    public static let altWidgetVerboseLoggingSettingID = "SET-099"

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// The returned descriptors preserve source defaults and accepted byStore overrides
    /// separately, and include M18's per-operation diagnostic preferences.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let existing = [
            try descriptor(
                id: rotateLogsOnStartupSettingID,
                alias: "isRotateLogsOnStartupEnabled",
                upstreamDefault: true
            ),
            try descriptor(
                id: verboseOperationsLoggingSettingID,
                alias: "isVerboseOperationsLoggingEnabled",
                upstreamDefault: false
            ),
            try descriptor(
                id: altSignVerboseLoggingSettingID,
                alias: "isAltSignVerboseLoggingEnabled",
                upstreamDefault: false
            ),
            try descriptor(
                id: sideStoreVerboseLoggingSettingID,
                alias: "isSideStoreVerboseLoggingEnabled",
                upstreamDefault: false
            ),
            try descriptor(
                id: minimuxerVerboseLoggingSettingID,
                alias: "isMinimuxerVerboseLoggingEnabled",
                upstreamDefault: false
            ),
            try descriptor(
                id: debugModeSettingID,
                alias: "isDebugModeEnabled",
                upstreamDefault: true,
                acceptedOverride: false
            ),
            try descriptor(
                id: altWidgetVerboseLoggingSettingID,
                alias: "isAltWidgetVerboseLoggingEnabled",
                upstreamDefault: true,
                acceptedOverride: false
            )
        ]
        return existing + (try LoggingSettings.configurationDescriptors())
    }

    /// Maps only the exact SET identifiers and source aliases. The caller receives typed rows
    /// for M02 to validate atomically; this operation never writes or changes a snapshot.
    public static func migrateConfiguration(
        _ entries: [M18LegacySettingEntry],
        sourceSchema: M18ConfigurationSourceSchema,
        globalScope: SettingScope
    ) throws -> M18ConfigurationMigration {
        guard globalScope.kind == .global,
              entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M18SettingsFailure.invalid(scope: globalScope)
        }
        if case .version(let version) = sourceSchema, version != configurationSchemaVersion {
            throw M18SettingsFailure.invalid(scope: globalScope)
        }

        let descriptors = try configurationDescriptors()
        var descriptorsByIdentifier: [String: SettingDescriptor] = [:]
        for descriptor in descriptors {
            descriptorsByIdentifier[descriptor.id.rawValue] = descriptor
            for alias in descriptor.aliases {
                descriptorsByIdentifier[alias] = descriptor
            }
        }

        var seenKeys = Set<String>()
        var seenSettings = Set<SettingID>()
        var migrated: [ConfigurationSetting] = []
        var unconsumed: [M18LegacySettingEntry] = []
        var compatibilityBytes = 0

        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M18SettingsFailure.invalid(scope: globalScope)
            }
            guard let descriptor = descriptorsByIdentifier[entry.key] else {
                let (entryBytes, entryOverflow) = entry.key.utf8.count
                    .addingReportingOverflow(entry.value.boundedUTF8ByteCount)
                let (totalBytes, totalOverflow) = compatibilityBytes.addingReportingOverflow(entryBytes)
                guard !entryOverflow, !totalOverflow,
                      totalBytes <= ConfigSnapshot.maximumCompatibilityBytes else {
                    throw M18SettingsFailure.invalid(scope: globalScope)
                }
                compatibilityBytes = totalBytes
                unconsumed.append(entry)
                continue
            }

            guard seenSettings.insert(descriptor.id).inserted,
                  descriptor.businessOwner == .diagnostics,
                  descriptor.writer == .configuration,
                  descriptor.scopes == [.global],
                  descriptor.definition.migration == .explicitAliasMapping,
                  entry.value.kind == descriptor.valueKind else {
                throw M18SettingsFailure.invalid(scope: globalScope)
            }
            let value = try descriptor.normalizedValue(entry.value)
            guard descriptor.definition.allowedValues?.contains(value) ?? true else {
                throw M18SettingsFailure.invalid(scope: globalScope)
            }
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: globalScope),
                value: value,
                businessOwner: .diagnostics
            ))
        }

        return M18ConfigurationMigration(settings: migrated, unconsumedLegacyEntries: unconsumed)
    }

    private static func descriptor(
        id rawID: String,
        alias: String,
        upstreamDefault: Bool,
        acceptedOverride: Bool? = nil
    ) throws -> SettingDescriptor {
        let values = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: upstreamDefault)),
            acceptedOverride: acceptedOverride.map { .value(SettingValue(boolean: $0)) } ?? .absent,
            allowedValues: values,
            aliases: [alias],
            businessOwner: .diagnostics,
            writer: .configuration,
            scopes: [.global],
            migration: .explicitAliasMapping,
            effect: .applyLive,
            transition: .none
        )
    }
}
