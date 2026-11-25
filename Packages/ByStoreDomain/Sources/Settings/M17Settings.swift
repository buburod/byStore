import Foundation

private enum M17SettingsFailure {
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

public enum M17OwnerSettingScope: String, Hashable, Sendable {
    case installationGlobal
}

public enum M17OwnerSettingStorage: String, Hashable, Sendable {
    case ownerDatabase
}

public enum M17OwnerSettingPrivacy: String, Hashable, Sendable {
    case privateMetadata
}

public enum M17OwnerSettingMigrationPolicy: String, Hashable, Sendable {
    case ownerV1RevalidateOrReconstruct
}

public enum M17OwnerSettingEffect: String, Hashable, Sendable {
    case internalState
}

public enum M17OwnerSettingRestartPolicy: String, Hashable, Sendable {
    case nextExclusiveStartupOnly
}

/// SET-069's M17-owned contract. It is deliberately separate from `SettingDescriptor`:
/// M02 is not its writer, and persisting this request does not execute database maintenance.
public struct M17OwnerSettingDescriptor: Hashable, Sendable,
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
    public let scope: M17OwnerSettingScope
    public let storage: M17OwnerSettingStorage
    public let privacy: M17OwnerSettingPrivacy
    public let migration: M17OwnerSettingMigrationPolicy
    public let readConsumer: ConfigurationModule
    public let effect: M17OwnerSettingEffect
    public let restartPolicy: M17OwnerSettingRestartPolicy

    fileprivate init() throws {
        id = try SettingID(M17Settings.set069)
        legacyKey = M17Settings.legacyKey
        valueKind = .boolean
        sourceDefault = SettingValue(boolean: false)
        acceptedDefault = false
        allowedValues = [SettingValue(boolean: false), SettingValue(boolean: true)]
        businessOwner = .persistenceSecurity
        writer = .persistenceSecurity
        scope = .installationGlobal
        storage = .ownerDatabase
        privacy = .privateMetadata
        migration = .ownerV1RevalidateOrReconstruct
        readConsumer = .persistenceSecurity
        effect = .internalState
        restartPolicy = .nextExclusiveStartupOnly
    }

