import Foundation

private enum M15SettingsFailure {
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
                domain: .persistence,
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

public enum M15OwnerSettingScope: String, Hashable, Sendable {
    case installationGlobal
}

public enum M15OwnerSettingStorage: String, Hashable, Sendable {
    case ownerDatabase
}

public enum M15OwnerSettingPrivacy: String, Hashable, Sendable {
    case privateMetadata
}

public enum M15OwnerSettingMigrationPolicy: String, Hashable, Sendable {
    case ownerV1RevalidateOrReconstruct
}

public enum M15OwnerSettingEffect: String, Hashable, Sendable {
    case internalState
}

public enum M15OwnerSettingRestartPolicy: String, Hashable, Sendable {
    case none
}

/// SET-072 is M15-owned internal state, not an M02 CFG-v1 preference. Keeping this descriptor
/// distinct from `SettingDescriptor` prevents configuration candidates and ChangePlans from
/// writing notification-owner state.
public struct M15OwnerSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let legacyKey: String
    public let valueKind: SettingValueKind
    public let sourceDefault: SettingValue
    public let acceptedDefault: Bool
    public let allowedValues: [SettingValue]
    public let businessOwner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: M15OwnerSettingScope
    public let storage: M15OwnerSettingStorage
    public let privacy: M15OwnerSettingPrivacy
    public let migration: M15OwnerSettingMigrationPolicy
    public let readConsumer: ConfigurationModule
    public let effect: M15OwnerSettingEffect
    public let restartPolicy: M15OwnerSettingRestartPolicy

    fileprivate init() throws {
        id = try SettingID(M15Settings.set072)
        legacyKey = M15Settings.legacyKey
        valueKind = .boolean
        sourceDefault = SettingValue(boolean: false)
        acceptedDefault = false
        allowedValues = [SettingValue(boolean: false), SettingValue(boolean: true)]
        businessOwner = .notifications
        writer = .notifications
        scope = .installationGlobal
        storage = .ownerDatabase
        privacy = .privateMetadata
        migration = .ownerV1RevalidateOrReconstruct
        readConsumer = .notifications
        effect = .internalState
        restartPolicy = .none
    }

