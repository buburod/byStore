import Foundation

private enum M09SettingsFailure {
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

/// M09's accepted Browse sorting values. Unknown legacy values migrate to `.default`, matching
/// the pinned source getter; typed CFG-v1 candidates must already contain one of these values.
public enum M09AppSorting: String, CaseIterable, Codable, Hashable, Sendable {
    case `default`
    case name
    case developer
    case lastUpdated
}

/// Immutable M09 values for an installation-global configuration revision. Construction from a
/// raw snapshot is module-internal: production callers load through the M02-owned
/// ConfigurationPort, whose contract validates the complete active schema before returning.
public struct M09GlobalConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isBetaUpdatesEnabled: Bool
    public let betaUpdatesTrack: String
    public let responseCachingDisabled: Bool
    public let preferredAppSorting: M09AppSorting

    init(snapshot: ConfigSnapshot, expectedScope: SettingScope, expectedRevision: ConfigurationRevision) throws {
        guard expectedScope.kind == .global else {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        try M09Settings.validateSnapshotHeader(
            snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )

        let registry = try M09Settings.configurationRegistry()
        let beta = try M09Settings.value(
            M09Settings.betaUpdatesSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )
        let track = try M09Settings.value(
            M09Settings.betaUpdatesTrackSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )
        let caching = try M09Settings.value(
            M09Settings.responseCachingDisabledSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )
        let sorting = try M09Settings.value(
            M09Settings.preferredAppSortingSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )

        guard let betaValue = beta.booleanValue,
              let trackValue = track.stringValue,
              let cachingValue = caching.booleanValue,
              let sortingRawValue = sorting.stringValue,
              let sortingValue = M09AppSorting(rawValue: sortingRawValue) else {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        scope = expectedScope
        revision = snapshot.revision
        isBetaUpdatesEnabled = betaValue
        betaUpdatesTrack = trackValue
        responseCachingDisabled = cachingValue
        preferredAppSorting = sortingValue
    }

    public var description: String { "M09GlobalConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable source-specific overrides. A missing row means inherit the installation-global M09
/// value; it does not apply another default or imply that a source was fetched or trusted.
public struct M09SourceOverrides: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isBetaUpdatesEnabled: Bool?
    public let betaUpdatesTrack: String?
    public let responseCachingDisabled: Bool?

    init(snapshot: ConfigSnapshot, expectedScope: SettingScope, expectedRevision: ConfigurationRevision) throws {
        guard expectedScope.kind == .source else {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        try M09Settings.validateSnapshotHeader(
            snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )

        let registry = try M09Settings.configurationRegistry()
        let beta = try M09Settings.optionalValue(
            M09Settings.betaUpdatesSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )?.booleanValue
        let track = try M09Settings.optionalValue(
            M09Settings.betaUpdatesTrackSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )?.stringValue
        let caching = try M09Settings.optionalValue(
            M09Settings.responseCachingDisabledSettingID,
            snapshot: snapshot,
            scope: expectedScope,
            registry: registry
        )?.booleanValue

        let betaID = try SettingID(M09Settings.betaUpdatesSettingID)
        let trackID = try SettingID(M09Settings.betaUpdatesTrackSettingID)
        let cachingID = try SettingID(M09Settings.responseCachingDisabledSettingID)
        if (snapshot.setting(betaID) != nil && beta == nil)
            || (snapshot.setting(trackID) != nil && track == nil)
            || (snapshot.setting(cachingID) != nil && caching == nil) {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        scope = expectedScope
        revision = snapshot.revision
        isBetaUpdatesEnabled = beta
        betaUpdatesTrack = track
        responseCachingDisabled = caching
    }

    public var description: String { "M09SourceOverrides(<redacted>)" }
    public var debugDescription: String { description }
}

/// A read-only, two-revision M09 projection. It retains both scope revisions so consumers can
/// freeze and revalidate exactly the values they observed before applying later work.
public struct M09ResolvedSourceConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let sourceScope: SettingScope
    public let globalRevision: ConfigurationRevision
    public let sourceRevision: ConfigurationRevision
    public let isBetaUpdatesEnabled: Bool
    public let betaUpdatesTrack: String
    public let responseCachingDisabled: Bool
    public let preferredAppSorting: M09AppSorting

    public init(global: M09GlobalConfiguration, source: M09SourceOverrides) throws {
        guard source.scope.kind == .source,
              source.scope.identity.installationID == global.scope.identity.installationID else {
            throw M09SettingsFailure.invalid(scope: source.scope)
        }
        sourceScope = source.scope
        globalRevision = global.revision
        sourceRevision = source.revision
        isBetaUpdatesEnabled = source.isBetaUpdatesEnabled ?? global.isBetaUpdatesEnabled
        betaUpdatesTrack = source.betaUpdatesTrack ?? global.betaUpdatesTrack
        responseCachingDisabled = source.responseCachingDisabled ?? global.responseCachingDisabled
        preferredAppSorting = global.preferredAppSorting
    }

    public var description: String { "M09ResolvedSourceConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M09ConfigurationSourceSchema: Hashable, Sendable {
    /// The pinned UserDefaults keys were installation-global; they cannot be assigned to a source.
    case unversionedUserDefaults
    /// A persisted CFG-v1 compatibility record bound to its original SettingScope.
    case version(UInt32)
}

/// Bounded legacy configuration data. A source-scope provenance value must come from the
/// persisted record, not from a requested destination scope.
public struct M09LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: SettingScope?

    public init(key: String, value: SettingValue, sourceScopeProvenance: SettingScope? = nil) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M09SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M09LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M09ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let scope: SettingScope
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M09LegacySettingEntry]

    fileprivate init(scope: SettingScope, settings: [ConfigurationSetting], unconsumed: [M09LegacySettingEntry]) {
        schemaVersion = SettingSchema.v1Version
        self.scope = scope
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M09ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M09OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

public struct M09OwnerLegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M09SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M09OwnerLegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// SET-077's owner-managed state is a hint, not a validated source registry or active source
/// selection. The legacy UserDefaults value carries no originating-installation field; its
/// installation association comes from the installation-scoped owner-store boundary. This pure
/// migration value cannot attest that boundary or authorize transferring the hint. A later M09
/// registry operation must validate the IDs against the current installation's sources before use.
public struct M09SourceOwnerState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let schemaVersion: UInt32
    public let defaultSourceIDsHint: [String]?
    public let requiresCurrentSourceValidation: Bool

    fileprivate init(scope: SettingScope, defaultSourceIDsHint: [String]?) {
        self.scope = scope
        schemaVersion = 1
        self.defaultSourceIDsHint = defaultSourceIDsHint
        requiresCurrentSourceValidation = defaultSourceIDsHint != nil
    }

    public var description: String { "M09SourceOwnerState(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M09OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let state: M09SourceOwnerState
    public let unconsumedLegacyEntries: [M09OwnerLegacySettingEntry]

    fileprivate init(state: M09SourceOwnerState, unconsumed: [M09OwnerLegacySettingEntry]) {
        self.state = state
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M09OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M09Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let set038 = "SET-038"
    public static let set077 = "SET-077"
    public static let set079 = "SET-079"
    public static let set088 = "SET-088"
    public static let set091 = "SET-091"

    public static let betaUpdatesLegacyAlias = "isBetaUpdatesEnabled"
    public static let defaultSourceIDsLegacyAlias = "defaultSourceIDs"
    public static let betaUpdatesTrackLegacyAlias = "betaUdpatesTrack"
    public static let responseCachingDisabledLegacyAlias = "responseCachingDisabled"
    public static let preferredAppSortingLegacyAlias = "preferredAppSorting"

    static let betaUpdatesSettingID = set038
    static let betaUpdatesTrackSettingID = set079
    static let responseCachingDisabledSettingID = set088
    static let preferredAppSortingSettingID = set091

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let sorting = try M09AppSorting.allCases.map { try SettingValue(string: $0.rawValue) }
        return [
            try SettingDescriptor(
                id: SettingID(set038), valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)), acceptedOverride: .absent,
                nonMaterializedDefaultScopes: [.source],
                allowedValues: booleans, aliases: [betaUpdatesLegacyAlias],
                businessOwner: .sourcesAndCatalog, writer: .configuration,
                scopes: [.global, .source], migration: .explicitAliasMapping,
                effect: .applyLive, transition: .none, presenceSensitiveScopes: [.source], isSensitive: true
            ),
            try SettingDescriptor(
                id: SettingID(set079), valueKind: .string,
                upstreamDefault: .value(try SettingValue(string: "nightly")), acceptedOverride: .absent,
                nonMaterializedDefaultScopes: [.source],
                aliases: [betaUpdatesTrackLegacyAlias],
                businessOwner: .sourcesAndCatalog, writer: .configuration,
                scopes: [.global, .source], migration: .explicitAliasMapping,
                effect: .applyLive, transition: .none, presenceSensitiveScopes: [.source], isSensitive: true
            ),
            try SettingDescriptor(
                id: SettingID(set088), valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)), acceptedOverride: .absent,
                nonMaterializedDefaultScopes: [.source],
                allowedValues: booleans, aliases: [responseCachingDisabledLegacyAlias],
                businessOwner: .sourcesAndCatalog, writer: .configuration,
                scopes: [.global, .source], migration: .explicitAliasMapping,
                effect: .applyLive, transition: .none, presenceSensitiveScopes: [.source], isSensitive: true
            ),
            try SettingDescriptor(
                id: SettingID(set091), valueKind: .string,
                upstreamDefault: .value(try SettingValue(string: M09AppSorting.default.rawValue)),
                acceptedOverride: .absent, allowedValues: sorting,
                aliases: [preferredAppSortingLegacyAlias],
                businessOwner: .sourcesAndCatalog, writer: .configuration,
                scopes: [.global], migration: .explicitAliasMapping,
                effect: .applyLive, transition: .none, isSensitive: false
            )
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// SET-077 is an M09-owned owner-DB value. It is intentionally absent from M02's registry.
    public static func ownerStateDescriptor() throws -> M09OwnerStateSettingDescriptor {
        try M09OwnerStateSettingDescriptor(
            id: SettingID(set077), alias: defaultSourceIDsLegacyAlias,
            valueKind: .stringList, defaultValue: nil,
            businessOwner: .sourcesAndCatalog, writer: .sourcesAndCatalog,
            scope: .global, migration: .ownerReconstruction,
            effect: .ownerManaged, transition: .none
        )
    }

    /// Loads only through M02's validated snapshot boundary. No raw-snapshot production initializer
    /// is exposed to clients of ByStoreDomain.
    public static func loadGlobalConfiguration(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M09GlobalConfiguration {
        try Task.checkCancellation()
        guard expectedScope.kind == .global else {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        let snapshot = try await configuration.snapshot(expectedScope)
        try Task.checkCancellation()
        return try M09GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    public static func loadSourceOverrides(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M09SourceOverrides {
        try Task.checkCancellation()
        guard expectedScope.kind == .source else {
            throw M09SettingsFailure.invalid(scope: expectedScope)
        }
        let snapshot = try await configuration.snapshot(expectedScope)
        try Task.checkCancellation()
        return try M09SourceOverrides(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    public static func migrateConfiguration(
        sourceSchema: M09ConfigurationSourceSchema,
        targetScope: SettingScope,
        entries: [M09LegacySettingEntry]
    ) throws -> M09ConfigurationMigration {
        switch sourceSchema {
        case .unversionedUserDefaults:
            guard targetScope.kind == .global else { throw M09SettingsFailure.invalid(scope: targetScope) }
        case .version(let version):
            guard version == SettingSchema.v1Version else { throw M09SettingsFailure.invalid(scope: targetScope) }
        }
        guard targetScope.kind == .global || targetScope.kind == .source else {
            throw M09SettingsFailure.invalid(scope: targetScope)
        }
        try validateMigrationScopeProvenance(entries, targetScope: targetScope)
        try validateMigrationResources(entries, scope: targetScope)

        var seenKeys = Set<String>()
        var recognized: [SettingID: M09LegacySettingEntry] = [:]
        var unconsumed: [M09LegacySettingEntry] = []
        let descriptors = try configurationDescriptors()
        let descriptorByAlias = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.aliases[0], $0) })
        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M09SettingsFailure.invalid(scope: targetScope)
            }
            guard let descriptor = descriptorByAlias[entry.key] else {
                unconsumed.append(entry)
                continue
            }
            guard descriptor.scopes.contains(targetScope.kind), recognized[descriptor.id] == nil else {
                throw M09SettingsFailure.invalid(scope: targetScope)
            }
            recognized[descriptor.id] = entry
        }

        var migrated: [ConfigurationSetting] = []
        for descriptor in descriptors where descriptor.scopes.contains(targetScope.kind) {
            guard let entry = recognized[descriptor.id] else { continue }
            let value: SettingValue
            if descriptor.id.rawValue == set091 {
                guard let raw = entry.value.stringValue else { throw M09SettingsFailure.invalid(scope: targetScope) }
                let sorting = M09AppSorting(rawValue: raw) ?? .default
                value = try SettingValue(string: sorting.rawValue)
            } else {
                guard entry.value.kind == descriptor.valueKind,
                      (try? descriptor.normalizedValue(entry.value)) == entry.value,
                      descriptor.definition.allowedValues.map({ $0.contains(entry.value) }) ?? true else {
                    throw M09SettingsFailure.invalid(scope: targetScope)
                }
                value = entry.value
            }
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: targetScope),
                value: value,
                businessOwner: .sourcesAndCatalog
            ))
        }
        return M09ConfigurationMigration(scope: targetScope, settings: migrated, unconsumed: unconsumed)
    }

    public static func migrateOwnerState(
        sourceSchema: M09OwnerStateSourceSchema,
        targetScope: SettingScope,
        entries: [M09OwnerLegacySettingEntry]
    ) throws -> M09OwnerStateMigration {
        guard targetScope.kind == .global else { throw M09SettingsFailure.invalid(scope: targetScope) }
        switch sourceSchema {
        case .unversionedUserDefaults:
            break
        case .version(let version):
            guard version == 1 else { throw M09SettingsFailure.invalid(scope: targetScope) }
        }
        try validateMigrationResources(entries, scope: targetScope)
        var seen = Set<String>()
        var defaultSourceIDs: [String]?
        var unconsumed: [M09OwnerLegacySettingEntry] = []
        for entry in entries {
            guard seen.insert(entry.key.lowercased()).inserted else {
                throw M09SettingsFailure.invalid(scope: targetScope)
            }
            guard entry.key == defaultSourceIDsLegacyAlias else {
                unconsumed.append(entry)
                continue
            }
            guard entry.value.kind == .stringList,
                  let values = entry.value.stringListValue,
                  Set(values).count == values.count else {
                throw M09SettingsFailure.invalid(scope: targetScope)
            }
            defaultSourceIDs = values
        }
        let state = M09SourceOwnerState(scope: targetScope, defaultSourceIDsHint: defaultSourceIDs)
        return M09OwnerStateMigration(state: state, unconsumed: unconsumed)
    }

    fileprivate static func validateSnapshotHeader(
        _ snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M09SettingsFailure.stale(scope: expectedScope)
        }
    }

