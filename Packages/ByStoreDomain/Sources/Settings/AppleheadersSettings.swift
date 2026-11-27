import Foundation

private enum AppleheadersContractFailure {
    static func make(
        _ code: FailureCode,
        scope: SettingScope? = nil,
        domain: FailureDomain = .configuration,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            scope: scope?.identity
        )
    }

    static func invalid(_ scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, scope: scope)
    }

    static func stale(_ scope: SettingScope? = nil) -> Failure {
        make(
            .staleGeneration,
            scope: scope,
            retry: .newAttempt,
            recovery: .repairConfiguration
        )
    }

    static func cancelled(_ scope: SettingScope? = nil) -> Failure {
        make(
            .cancelled,
            scope: scope,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt
        )
    }
}

/// A bounded, non-empty Apple client metadata value. Its display forms redact the value; an
/// authorized M03 consumer can read `rawValue` when building a later operation-specific request.
/// This generic wrapper does not attest to a setting identity or field-specific constraint.
/// For example, SET-119's 64-character ASCII-hex rule is enforced by its descriptor before this
/// wrapper is placed in an M03 configuration projection.
public struct M03AppleheadersValue: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String

    public init(_ rawValue: String) throws {
        let value = try SettingValue(string: rawValue)
        guard try SettingValueConstraint.appleClientHeaderValue.normalize(value) == value else {
            throw AppleheadersContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "M03AppleheadersValue(<redacted>)" }
    public var debugDescription: String { description }
}

/// A read-only result of the M02-owned account configuration for one exact committed revision.
/// It contains protocol metadata only; it is not an authenticated account, session or credential.
public struct M03AppleheadersConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision

    public let grandSlamService: M03AppleheadersValue
    public let grandSlamHeaderVersion: M03AppleheadersValue
    public let grandSlamAuthApp: M03AppleheadersValue
    public let grandSlamUserAgent: M03AppleheadersValue
    public let appleAuthAppIDKey: M03AppleheadersValue
    public let appleAuthUserAgent: M03AppleheadersValue
    public let developerServicesClientID: M03AppleheadersValue
    public let developerServicesProtocolVersion: M03AppleheadersValue
    public let developerServicesServicesProtocolVersion: M03AppleheadersValue
    public let developerServicesUserAgent: M03AppleheadersValue

    fileprivate init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .account else {
            throw AppleheadersContractFailure.invalid(expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == AppleheadersSettings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw AppleheadersContractFailure.stale(expectedScope)
        }

        let descriptors = try M03Settings.configurationRegistry()
        func value(_ rawID: String) throws -> M03AppleheadersValue {
            let id = try SettingID(rawID)
            guard let descriptor = descriptors.descriptor(for: id),
                  descriptor.businessOwner == .accounts,
                  descriptor.writer == .configuration,
                  descriptor.scopes == [.account],
                  descriptor.valueKind == .string else {
                throw AppleheadersContractFailure.invalid(expectedScope)
            }

            let settingValue: SettingValue
            if let row = snapshot.setting(id) {
                guard row.identity.scope == expectedScope,
                      row.businessOwner == .accounts,
                      row.value.kind == .string,
                      descriptor.definition.allowedValues?.contains(row.value) ?? true,
                      (try? descriptor.normalizedValue(row.value)) == row.value else {
                    throw AppleheadersContractFailure.invalid(expectedScope)
                }
                settingValue = row.value
            } else if case .value(let defaultValue) = descriptor.effectiveDefault {
                settingValue = defaultValue
            } else {
                throw AppleheadersContractFailure.invalid(expectedScope)
            }

            guard let rawValue = settingValue.stringValue else {
                throw AppleheadersContractFailure.invalid(expectedScope)
            }
            return try M03AppleheadersValue(rawValue)
        }

        scope = expectedScope
        revision = expectedRevision
        grandSlamService = try value(AppleheadersSettings.grandSlamServiceSettingID)
        grandSlamHeaderVersion = try value(AppleheadersSettings.grandSlamHeaderVersionSettingID)
        grandSlamAuthApp = try value(AppleheadersSettings.grandSlamAuthAppSettingID)
        grandSlamUserAgent = try value(AppleheadersSettings.grandSlamUserAgentSettingID)
        appleAuthAppIDKey = try value(AppleheadersSettings.appleAuthAppIDKeySettingID)
        appleAuthUserAgent = try value(AppleheadersSettings.appleAuthUserAgentSettingID)
        developerServicesClientID = try value(AppleheadersSettings.developerServicesClientIDSettingID)
        developerServicesProtocolVersion = try value(AppleheadersSettings.developerServicesProtocolVersionSettingID)
        developerServicesServicesProtocolVersion = try value(AppleheadersSettings.developerServicesServicesProtocolVersionSettingID)
        developerServicesUserAgent = try value(AppleheadersSettings.developerServicesUserAgentSettingID)
    }

    public var description: String { "M03AppleheadersConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// One already-decoded legacy row. The decoder/import boundary owns raw JSON byte limits; this
/// value enforces the shared key and typed-value bounds before migration materializes collections.
public struct M03AppleheadersLegacyEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        _ = try ConfigurationCompatibilityEntry(legacyKey: key, value: value)
        self.key = key
        self.value = value
    }

    public var description: String { "M03AppleheadersLegacyEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M03AppleheadersSourceSchema: Hashable, Sendable {
    case version(UInt32)
}