    public var description: String { "M15OwnerSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-local monotonic revision for one M15 setting record. Store CAS and restoration remain
/// the responsibility of the authorized owner repository.
public struct M15OwnerStateRevision: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw M15SettingsFailure.invalid() }
        self.rawValue = rawValue
    }

    public func successor(scope: Scope) throws -> Self {
        let (next, overflow) = rawValue.addingReportingOverflow(1)
        guard !overflow else { throw M15SettingsFailure.invalid(scope: scope) }
        return try Self(rawValue: next)
    }

    public var description: String { "M15OwnerStateRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// One validated SET-072 owner database value. `false` is an explicit stored value; absence is
/// represented by no state row and resolves to the source default in the owner projection.
/// The marker records notification scheduling history only. It is not evidence that the OS
/// displayed a notification or granted notification authorization.
public struct M15LaunchReminderState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let schemaVersion: UInt32 = 1

    public let scope: Scope
    public let schemaVersion: UInt32
    public let ownerRevision: M15OwnerStateRevision
    public let presentedLaunchReminderNotification: Bool

    public init(
        scope: Scope,
        schemaVersion: UInt32 = M15LaunchReminderState.schemaVersion,
        ownerRevision: M15OwnerStateRevision,
        presentedLaunchReminderNotification: Bool
    ) throws {
        guard Self.isInstallationScope(scope), schemaVersion == Self.schemaVersion else {
            throw M15SettingsFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.schemaVersion = schemaVersion
        self.ownerRevision = ownerRevision
        self.presentedLaunchReminderNotification = presentedLaunchReminderNotification
    }

    static func isInstallationScope(_ scope: Scope) -> Bool {
        scope.accountID == nil && scope.teamID == nil && scope.deviceID == nil
            && scope.appID == nil && scope.sourceID == nil
    }

    public var description: String { "M15LaunchReminderState(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M15OwnerStateSourceSchema: Hashable, Sendable {
    case ownerV1(UInt32)
}

/// Bounded owner-v1 input. Provenance must be supplied by the source owner-store boundary and is
/// checked against the destination; it is never inferred from the requested destination scope.
public struct M15LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: Scope?

    public init(key: String, value: SettingValue, sourceScopeProvenance: Scope?) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M15SettingsFailure.invalid(scope: sourceScopeProvenance)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M15LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// A fully checked migration result. Unknown bounded owner-v1 entries remain inert and are
/// returned in stable order for the authorized persistence boundary to retain atomically.
public struct M15OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let destinationScope: Scope
    public let presentedLaunchReminderNotification: Bool?
    public let unconsumedLegacyEntries: [M15LegacySettingEntry]

    fileprivate init(
        destinationScope: Scope,
        presentedLaunchReminderNotification: Bool?,
        unconsumedLegacyEntries: [M15LegacySettingEntry]
    ) {
        self.destinationScope = destinationScope
        self.presentedLaunchReminderNotification = presentedLaunchReminderNotification
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    /// Returns no state for an absent legacy setting, allowing the owner to reconstruct the
    /// canonical false default without manufacturing a persisted value.
    public func persistedState(ownerRevision: M15OwnerStateRevision) throws -> M15LaunchReminderState? {
        guard let presentedLaunchReminderNotification else { return nil }
        return try M15LaunchReminderState(
            scope: destinationScope,
            ownerRevision: ownerRevision,
            presentedLaunchReminderNotification: presentedLaunchReminderNotification
        )
    }

    public var description: String { "M15OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable delivery DTO for the M15 notification owner. Its construction validates identity,
/// schema and revision compatibility, but does not prove that the supplied state was read
/// atomically from persistence or that a true marker was actually delivered by the OS.
public struct M15LaunchReminderProjection: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let storeRevision: StoreRevision
    public let ownerRevision: M15OwnerStateRevision?
    public let presentedLaunchReminderNotification: Bool
    public let hasExplicitlyStoredValue: Bool

    public init(
        state: M15LaunchReminderState?,
        expectedScope: Scope,
        schema: StoreSchema,
        storeRevision: StoreRevision
    ) throws {
        guard M15LaunchReminderState.isInstallationScope(expectedScope) else {
            throw M15SettingsFailure.invalid(scope: expectedScope)
        }
        guard storeRevision.scope == expectedScope,
              storeRevision.generations == ContextGenerations(),
              storeRevision.schemaID == schema.id,
              storeRevision.schemaVersion == schema.version else {
            throw M15SettingsFailure.stale(scope: expectedScope)
        }
        try storeRevision.validate(schema: schema, scope: expectedScope, generations: ContextGenerations())
        if let state {
            guard state.scope == expectedScope,
                  state.schemaVersion == M15LaunchReminderState.schemaVersion,
                  state.ownerRevision.rawValue <= storeRevision.value else {
                throw M15SettingsFailure.stale(scope: expectedScope)
            }
        }

        scope = expectedScope
        self.storeRevision = storeRevision
        ownerRevision = state?.ownerRevision
        presentedLaunchReminderNotification = state?.presentedLaunchReminderNotification ?? false
        hasExplicitlyStoredValue = state != nil
    }

    public var description: String { "M15LaunchReminderProjection(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M15Settings {
    public static let set072 = "SET-072"
    public static let legacyKey = "presentedLaunchReminderNotification"
    public static let ownerSchemaVersion: UInt32 = 1
    public static let maximumLegacyEntries = ConfigSnapshot.maximumCompatibilityEntries

    /// SET-072 is intentionally described outside M02's SettingDescriptor registry.
    public static func ownerSettingDescriptor() throws -> M15OwnerSettingDescriptor {
        try M15OwnerSettingDescriptor()
    }

    /// Validates the complete bounded owner-v1 candidate before producing a migration result.
    /// Missing or mismatched origin provenance is stale evidence and fails closed. Only the exact
    /// historical key is consumed; all other entries remain opaque and inert.
    public static func migrateOwnerV1(
        _ entries: [M15LegacySettingEntry],
        sourceSchema: M15OwnerStateSourceSchema,
        destinationScope: Scope
    ) throws -> M15OwnerStateMigration {
        guard M15LaunchReminderState.isInstallationScope(destinationScope) else {
            throw M15SettingsFailure.invalid(scope: destinationScope)
        }
        guard case .ownerV1(let version) = sourceSchema,
              version == ownerSchemaVersion,
              entries.count <= maximumLegacyEntries else {
            throw M15SettingsFailure.invalid(scope: destinationScope)
        }

        var seenKeys = Set<String>()
        seenKeys.reserveCapacity(entries.count)
        var value: Bool?
        var retainedEntries: [M15LegacySettingEntry] = []
        retainedEntries.reserveCapacity(entries.count)
        var retainedBytes = 0

        for entry in entries {
            guard let provenance = entry.sourceScopeProvenance,
                  provenance == destinationScope,
                  M15LaunchReminderState.isInstallationScope(provenance) else {
                throw M15SettingsFailure.stale(scope: destinationScope)
            }
            // The historical UserDefaults key is exact and case-sensitive. Case variants are
            // distinct opaque keys, not aliases; duplicate exact keys are malformed input.
            guard seenKeys.insert(entry.key).inserted else {
                throw M15SettingsFailure.invalid(scope: destinationScope)
            }

            if entry.key == legacyKey {
                guard let marker = entry.value.booleanValue else {
                    throw M15SettingsFailure.invalid(scope: destinationScope)
                }
                value = marker
                continue
            }

            let provenanceBytes = provenance.installationID.rawValue.uuidString.utf8.count
            let (keyValueBytes, keyValueOverflow) = entry.key.utf8.count
                .addingReportingOverflow(entry.value.boundedUTF8ByteCount)
            let (entryBytes, provenanceOverflow) = keyValueBytes.addingReportingOverflow(provenanceBytes)
            let (nextBytes, totalOverflow) = retainedBytes.addingReportingOverflow(entryBytes)
            guard !keyValueOverflow, !provenanceOverflow, !totalOverflow,
                  nextBytes <= ConfigSnapshot.maximumCompatibilityBytes else {
                throw M15SettingsFailure.invalid(scope: destinationScope)
            }
            retainedBytes = nextBytes
            retainedEntries.append(entry)
        }

        return M15OwnerStateMigration(
            destinationScope: destinationScope,
            presentedLaunchReminderNotification: value,
            unconsumedLegacyEntries: retainedEntries
        )
    }

    public static func project(
        state: M15LaunchReminderState?,
        expectedScope: Scope,
        schema: StoreSchema,
        storeRevision: StoreRevision
    ) throws -> M15LaunchReminderProjection {
        try M15LaunchReminderProjection(
            state: state,
            expectedScope: expectedScope,
            schema: schema,
            storeRevision: storeRevision
        )
    }
}
