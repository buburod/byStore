import Foundation

private enum M01SettingsContractFailure {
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

/// The canonical, presentation-safe form of SET-100. The hex value is intentionally omitted
/// from diagnostics even though it is not a credential.
public struct M01ThemeHex: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String

    public init(_ input: String) throws {
        let typed = try SettingValue(string: input)
        let normalized = try SettingValueConstraint.rgbOrRgbaHex.normalize(typed)
        guard let value = normalized.stringValue else { throw M01SettingsContractFailure.invalid() }
        self.value = value
    }

    public var description: String { "M01ThemeHex(<redacted>)" }
    public var debugDescription: String { description }
}

/// Only M01-owned launch-state fields are reconstructed here. Unknown keys are returned by name
/// for the original store owner to leave untouched; values are never copied into this result.
public struct M01LegacySettingEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M01SettingsContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M01LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M01-owned first-run state. Onboarding completion is not a readiness assertion.
public struct M01LaunchState: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let firstLaunch: Date?
    public let hasCompletedOnboarding: Bool

    public init(firstLaunch: Date?, hasCompletedOnboarding: Bool) throws {
        guard firstLaunch?.timeIntervalSinceReferenceDate.isFinite ?? true else {
            throw M01SettingsContractFailure.invalid()
        }
        self.firstLaunch = firstLaunch
        self.hasCompletedOnboarding = hasCompletedOnboarding
    }

    private enum CodingKeys: String, CodingKey { case firstLaunch, hasCompletedOnboarding }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                firstLaunch: container.decodeIfPresent(Date.self, forKey: .firstLaunch),
                hasCompletedOnboarding: container.decode(Bool.self, forKey: .hasCompletedOnboarding)
            )
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .firstLaunch,
                in: container,
                debugDescription: "Invalid M01 launch state."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(firstLaunch, forKey: .firstLaunch)
        try container.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
    }

    public var description: String { "M01LaunchState(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M01LaunchStateSourceSchema: Hashable, Sendable {
    /// The original UserDefaults representation had no schema marker.
    case unversionedUserDefaults
    /// Versioned owner-private metadata currently uses version 1.
    case version(UInt32)
}

