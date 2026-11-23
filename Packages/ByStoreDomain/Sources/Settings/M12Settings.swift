import Foundation

private enum M12SettingsFailure {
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

/// Numeric OS input used only to reconstruct M12's legacy compatibility fact. It is not a
/// capability qualification or evidence that a legacy operation is executable.
public struct M12OperatingSystemVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let major: UInt16
    public let minor: UInt16
    public let patch: UInt16

    public init(major: Int, minor: Int = 0, patch: Int = 0) throws {
        guard (1...Int(UInt16.max)).contains(major),
              (0...Int(UInt16.max)).contains(minor),
              (0...Int(UInt16.max)).contains(patch) else {
            throw M12SettingsFailure.invalid()
        }
        self.major = UInt16(major)
        self.minor = UInt16(minor)
        self.patch = UInt16(patch)
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    /// Source-compatible SET-074 calculation. The deployment floor makes this false in normal
    /// byStore use; a true value is not permission or proof that a legacy workflow can run.
    public var supportsLegacyDeactivation: Bool {
        self < Self(uncheckedMajor: 13, minor: 5, patch: 0)
    }

    private init(uncheckedMajor: UInt16, minor: UInt16, patch: UInt16) {
        major = uncheckedMajor
        self.minor = minor
        self.patch = patch
    }

    public var description: String { "\(major).\(minor).\(patch)" }
}

/// SET-074 owner-state allocation. It is intentionally separate from M02's CFG-v1 registry:
/// only M12 may reconstruct it from current device OS evidence.
public struct M12OwnerStateSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let alias: String
    public let valueKind: SettingValueKind
    public let defaultValue: ConfigurationDefault
    public let owner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: SettingScopeKind
    public let storage: String
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let isDerivedReadOnly: Bool

    fileprivate init() throws {
        id = try SettingID(M12Settings.legacyDeactivationSupportedSettingID)
        alias = "isLegacyDeactivationSupported"
        valueKind = .boolean
        defaultValue = .value(SettingValue(boolean: false))
        owner = .dataTransfer
        writer = .dataTransfer
        scope = .device
        storage = "M12 device owner database; reconstructed from current OS version"
        migration = .ownerReconstruction
        effect = .none
        isDerivedReadOnly = true
    }