/// Deterministic CFG-v1 migration output. It is data for M02 to validate and persist; it is not
/// an authorization receipt. A legacy installation-wide file without independently verified
/// account scope provenance cannot be assigned to an account by this migration.
public struct M03AppleheadersMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let scope: SettingScope
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [ConfigurationCompatibilityEntry]

    fileprivate init(
        scope: SettingScope,
        settings: [ConfigurationSetting],
        unconsumedLegacyEntries: [ConfigurationCompatibilityEntry]
    ) {
        schemaVersion = AppleheadersSettings.configurationSchemaVersion
        self.scope = scope
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        self.unconsumedLegacyEntries = unconsumedLegacyEntries.sorted {
            $0.legacyKey.utf8.lexicographicallyPrecedes($1.legacyKey.utf8)
        }
    }

    public var description: String { "M03AppleheadersMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M03's ten Apple client metadata leaves. M02 owns every durable write; M03 only receives an
/// immutable account-scoped projection for the requested revision. This module does not build
/// requests, authenticate, create sessions or perform network effects.
public enum AppleheadersSettings {
    public static let configurationSchemaVersion = SettingSchema.v1Version

    public static let grandSlamServiceSettingID = "SET-115"
    public static let grandSlamHeaderVersionSettingID = "SET-116"
    public static let grandSlamAuthAppSettingID = "SET-117"
    public static let grandSlamUserAgentSettingID = "SET-118"
    public static let appleAuthAppIDKeySettingID = "SET-119"
    public static let appleAuthUserAgentSettingID = "SET-120"
    public static let developerServicesClientIDSettingID = "SET-121"
    public static let developerServicesProtocolVersionSettingID = "SET-122"
    public static let developerServicesServicesProtocolVersionSettingID = "SET-123"
    public static let developerServicesUserAgentSettingID = "SET-124"

    public static let maximumHeaderValueBytes = SettingValue.maximumStringBytes

    private struct Field: Sendable {
        let id: String
        let alias: String
        let defaultValue: String
    }

    private static let fields: [Field] = [
        Field(id: grandSlamServiceSettingID, alias: "grandSlam.service", defaultValue: "iCloud"),
        Field(id: grandSlamHeaderVersionSettingID, alias: "grandSlam.headerVersion", defaultValue: "1.0.1"),
        Field(id: grandSlamAuthAppSettingID, alias: "grandSlam.authApp", defaultValue: "com.apple.gs.xcode.auth"),
        Field(id: grandSlamUserAgentSettingID, alias: "grandSlam.userAgent", defaultValue: "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.dt.Xcode/26.0)"),
        Field(id: appleAuthAppIDKeySettingID, alias: "appleAuth.appIDKey", defaultValue: "ba2ec180e6ca6e6c6a542255453b24d6e6e5b2be0cc48bc1b0d8ad64cfe0228f"),
        Field(id: appleAuthUserAgentSettingID, alias: "appleAuth.userAgent", defaultValue: "AuthKit/1 (Macintosh; OS X 26.6)"),
        Field(id: developerServicesClientIDSettingID, alias: "developerServices.clientID", defaultValue: "XABBG36SBA"),
        Field(id: developerServicesProtocolVersionSettingID, alias: "developerServices.protocolVersion", defaultValue: "QH65B2"),
        Field(id: developerServicesServicesProtocolVersionSettingID, alias: "developerServices.servicesProtocolVersion", defaultValue: "v1"),
        Field(id: developerServicesUserAgentSettingID, alias: "developerServices.userAgent", defaultValue: "Xcode")
    ]

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        try fields.map { field in
            try SettingDescriptor(
                id: try SettingID(field.id),
                valueKind: .string,
                upstreamDefault: .value(try SettingValue(string: field.defaultValue)),
                acceptedOverride: .absent,
                aliases: [field.alias],
                businessOwner: .accounts,
                writer: .configuration,
                scopes: [.account],
                migration: .explicitAliasMapping,
                effect: .invalidateGeneration,
                transition: .drain,
                isSensitive: true,
                valueConstraint: field.id == appleAuthAppIDKeySettingID
                    ? .appleAppIDKey
                    : .appleClientHeaderValue
            )
        }
    }

    /// This is M03's contribution as composed with its existing account configuration. The
    /// application-level M02 schema still composes every owner's contribution at its boundary.
    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try M03Settings.configurationRegistry()
    }

    /// M02 is the only persistence writer. Reads enter through ConfigurationPort, whose contract
    /// validates the complete application schema; the raw-snapshot constructor remains private.
    public static func loadConfiguration(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M03AppleheadersConfiguration {
        guard expectedScope.kind == .account else {
            throw AppleheadersContractFailure.invalid(expectedScope)
        }
        guard !Task.isCancelled else {
            throw AppleheadersContractFailure.cancelled(expectedScope)
        }

        let snapshot: ConfigSnapshot
        do {
            snapshot = try await configuration.snapshot(expectedScope)
        } catch is CancellationError {
            throw AppleheadersContractFailure.cancelled(expectedScope)
        }

        guard !Task.isCancelled else {
            throw AppleheadersContractFailure.cancelled(expectedScope)
        }
        return try M03AppleheadersConfiguration(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    /// Translates an already-scoped CFG-v1 record. The caller must supply the record's original
    /// scope, not copy the destination scope into missing provenance. M02 remains responsible
    /// for validating the complete candidate and authorizing the write.
    public static func migrateConfiguration(
        _ entries: [M03AppleheadersLegacyEntry],
        sourceSchema: M03AppleheadersSourceSchema,
        sourceScopeProvenance: SettingScope?,
        destinationScope: SettingScope
    ) throws -> M03AppleheadersMigration {
        guard destinationScope.kind == .account,
              entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw AppleheadersContractFailure.invalid(destinationScope)
        }
        if case .version(let version) = sourceSchema,
           version != configurationSchemaVersion {
            throw AppleheadersContractFailure.invalid(destinationScope)
        }
        guard let sourceScopeProvenance,
              sourceScopeProvenance.kind == .account else {
            throw AppleheadersContractFailure.invalid(destinationScope)
        }
        guard sourceScopeProvenance == destinationScope else {
            throw AppleheadersContractFailure.stale(destinationScope)
        }

        var fieldsByKey: [String: Field] = [:]
        var fieldsByID: [String: Field] = [:]
        for field in fields {
            fieldsByKey[field.alias] = field
            fieldsByID[field.id] = field
        }

        var seenKeys = Set<String>()
        var seenSettingIDs = Set<String>()
        var migrated: [ConfigurationSetting] = []
        var unconsumed: [ConfigurationCompatibilityEntry] = []
        var compatibilityBytes = 0
        seenKeys.reserveCapacity(entries.count)
        seenSettingIDs.reserveCapacity(min(entries.count, fields.count))
        migrated.reserveCapacity(min(entries.count, fields.count))
        unconsumed.reserveCapacity(entries.count)

        for entry in entries {
            // ConfigSnapshot rejects case-folded compatibility duplicates, so reject those
            // before either a recognized alias or an opaque row can enter the migration result.
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw AppleheadersContractFailure.invalid(destinationScope)
            }

            guard let field = fieldsByKey[entry.key] ?? fieldsByID[entry.key] else {
                let compatibilityEntry = try ConfigurationCompatibilityEntry(
                    legacyKey: entry.key,
                    value: entry.value
                )
                let (entrySize, entryOverflow) = entry.key.utf8.count
                    .addingReportingOverflow(entry.value.boundedUTF8ByteCount)
                let (totalSize, totalOverflow) = compatibilityBytes.addingReportingOverflow(entrySize)
                guard !entryOverflow, !totalOverflow,
                      totalSize <= ConfigSnapshot.maximumCompatibilityBytes else {
                    throw AppleheadersContractFailure.invalid(destinationScope)
                }
                compatibilityBytes = totalSize
                unconsumed.append(compatibilityEntry)
                continue
            }

            guard seenSettingIDs.insert(field.id).inserted,
                  entry.value.kind == .string else {
                throw AppleheadersContractFailure.invalid(destinationScope)
            }
            let valueConstraint: SettingValueConstraint = field.id == appleAuthAppIDKeySettingID
                ? .appleAppIDKey
                : .appleClientHeaderValue
            let value = try valueConstraint.normalize(entry.value)
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID(field.id), scope: destinationScope),
                value: value,
                businessOwner: .accounts
            ))
        }

        return M03AppleheadersMigration(
            scope: destinationScope,
            settings: migrated,
            unconsumedLegacyEntries: unconsumed
        )
    }
}
