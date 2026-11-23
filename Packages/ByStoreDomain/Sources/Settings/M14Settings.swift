import Foundation

private enum M14SettingsContractFailure {
    static func make(_ code: FailureCode, scope: SettingScope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: code,
                phase: .validating,
                retry: code == .staleGeneration ? .newAttempt : .never,
                effectCertainty: .unavailable,
                recoveryAction: code == .staleGeneration ? .repairConfiguration : .none
            ),
            scope: scope?.identity
        )
    }

    static func invalid(_ scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, scope: scope)
    }

    static func stale(_ scope: SettingScope? = nil) -> Failure {
        make(.staleGeneration, scope: scope)
    }
}

/// The source-compatible M14 service selector. This is a persisted preference value only; it
/// does not establish OS permission, service qualification, or a running background service.
public enum M14BackgroundServiceMode: String, CaseIterable, Hashable, Sendable {
    case audio
    case location
}

/// A sanitized, bounded shortcut display name. Diagnostics redact the user's chosen name.
public struct M14ShortcutName: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let value: String

    fileprivate init(normalizedValue: String) {
        value = normalizedValue
    }

    public var description: String { "M14ShortcutName(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M14-owned preferences read from one committed global CFG-v1 snapshot.
///
/// These values express user preferences only. In particular, `isBackgroundServiceEnabled` and
/// `isCellularRefreshEnabled` do not supply OS permission, installed-shortcut evidence, qualified
/// runtime capability, or authority to schedule or execute work. Per-operation generation,
/// deadline, service-generation, permission and qualification checks remain in the M14 operation
/// contracts such as `KeepalivePolicy`.
public struct M14BackgroundConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isBackgroundRefreshEnabled: Bool
    public let isBackgroundServiceEnabled: Bool
    public let backgroundServiceMode: M14BackgroundServiceMode
    public let isIdleTimeoutDisableEnabled: Bool
    public let turnOffDataShortcutName: M14ShortcutName
    public let turnOnDataShortcutName: M14ShortcutName
    public let isCellularRefreshEnabled: Bool
    public let turnOffDataBaseDelayOverride: Double?
    public let turnOnDataBaseDelayOverride: Double?

    /// The legacy owner applies a one-second fallback when the optional override is absent.
    public var effectiveTurnOffDataBaseDelay: Double {
        turnOffDataBaseDelayOverride ?? M14Settings.defaultCellularShortcutDelaySeconds
    }

    /// The legacy owner applies a one-second fallback when the optional override is absent.
    public var effectiveTurnOnDataBaseDelay: Double {
        turnOnDataBaseDelayOverride ?? M14Settings.defaultCellularShortcutDelaySeconds
    }

    /// Reads only canonical, already-committed M14 rows. Supplying `expectedRevision` lets an
    /// owner reject a delayed delivery after a newer configuration revision has been observed.
    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision? = nil
    ) throws {
        guard expectedScope.kind == .global else {
            throw M14SettingsContractFailure.invalid(expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M14Settings.configurationSchemaVersion,
              expectedRevision.map({ $0 == snapshot.revision }) ?? true else {
            throw M14SettingsContractFailure.stale(expectedScope)
        }

        let descriptors = try M14Settings.configurationDescriptors()
        let registry = try SettingDescriptorRegistry(descriptors: descriptors)

        func value(_ rawID: String) throws -> SettingValue? {
            let id = try SettingID(rawID)
            guard let descriptor = registry.descriptor(for: id) else {
                throw M14SettingsContractFailure.invalid(expectedScope)
            }
            guard let row = snapshot.setting(id) else {
                if case .value(let defaultValue) = descriptor.effectiveDefault {
                    return defaultValue
                }
                return nil
            }
            guard row.identity.scope == expectedScope,
                  row.businessOwner == .background,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues.map({ $0.contains(row.value) }) ?? true,
                  (try? descriptor.normalizedValue(row.value)) == row.value else {
                throw M14SettingsContractFailure.invalid(expectedScope)
            }
            return row.value
        }

        func boolean(_ id: String) throws -> Bool {
            guard let result = try value(id)?.booleanValue else {
                throw M14SettingsContractFailure.invalid(expectedScope)
            }
            return result
        }

        func shortcutName(_ id: String) throws -> M14ShortcutName {
            guard let result = try value(id)?.stringValue, !result.isEmpty else {
                throw M14SettingsContractFailure.invalid(expectedScope)
            }
            return M14ShortcutName(normalizedValue: result)
        }

        guard let rawMode = try value(M14Settings.backgroundServiceModeSettingID)?.stringValue,
              let mode = M14BackgroundServiceMode(rawValue: rawMode) else {
            throw M14SettingsContractFailure.invalid(expectedScope)
        }

        let offDelayValue = try value(M14Settings.turnOffDataBaseDelaySettingID)
        let onDelayValue = try value(M14Settings.turnOnDataBaseDelaySettingID)
        let offDelay = offDelayValue?.decimalValue
        let onDelay = onDelayValue?.decimalValue
        guard (offDelayValue == nil || offDelay != nil), (onDelayValue == nil || onDelay != nil) else {
            throw M14SettingsContractFailure.invalid(expectedScope)
        }

        scope = expectedScope
        revision = snapshot.revision
        isBackgroundRefreshEnabled = try boolean(M14Settings.backgroundRefreshEnabledSettingID)
        isBackgroundServiceEnabled = try boolean(M14Settings.backgroundServiceEnabledSettingID)
        backgroundServiceMode = mode
        isIdleTimeoutDisableEnabled = try boolean(M14Settings.idleTimeoutDisableEnabledSettingID)
        turnOffDataShortcutName = try shortcutName(M14Settings.turnOffDataShortcutNameSettingID)
        turnOnDataShortcutName = try shortcutName(M14Settings.turnOnDataShortcutNameSettingID)
        isCellularRefreshEnabled = try boolean(M14Settings.cellularRefreshEnabledSettingID)
        turnOffDataBaseDelayOverride = offDelay
        turnOnDataBaseDelayOverride = onDelay
    }

    public var description: String { "M14BackgroundConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M14's nine global, non-secret preferences in M02's sole-writer CFG-v1 registry.
/// Session observations and operating-system-owned state are intentionally excluded.
public enum M14Settings {
    public static let configurationSchemaVersion: UInt32 = SettingSchema.v1Version

    public static let backgroundRefreshEnabledSettingID = "SET-021"
    public static let backgroundServiceEnabledSettingID = "SET-022"
    public static let backgroundServiceModeSettingID = "SET-023"
    public static let idleTimeoutDisableEnabledSettingID = "SET-034"
    public static let turnOffDataShortcutNameSettingID = "SET-046"
    public static let turnOnDataShortcutNameSettingID = "SET-047"
    public static let cellularRefreshEnabledSettingID = "SET-093"
    public static let turnOffDataBaseDelaySettingID = "SET-101"
    public static let turnOnDataBaseDelaySettingID = "SET-102"

    public static let defaultTurnOffDataShortcutName = "TurnOffData"
    public static let defaultTurnOnDataShortcutName = "TurnOnData"
    public static let defaultCellularShortcutDelaySeconds = 1.0

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return [
            try descriptor(
                id: backgroundRefreshEnabledSettingID,
                alias: "isBackgroundRefreshEnabled",
                kind: .boolean,
                defaultValue: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                effect: .applyLive
            ),
            try descriptor(
                id: backgroundServiceEnabledSettingID,
                alias: "isBackgroundServiceEnabled",
                kind: .boolean,
                defaultValue: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                effect: .restartOwnerService
            ),
            try descriptor(
                id: backgroundServiceModeSettingID,
                alias: "backgroundServiceMode",
                kind: .string,
                defaultValue: .value(SettingValue(string: M14BackgroundServiceMode.audio.rawValue)),
                allowedValues: try M14BackgroundServiceMode.allCases.map { try SettingValue(string: $0.rawValue) },
                effect: .restartOwnerService
            ),
            try descriptor(
                id: idleTimeoutDisableEnabledSettingID,
                alias: "isIdleTimeoutDisableEnabled",
                kind: .boolean,
                defaultValue: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                effect: .nextOperation
            ),
            try descriptor(
                id: turnOffDataShortcutNameSettingID,
                alias: "turnOffDataShortcutName",
                kind: .string,
                defaultValue: .value(SettingValue(string: defaultTurnOffDataShortcutName)),
                effect: .restartOwnerService,
                valueConstraint: .backgroundShortcutName
            ),
            try descriptor(
                id: turnOnDataShortcutNameSettingID,
                alias: "turnOnDataShortcutName",
                kind: .string,
                defaultValue: .value(SettingValue(string: defaultTurnOnDataShortcutName)),
                effect: .restartOwnerService,
                valueConstraint: .backgroundShortcutName
            ),
            try descriptor(
                id: cellularRefreshEnabledSettingID,
                alias: "isCellularRefreshEnabled",
                kind: .boolean,
                defaultValue: .value(SettingValue(boolean: false)),
                allowedValues: booleans,
                effect: .restartOwnerService
            ),
            try descriptor(
                id: turnOffDataBaseDelaySettingID,
                alias: "turnOffDataBaseDelayOverride",
                kind: .decimal,
                defaultValue: .absent,
                effect: .restartOwnerService,
                valueConstraint: .cellularShortcutDelaySeconds
            ),
            try descriptor(
                id: turnOnDataBaseDelaySettingID,
                alias: "turnOnDataBaseDelayOverride",
                kind: .decimal,
                defaultValue: .absent,
                effect: .restartOwnerService,
                valueConstraint: .cellularShortcutDelaySeconds
            )
        ]
    }

    private static func descriptor(
        id rawID: String,
        alias: String,
        kind: SettingValueKind,
        defaultValue: ConfigurationDefault,
        allowedValues: [SettingValue]? = nil,
        effect: ConfigurationEffect,
        valueConstraint: SettingValueConstraint = .none
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: kind,
            upstreamDefault: defaultValue,
            acceptedOverride: .absent,
            allowedValues: allowedValues,
            aliases: [alias],
            businessOwner: .background,
            writer: .configuration,
            scopes: [.global],
            migration: .explicitAliasMapping,
            effect: effect,
            transition: .none,
            isSensitive: false,
            valueConstraint: valueConstraint
        )
    }
}
