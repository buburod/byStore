import Foundation

private enum M05SettingsFailure {
    static func invalid(scope: Scope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope
        )
    }

    static func stale(scope: Scope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: .staleGeneration,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            scope: scope
        )
    }
}

/// The only accepted composite owner-state scope for SET-063.
public enum M05OwnerStateScope: String, Hashable, Sendable {
    case teamAndDevice
}

/// Scope identity carried by an independently persisted source record. A UserDefaults value has
/// no such provenance; adapters must not manufacture it from the requested destination scope.
public struct M05LegacyScopeProvenance: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    /// Reuses the existing bound for keys in retained legacy compatibility data.
    public static let maximumIdentifierBytes = ConfigurationCompatibilityEntry.maximumKeyBytes

    public let scope: Scope
    public let accountGeneration: AccountGeneration?
    public let teamGeneration: TeamGeneration?
    public let deviceGeneration: DeviceGeneration?

    /// Semantic identity and generation bytes retained with a legacy entry. Fixed identity and
    /// generation components are counted alongside the variable team identifier.
    var boundedUTF8ByteCount: Int {
        scope.installationID.rawValue.uuidString.utf8.count
            + (scope.accountID?.rawValue.uuidString.utf8.count ?? 0)
            + (scope.teamID?.rawValue.utf8.count ?? 0)
            + (scope.deviceID?.rawValue.uuidString.utf8.count ?? 0)
            + (accountGeneration == nil ? 0 : MemoryLayout<UInt64>.size)
            + (teamGeneration == nil ? 0 : MemoryLayout<UInt64>.size)
            + (deviceGeneration == nil ? 0 : MemoryLayout<UInt64>.size)
    }

    public init(
        scope: Scope,
        accountGeneration: AccountGeneration? = nil,
        teamGeneration: TeamGeneration? = nil,
        deviceGeneration: DeviceGeneration? = nil
    ) throws {
        guard scope.accountID != nil,
              let teamID = scope.teamID,
              teamID.rawValue.utf8.count <= Self.maximumIdentifierBytes,
              scope.appID == nil,
              scope.sourceID == nil else {
            throw M05SettingsFailure.invalid(scope: scope)
        }

        if scope.deviceID != nil {
            guard accountGeneration != nil,
                  teamGeneration != nil,
                  deviceGeneration != nil else {
                throw M05SettingsFailure.invalid(scope: scope)
            }
        } else {
            guard deviceGeneration == nil,
                  (accountGeneration == nil) == (teamGeneration == nil) else {
                throw M05SettingsFailure.invalid(scope: scope)
            }
        }

        self.scope = scope
        self.accountGeneration = accountGeneration
        self.teamGeneration = teamGeneration
        self.deviceGeneration = deviceGeneration
    }

    public var description: String { "M05LegacyScopeProvenance(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded legacy data passed to a pure migration. Optional source provenance must come from
/// the persisted source record; it is never inferred from a destination team or device.
public struct M05LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: M05LegacyScopeProvenance?

    public init(
        key: String,
        value: SettingValue,
        sourceScopeProvenance: M05LegacyScopeProvenance? = nil
    ) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M05SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M05LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M05ConfigurationSourceSchema: Hashable, Sendable {
    /// Installation-scoped UserDefaults has no verified team provenance.
    case unversionedUserDefaults
    /// An already scoped configuration record with independently persisted scope provenance.
    case version(UInt32)
}

/// Deterministic migration output. Unscoped SET-037 values stay inert and unconsumed.
public struct M05ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M05LegacySettingEntry]
    public var migratedSettingIDs: [SettingID] { settings.map(\.identity.id) }
    public var unconsumedLegacyKeys: [String] { unconsumedLegacyEntries.map(\.key) }

    fileprivate init(settings: [ConfigurationSetting], unconsumedLegacyEntries: [M05LegacySettingEntry]) {
        schemaVersion = SettingSchema.v1Version
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M05ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable, revision-bound M05 compatibility preference projection. The Boolean is data for
/// M02's compatibility editor only; it never authorizes or performs App ID deletion.
public struct M05TeamConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let freeAccountAppIDDeletionCompatibilityValue: Bool

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .team else {
            throw M05SettingsFailure.invalid(scope: expectedScope.identity)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M05Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M05SettingsFailure.stale(scope: expectedScope.identity)
        }

        guard let descriptor = try M05Settings.configurationDescriptors().first else {
            throw M05SettingsFailure.invalid(scope: expectedScope.identity)
        }

        let preference: Bool
        if let row = snapshot.setting(descriptor.id) {
            guard row.identity.scope == expectedScope,
                  row.businessOwner == .developerPortal,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues?.contains(row.value) ?? true,
                  let boolean = row.value.booleanValue else {
                throw M05SettingsFailure.invalid(scope: expectedScope.identity)
            }
            preference = boolean
        } else {
            guard case .value(let defaultValue) = descriptor.effectiveDefault,
                  let boolean = defaultValue.booleanValue else {
                throw M05SettingsFailure.invalid(scope: expectedScope.identity)
            }
            preference = boolean
        }

        scope = expectedScope
        revision = snapshot.revision
        freeAccountAppIDDeletionCompatibilityValue = preference
    }

    public var description: String { "M05TeamConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Metadata for the owner-database SET-063 leaf. It is deliberately separate from CFG-v1:
/// M05 is its sole writer, and the value is scoped to one account, team and device.
public struct M05OwnerStateSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let alias: String
    public let valueKind: SettingValueKind
    public let defaultValue: ConfigurationDefault
    public let owner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: M05OwnerStateScope
    public let storage: String
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let transition: ConfigurationTransitionRequirement
    public let isDerivedReadOnly: Bool

    fileprivate init() throws {
        id = try SettingID(M05Settings.deviceRegisteredSettingID)
        alias = "isDeviceRegistered"
        valueKind = .boolean
        defaultValue = .value(SettingValue(boolean: false))
        owner = .developerPortal
        writer = .developerPortal
        scope = .teamAndDevice
        storage = "M05 team/device owner database"
        migration = .ownerReconstruction
        effect = .ownerManaged
        transition = .none
        isDerivedReadOnly = false
    }

    public var description: String { "M05OwnerStateSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen identity and generation binding for M05-owned registration metadata. This value carries
/// no session generation: registration metadata is team/device scoped, not session authority.
public struct M05RegistrationContext: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let accountGeneration: AccountGeneration
    public let teamGeneration: TeamGeneration
    public let deviceGeneration: DeviceGeneration

    public init(
        scope: Scope,
        accountGeneration: AccountGeneration,
        teamGeneration: TeamGeneration,
        deviceGeneration: DeviceGeneration
    ) throws {
        guard scope.accountID != nil,
              scope.teamID != nil,
              scope.deviceID != nil,
              scope.appID == nil,
              scope.sourceID == nil else {
            throw M05SettingsFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.accountGeneration = accountGeneration
        self.teamGeneration = teamGeneration
        self.deviceGeneration = deviceGeneration
    }

    public var description: String { "M05RegistrationContext(<redacted>)" }
    public var debugDescription: String { description }
}

/// M05-owned cached registration metadata. A cached true value remains only a hint and always
/// requires current Portal/device revalidation; this type exposes no registration authorization.
public struct M05DeviceRegistrationState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let context: M05RegistrationContext
    public let cachedRegistrationHint: Bool
    public let schemaVersion: UInt32

    public var requiresCurrentRegistrationRevalidation: Bool { true }

    public init(context: M05RegistrationContext, cachedRegistrationHint: Bool = false) {
        self.context = context
        self.cachedRegistrationHint = cachedRegistrationHint
        schemaVersion = Self.currentSchemaVersion
    }

    /// Confirms only that persisted metadata belongs to the same current identity generations.
    /// It does not verify registration with the Developer Portal.
    public func validateBinding(against currentContext: M05RegistrationContext) throws {
        guard context == currentContext else {
            throw M05SettingsFailure.stale(scope: currentContext.scope)
        }
    }

    public var description: String { "M05DeviceRegistrationState(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M05OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Deterministic owner-state reconstruction. Unscoped legacy flags are retained inertly and
/// reconstructed as false; scoped v1 hints remain non-authoritative and require revalidation.
public struct M05OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let deviceRegistrationState: M05DeviceRegistrationState
    public let unconsumedLegacyEntries: [M05LegacySettingEntry]
    public let reconstructedSettingIDs: [SettingID]
    public var unconsumedLegacyKeys: [String] { unconsumedLegacyEntries.map(\.key) }

    fileprivate init(
        deviceRegistrationState: M05DeviceRegistrationState,
        unconsumedLegacyEntries: [M05LegacySettingEntry]
    ) throws {
        schemaVersion = M05DeviceRegistrationState.currentSchemaVersion
        self.deviceRegistrationState = deviceRegistrationState
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        reconstructedSettingIDs = [try SettingID(M05Settings.deviceRegisteredSettingID)]
    }

    public var description: String { "M05OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M05Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let ownerStateSchemaVersion = M05DeviceRegistrationState.currentSchemaVersion

    public static let freeAccountAppIDDeletionSettingID = "SET-037"
    public static let deviceRegisteredSettingID = "SET-063"
    public static let freeAccountAppIDDeletionLegacyAlias = "freeAcctAppIdDeletion"
    public static let deviceRegisteredLegacyAlias = "isDeviceRegistered"

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        [
            try SettingDescriptor(
                id: SettingID(freeAccountAppIDDeletionSettingID),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)),
                allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                aliases: [freeAccountAppIDDeletionLegacyAlias],
                businessOwner: .developerPortal,
                writer: .configuration,
                scopes: [.team],
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .none
            )
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    public static func ownerStateDescriptors() throws -> [M05OwnerStateSettingDescriptor] {
        [try M05OwnerStateSettingDescriptor()]
    }

    /// Migrates only the exact SET-037 identifier/alias and Boolean type. An installation-scoped
    /// UserDefaults input has no team provenance and is therefore preserved as inert compatibility
    /// data. A scoped source record is accepted only when its persisted stable scope equals the target.
    /// Account/team generations fence live work, while the same logical team's saved preference
    /// remains readable across generation renewal under CON-M02.
    public static func migrateConfiguration(
        _ entries: [M05LegacySettingEntry],
        sourceSchema: M05ConfigurationSourceSchema,
        teamScope: SettingScope
    ) throws -> M05ConfigurationMigration {
        guard teamScope.kind == .team,
              entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M05SettingsFailure.invalid(scope: teamScope.identity)
        }
        if case .version(let version) = sourceSchema, version != configurationSchemaVersion {
            throw M05SettingsFailure.invalid(scope: teamScope.identity)
        }

        let recognizedKeys = [freeAccountAppIDDeletionSettingID, freeAccountAppIDDeletionLegacyAlias]
        var seenKeys = Set<String>()
        var didSeeSetting = false
        var migrated: [ConfigurationSetting] = []
        var unconsumed: [M05LegacySettingEntry] = []
        var retainedBytes = 0

        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M05SettingsFailure.invalid(scope: teamScope.identity)
            }
            guard recognizedKeys.contains(entry.key) else {
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: teamScope.identity)
                continue
            }
            guard !didSeeSetting,
                  entry.value.kind == .boolean,
                  let _ = entry.value.booleanValue else {
                throw M05SettingsFailure.invalid(scope: teamScope.identity)
            }
            didSeeSetting = true

            if case .unversionedUserDefaults = sourceSchema {
                guard entry.sourceScopeProvenance == nil else {
                    throw M05SettingsFailure.invalid(scope: teamScope.identity)
                }
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: teamScope.identity)
                continue
            }

            guard let provenance = entry.sourceScopeProvenance else {
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: teamScope.identity)
                continue
            }
            guard provenance.scope == teamScope.identity,
                  provenance.scope.deviceID == nil else {
                throw M05SettingsFailure.stale(scope: teamScope.identity)
            }

            let id = try SettingID(freeAccountAppIDDeletionSettingID)
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: id, scope: teamScope),
                value: entry.value,
                businessOwner: .developerPortal
            ))
        }

        return M05ConfigurationMigration(settings: migrated, unconsumedLegacyEntries: unconsumed)
    }

    /// Reconstructs the scoped owner row without treating unscoped UserDefaults state as authority.
    /// Owner-v1 data is consumed only when its persisted scope and account/team/device generations
    /// match the current context; all returned states still require a live registration check.
    public static func migrateOwnerState(
        _ entries: [M05LegacySettingEntry],
        sourceSchema: M05OwnerStateSourceSchema,
        currentContext: M05RegistrationContext
    ) throws -> M05OwnerStateMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M05SettingsFailure.invalid(scope: currentContext.scope)
        }
        if case .version(let version) = sourceSchema,
           version != M05DeviceRegistrationState.currentSchemaVersion {
            throw M05SettingsFailure.invalid(scope: currentContext.scope)
        }

        let recognizedKeys = [deviceRegisteredSettingID, deviceRegisteredLegacyAlias]
        var seenKeys = Set<String>()
        var didSeeSetting = false
        var cachedHint = false
        var unconsumed: [M05LegacySettingEntry] = []
        var retainedBytes = 0

        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M05SettingsFailure.invalid(scope: currentContext.scope)
            }
            guard recognizedKeys.contains(entry.key) else {
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: currentContext.scope)
                continue
            }
            guard !didSeeSetting,
                  entry.value.kind == .boolean,
                  let value = entry.value.booleanValue else {
                throw M05SettingsFailure.invalid(scope: currentContext.scope)
            }
            didSeeSetting = true

            if case .unversionedUserDefaults = sourceSchema {
                guard entry.sourceScopeProvenance == nil else {
                    throw M05SettingsFailure.invalid(scope: currentContext.scope)
                }
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: currentContext.scope)
                continue
            }

            guard let provenance = entry.sourceScopeProvenance else {
                try Self.retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: currentContext.scope)
                continue
            }
            guard provenance.scope == currentContext.scope,
                  provenance.accountGeneration == currentContext.accountGeneration,
                  provenance.teamGeneration == currentContext.teamGeneration,
                  provenance.deviceGeneration == currentContext.deviceGeneration else {
                throw M05SettingsFailure.stale(scope: currentContext.scope)
            }
            cachedHint = value
        }

        return try M05OwnerStateMigration(
            deviceRegistrationState: M05DeviceRegistrationState(
                context: currentContext,
                cachedRegistrationHint: cachedHint
            ),
            unconsumedLegacyEntries: unconsumed
        )
    }

    private static func retain(
        _ entry: M05LegacySettingEntry,
        in entries: inout [M05LegacySettingEntry],
        byteCount: inout Int,
        scope: Scope
    ) throws {
        let (keyAndValueBytes, keyValueOverflow) = entry.key.utf8.count
            .addingReportingOverflow(entry.value.boundedUTF8ByteCount)
        let (entryBytes, provenanceOverflow) = keyAndValueBytes.addingReportingOverflow(
            entry.sourceScopeProvenance?.boundedUTF8ByteCount ?? 0
        )
        let (totalBytes, totalOverflow) = byteCount.addingReportingOverflow(entryBytes)
        guard !keyValueOverflow, !provenanceOverflow, !totalOverflow,
              totalBytes <= ConfigSnapshot.maximumCompatibilityBytes else {
            throw M05SettingsFailure.invalid(scope: scope)
        }
        byteCount = totalBytes
        entries.append(entry)
    }
}
