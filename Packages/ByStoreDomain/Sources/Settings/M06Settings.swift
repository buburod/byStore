import Foundation

private enum M06SettingsFailure {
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

/// Stable installation/account/team ownership for imported certificate metadata. A certificate
/// digest is carried separately because issuer serials are lookup hints and are never unique IDs.
public struct M06CertificateOwnerScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: Scope

    public init(identity: Scope) throws {
        guard identity.accountID != nil,
              identity.teamID != nil,
              identity.deviceID == nil,
              identity.appID == nil,
              identity.sourceID == nil,
              identity.teamID.map(isSafeIdentityTeam) == true else {
            throw M06SettingsFailure.invalid(scope: identity)
        }
        self.identity = identity
    }

    public var description: String { "M06CertificateOwnerScope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact metadata for one M06-owned imported certificate. It contains no DER bytes, private-key
/// reference, signer selection, trust verdict or current authorization.
public struct M06ImportedCertificateRecord: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: M06CertificateOwnerScope
    public let certificateID: CertificateID
    public let displayName: String?
    /// Serial numbers are retained only for lookup and display; they are not unique identities.
    public let serialNumber: String?
    public let importedAt: Date
    public let origin: IdentityOrigin
    public let formatVersion: UInt32

    public init(
        scope: M06CertificateOwnerScope,
        certificateID: CertificateID,
        displayName: String?,
        serialNumber: String?,
        importedAt: Date,
        origin: IdentityOrigin,
        formatVersion: UInt32
    ) throws {
        guard importedAt.timeIntervalSinceReferenceDate.isFinite,
              formatVersion > 0,
              Self.isBounded(displayName),
              Self.isBounded(serialNumber) else {
            throw M06SettingsFailure.invalid(scope: scope.identity)
        }
        self.scope = scope
        self.certificateID = certificateID
        self.displayName = displayName
        self.serialNumber = serialNumber
        self.importedAt = importedAt
        self.origin = origin
        self.formatVersion = formatVersion
    }

    private static func isBounded(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.utf8.count <= SettingValue.maximumStringBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    public var description: String { "M06ImportedCertificateRecord(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M06 owner-store metadata projection. Construction validates structure and ownership;
/// it does not prove that a certificate is currently available, trusted, unrevoked or signable.
public struct M06ImportedCertificateProjection: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumRecords = SettingValue.maximumListCount

    public let scope: M06CertificateOwnerScope
    public let revision: IdentityRevision
    public let records: [M06ImportedCertificateRecord]
    public let requiresCurrentIdentityInspection: Bool

    public init(
        scope: M06CertificateOwnerScope,
        revision: IdentityRevision,
        records: [M06ImportedCertificateRecord]
    ) throws {
        guard records.count <= Self.maximumRecords else {
            throw M06SettingsFailure.invalid(scope: scope.identity)
        }
        var certificateIDs = Set<CertificateID>()
        certificateIDs.reserveCapacity(records.count)
        for record in records {
            guard record.scope == scope,
                  certificateIDs.insert(record.certificateID).inserted else {
                throw M06SettingsFailure.invalid(scope: scope.identity)
            }
        }
        self.scope = scope
        self.revision = revision
        self.records = records.sorted { $0.certificateID.digest.hex < $1.certificateID.digest.hex }
        requiresCurrentIdentityInspection = !records.isEmpty
    }

    public var description: String { "M06ImportedCertificateProjection(<redacted>)" }
    public var debugDescription: String { description }
}

/// Metadata for owner-database settings that are deliberately excluded from M02's CFG-v1 schema.
public enum M06OwnerStateScope: String, CaseIterable, Codable, Hashable, Sendable {
    /// Account/team serial index; serials are not individual certificate identities.
    case accountTeam
    /// Account/team metadata bound to one exact CertificateID.
    case accountTeamCertificate
}

public enum M06OwnerStateStorage: String, CaseIterable, Codable, Hashable, Sendable {
    case scopedOwnerDatabase
}

public enum M06OwnerStatePrivacy: String, CaseIterable, Codable, Hashable, Sendable {
    case privateMetadata
}

public struct M06OwnerStateSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    /// Exact old key or key prefix; a prefix is used only for SET-109's serial suffix.
    public let legacyKey: String
    public let valueKind: SettingValueKind
    public let defaultValue: ConfigurationDefault
    public let owner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: M06OwnerStateScope
    public let storage: M06OwnerStateStorage
    public let privacy: M06OwnerStatePrivacy
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let transition: ConfigurationTransitionRequirement

    fileprivate init(
        id: String,
        legacyKey: String,
        valueKind: SettingValueKind,
        defaultValue: ConfigurationDefault,
        scope: M06OwnerStateScope
    ) throws {
        self.id = try SettingID(id)
        self.legacyKey = legacyKey
        self.valueKind = valueKind
        self.defaultValue = defaultValue
        owner = .signingIdentities
        writer = .signingIdentities
        self.scope = scope
        storage = .scopedOwnerDatabase
        privacy = .privateMetadata
        migration = .ownerReconstruction
        effect = .ownerManaged
        transition = .none
    }

    public var description: String { "M06OwnerStateSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Source-scope provenance must be read from the independently persisted owner/configuration row;
/// callers must not manufacture it from a requested destination. No generation is carried because
/// these are stable saved preferences and metadata hints, not live signing authority.
public struct M06LegacyScopeProvenance: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: Scope
    public let certificateID: CertificateID?

    var boundedUTF8ByteCount: Int {
        scope.installationID.rawValue.uuidString.utf8.count
            + (scope.accountID?.rawValue.uuidString.utf8.count ?? 0)
            + (scope.teamID?.rawValue.utf8.count ?? 0)
            + (certificateID?.digest.bytes.count ?? 0)
    }

    public init(scope: Scope, certificateID: CertificateID? = nil) throws {
        guard scope.accountID != nil,
              scope.deviceID == nil,
              scope.appID == nil,
              scope.sourceID == nil,
              scope.teamID.map(isSafeIdentityTeam) ?? true,
              certificateID == nil || scope.teamID != nil else {
            throw M06SettingsFailure.invalid(scope: scope)
        }
        self.scope = scope
        self.certificateID = certificateID
    }

    public var description: String { "M06LegacyScopeProvenance(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded legacy setting input. The values are typed but remain untrusted until the owning
/// migration validates their exact setting and provenance.
public struct M06LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: M06LegacyScopeProvenance?

    public init(
        key: String,
        value: SettingValue,
        sourceScopeProvenance: M06LegacyScopeProvenance? = nil
    ) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M06SettingsFailure.invalid(scope: sourceScopeProvenance?.scope)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M06LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M06ConfigurationSourceSchema: Hashable, Sendable {
    /// The historical UserDefaults key was installation-wide and carries no account provenance.
    case unversionedUserDefaults
    /// A saved CFG-v1 setting row with independently persisted stable scope identity.
    case version(UInt32)
}

public enum M06OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Migration values for the account-scoped M02 preference and opaque legacy remainder.
public struct M06ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M06LegacySettingEntry]

    fileprivate init(settings: [ConfigurationSetting], unconsumedLegacyEntries: [M06LegacySettingEntry]) {
        schemaVersion = SettingSchema.v1Version
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M06ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// SET-108 serial values remain ordered, non-authoritative hints. Serial is not a certificate ID.
public struct M06LegacySerialIndexHint: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: M06CertificateOwnerScope
    public let serialNumbers: [String]
    public let requiresCertificateIdentityReconstruction: Bool

    fileprivate init(scope: M06CertificateOwnerScope, serialNumbers: [String]) {
        self.scope = scope
        self.serialNumbers = serialNumbers
        requiresCertificateIdentityReconstruction = true
    }

    public var description: String { "M06LegacySerialIndexHint(<redacted>)" }
    public var debugDescription: String { description }
}

/// SET-109 metadata remains bound to an exact CertificateID but is still only a hint. The owner
/// must re-read and validate current certificate/key state before using it for an operation.
public struct M06LegacyCertificateMetadataHint: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: M06CertificateOwnerScope
    public let certificateID: CertificateID
    public let serialNumber: String
    public let metadata: SettingStringMap
    public let requiresCurrentIdentityInspection: Bool

    fileprivate init(
        scope: M06CertificateOwnerScope,
        certificateID: CertificateID,
        serialNumber: String,
        metadata: SettingStringMap
    ) {
        self.scope = scope
        self.certificateID = certificateID
        self.serialNumber = serialNumber
        self.metadata = metadata
        requiresCurrentIdentityInspection = true
    }

    public var description: String { "M06LegacyCertificateMetadataHint(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M06OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let serialIndexHint: M06LegacySerialIndexHint?
    public let certificateMetadataHints: [M06LegacyCertificateMetadataHint]
    public let unconsumedLegacyEntries: [M06LegacySettingEntry]
    public let requiresOwnerReconstruction: Bool

    fileprivate init(
        serialIndexHint: M06LegacySerialIndexHint?,
        certificateMetadataHints: [M06LegacyCertificateMetadataHint],
        unconsumedLegacyEntries: [M06LegacySettingEntry],
        requiresOwnerReconstruction: Bool
    ) {
        schemaVersion = 1
        self.serialIndexHint = serialIndexHint
        self.certificateMetadataHints = certificateMetadataHints.sorted {
            let left = $0.certificateID.digest.hex
            let right = $1.certificateID.digest.hex
            return left == right
                ? $0.serialNumber.utf8.lexicographicallyPrecedes($1.serialNumber.utf8)
                : left < right
        }
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
        self.requiresOwnerReconstruction = requiresOwnerReconstruction
    }

    public var description: String { "M06OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M02 owns CFG-v1 persistence. M06 only receives validated account snapshots and keeps owner DB
/// metadata separate. SET-108/109 serial data never establishes current identity or key authority.
public enum M06Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let ownerStateSchemaVersion: UInt32 = 1

    public static let keepSigningCertificatesAfterLogoutSettingID = "SET-061"
    public static let keepSigningCertificatesAfterLogoutLegacyAlias = "keepSigningCertsAfterLogout"
    public static let importedCertificateSerialsSettingID = "SET-108"
    public static let importedCertificateSerialsLegacyKey = "importedCertificateSerials"
    public static let certificateMetadataSettingID = "SET-109"
    public static let certificateMetadataLegacyKeyPrefix = "certMetadata_"

    private static let maximumLegacyEntries = ConfigSnapshot.maximumCompatibilityEntries
    private static let legacyMetadataKeys: Set<String> = [
        "name", "serialNumber", "machineIdentifier", "machineName", "requesterEmail"
    ]

    /// Only SET-061 belongs in M02. SET-108/109 remain M06 owner-database state.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleanValues = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return [
            try SettingDescriptor(
                id: SettingID(keepSigningCertificatesAfterLogoutSettingID),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                acceptedOverride: .absent,
                allowedValues: booleanValues,
                aliases: [keepSigningCertificatesAfterLogoutLegacyAlias],
                businessOwner: .signingIdentities,
                writer: .configuration,
                scopes: [.account],
                migration: .explicitAliasMapping,
                effect: .nextOperation,
                transition: .none,
                isSensitive: true
            )
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    public static func ownerStateDescriptors() throws -> [M06OwnerStateSettingDescriptor] {
        [
            try M06OwnerStateSettingDescriptor(
                id: importedCertificateSerialsSettingID,
                legacyKey: importedCertificateSerialsLegacyKey,
                valueKind: .stringList,
                defaultValue: .value(try SettingValue(stringList: [])),
                scope: .accountTeam
            ),
            try M06OwnerStateSettingDescriptor(
                id: certificateMetadataSettingID,
                legacyKey: certificateMetadataLegacyKeyPrefix,
                valueKind: .stringMap,
                defaultValue: .absent,
                scope: .accountTeamCertificate
            )
        ]
    }

    /// Loads through the M02-owned complete-snapshot boundary. M06 deliberately does not duplicate
    /// M02's full schema validation. The validated result is frozen at the returned revision.
    public static func loadAccountConfiguration(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M06AccountConfiguration {
        try Task.checkCancellation()
        guard expectedScope.kind == .account else {
            throw M06SettingsFailure.invalid(scope: expectedScope.identity)
        }
        let snapshot = try await configuration.snapshot(expectedScope)
        try Task.checkCancellation()
        return try M06AccountConfiguration(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    /// Migrates SET-061 only from an exact, independently scoped CFG-v1 account row. The old
    /// installation-wide UserDefaults key cannot be assigned to an arbitrary account.
    public static func migrateConfiguration(
        _ entries: [M06LegacySettingEntry],
        sourceSchema: M06ConfigurationSourceSchema,
        accountScope: SettingScope
    ) throws -> M06ConfigurationMigration {
        guard accountScope.kind == .account,
              entries.count <= maximumLegacyEntries else {
            throw M06SettingsFailure.invalid(scope: accountScope.identity)
        }
        if case .version(let version) = sourceSchema, version != configurationSchemaVersion {
            throw M06SettingsFailure.invalid(scope: accountScope.identity)
        }

        let recognized = [keepSigningCertificatesAfterLogoutSettingID,
                          keepSigningCertificatesAfterLogoutLegacyAlias]
        var seenKeys = Set<String>()
        var sawPreference = false
        var settings: [ConfigurationSetting] = []
        var unconsumed: [M06LegacySettingEntry] = []
        var retainedBytes = 0

        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M06SettingsFailure.invalid(scope: accountScope.identity)
            }
            guard recognized.contains(entry.key) else {
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: accountScope.identity)
                continue
            }
            guard !sawPreference,
                  entry.value.kind == .boolean,
                  let _ = entry.value.booleanValue else {
                throw M06SettingsFailure.invalid(scope: accountScope.identity)
            }
            sawPreference = true

            if case .unversionedUserDefaults = sourceSchema {
                guard entry.sourceScopeProvenance == nil else {
                    throw M06SettingsFailure.invalid(scope: accountScope.identity)
                }
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: accountScope.identity)
                continue
            }

            guard let provenance = entry.sourceScopeProvenance else {
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: accountScope.identity)
                continue
            }
            guard provenance.certificateID == nil,
                  provenance.scope == accountScope.identity else {
                throw M06SettingsFailure.stale(scope: accountScope.identity)
            }

            settings.append(ConfigurationSetting(
                identity: SettingIdentity(
                    id: try SettingID(keepSigningCertificatesAfterLogoutSettingID),
                    scope: accountScope
                ),
                value: entry.value,
                businessOwner: .signingIdentities
            ))
        }

        return M06ConfigurationMigration(settings: settings, unconsumedLegacyEntries: unconsumed)
    }

    /// Reconstructs only scoped metadata hints. Installation-wide serial strings stay inert;
    /// serials alone cannot identify a certificate. M06's later owner-store operation must bind
    /// hints to a CertificateID and revalidate the current identity before any signing use.
    public static func migrateOwnerState(
        _ entries: [M06LegacySettingEntry],
        sourceSchema: M06OwnerStateSourceSchema,
        targetScope: M06CertificateOwnerScope
    ) throws -> M06OwnerStateMigration {
        guard entries.count <= maximumLegacyEntries else {
            throw M06SettingsFailure.invalid(scope: targetScope.identity)
        }
        if case .version(let version) = sourceSchema, version != ownerStateSchemaVersion {
            throw M06SettingsFailure.invalid(scope: targetScope.identity)
        }

        var seenKeys = Set<String>()
        var serialIndexHint: M06LegacySerialIndexHint?
        var metadataHints: [M06LegacyCertificateMetadataHint] = []
        var seenCertificateIDs = Set<CertificateID>()
        var unconsumed: [M06LegacySettingEntry] = []
        var retainedBytes = 0
        var requiresReconstruction = false

        for entry in entries {
            guard seenKeys.insert(entry.key).inserted else {
                throw M06SettingsFailure.invalid(scope: targetScope.identity)
            }

            let isSerialIndex = entry.key == importedCertificateSerialsLegacyKey
            let hasMetadataPrefix = entry.key.hasPrefix(certificateMetadataLegacyKeyPrefix)
            guard isSerialIndex || hasMetadataPrefix else {
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: targetScope.identity)
                continue
            }
            let metadataSerial = metadataSerialSuffix(for: entry.key)
            guard isSerialIndex || metadataSerial != nil else {
                throw M06SettingsFailure.invalid(scope: targetScope.identity)
            }
            requiresReconstruction = true

            var metadataMap: SettingStringMap?
            var metadataHasUnknownFields = false
            if isSerialIndex {
                guard entry.value.kind == .stringList,
                      let serials = entry.value.stringListValue,
                      Set(serials).count == serials.count else {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
            } else {
                guard entry.value.kind == .stringMap,
                      let map = entry.value.stringMapValue else {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
                let fields = Set(map.entries.map(\.key))
                metadataMap = map
                metadataHasUnknownFields = !fields.isSubset(of: legacyMetadataKeys)
                if let storedSerial = map.entries.first(where: { $0.key == "serialNumber" })?.value,
                   storedSerial != metadataSerial {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
            }

            if case .unversionedUserDefaults = sourceSchema {
                guard entry.sourceScopeProvenance == nil else {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: targetScope.identity)
                continue
            }

            guard let provenance = entry.sourceScopeProvenance else {
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: targetScope.identity)
                continue
            }
            guard provenance.scope == targetScope.identity else {
                throw M06SettingsFailure.stale(scope: targetScope.identity)
            }

            if metadataHasUnknownFields {
                try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: targetScope.identity)
                continue
            }

            if isSerialIndex {
                guard provenance.certificateID == nil, serialIndexHint == nil,
                      let serials = entry.value.stringListValue else {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
                serialIndexHint = M06LegacySerialIndexHint(scope: targetScope, serialNumbers: serials)
            } else {
                guard let certificateID = provenance.certificateID else {
                    try retain(entry, in: &unconsumed, byteCount: &retainedBytes, scope: targetScope.identity)
                    continue
                }
                guard seenCertificateIDs.insert(certificateID).inserted,
                      let serial = metadataSerial,
                      let metadata = metadataMap else {
                    throw M06SettingsFailure.invalid(scope: targetScope.identity)
                }
                metadataHints.append(M06LegacyCertificateMetadataHint(
                    scope: targetScope,
                    certificateID: certificateID,
                    serialNumber: serial,
                    metadata: metadata
                ))
            }
        }

        return M06OwnerStateMigration(
            serialIndexHint: serialIndexHint,
            certificateMetadataHints: metadataHints,
            unconsumedLegacyEntries: unconsumed,
            requiresOwnerReconstruction: requiresReconstruction
        )
    }

    private static func metadataSerialSuffix(for key: String) -> String? {
        guard key.hasPrefix(certificateMetadataLegacyKeyPrefix) else { return nil }
        let suffix = String(key.dropFirst(certificateMetadataLegacyKeyPrefix.count))
        guard !suffix.isEmpty else { return nil }
        return suffix
    }

    private static func retain(
        _ entry: M06LegacySettingEntry,
        in entries: inout [M06LegacySettingEntry],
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
            throw M06SettingsFailure.invalid(scope: scope)
        }
        byteCount = totalBytes
        entries.append(entry)
    }
}

/// Immutable M06 consumer values for the account-scoped logout choice. The preference is a
/// requested choice for the next confirmed logout; it does not itself delete, retain or authorize
/// any identity and does not change account/team access.
public struct M06AccountConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let keepSigningCertificatesAfterLogout: Bool

    init(snapshot: ConfigSnapshot, expectedScope: SettingScope, expectedRevision: ConfigurationRevision) throws {
        guard expectedScope.kind == .account else {
            throw M06SettingsFailure.invalid(scope: expectedScope.identity)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M06Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M06SettingsFailure.stale(scope: expectedScope.identity)
        }

        let descriptor = try M06Settings.configurationDescriptors()[0]
        let preference: Bool
        if let row = snapshot.setting(descriptor.id) {
            guard row.identity.scope == expectedScope,
                  row.businessOwner == .signingIdentities,
                  row.value.kind == .boolean,
                  descriptor.definition.allowedValues?.contains(row.value) == true,
                  let value = row.value.booleanValue else {
                throw M06SettingsFailure.invalid(scope: expectedScope.identity)
            }
            preference = value
        } else {
            guard case .value(let value) = descriptor.effectiveDefault,
                  let defaultValue = value.booleanValue else {
                throw M06SettingsFailure.invalid(scope: expectedScope.identity)
            }
            preference = defaultValue
        }

        scope = expectedScope
        revision = snapshot.revision
        keepSigningCertificatesAfterLogout = preference
    }

    public var description: String { "M06AccountConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}
