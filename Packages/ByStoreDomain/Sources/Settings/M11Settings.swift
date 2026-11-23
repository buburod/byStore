import Foundation

private enum M11SettingsFailure {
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

/// An immutable, numeric OS version supplied by the device owner. It is compatibility input,
/// not evidence that an exploit or a device operation is available.
public struct M11OperatingSystemVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let major: UInt16
    public let minor: UInt16
    public let patch: UInt16

    public init(major: Int, minor: Int = 0, patch: Int = 0) throws {
        guard (1...Int(UInt16.max)).contains(major),
              (0...Int(UInt16.max)).contains(minor),
              (0...Int(UInt16.max)).contains(patch) else {
            throw M11SettingsFailure.invalid()
        }
        self.init(major: UInt16(major), minor: UInt16(minor), patch: UInt16(patch))
    }

    private init(major: UInt16, minor: UInt16, patch: UInt16) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    private init(uncheckedMajor: UInt16, minor: UInt16, patch: UInt16) {
        major = uncheckedMajor
        self.minor = minor
        self.patch = patch
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    /// Source compatibility calculation for SET-075. byStore's supported iOS floor is 15,
    /// where this value is always false. It is recalculated from current OS evidence.
    public var activeAppLimitIncludesExtensions: Bool {
        self < Self(uncheckedMajor: 13, minor: 5, patch: 0)
    }

    /// Source compatibility window for SET-080. This is not proof that the capability works,
    /// permission to use it, or a JIT/installation grant.
    public var cowExploitCompatibilityWindow: Bool {
        let ios14 = Self(uncheckedMajor: 14, minor: 0, patch: 0)
        let ios15_7_2 = Self(uncheckedMajor: 15, minor: 7, patch: 2)
        let ios16 = Self(uncheckedMajor: 16, minor: 0, patch: 0)
        let ios16_2 = Self(uncheckedMajor: 16, minor: 2, patch: 0)
        return (self >= ios14 && self < ios15_7_2) || (self >= ios16 && self < ios16_2)
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

/// A validated application bundle identifier used by M11 owner metadata.
public struct M11BundleIdentifier: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumUTF8Bytes = 255
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let components = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard rawValue.utf8.count <= Self.maximumUTF8Bytes,
              components.count >= 2,
              components.allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy { byte in
                      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                          || byte == 45 || byte == 95
                  }
              }) else {
            throw M11SettingsFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "M11BundleIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

/// Private owner metadata is not part of the M02 CFG-v1 preference registry. The composite
/// team+device scope for SET-092 is represented explicitly instead of being flattened to either
/// a team-only or device-only configuration key.
public enum M11OwnerStateScope: String, Hashable, Sendable {
    case device
    case teamAndDevice
}

/// M11-only metadata for owner-private state. Derived leaves are read-only and are reconstructed
/// from current owner/OS facts; only M02-written preferences use SettingDescriptor.
public struct M11OwnerStateSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let alias: String
    public let valueKind: SettingValueKind
    public let defaultValue: ConfigurationDefault
    public let scope: M11OwnerStateScope
    public let storage: String
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let isDerivedReadOnly: Bool

    fileprivate init(
        id: String,
        alias: String,
        valueKind: SettingValueKind,
        defaultValue: ConfigurationDefault,
        scope: M11OwnerStateScope,
        storage: String,
        effect: ConfigurationEffect = .none,
        isDerivedReadOnly: Bool = false
    ) throws {
        self.id = try SettingID(id)
        self.alias = alias
        self.valueKind = valueKind
        self.defaultValue = defaultValue
        self.scope = scope
        self.storage = storage
        migration = .ownerReconstruction
        self.effect = effect
        self.isDerivedReadOnly = isDerivedReadOnly
    }

    public var description: String { "M11OwnerStateSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M11-owned owner-database facts. OS-derived values are recomputed on construction;
/// they are never accepted as global preferences or as capability authorization.
public struct M11DeviceOwnerState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumApplicationIdentifiers = SettingValue.maximumListCount

    public let scope: Scope
    public let legacySideloadedApps: [M11BundleIdentifier]?
    public let activeAppLimitIncludesExtensions: Bool
    public let patchedApps: [M11BundleIdentifier]?
    public let isCowExploitSupported: Bool
    public let schemaVersion: UInt32

    public init(
        scope: Scope,
        operatingSystemVersion: M11OperatingSystemVersion,
        legacySideloadedApps: [M11BundleIdentifier]?,
        patchedApps: [M11BundleIdentifier]?
    ) throws {
        guard scope.deviceID != nil,
              scope.accountID == nil,
              scope.teamID == nil,
              scope.appID == nil,
              scope.sourceID == nil,
              Self.isValidList(legacySideloadedApps),
              Self.isValidList(patchedApps) else {
            throw M11SettingsFailure.invalid()
        }
        self.scope = scope
        self.legacySideloadedApps = legacySideloadedApps
        activeAppLimitIncludesExtensions = operatingSystemVersion.activeAppLimitIncludesExtensions
        self.patchedApps = patchedApps
        isCowExploitSupported = operatingSystemVersion.cowExploitCompatibilityWindow
        schemaVersion = M11OwnerStateMigration.currentSchemaVersion
    }

    fileprivate static func isValidList(_ list: [M11BundleIdentifier]?) -> Bool {
        guard let list else { return true }
        return list.count <= maximumApplicationIdentifiers
            && Set(list).count == list.count
    }

    public var description: String { "M11DeviceOwnerState(<redacted>)" }
    public var debugDescription: String { description }
}

/// Account-derived app limit with its exact account, team and device binding. A missing limit is
/// distinct from an invalid or non-positive value and cannot be entered through a preference UI.
public struct M11TeamDeviceActiveAppsLimit: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let value: Int64?

    public init(scope: Scope, value: Int64?) throws {
        guard scope.accountID != nil,
              scope.teamID != nil,
              scope.deviceID != nil,
              scope.appID == nil,
              scope.sourceID == nil,
              value.map({ $0 > 0 }) ?? true else {
            throw M11SettingsFailure.invalid()
        }
        self.scope = scope
        self.value = value
    }

    public var description: String { "M11TeamDeviceActiveAppsLimit(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M11LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M11SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M11LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M11OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

public struct M11OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let schemaVersion: UInt32
    public let deviceState: M11DeviceOwnerState
    public let teamDeviceActiveAppsLimit: M11TeamDeviceActiveAppsLimit?
    /// Unrecognized or out-of-scope source entries remain available to the owner migration so
    /// they can be retained inertly. Their descriptions redact values and diagnostics use keys only.
    public let unconsumedLegacyEntries: [M11LegacySettingEntry]
    public var unconsumedLegacyKeys: [String] { unconsumedLegacyEntries.map(\.key) }
    /// Derived state keys are reconstructed from the current OS version, not trusted from storage.
    public let reconstructedDerivedSettingIDs: [SettingID]

    fileprivate init(
        deviceState: M11DeviceOwnerState,
        teamDeviceActiveAppsLimit: M11TeamDeviceActiveAppsLimit?,
        unconsumedLegacyEntries: [M11LegacySettingEntry]
    ) throws {
        schemaVersion = Self.currentSchemaVersion
        self.deviceState = deviceState
        self.teamDeviceActiveAppsLimit = teamDeviceActiveAppsLimit
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        reconstructedDerivedSettingIDs = try [SettingID("SET-075"), SettingID("SET-080")]
    }

    public var description: String { "M11OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M11 view of one committed global CFG-v1 snapshot. The expected revision is mandatory
/// so an owner never applies delayed delivery to a newer or different saved configuration.
public struct M11GlobalConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isInstallConfirmationEnabled: Bool
    public let isClearCustomizationsOnUninstallEnabled: Bool
    public let isAutoLaunchAppAfterInstallEnabled: Bool
    public let permissionCheckingDisabled: Bool

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .global else {
            throw M11SettingsFailure.invalid(scope: expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M11Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M11SettingsFailure.stale(scope: expectedScope)
        }

        let descriptors = try M11Settings.configurationRegistry()
        func value(_ rawID: String) throws -> SettingValue {
            try M11Settings.validatedValue(
                rawID,
                snapshot: snapshot,
                expectedScope: expectedScope,
                registry: descriptors
            )
        }
        func boolean(_ rawID: String) throws -> Bool {
            guard let result = try value(rawID).booleanValue else {
                throw M11SettingsFailure.invalid(scope: expectedScope)
            }
            return result
        }

        scope = expectedScope
        revision = snapshot.revision
        isInstallConfirmationEnabled = try boolean(M11Settings.installConfirmationSettingID)
        isClearCustomizationsOnUninstallEnabled = try boolean(M11Settings.clearCustomizationsSettingID)
        isAutoLaunchAppAfterInstallEnabled = try boolean(M11Settings.autoLaunchAfterInstallSettingID)
        permissionCheckingDisabled = try boolean(M11Settings.permissionCheckingDisabledSettingID)
    }

    public var description: String { "M11GlobalConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable device-scoped projection for the M11 app-limit preference. A true preference does
/// not prove a compatible device capability or authorize any bypass implementation.
public struct M11DeviceConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isAppLimitDisabled: Bool

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .device else {
            throw M11SettingsFailure.invalid(scope: expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M11Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M11SettingsFailure.stale(scope: expectedScope)
        }
        let registry = try M11Settings.configurationRegistry()
        guard let value = try M11Settings.validatedValue(
            M11Settings.appLimitDisabledSettingID,
            snapshot: snapshot,
            expectedScope: expectedScope,
            registry: registry
        ).booleanValue else {
            throw M11SettingsFailure.invalid(scope: expectedScope)
        }
        scope = expectedScope
        revision = snapshot.revision
        isAppLimitDisabled = value
    }

    public var description: String { "M11DeviceConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M11's M02-written CFG-v1 preferences and separately reconstructed private owner state.
/// Session values and OS facts are intentionally not registered as global preferences.
public enum M11Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version

    public static let installConfirmationSettingID = "SET-029"
    public static let clearCustomizationsSettingID = "SET-030"
    public static let autoLaunchAfterInstallSettingID = "SET-031"
    public static let appLimitDisabledSettingID = "SET-035"
    public static let legacySideloadedAppsSettingID = "SET-073"
    public static let activeAppLimitIncludesExtensionsSettingID = "SET-075"
    public static let patchedAppsSettingID = "SET-076"
    public static let cowExploitSupportedSettingID = "SET-080"
    public static let permissionCheckingDisabledSettingID = "SET-081"
    public static let activeAppsLimitSettingID = "SET-092"

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// Only M02-written durable preferences belong here. M11-owned DB values and derived OS facts
    /// are deliberately excluded.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        return [
            try descriptor(
                id: installConfirmationSettingID,
                alias: "isInstallConfirmationEnabled",
                upstreamDefault: .value(SettingValue(boolean: true)),
                acceptedOverride: .absent,
                scope: .global,
                effect: .nextOperation
            ),
            try descriptor(
                id: clearCustomizationsSettingID,
                alias: "isClearCustomizationsOnUninstallEnabled",
                upstreamDefault: .value(SettingValue(boolean: true)),
                acceptedOverride: .absent,
                scope: .global,
                effect: .nextOperation
            ),
            try descriptor(
                id: autoLaunchAfterInstallSettingID,
                alias: "isAutoLaunchAppAfterInstallEnabled",
                upstreamDefault: .value(SettingValue(boolean: false)),
                acceptedOverride: .absent,
                scope: .global,
                effect: .nextOperation
            ),
            try descriptor(
                id: appLimitDisabledSettingID,
                alias: "isAppLimitDisabled",
                upstreamDefault: .value(SettingValue(boolean: false)),
                acceptedOverride: .absent,
                scope: .device,
                effect: .drainOwnerWork,
                transition: .drain
            ),
            try descriptor(
                id: permissionCheckingDisabledSettingID,
                alias: "permissionCheckingDisabled",
                upstreamDefault: .value(SettingValue(boolean: true)),
                acceptedOverride: .value(SettingValue(boolean: false)),
                scope: .global,
                effect: .nextOperation
            )
        ]
    }

    /// Describes M11-owned private state without placing it in M02's SettingDescriptorRegistry.
    public static func ownerStateSchema() throws -> [M11OwnerStateSettingDescriptor] {
        [
            try M11OwnerStateSettingDescriptor(
                id: legacySideloadedAppsSettingID,
                alias: "legacySideloadedApps",
                valueKind: .stringList,
                defaultValue: .absent,
                scope: .device,
                storage: "M11 device owner database"
            ),
            try M11OwnerStateSettingDescriptor(
                id: activeAppLimitIncludesExtensionsSettingID,
                alias: "activeAppLimitIncludesExtensions",
                valueKind: .boolean,
                defaultValue: .value(SettingValue(boolean: false)),
                scope: .device,
                storage: "M11 device owner database; recomputed from OS version",
                isDerivedReadOnly: true
            ),
            try M11OwnerStateSettingDescriptor(
                id: patchedAppsSettingID,
                alias: "patchedApps",
                valueKind: .stringList,
                defaultValue: .absent,
                scope: .device,
                storage: "M11 device owner database"
            ),
            try M11OwnerStateSettingDescriptor(
                id: cowExploitSupportedSettingID,
                alias: "isCowExploitSupported",
                valueKind: .boolean,
                defaultValue: .absent,
                scope: .device,
                storage: "M11 device owner database; recomputed from OS version",
                isDerivedReadOnly: true
            ),
            try M11OwnerStateSettingDescriptor(
                id: activeAppsLimitSettingID,
                alias: "activeAppsLimit",
                valueKind: .integer,
                defaultValue: .absent,
                scope: .teamAndDevice,
                storage: "M11 team+device owner database",
                isDerivedReadOnly: true
            )
        ]
    }

    /// Imports only explicitly mapped M11 legacy owner keys. Derived values are recalculated from
    /// current OS input. SET-092 remains unconsumed if its exact team+device scope is unavailable.
    public static func migrateOwnerState(
        _ entries: [M11LegacySettingEntry],
        sourceSchema: M11OwnerStateSourceSchema,
        deviceScope: Scope,
        teamDeviceScope: Scope? = nil,
        operatingSystemVersion: M11OperatingSystemVersion
    ) throws -> M11OwnerStateMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M11SettingsFailure.invalid()
        }
        if case .version(let version) = sourceSchema, version != M11OwnerStateMigration.currentSchemaVersion {
            throw M11SettingsFailure.invalid()
        }
        guard isDeviceOnlyScope(deviceScope),
              teamDeviceScope.map({ isMatchingTeamDeviceScope($0, deviceScope: deviceScope) }) ?? true else {
            throw M11SettingsFailure.invalid()
        }

        enum Key: Hashable {
            case legacyApps
            case includesExtensions
            case patchedApps
            case cowCompatibility
            case activeAppsLimit
        }
        let keyMap: [String: Key] = [
            "SET-073": .legacyApps, "legacySideloadedApps": .legacyApps,
            "SET-075": .includesExtensions, "activeAppLimitIncludesExtensions": .includesExtensions,
            "SET-076": .patchedApps, "patchedApps": .patchedApps,
            "SET-080": .cowCompatibility, "isCowExploitSupported": .cowCompatibility,
            "SET-092": .activeAppsLimit, "activeAppsLimit": .activeAppsLimit
        ]
        var seenKeys = Set<String>()
        var seenFields = Set<Key>()
        var lists: [Key: [M11BundleIdentifier]] = [:]
        var legacyLimit: Int64?
        var legacyLimitEntry: M11LegacySettingEntry?
        var unconsumedEntries: [M11LegacySettingEntry] = []

        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M11SettingsFailure.invalid()
            }
            guard let field = keyMap[entry.key] else {
                unconsumedEntries.append(entry)
                continue
            }
            guard seenFields.insert(field).inserted else {
                throw M11SettingsFailure.invalid()
            }

            switch field {
            case .legacyApps, .patchedApps:
                guard entry.value.kind == .stringList,
                      let rawValues = entry.value.stringListValue,
                      rawValues.count <= M11DeviceOwnerState.maximumApplicationIdentifiers else {
                    throw M11SettingsFailure.invalid()
                }
                let identifiers = try rawValues.map(M11BundleIdentifier.init)
                guard Set(identifiers).count == identifiers.count else {
                    throw M11SettingsFailure.invalid()
                }
                lists[field] = identifiers
            case .includesExtensions, .cowCompatibility:
                guard entry.value.kind == .boolean, entry.value.booleanValue != nil else {
                    throw M11SettingsFailure.invalid()
                }
                // The persisted Boolean is stale compatibility metadata, not current OS evidence.
            case .activeAppsLimit:
                guard entry.value.kind == .integer,
                      let limit = entry.value.integerValue,
                      limit > 0 else {
                    throw M11SettingsFailure.invalid()
                }
                legacyLimit = limit
                legacyLimitEntry = entry
            }
        }