    fileprivate static func value(
        _ rawID: String,
        snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> SettingValue {
        let id = try SettingID(rawID)
        guard let descriptor = registry.descriptor(for: id) else { throw M09SettingsFailure.invalid(scope: scope) }
        if let row = snapshot.setting(id) {
            guard descriptor.scopes.contains(scope.kind),
                  row.identity.scope == scope,
                  row.businessOwner == .sourcesAndCatalog,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues.map({ $0.contains(row.value) }) ?? true,
                  (try? descriptor.normalizedValue(row.value)) == row.value else {
                throw M09SettingsFailure.invalid(scope: scope)
            }
            return row.value
        }
        guard case .value(let defaultValue) = descriptor.effectiveDefault else {
            throw M09SettingsFailure.invalid(scope: scope)
        }
        return defaultValue
    }

    fileprivate static func optionalValue(
        _ rawID: String,
        snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> SettingValue? {
        guard snapshot.setting(try SettingID(rawID)) != nil else { return nil }
        return try value(rawID, snapshot: snapshot, scope: scope, registry: registry)
    }

    private static func validateMigrationResources(
        _ entries: [M09LegacySettingEntry],
        scope: SettingScope
    ) throws {
        try validateMigrationResources(count: entries.count, scope: scope) { index in
            let entry = entries[index]
            return (entry.key, entry.value, entry.sourceScopeProvenance)
        }
    }

    private static func validateMigrationResources(
        _ entries: [M09OwnerLegacySettingEntry],
        scope: SettingScope
    ) throws {
        try validateMigrationResources(count: entries.count, scope: scope) { index in
            let entry = entries[index]
            return (entry.key, entry.value, nil)
        }
    }

    private static func validateMigrationScopeProvenance(
        _ entries: [M09LegacySettingEntry],
        targetScope: SettingScope
    ) throws {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M09SettingsFailure.invalid(scope: targetScope)
        }
        for entry in entries {
            if let provenance = entry.sourceScopeProvenance, provenance != targetScope {
                throw M09SettingsFailure.stale(scope: targetScope)
            }
            if targetScope.kind == .source, entry.sourceScopeProvenance != targetScope {
                throw M09SettingsFailure.invalid(scope: targetScope)
            }
        }
    }

    private static func validateMigrationResources(
        count: Int,
        scope: SettingScope,
        entryAt: (Int) -> (key: String, value: SettingValue, provenance: SettingScope?)
    ) throws {
        // Check the count before iterating or materializing any derived representation. Migration
        // inputs are already value-bounded individually, and this keeps additional work at most
        // the shared compatibility entry limit.
        guard count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M09SettingsFailure.invalid(scope: scope)
        }
        var total = 0
        for index in 0..<count {
            let (key, value, provenance) = entryAt(index)
            let provenanceSize: Int
            if let provenance {
                guard provenance == scope else {
                    throw M09SettingsFailure.stale(scope: scope)
                }
                provenanceSize = try semanticProvenanceByteCount(provenance, scope: scope)
            } else {
                provenanceSize = 0
            }
            let (entryBytes, entryOverflow) = key.utf8.count.addingReportingOverflow(value.boundedUTF8ByteCount)
            let (withProvenance, provenanceOverflow) = entryBytes.addingReportingOverflow(provenanceSize)
            let (nextTotal, totalOverflow) = total.addingReportingOverflow(withProvenance)
            guard !entryOverflow, !provenanceOverflow, !totalOverflow,
                  nextTotal <= ConfigSnapshot.maximumCompatibilityBytes else {
                throw M09SettingsFailure.invalid(scope: scope)
            }
            total = nextTotal
        }
    }