    public var description: String { "M12OwnerStateSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M12-owned device facts. SET-074 is always derived from current OS input, never read
/// as an authoritative persisted Boolean and never placed in a global configuration snapshot.
public struct M12DeviceOwnerState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let scope: Scope
    public let operatingSystemVersion: M12OperatingSystemVersion
    public let isLegacyDeactivationSupported: Bool
    public let schemaVersion: UInt32

    public init(scope: Scope, operatingSystemVersion: M12OperatingSystemVersion) throws {
        guard Self.isDeviceOnly(scope) else { throw M12SettingsFailure.invalid() }
        self.scope = scope
        self.operatingSystemVersion = operatingSystemVersion
        isLegacyDeactivationSupported = operatingSystemVersion.supportsLegacyDeactivation
        schemaVersion = Self.currentSchemaVersion
    }

    fileprivate static func isDeviceOnly(_ scope: Scope) -> Bool {
        scope.deviceID != nil && scope.accountID == nil && scope.teamID == nil
            && scope.appID == nil && scope.sourceID == nil
    }

    public var description: String { "M12DeviceOwnerState(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded legacy input. Values are preserved only in inert, unconsumed migration output; all
/// diagnostics redact both keys and values.
public struct M12LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M12SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M12LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M12OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Deterministic, side-effect-free owner-state migration result. Unknown entries remain inert and
/// available to the original owner; the recognized SET-074 value is always reconstructed.
public struct M12OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let deviceState: M12DeviceOwnerState
    public let unconsumedLegacyEntries: [M12LegacySettingEntry]
    public let reconstructedDerivedSettingIDs: [SettingID]

    public var unconsumedLegacyKeys: [String] { unconsumedLegacyEntries.map(\.key) }

    fileprivate init(
        deviceState: M12DeviceOwnerState,
        unconsumedLegacyEntries: [M12LegacySettingEntry]
    ) throws {
        schemaVersion = M12DeviceOwnerState.currentSchemaVersion
        self.deviceState = deviceState
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        reconstructedDerivedSettingIDs = [try SettingID(M12Settings.legacyDeactivationSupportedSettingID)]
    }

    public var description: String { "M12OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable projection of the committed M02 global configuration consumed by M12. The
/// preference controls only the next plan; it does not establish completeness or authorize skips.
public struct M12BackupConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let skipNonCopyableBackupFiles: Bool

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .global else {
            throw M12SettingsFailure.invalid(scope: expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M12Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M12SettingsFailure.stale(scope: expectedScope)
        }

        guard let descriptor = try M12Settings.configurationDescriptors().first else {
            throw M12SettingsFailure.invalid(scope: expectedScope)
        }
        let settingID = descriptor.id
        let resolvedValue: SettingValue
        if let row = snapshot.setting(settingID) {
            guard row.identity.scope == expectedScope,
                  row.businessOwner == .dataTransfer,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues?.contains(row.value) ?? true,
                  (try? descriptor.normalizedValue(row.value)) == row.value,
                  let boolean = row.value.booleanValue else {
                throw M12SettingsFailure.invalid(scope: expectedScope)
            }
            resolvedValue = SettingValue(boolean: boolean)
        } else {
            guard case .value(let defaultValue) = descriptor.effectiveDefault else {
                throw M12SettingsFailure.invalid(scope: expectedScope)
            }
            resolvedValue = defaultValue
        }

        guard let value = resolvedValue.booleanValue else {
            throw M12SettingsFailure.invalid(scope: expectedScope)
        }
        scope = expectedScope
        revision = snapshot.revision
        skipNonCopyableBackupFiles = value
    }

    public var description: String { "M12BackupConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M12's M02-written preference and separately reconstructed, device-owned OS compatibility
/// state. Only SET-033 belongs in CFG-v1; SET-074 remains an M12 owner-state fact.
public enum M12Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let ownerStateSchemaVersion = M12DeviceOwnerState.currentSchemaVersion

    public static let skipNonCopyableBackupFilesSettingID = "SET-033"
    public static let legacyDeactivationSupportedSettingID = "SET-074"

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// SET-033 uses the source default true and the explicitly accepted byStore default false.
    /// M02 is its sole durable writer; M12 consumes the immutable committed snapshot.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        [
            try SettingDescriptor(
                id: try SettingID(skipNonCopyableBackupFilesSettingID),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                acceptedOverride: .value(SettingValue(boolean: false)),
                allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                aliases: ["skipNonCopyableBackupFiles"],
                businessOwner: .dataTransfer,
                writer: .configuration,
                scopes: [.global],
                migration: .explicitAliasMapping,
                effect: .nextOperation,
                transition: .none
            )
        ]
    }

    /// SET-074 documents M12 ownership without registering an OS-derived value in CFG-v1.
    public static func ownerStateDescriptors() throws -> [M12OwnerStateSettingDescriptor] {
        [try M12OwnerStateSettingDescriptor()]
    }

    public static func migrateOwnerState(
        _ entries: [M12LegacySettingEntry],
        sourceSchema: M12OwnerStateSourceSchema,
        deviceScope: Scope,
        operatingSystemVersion: M12OperatingSystemVersion
    ) throws -> M12OwnerStateMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries,
              M12DeviceOwnerState.isDeviceOnly(deviceScope) else {
            throw M12SettingsFailure.invalid()
        }
        if case .version(let version) = sourceSchema,
           version != M12DeviceOwnerState.currentSchemaVersion {
            throw M12SettingsFailure.invalid()
        }

        var seenKeys = Set<String>()
        var seenDerivedField = false
        var retainedLegacyBytes = 0
        var unconsumedEntries: [M12LegacySettingEntry] = []
        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M12SettingsFailure.invalid()
            }
            guard entry.key == legacyDeactivationSupportedSettingID
                    || entry.key == "isLegacyDeactivationSupported" else {
                let (entryBytes, entryOverflow) = entry.key.utf8.count
                    .addingReportingOverflow(entry.value.boundedUTF8ByteCount)
                let (totalBytes, totalOverflow) = retainedLegacyBytes.addingReportingOverflow(entryBytes)
                guard !entryOverflow, !totalOverflow,
                      totalBytes <= ConfigSnapshot.maximumCompatibilityBytes else {
                    throw M12SettingsFailure.invalid()
                }
                retainedLegacyBytes = totalBytes
                unconsumedEntries.append(entry)
                continue
            }
            guard !seenDerivedField,
                  entry.value.kind == .boolean,
                  entry.value.booleanValue != nil else {
                throw M12SettingsFailure.invalid()
            }
            // The old persisted bit is accepted only as schema input and is never trusted.
            seenDerivedField = true
        }

        return try M12OwnerStateMigration(
            deviceState: M12DeviceOwnerState(
                scope: deviceScope,
                operatingSystemVersion: operatingSystemVersion
            ),
            unconsumedLegacyEntries: unconsumedEntries
        )
    }
}