    public var description: String { "M17OwnerSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// The per-record revision stored inside the M17 row. Infrastructure checks it against the
/// private-store row revision on both read and write.
public struct M17OwnerStateRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw M17SettingsFailure.invalid() }
        self.rawValue = rawValue
    }

    public func successor(scope: Scope) throws -> Self {
        let (next, overflow) = rawValue.addingReportingOverflow(1)
        guard !overflow else { throw M17SettingsFailure.invalid(scope: scope) }
        return try Self(rawValue: next)
    }

    public var description: String { "M17OwnerStateRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable persisted request state. `nil` means no explicit saved value; it is not equivalent
/// to a persisted false. A true value records a request only and carries no destructive authority.
public struct M17DatabaseMaintenanceState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let schemaVersion: UInt32 = 1

    public let scope: Scope
    public let schemaVersion: UInt32
    public let ownerRevision: M17OwnerStateRevision
    public let recreateDatabaseOnNextStart: Bool?

    public init(
        scope: Scope,
        schemaVersion: UInt32 = M17DatabaseMaintenanceState.schemaVersion,
        ownerRevision: M17OwnerStateRevision,
        recreateDatabaseOnNextStart: Bool?
    ) throws {
        guard Self.isInstallationScope(scope), schemaVersion == Self.schemaVersion else {
            throw M17SettingsFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.schemaVersion = schemaVersion
        self.ownerRevision = ownerRevision
        self.recreateDatabaseOnNextStart = recreateDatabaseOnNextStart
    }

    static func isInstallationScope(_ scope: Scope) -> Bool {
        scope.accountID == nil && scope.teamID == nil && scope.deviceID == nil
            && scope.appID == nil && scope.sourceID == nil
    }

    public var description: String { "M17DatabaseMaintenanceState(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded owner-v1 legacy entry. Provenance is data to be checked against the destination;
/// the migration never manufactures it from that destination.
public struct M17LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: Scope?

    public init(key: String, value: SettingValue, sourceScopeProvenance: Scope?) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M17SettingsFailure.invalid(scope: sourceScopeProvenance)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M17LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M17OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    /// Optional preserves absence versus an explicit false value.
    public let recreateDatabaseOnNextStart: Bool?
    public let unconsumedLegacyEntries: [M17LegacySettingEntry]

    fileprivate init(scope: Scope, requestedValue: Bool?, unconsumed: [M17LegacySettingEntry]) {
        self.scope = scope
        recreateDatabaseOnNextStart = requestedValue
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public func persistedState(ownerRevision: M17OwnerStateRevision) throws -> M17DatabaseMaintenanceState? {
        guard let recreateDatabaseOnNextStart else { return nil }
        return try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: ownerRevision,
            recreateDatabaseOnNextStart: recreateDatabaseOnNextStart
        )
    }

    public var description: String { "M17OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M17 DTO over a caller-supplied owner-state snapshot and revision context.
///
/// Construction validates scope, schema, and numerical revision compatibility. It does not prove
/// that `state` was read from persistence, that the supplied revision was observed atomically with
/// it, or that this DTO is current operational authority. Callers requiring current persisted
/// state must obtain the state through the authorized PrivateStore read boundary and keep this DTO
/// historical after later writes. The requested value is never authorization to reset, delete,
/// migrate, export, or otherwise mutate a store; those operations require a separate workflow.
public struct M17DatabaseMaintenanceProjection: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let storeRevision: StoreRevision
    public let ownerRevision: M17OwnerStateRevision?
    public let recreateDatabaseOnNextStart: Bool
    public let hasExplicitlyStoredValue: Bool

    public init(
        state: M17DatabaseMaintenanceState?,
        expectedScope: Scope,
        schema: StoreSchema,
        storeRevision: StoreRevision
    ) throws {
        guard M17DatabaseMaintenanceState.isInstallationScope(expectedScope) else {
            throw M17SettingsFailure.invalid(scope: expectedScope)
        }
        try storeRevision.validate(schema: schema, scope: expectedScope, generations: ContextGenerations())
        if let state {
            guard state.scope == expectedScope, state.schemaVersion == M17DatabaseMaintenanceState.schemaVersion,
                  state.ownerRevision.rawValue <= storeRevision.value else {
                throw M17SettingsFailure.stale(scope: expectedScope)
            }
        }
        scope = expectedScope
        self.storeRevision = storeRevision
        ownerRevision = state?.ownerRevision
        recreateDatabaseOnNextStart = state?.recreateDatabaseOnNextStart ?? false
        hasExplicitlyStoredValue = state?.recreateDatabaseOnNextStart != nil
    }

    public var description: String { "M17DatabaseMaintenanceProjection(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M17OwnerStateSourceSchema: Hashable, Sendable {
    case ownerV1(UInt32)
}

public enum M17Settings {
    public static let set069 = "SET-069"
    public static let legacyKey = "recreateDatabaseOnNextStart"
    public static let ownerSchemaVersion: UInt32 = 1
    public static let maximumLegacyEntries = ConfigSnapshot.maximumCompatibilityEntries

    public static func descriptors() throws -> [M17OwnerSettingDescriptor] {
        [try M17OwnerSettingDescriptor()]
    }

    /// Validates the complete bounded owner-v1 input before returning any accepted setting.
    /// All entries, including unknown ones, require independently supplied matching provenance.
    public static func migrateOwnerV1(
        _ entries: [M17LegacySettingEntry],
        sourceSchema: M17OwnerStateSourceSchema,
        destinationScope: Scope
    ) throws -> M17OwnerStateMigration {
        guard M17DatabaseMaintenanceState.isInstallationScope(destinationScope) else {
            throw M17SettingsFailure.invalid(scope: destinationScope)
        }
        guard case .ownerV1(Self.ownerSchemaVersion) = sourceSchema,
              entries.count <= Self.maximumLegacyEntries else {
            throw M17SettingsFailure.invalid(scope: destinationScope)
        }

        var keys = Set<String>()
        keys.reserveCapacity(entries.count)
        var requestedValue: Bool?
        var unconsumed: [M17LegacySettingEntry] = []
        unconsumed.reserveCapacity(entries.count)
        var retainedBytes = 0

        for entry in entries {
            guard !entry.key.isEmpty,
                  entry.key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
                  entry.sourceScopeProvenance == destinationScope,
                  M17DatabaseMaintenanceState.isInstallationScope(entry.sourceScopeProvenance ?? destinationScope),
                  keys.insert(entry.key.lowercased()).inserted else {
                throw M17SettingsFailure.stale(scope: destinationScope)
            }

            if entry.key == Self.legacyKey {
                guard let value = entry.value.booleanValue else {
                    throw M17SettingsFailure.invalid(scope: destinationScope)
                }
                requestedValue = value
            } else {
                let provenanceBytes = destinationScope.installationID.rawValue.uuidString.utf8.count
                let (entryBytes, firstOverflow) = entry.key.utf8.count.addingReportingOverflow(
                    entry.value.boundedUTF8ByteCount
                )
                let (completeBytes, secondOverflow) = entryBytes.addingReportingOverflow(provenanceBytes)
                let (nextBytes, thirdOverflow) = retainedBytes.addingReportingOverflow(completeBytes)
                guard !firstOverflow, !secondOverflow, !thirdOverflow,
                      nextBytes <= ConfigSnapshot.maximumCompatibilityBytes else {
                    throw M17SettingsFailure.invalid(scope: destinationScope)
                }
                retainedBytes = nextBytes
                unconsumed.append(entry)
            }
        }

        return M17OwnerStateMigration(scope: destinationScope, requestedValue: requestedValue, unconsumed: unconsumed)
    }

    /// Produces one M17-owned CAS plan. It persists an explicit request only; it never executes it.
    public static func makeMutationPlan(
        recreateDatabaseOnNextStart: Bool,
        replacing previousState: M17DatabaseMaintenanceState?,
        expectedRevision: StoreRevision,
        schema: StoreSchema,
        operation: OperationIdentity,
        planID: UUID,
        deadline: MonotonicDeadline
    ) throws -> OwnerMutationPlan {
        let scope = expectedRevision.scope
        guard M17DatabaseMaintenanceState.isInstallationScope(scope),
              expectedRevision.generations == ContextGenerations(),
              operation.attemptID.rawValue == planID else {
            throw M17SettingsFailure.invalid(scope: scope)
        }
        try expectedRevision.validate(schema: schema, scope: scope, generations: ContextGenerations())

        let nextOwnerRevision: M17OwnerStateRevision
        if let previousState {
            guard previousState.scope == scope,
                  previousState.schemaVersion == M17DatabaseMaintenanceState.schemaVersion else {
                throw M17SettingsFailure.stale(scope: scope)
            }
            nextOwnerRevision = try previousState.ownerRevision.successor(scope: scope)
        } else {
            nextOwnerRevision = try M17OwnerStateRevision(rawValue: 1)
        }
        let state = try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: nextOwnerRevision,
            recreateDatabaseOnNextStart: recreateDatabaseOnNextStart
        )
        return try OwnerMutationPlan(
            id: planID,
            owner: .persistenceSecurity,
            operation: operation,
            scope: scope,
            generations: ContextGenerations(),
            deadline: deadline,
            mutations: [.upsert(.m17DatabaseMaintenance(state))]
        )
    }

    /// Builds a historical, immutable DTO after validating its declared scope and revision.
    /// `storeRevision` is caller-supplied context, not persistence attestation. Current-state
    /// consumers must first use the authorized PrivateStore read path; a projection alone grants
    /// no mutation or database-maintenance authority.
    public static func project(
        state: M17DatabaseMaintenanceState?,
        expectedScope: Scope,
        schema: StoreSchema,
        storeRevision: StoreRevision
    ) throws -> M17DatabaseMaintenanceProjection {
        try M17DatabaseMaintenanceProjection(
            state: state,
            expectedScope: expectedScope,
            schema: schema,
            storeRevision: storeRevision
        )
    }
}
