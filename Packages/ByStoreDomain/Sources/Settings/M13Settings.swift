import Foundation

private enum M13SettingsContractFailure {
    static func make(_ code: FailureCode, scope: SettingScope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .configuration,
                code: code,
                phase: .validating,
                retry: code == .staleGeneration ? .newAttempt : .never,
                effectCertainty: .unavailable,
                recoveryAction: code == .staleGeneration ? .repairConfiguration : .none
            ),
            scope: scope?.identity
        )
    }

    static func invalid(_ scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, scope: scope)
    }

    static func stale(_ scope: SettingScope? = nil) -> Failure {
        make(.staleGeneration, scope: scope)
    }
}

/// A bounded SET-006 value. It remains an untrusted preference, not a selected transport,
/// authorization, server identity, or JIT grant. Diagnostics intentionally omit its contents.
public struct M13JITServerAddress: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let value: String

    public init(_ input: String) throws {
        let candidate = try SettingValue(string: input)
        let normalized = try SettingValueConstraint.developerToolsServerAddress.normalize(candidate)
        guard let value = normalized.stringValue else { throw M13SettingsContractFailure.invalid() }
        self.value = value
    }

    public var description: String { "M13JITServerAddress(<redacted>)" }
    public var debugDescription: String { description }
}

/// The account-scoped M13 projection of a committed CFG-v1 snapshot. The enabled value is only
/// a saved preference; it cannot select a JIT path, grant consent, establish server trust, or
/// represent an active JIT session. M13 must validate those independently for each request.
public struct M13DeveloperToolsConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let serverPathPreferred: Bool
    public let serverAddress: M13JITServerAddress?

    public init(snapshot: ConfigSnapshot, expectedScope: SettingScope) throws {
        guard expectedScope.kind == .account else {
            throw M13SettingsContractFailure.invalid(expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M13Settings.configurationSchemaVersion else {
            throw M13SettingsContractFailure.stale(expectedScope)
        }

        let enabledID = try SettingID(M13Settings.serverPathEnabledSettingID)
        let addressID = try SettingID(M13Settings.serverAddressSettingID)
        let enabledSetting = snapshot.setting(enabledID)
        let addressSetting = snapshot.setting(addressID)

        if let enabledSetting {
            guard enabledSetting.identity.scope == expectedScope,
                  enabledSetting.businessOwner == .jit,
                  enabledSetting.value.kind == .boolean,
                  let enabled = enabledSetting.value.booleanValue else {
                throw M13SettingsContractFailure.invalid(expectedScope)
            }
            serverPathPreferred = enabled
        } else {
            serverPathPreferred = false
        }

        if let addressSetting {
            guard addressSetting.identity.scope == expectedScope,
                  addressSetting.businessOwner == .jit,
                  addressSetting.value.kind == .string,
                  let rawAddress = addressSetting.value.stringValue else {
                throw M13SettingsContractFailure.invalid(expectedScope)
            }
            let address = try M13JITServerAddress(rawAddress)
            // A committed snapshot must already contain the schema-normalized representation.
            guard address.value == rawAddress else {
                throw M13SettingsContractFailure.invalid(expectedScope)
            }
            serverAddress = address
        } else {
            serverAddress = nil
        }

        scope = expectedScope
        revision = snapshot.revision
    }

    public var description: String { "M13DeveloperToolsConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M13's two SET leaves in M02's sole-writer CFG-v1 registry. Session, device, trust, consent,
/// discovery, and activation values do not belong in this durable account-scoped configuration.
public enum M13Settings {
    public static let configurationSchemaVersion: UInt32 = SettingSchema.v1Version
    public static let serverPathEnabledSettingID = "SET-005"
    public static let serverAddressSettingID = "SET-006"

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// M02 alone writes these account-scoped preferences. Both changes drain and invalidate the
    /// M13 generation; neither restarts a service. The actual effects are dispatched by M02's
    /// injected M13 owner port after the saved revision commits.
    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleanValues = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return [
            try SettingDescriptor(
                id: try SettingID(serverPathEnabledSettingID),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)),
                acceptedOverride: .absent,
                allowedValues: booleanValues,
                aliases: ["isSideJITServerEnabled"],
                businessOwner: .jit,
                writer: .configuration,
                scopes: [.account],
                migration: .explicitAliasMapping,
                effect: .invalidateGeneration,
                transition: .drain
            ),
            try SettingDescriptor(
                id: try SettingID(serverAddressSettingID),
                valueKind: .string,
                upstreamDefault: .absent,
                acceptedOverride: .absent,
                aliases: ["textInputSideJITServerurl"],
                businessOwner: .jit,
                writer: .configuration,
                scopes: [.account],
                migration: .explicitAliasMapping,
                effect: .invalidateGeneration,
                transition: .drain,
                isSensitive: true,
                valueConstraint: .developerToolsServerAddress
            )
        ]
    }
}