    /// The shared 65,536-byte compatibility budget counts retained semantic UTF-8 identifiers,
    /// matching ConfigSnapshot and M05 owner migration. For M09's accepted global/source scopes,
    /// provenance consists only of the installation UUID and (for source scope) source UUID.
    /// Scope shape is validated before this calculation, so no serialized JSON buffer is needed.
    private static func semanticProvenanceByteCount(
        _ provenance: SettingScope,
        scope: SettingScope
    ) throws -> Int {
        guard provenance.kind == .global || provenance.kind == .source,
              provenance == scope,
              provenance.providerID == nil,
              provenance.identity.accountID == nil,
              provenance.identity.teamID == nil,
              provenance.identity.deviceID == nil,
              provenance.identity.appID == nil else {
            throw M09SettingsFailure.stale(scope: scope)
        }
        let installationBytes = provenance.identity.installationID.rawValue.uuidString.utf8.count
        guard installationBytes <= ConfigurationCompatibilityEntry.maximumKeyBytes else {
            throw M09SettingsFailure.invalid(scope: scope)
        }
        guard let sourceID = provenance.identity.sourceID else {
            return installationBytes
        }
        let sourceBytes = sourceID.rawValue.uuidString.utf8.count
        guard sourceBytes <= ConfigurationCompatibilityEntry.maximumKeyBytes else {
            throw M09SettingsFailure.invalid(scope: scope)
        }
        let (total, overflow) = installationBytes.addingReportingOverflow(sourceBytes)
        guard !overflow else { throw M09SettingsFailure.invalid(scope: scope) }
        return total
    }
}