/// Pure migration output. `unconsumedLegacyKeys` are diagnostic ownership hints, not permission
/// to delete or rewrite those values. The storage owner retains the original last-good record.
public struct M01LaunchStateMigration: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentSchemaVersion: UInt32 = 1

    public let schemaVersion: UInt32
    public let state: M01LaunchState
    public let unconsumedLegacyKeys: [String]

    fileprivate init(state: M01LaunchState, unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.state = state
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "M01LaunchStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M01's SET contribution to M02's single configuration schema plus separately-owned launch and
/// OS settings. `configurationRegistry()` contains only preferences M02 is authorized to write.
public enum M01Settings {
    public static let configurationSchemaVersion: UInt32 = SettingSchema.v1Version
    public static let launchStateSchemaVersion: UInt32 = M01LaunchStateMigration.currentSchemaVersion
    public static let defaultThemeAssetName = "Primary"

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    /// M02 persists these four non-secret preferences in its scoped CFG-v1 snapshot.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return [
            try descriptor(
                id: "SET-040",
                alias: "preferSheetForInfoPlistCustomization",
                kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                scope: .global,
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .reprobe
            ),
            try descriptor(
                id: "SET-042",
                alias: "preferSheetForEntitlementsCustomization",
                kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                scope: .global,
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .reprobe
            ),
            try descriptor(
                id: "SET-089",
                alias: "alwaysShowWireGuardConfig",
                kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)),
                allowedValues: booleans,
                scope: .device,
                migration: .explicitAliasMapping,
                effect: .drainOwnerWork,
                transition: .drain
            ),
            try descriptor(
                id: "SET-100",
                alias: "userCustomThemeHex",
                kind: .string,
                upstreamDefault: .absent,
                scope: .global,
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .reprobe,
                valueConstraint: .rgbOrRgbaHex
            )
        ]
    }

    /// SET-001 and SET-002 are M01-owned launch state, not M02 durable preferences. These
    /// descriptors document their type/default/owner allocation but must not be merged into the
    /// M02 configuration registry.
    public static func ownerStateDescriptors() throws -> [SettingDescriptor] {
        [
            try descriptor(
                id: "SET-001",
                alias: "firstLaunch",
                kind: .date,
                upstreamDefault: .absent,
                scope: .global,
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                writer: .application
            ),
            try descriptor(
                id: "SET-002",
                alias: "hasCompletedOnboarding",
                kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)),
                allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                scope: .global,
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                writer: .application
            )
        ]
    }

    /// SET-138 is system-owned. It is deliberately excluded from M02's registry and snapshot.
    public static func osOwnedAlternateIconDescriptor() throws -> SettingDescriptor {
        try descriptor(
            id: "SET-138",
            alias: "UIApplication.alternateIconName",
            kind: .string,
            upstreamDefault: .absent,
            scope: .global,
            migration: .none,
            effect: .ownerManaged,
            transition: .reprobe,
            writer: .application
        )
    }

    public static func migrateLaunchState(
        _ entries: [M01LegacySettingEntry],
        sourceSchema: M01LaunchStateSourceSchema
    ) throws -> M01LaunchStateMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M01SettingsContractFailure.invalid()
        }
        if case .version(let version) = sourceSchema, version != launchStateSchemaVersion {
            throw M01SettingsContractFailure.invalid()
        }

        var seen = Set<String>()
        var firstLaunch: Date?
        var hasCompletedOnboarding = false
        var unknownKeys: [String] = []

        for entry in entries {
            let normalizedKey = entry.key.lowercased()
            guard seen.insert(normalizedKey).inserted else {
                throw M01SettingsContractFailure.invalid()
            }
            switch normalizedKey {
            case "firstlaunch":
                guard entry.value.kind == .date, let date = entry.value.dateValue else {
                    throw M01SettingsContractFailure.invalid()
                }
                firstLaunch = date
            case "hascompletedonboarding":
                guard entry.value.kind == .boolean, let value = entry.value.booleanValue else {
                    throw M01SettingsContractFailure.invalid()
                }
                hasCompletedOnboarding = value
            default:
                unknownKeys.append(entry.key)
            }
        }

        return M01LaunchStateMigration(
            state: try M01LaunchState(firstLaunch: firstLaunch, hasCompletedOnboarding: hasCompletedOnboarding),
            unconsumedLegacyKeys: unknownKeys.sorted { $0.lowercased() < $1.lowercased() }
        )
    }

    /// `nil` means the system's primary icon. A non-nil value must be present in the current
    /// build's bounded icon manifest; an icon name is never persisted by M02.
    public static func alternateIconSelection(
        name: String?,
        bundledAlternateIconNames: [String]
    ) throws -> M01AlternateIconSelection {
        try M01AlternateIconSelection(name: name, bundledAlternateIconNames: bundledAlternateIconNames)
    }

    private static func descriptor(
        id rawID: String,
        alias: String,
        kind: SettingValueKind,
        upstreamDefault: ConfigurationDefault,
        allowedValues: [SettingValue]? = nil,
        scope: SettingScopeKind,
        migration: ConfigurationMigrationPolicy,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement,
        writer: ConfigurationModule = .configuration,
        valueConstraint: SettingValueConstraint = .none
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: kind,
            upstreamDefault: upstreamDefault,
            acceptedOverride: .absent,
            allowedValues: allowedValues,
            aliases: [alias],
            businessOwner: .application,
            writer: writer,
            scopes: [scope],
            migration: migration,
            effect: effect,
            transition: transition,
            valueConstraint: valueConstraint
        )
    }
}

public struct M01AlternateIconSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumBundledIconCount = 64
    public static let maximumNameBytes = 128

    public let name: String?

    public init(name: String?, bundledAlternateIconNames: [String]) throws {
        guard bundledAlternateIconNames.count <= Self.maximumBundledIconCount,
              bundledAlternateIconNames.allSatisfy(Self.isValidName),
              Set(bundledAlternateIconNames).count == bundledAlternateIconNames.count else {
            throw M01SettingsContractFailure.invalid()
        }
        if let name {
            guard Self.isValidName(name), bundledAlternateIconNames.contains(name) else {
                throw M01SettingsContractFailure.invalid()
            }
        }
        self.name = name
    }

    public var description: String { "M01AlternateIconSelection(<redacted>)" }
    public var debugDescription: String { description }

    private static func isValidName(_ name: String) -> Bool {
        !name.isEmpty
            && name.utf8.count <= maximumNameBytes
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !name.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
    }
}