        let deviceState = try M11DeviceOwnerState(
            scope: deviceScope,
            operatingSystemVersion: operatingSystemVersion,
            legacySideloadedApps: lists[.legacyApps],
            patchedApps: lists[.patchedApps]
        )
        let activeLimit: M11TeamDeviceActiveAppsLimit?
        if let legacyLimit, let teamDeviceScope {
            activeLimit = try M11TeamDeviceActiveAppsLimit(
                scope: teamDeviceScope,
                value: legacyLimit
            )
        } else {
            activeLimit = nil
            if let legacyLimitEntry { unconsumedEntries.append(legacyLimitEntry) }
        }
        return try M11OwnerStateMigration(
            deviceState: deviceState,
            teamDeviceActiveAppsLimit: activeLimit,
            unconsumedLegacyEntries: unconsumedEntries
        )
    }

    fileprivate static func validatedValue(
        _ rawID: String,
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> SettingValue {
        let id = try SettingID(rawID)
        guard let descriptor = registry.descriptor(for: id) else {
            throw M11SettingsFailure.invalid(scope: expectedScope)
        }
        guard let row = snapshot.setting(id) else {
            guard case .value(let defaultValue) = descriptor.effectiveDefault else {
                throw M11SettingsFailure.invalid(scope: expectedScope)
            }
            return defaultValue
        }
        guard row.identity.scope == expectedScope,
              row.businessOwner == .operations,
              row.value.kind == descriptor.valueKind,
              descriptor.definition.allowedValues.map({ $0.contains(row.value) }) ?? true,
              (try? descriptor.normalizedValue(row.value)) == row.value else {
            throw M11SettingsFailure.invalid(scope: expectedScope)
        }
        return row.value
    }

    private static func descriptor(
        id rawID: String,
        alias: String,
        upstreamDefault: ConfigurationDefault,
        acceptedOverride: ConfigurationDefault,
        scope: SettingScopeKind,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement = .none
    ) throws -> SettingDescriptor {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: .boolean,
            upstreamDefault: upstreamDefault,
            acceptedOverride: acceptedOverride,
            allowedValues: booleans,
            aliases: [alias],
            businessOwner: .operations,
            writer: .configuration,
            scopes: [scope],
            migration: .explicitAliasMapping,
            effect: effect,
            transition: transition,
            requiresExplicitAuthorization: true
        )
    }

    private static func isDeviceOnlyScope(_ scope: Scope) -> Bool {
        scope.deviceID != nil && scope.accountID == nil && scope.teamID == nil
            && scope.appID == nil && scope.sourceID == nil
    }

    private static func isMatchingTeamDeviceScope(_ scope: Scope, deviceScope: Scope) -> Bool {
        scope.installationID == deviceScope.installationID
            && scope.deviceID == deviceScope.deviceID
            && scope.accountID != nil
            && scope.teamID != nil
            && scope.appID == nil
            && scope.sourceID == nil
    }
}
