import Foundation

private enum M03SettingsContractFailure {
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

/// The SideStore account-file fingerprint representation. It is used only to avoid repeating an
/// import; it is not a signature, proof of ownership, or authorization to import an account.
public struct M03AccountFileFingerprint: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let hexadecimalByteCount = 64

    public let value: String

    public init(_ value: String) throws {
        let bytes = Array(value.utf8)
        guard bytes.count == Self.hexadecimalByteCount,
              bytes.allSatisfy(Self.isASCIIHexDigit) else {
            throw M03SettingsContractFailure.invalid()
        }
        self.value = value.lowercased()
    }

    public var description: String { "M03AccountFileFingerprint(<redacted>)" }
    public var debugDescription: String { description }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}

/// A bounded legacy entry presented to the pure M03 migration. Unknown values are never copied
/// into the migration result; the original owner keeps the source record until its write commits.
public struct M03LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M03SettingsContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M03LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// M03-owned metadata for automatic `Account.sideconf` import suppression. An absent fingerprint
/// means that no import fingerprint has been recorded; it is not a failed or trusted import.
public struct M03AccountImportState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let fileFingerprint: M03AccountFileFingerprint?

    public init(fileFingerprint: M03AccountFileFingerprint?) {
        self.fileFingerprint = fileFingerprint
    }

    public var description: String { "M03AccountImportState(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M03AccountImportSourceSchema: Hashable, Sendable {
    /// The pinned source stored `acctFileChecksum` directly in UserDefaults without a schema tag.
    case unversionedUserDefaults
    case version(UInt32)
}

/// Deterministic migration output. Unconsumed keys are ownership hints only; they do not authorize
/// deletion or rewriting of the original metadata.
public struct M03AccountImportMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1

    public let schemaVersion: UInt32
    public let state: M03AccountImportState
    public let unconsumedLegacyKeys: [String]

    fileprivate init(state: M03AccountImportState, unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.state = state
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "M03AccountImportMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M03's SET contribution to M02's CFG-v1 configuration plus separately owned account metadata.
/// SET-065 and SET-115...SET-124 are account configuration written only by M02. SET-003 is
/// reconstructed by M03 in its private owner store.
public enum M03Settings {
    public static let configurationSchemaVersion: UInt32 = SettingSchema.v1Version
    public static let accountImportSchemaVersion: UInt32 = M03AccountImportMigration.currentSchemaVersion

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    /// M02 is the sole writer of the account-scoped protected CFG-v1 value. M03 consumes it for
    /// logout behavior; a change is delivered live and requires no service restart.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleanValues = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let keepHeadersDescriptor = try descriptor(
                id: "SET-065",
                alias: "keepSideSignHeadersAfterLogout",
                kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                allowedValues: booleanValues,
                scope: .account,
                migration: .explicitAliasMapping,
                effect: .applyLive,
                transition: .none,
                owner: .accounts,
                writer: .configuration
            )
        return [keepHeadersDescriptor] + (try AppleheadersSettings.configurationDescriptors())
    }

    /// SET-003 is M03-owned internal metadata, not a global M02 preference or a user-facing
    /// setting. Its absent default remains distinct from a malformed or empty fingerprint.
    public static func ownerStateDescriptors() throws -> [SettingDescriptor] {
        [
            try descriptor(
                id: "SET-003",
                alias: "acctFileChecksum",
                kind: .string,
                upstreamDefault: .absent,
                scope: .global,
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                owner: .accounts,
                writer: .accounts,
                isSensitive: true
            )
        ]
    }

    /// Reconstructs only the exact legacy fingerprint. Unknown keys remain with the source owner,
    /// malformed values fail the whole migration, and repeated execution is deterministic.
    public static func migrateAccountImportState(
        _ entries: [M03LegacySettingEntry],
        sourceSchema: M03AccountImportSourceSchema
    ) throws -> M03AccountImportMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M03SettingsContractFailure.invalid()
        }
        if case .version(let version) = sourceSchema, version != accountImportSchemaVersion {
            throw M03SettingsContractFailure.invalid()
        }

        var seen = Set<Data>()
        var fingerprint: M03AccountFileFingerprint?
        var unknownKeys: [String] = []

        for entry in entries {
            // The legacy UserDefaults property uses the exact key `acctFileChecksum`.
            // Case variants are unknown owner data, not compatibility aliases.
            guard seen.insert(Data(entry.key.utf8)).inserted else {
                throw M03SettingsContractFailure.invalid()
            }

            if entry.key.utf8.elementsEqual("acctFileChecksum".utf8) {
                guard entry.value.kind == .string,
                      let value = entry.value.stringValue else {
                    throw M03SettingsContractFailure.invalid()
                }
                fingerprint = try M03AccountFileFingerprint(value)
            } else {
                unknownKeys.append(entry.key)
            }
        }

        return M03AccountImportMigration(
            state: M03AccountImportState(fileFingerprint: fingerprint),
            unconsumedLegacyKeys: unknownKeys.sorted {
                $0.utf8.lexicographicallyPrecedes($1.utf8)
            }
        )
    }

    private static func descriptor(
        id rawID: String,
        alias: String,
        kind: SettingValueKind,
        upstreamDefault: ConfigurationDefault,
        acceptedOverride: ConfigurationDefault = .absent,
        allowedValues: [SettingValue]? = nil,
        scope: SettingScopeKind,
        migration: ConfigurationMigrationPolicy,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement,
        owner: ConfigurationModule,
        writer: ConfigurationModule,
        isSensitive: Bool = false
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: try SettingID(rawID),
            valueKind: kind,
            upstreamDefault: upstreamDefault,
            acceptedOverride: acceptedOverride,
            allowedValues: allowedValues,
            aliases: [alias],
            businessOwner: owner,
            writer: writer,
            scopes: [scope],
            migration: migration,
            effect: effect,
            transition: transition,
            isSensitive: isSensitive
        )
    }
}