/// Descriptor for SET-077's M09-owned owner DB state. It is deliberately not a SettingDescriptor
/// and therefore cannot be written through the M02 CFG-v1 registry or ChangePlan.
public struct M09OwnerStateSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let alias: String
    public let valueKind: SettingValueKind
    public let defaultValue: [String]?
    public let businessOwner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: SettingScopeKind
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let transition: ConfigurationTransitionRequirement

    fileprivate init(
        id: SettingID, alias: String, valueKind: SettingValueKind, defaultValue: [String]?,
        businessOwner: ConfigurationModule, writer: ConfigurationModule, scope: SettingScopeKind,
        migration: ConfigurationMigrationPolicy, effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement
    ) throws {
        guard valueKind == .stringList, defaultValue == nil,
              businessOwner == .sourcesAndCatalog, writer == .sourcesAndCatalog,
              scope == .global, migration == .ownerReconstruction,
              effect == .ownerManaged, transition == .none else {
            throw M09SettingsFailure.invalid()
        }
        self.id = id
        self.alias = alias
        self.valueKind = valueKind
        self.defaultValue = defaultValue
        self.businessOwner = businessOwner
        self.writer = writer
        self.scope = scope
        self.migration = migration
        self.effect = effect
        self.transition = transition
    }

    public var description: String { "M09OwnerStateSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}
