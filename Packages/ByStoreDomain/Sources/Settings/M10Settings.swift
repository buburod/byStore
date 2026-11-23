import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private enum M10SettingsContractFailure {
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

enum M10AddressFamily: Hashable, Sendable {
    case ipv4
    case ipv6
}

struct M10ParsedAddress: Hashable, Sendable {
    let normalized: String
    let family: M10AddressFamily
    let isLoopback: Bool
    let cidrPrefixLength: Int?
}

/// Uses the same literal-address parser required by the M10 crosswalk. No DNS lookup or
/// hostname-to-address resolution occurs while validating a preference.
enum M10AddressLiteral {
    static func normalized(_ input: String, allowCIDR: Bool, loopbackOnly: Bool) -> String? {
        parse(input, allowCIDR: allowCIDR, loopbackOnly: loopbackOnly)?.normalized
    }

    static func parse(
        _ input: String,
        allowCIDR: Bool = false,
        loopbackOnly: Bool = false
    ) -> M10ParsedAddress? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.components(separatedBy: "/")
        guard parts.count == 1 || (allowCIDR && parts.count == 2),
              !parts[0].isEmpty else { return nil }

        let address = parts[0]
        var v4Bytes = [UInt8](repeating: 0, count: 4)
        let isIPv4 = address.withCString { source in
            v4Bytes.withUnsafeMutableBytes { destination in
                inet_pton(AF_INET, source, destination.baseAddress)
            }
        } == 1

        let family: M10AddressFamily
        var canonical: String
        var isLoopback = false
        if isIPv4 {
            family = .ipv4
            isLoopback = v4Bytes[0] == 127
            canonical = canonicalAddress(bytes: v4Bytes, family: AF_INET, capacity: Int(INET_ADDRSTRLEN))
        } else {
            var v6Bytes = [UInt8](repeating: 0, count: 16)
            let isIPv6 = address.withCString { source in
                v6Bytes.withUnsafeMutableBytes { destination in
                    inet_pton(AF_INET6, source, destination.baseAddress)
                }
            } == 1
            guard isIPv6 else { return nil }
            family = .ipv6
            isLoopback = v6Bytes.dropLast().allSatisfy { $0 == 0 } && v6Bytes.last == 1
            canonical = canonicalAddress(bytes: v6Bytes, family: AF_INET6, capacity: Int(INET6_ADDRSTRLEN))
        }

        guard !canonical.isEmpty, !loopbackOnly || isLoopback else { return nil }
        var prefix: Int?
        if parts.count == 2 {
            guard let parsed = Int(parts[1]), !parts[1].isEmpty else { return nil }
            let maximum = family == .ipv4 ? 32 : 128
            guard (0...maximum).contains(parsed) else { return nil }
            prefix = parsed
            canonical += "/\(parsed)"
        }
        return M10ParsedAddress(
            normalized: canonical,
            family: family,
            isLoopback: isLoopback,
            cidrPrefixLength: prefix
        )
    }

    private static func canonicalAddress(bytes: [UInt8], family: Int32, capacity: Int) -> String {
        var output = [CChar](repeating: 0, count: capacity)
        let result = bytes.withUnsafeBytes { source in
            output.withUnsafeMutableBufferPointer { destination in
                inet_ntop(family, source.baseAddress, destination.baseAddress, socklen_t(destination.count))
            }
        }
        guard result != nil,
              let terminator = output.firstIndex(of: 0) else { return "" }
        return String(decoding: output[..<terminator].map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

/// M10's backend preference. Selecting `libimobiledevice` is not evidence that the backend is
/// installed, supported by the current target, or qualified for a real device.
public enum M10GatewayBackendPreference: String, CaseIterable, Hashable, Sendable {
    case idevice
    case libimobiledevice
}

/// The legacy raw value `rppairing` is mapped to the shared `.remotePairing` protocol. `unknown`
/// is retained as inert preference/observation data and never authorizes a device operation.
public enum M10PairingProtocolValue: String, CaseIterable, Hashable, Sendable {
    case lockdown
    case remotePairing = "rppairing"
    case unknown

    public var deviceProtocol: PairingProtocol? {
        switch self {
        case .lockdown: .lockdown
        case .remotePairing: .remotePairing
        case .unknown: nil
        }
    }
}

/// A validated IP literal. The string is available only to the connection owner; diagnostic
/// descriptions always redact it. CIDR is accepted only for the tunnel route override.
public struct M10IPAddress: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: String
    public let isIPv6: Bool
    public let isLoopback: Bool
    public let cidrPrefixLength: Int?

    public init(_ input: String, allowCIDR: Bool = false) throws {
        guard let parsed = M10AddressLiteral.parse(input, allowCIDR: allowCIDR) else {
            throw M10SettingsContractFailure.invalid()
        }
        value = parsed.normalized
        isIPv6 = parsed.family == .ipv6
        isLoopback = parsed.isLoopback
        cidrPrefixLength = parsed.cidrPrefixLength
    }

    fileprivate init(parsed: M10ParsedAddress) {
        value = parsed.normalized
        isIPv6 = parsed.family == .ipv6
        isLoopback = parsed.isLoopback
        cidrPrefixLength = parsed.cidrPrefixLength
    }

    public var description: String { "M10IPAddress(<redacted>)" }
    public var debugDescription: String { description }
}

/// The bounded, metadata-only SET-058 suppressions. A matching SHA is a display preference, not
/// proof that a pairing record is trusted, current, or safe to import.
public struct M10PairingFileEditSuppressions: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumEntries = 4_096
    public let value: SettingStringMap

    fileprivate init(value: SettingStringMap) {
        self.value = value
    }

    public func suppressesWarning(forContentSHA256 digest: String) -> Bool {
        guard M10Settings.isSHA256(digest) else { return false }
        return value.entries.first(where: { $0.key == digest.lowercased() })?.value == "true"
    }

    public var description: String { "M10PairingFileEditSuppressions(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable device-scoped projection of the M02-committed M10 preferences. It expresses user
/// preferences only: VPN state, backend capability, pairing trust, active leases, target selection,
/// and current device generation must be established independently by M10 for each operation.
public struct M10DeviceConnectivityConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let isEMPForWireGuardEnabled: Bool
    public let gatewayBackendPreference: M10GatewayBackendPreference
    public let remotePairingPortOverride: UInt16?
    public let isAutomaticRemotePairingRetryEnabled: Bool
    public let deviceProbeTimeoutMilliseconds: UInt16
    public let isBackendHotswapPreferred: Bool
    public let pairingFileEditSuppressions: M10PairingFileEditSuppressions
    public let preferredPairingProtocol: M10PairingProtocolValue?
    public let acceptsIPv6ConnectionConfiguration: Bool
    public let prefersLocalVPNPath: Bool
    public let tunnelOverridePeerAddress: M10IPAddress?
    public let remoteServerAddress: M10IPAddress?
    public let wireGuardServerHost: M10IPAddress?
    public let wireGuardServerPort: UInt16?

    /// Source fallbacks remain computed values; they are not written into the saved snapshot.
    public var effectiveRemoteServerAddress: M10IPAddress {
        remoteServerAddress ?? (try! M10IPAddress("10.7.0.1"))
    }

    /// The byStore contract keeps EMProxy on loopback unless a separate qualified policy exists.
    public var effectiveWireGuardServerHost: M10IPAddress {
        wireGuardServerHost ?? (try! M10IPAddress("127.0.0.1"))
    }

    public var effectiveWireGuardServerPort: UInt16 {
        wireGuardServerPort ?? 51_820
    }

    public init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision? = nil
    ) throws {
        guard expectedScope.kind == .device else {
            throw M10SettingsContractFailure.invalid(expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M10Settings.configurationSchemaVersion,
              expectedRevision.map({ $0 == snapshot.revision }) ?? true else {
            throw M10SettingsContractFailure.stale(expectedScope)
        }

        let descriptors = try M10Settings.configurationDescriptors()
        let registry = try SettingDescriptorRegistry(descriptors: descriptors)

        func value(_ rawID: String) throws -> SettingValue? {
            let id = try SettingID(rawID)
            guard let descriptor = registry.descriptor(for: id) else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            guard let setting = snapshot.setting(id) else {
                if case .value(let defaultValue) = descriptor.effectiveDefault {
                    return defaultValue
                }
                return nil
            }
            guard setting.identity.scope == expectedScope,
                  setting.businessOwner == .deviceConnectivity,
                  setting.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues.map({ $0.contains(setting.value) }) ?? true,
                  (try? descriptor.normalizedValue(setting.value)) == setting.value else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            return setting.value
        }

        func boolean(_ rawID: String) throws -> Bool {
            guard let result = try value(rawID)?.booleanValue else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            return result
        }

        func optionalString(
            _ rawID: String,
            allowCIDR: Bool = false,
            emptyMeansAbsent: Bool = false
        ) throws -> M10IPAddress? {
            guard let settingValue = try value(rawID) else { return nil }
            guard let raw = settingValue.stringValue else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            if emptyMeansAbsent && raw.isEmpty { return nil }
            let address = try M10IPAddress(raw, allowCIDR: allowCIDR)
            guard address.value == raw else { throw M10SettingsContractFailure.invalid(expectedScope) }
            return address
        }

        guard let rawBackend = try value(M10Settings.gatewayBackendSettingID)?.stringValue,
              let backend = M10GatewayBackendPreference(rawValue: rawBackend) else {
            throw M10SettingsContractFailure.invalid(expectedScope)
        }
        let rawPairingProtocol = try value(M10Settings.preferredPairingProtocolSettingID)?.stringValue
        let pairingProtocol: M10PairingProtocolValue?
        if let rawPairingProtocol {
            guard let parsed = M10PairingProtocolValue(rawValue: rawPairingProtocol) else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            pairingProtocol = parsed
        } else {
            pairingProtocol = nil
        }

        guard let timeoutValue = try value(M10Settings.deviceProbeTimeoutSettingID),
              let timeout = timeoutValue.integerValue,
              (50...10_000).contains(timeout),
              let timeoutMilliseconds = UInt16(exactly: timeout) else {
            throw M10SettingsContractFailure.invalid(expectedScope)
        }

        let remotePortValue = try value(M10Settings.remotePairingPortOverrideSettingID)
        let remotePort: UInt16?
        if let remotePortValue {
            guard let integer = remotePortValue.integerValue,
                  (0...65_535).contains(integer) else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            remotePort = integer == 0 ? nil : UInt16(integer)
        } else {
            remotePort = nil
        }

        guard let suppressionsValue = try value(M10Settings.pairingFileSuppressionsSettingID)?.stringMapValue else {
            throw M10SettingsContractFailure.invalid(expectedScope)
        }
        let suppressions = M10PairingFileEditSuppressions(value: suppressionsValue)
        let acceptsIPv6 = try boolean(M10Settings.acceptIPv6ConnectionSettingID)
        let tunnelAddress = try optionalString(
            M10Settings.tunnelOverridePeerSettingID,
            allowCIDR: true,
            emptyMeansAbsent: true
        )
        let remoteAddress = try optionalString(M10Settings.remoteServerAddressSettingID)
        let bindHost = try optionalString(M10Settings.wireGuardServerHostSettingID)

        if !acceptsIPv6,
           [tunnelAddress, remoteAddress, bindHost].compactMap({ $0 }).contains(where: \.isIPv6) {
            throw M10SettingsContractFailure.invalid(expectedScope)
        }

        let wireGuardPortValue = try value(M10Settings.wireGuardServerPortSettingID)
        let wireGuardPort: UInt16?
        if let wireGuardPortValue {
            guard let integer = wireGuardPortValue.integerValue,
                  (1...65_535).contains(integer),
                  let port = UInt16(exactly: integer) else {
                throw M10SettingsContractFailure.invalid(expectedScope)
            }
            wireGuardPort = port
        } else {
            wireGuardPort = nil
        }

        scope = expectedScope
        revision = snapshot.revision
        isEMPForWireGuardEnabled = try boolean(M10Settings.empEnabledSettingID)
        gatewayBackendPreference = backend
        remotePairingPortOverride = remotePort
        isAutomaticRemotePairingRetryEnabled = try boolean(M10Settings.remotePairingRetryEnabledSettingID)
        deviceProbeTimeoutMilliseconds = timeoutMilliseconds
        isBackendHotswapPreferred = try boolean(M10Settings.backendHotswapSettingID)
        pairingFileEditSuppressions = suppressions
        preferredPairingProtocol = pairingProtocol
        acceptsIPv6ConnectionConfiguration = acceptsIPv6
        prefersLocalVPNPath = try boolean(M10Settings.useLocalVPNSettingID)
        tunnelOverridePeerAddress = tunnelAddress
        remoteServerAddress = remoteAddress
        wireGuardServerHost = bindHost
        wireGuardServerPort = wireGuardPort
    }

    public var description: String { "M10DeviceConnectivityConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Internal M10 state reconstructed by its owner, never a durable M02 preference. Pairing protocol
/// observations and the reset-flow bit do not establish trust, pairing, or current device readiness.
public struct M10DeviceConnectivityOwnerState: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let lastDiscoveredRemotePairingPort: UInt16?
    public let activePairingProtocol: M10PairingProtocolValue?
    public let isPairingReset: Bool

    fileprivate init(
        lastDiscoveredRemotePairingPort: UInt16?,
        activePairingProtocol: M10PairingProtocolValue?,
        isPairingReset: Bool
    ) {
        self.lastDiscoveredRemotePairingPort = lastDiscoveredRemotePairingPort
        self.activePairingProtocol = activePairingProtocol
        self.isPairingReset = isPairingReset
    }

    public var description: String { "M10DeviceConnectivityOwnerState(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M10LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue

    public init(key: String, value: SettingValue) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M10SettingsContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "M10LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M10OwnerStateSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

public struct M10OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion: UInt32 = 1
    public let schemaVersion: UInt32
    public let state: M10DeviceConnectivityOwnerState
    public let unconsumedLegacyKeys: [String]

    fileprivate init(state: M10DeviceConnectivityOwnerState, unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.state = state
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "M10OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Session-only wireless pairing presentation choices. They are deliberately not represented as
/// SettingDescriptors or ConfigSnapshot rows. Selecting a discovered endpoint or interface is not
/// evidence that it remains available; M10 must bind/recheck it against the live session before use.
public enum M10WirelessPairingMode: String, CaseIterable, Hashable, Sendable {
    case server
    case client
}

public enum M10WirelessEndpointOption: String, CaseIterable, Hashable, Sendable {
    case discovered
    case configuredFallback
}

public struct M10ServerInterfaceID: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumUTF8Bytes = 128
    public let value: String

    public init(_ value: String) throws {
        guard !value.isEmpty,
              value.utf8.count <= Self.maximumUTF8Bytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M10SettingsContractFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "M10ServerInterfaceID(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M10WirelessPairingSessionOptions: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let maximumActiveInterfaces = 128
    public let dialogMode: M10WirelessPairingMode
    public let selectedServerInterfaceID: M10ServerInterfaceID?
    public let selectedEndpointOption: M10WirelessEndpointOption

    public init(
        dialogMode: M10WirelessPairingMode = .server,
        selectedServerInterfaceID: M10ServerInterfaceID? = nil,
        selectedEndpointOption: M10WirelessEndpointOption = .configuredFallback,
        activeServerInterfaceIDs: Set<M10ServerInterfaceID> = []
    ) throws {
        guard activeServerInterfaceIDs.count <= Self.maximumActiveInterfaces,
              selectedServerInterfaceID.map(activeServerInterfaceIDs.contains) ?? true else {
            throw M10SettingsContractFailure.invalid()
        }
        self.dialogMode = dialogMode
        self.selectedServerInterfaceID = selectedServerInterfaceID
        self.selectedEndpointOption = selectedEndpointOption
    }

    public var description: String { "M10WirelessPairingSessionOptions(<redacted>)" }
    public var debugDescription: String { description }
}

/// Source versions accepted by the pure M10 defaults migration. The pinned UserDefaults store had
/// no schema marker; byStore CFG-v1 values are revalidated rather than coerced.
public enum M10ConfigurationSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

/// Fully validated M02-owned M10 rows ready to become a candidate in the exact device scope.
/// This value is not a commit and does not bypass M02's current revision/generation checks.
public struct M10ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion = SettingSchema.v1Version

    public let schemaVersion: UInt32
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyKeys: [String]

    fileprivate init(settings: [ConfigurationSetting], unconsumedLegacyKeys: [String]) {
        schemaVersion = Self.currentSchemaVersion
        self.settings = settings
        self.unconsumedLegacyKeys = unconsumedLegacyKeys
    }

    public var description: String { "M10ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// M10's exact SET contribution to M02's sole-writer CFG-v1 registry plus private and transient
/// owner state. Only the 14 device-scoped preference rows below are writable by M02.
public enum M10Settings {
    public static let configurationSchemaVersion: UInt32 = SettingSchema.v1Version
    public static let ownerStateSchemaVersion: UInt32 = M10OwnerStateMigration.currentSchemaVersion
    public static let minimumProbeTimeoutMilliseconds: Int64 = 50
    public static let maximumProbeTimeoutMilliseconds: Int64 = 10_000
    public static let defaultProbeTimeoutMilliseconds: Int64 = 250
    public static let maximumPairingFileSuppressionEntries = 4_096
    public static let sha256HexadecimalByteCount = 64

    public static let empEnabledSettingID = "SET-024"
    public static let gatewayBackendSettingID = "SET-025"
    public static let remotePairingPortOverrideSettingID = "SET-026"
    public static let lastDiscoveredRemotePairingPortSettingID = "SET-027"
    public static let remotePairingRetryEnabledSettingID = "SET-028"
    public static let deviceProbeTimeoutSettingID = "SET-032"
    public static let backendHotswapSettingID = "SET-057"
    public static let pairingFileSuppressionsSettingID = "SET-058"
    public static let activePairingProtocolSettingID = "SET-059"
    public static let preferredPairingProtocolSettingID = "SET-060"
    public static let pairingResetSettingID = "SET-070"
    public static let acceptIPv6ConnectionSettingID = "SET-090"
    public static let useLocalVPNSettingID = "SET-094"
    public static let tunnelOverridePeerSettingID = "SET-095"
    public static let remoteServerAddressSettingID = "SET-096"
    public static let wireGuardServerHostSettingID = "SET-097"
    public static let wireGuardServerPortSettingID = "SET-098"
    public static let wirelessPairingModeSettingID = "SET-135"
    public static let wirelessServerInterfaceSettingID = "SET-136"
    public static let wirelessEndpointOptionSettingID = "SET-137"

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let emptySuppressions = SettingValue(stringMap: try SettingStringMap(entries: []))
        let backendValues = try M10GatewayBackendPreference.allCases.map { try SettingValue(string: $0.rawValue) }
        let protocolValues = try M10PairingProtocolValue.allCases.map { try SettingValue(string: $0.rawValue) }

        return [
            try descriptor(empEnabledSettingID, alias: "enableEMPforWireguard", kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)), allowedValues: booleans),
            try descriptor(gatewayBackendSettingID, alias: "minimuxerGatewayBackend", kind: .string,
                upstreamDefault: .value(SettingValue(string: M10GatewayBackendPreference.idevice.rawValue)),
                allowedValues: backendValues),
            try descriptor(remotePairingPortOverrideSettingID, alias: "remotePairingPortOverride", kind: .integer,
                valueConstraint: .m10RemotePairingPort),
            try descriptor(remotePairingRetryEnabledSettingID, alias: "isAutoRetryRemotePairingPortEnabled", kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)), allowedValues: booleans),
            try descriptor(deviceProbeTimeoutSettingID, alias: "deviceProbeTimeoutOverride", kind: .integer,
                upstreamDefault: .absent,
                acceptedOverride: .value(SettingValue(integer: defaultProbeTimeoutMilliseconds)),
                valueConstraint: .m10DeviceProbeTimeoutMilliseconds),
            try descriptor(backendHotswapSettingID, alias: "isMinimuxerBackendHotswapEnabled", kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)), allowedValues: booleans),
            try descriptor(pairingFileSuppressionsSettingID, alias: "pairingFileEditSuppressedSHAs", kind: .stringMap,
                upstreamDefault: .value(emptySuppressions), isSensitive: true,
                valueConstraint: .m10PairingFileSuppressionMap),
            try descriptor(preferredPairingProtocolSettingID, alias: "preferredPairingProtocol", kind: .string,
                allowedValues: protocolValues),
            try descriptor(acceptIPv6ConnectionSettingID, alias: "acceptIPv6ConnectionConfig", kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: false)), allowedValues: booleans),
            try descriptor(useLocalVPNSettingID, alias: "useLocalVPN", kind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)), allowedValues: booleans),
            try descriptor(tunnelOverridePeerSettingID, alias: "TunnelOverridePeerIp", kind: .string,
                isSensitive: true, valueConstraint: .m10RouteAddress,
                crossFieldConstraints: [.ipv6AddressRequiresEnabledSetting(try SettingID(acceptIPv6ConnectionSettingID))]),
            try descriptor(remoteServerAddressSettingID, alias: "RemoteServerIp", kind: .string,
                isSensitive: true, valueConstraint: .m10IPAddress,
                crossFieldConstraints: [.ipv6AddressRequiresEnabledSetting(try SettingID(acceptIPv6ConnectionSettingID))]),
            try descriptor(wireGuardServerHostSettingID, alias: "WireGuardServerHost", kind: .string,
                isSensitive: true, valueConstraint: .m10LoopbackBindAddress,
                crossFieldConstraints: [.ipv6AddressRequiresEnabledSetting(try SettingID(acceptIPv6ConnectionSettingID))]),
            try descriptor(wireGuardServerPortSettingID, alias: "WireGuardServerPort", kind: .integer,
                valueConstraint: .m10WireGuardPort)
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    /// Maps only exact source aliases to CFG-v1 rows. Unknown keys are returned by name only; their
    /// values stay with the caller. The output remains a candidate for M02 to validate and commit.
    public static func migrateConfiguration(
        _ entries: [M10LegacySettingEntry],
        sourceSchema: M10ConfigurationSourceSchema,
        deviceScope: SettingScope
    ) throws -> M10ConfigurationMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries,
              deviceScope.kind == .device else {
            throw M10SettingsContractFailure.invalid(deviceScope)
        }
        if case .version(let version) = sourceSchema, version != configurationSchemaVersion {
            throw M10SettingsContractFailure.invalid(deviceScope)
        }

        let descriptors = try configurationDescriptors()
        let descriptorsByExactAlias = Dictionary(uniqueKeysWithValues: descriptors.flatMap { descriptor in
            descriptor.aliases.map { ($0, descriptor) }
        })
        var seenKeys = Set<Data>()
        var seenIDs = Set<SettingID>()
        var migrated: [ConfigurationSetting] = []
        var unconsumed: [String] = []

        for entry in entries {
            guard seenKeys.insert(Data(entry.key.utf8)).inserted else {
                throw M10SettingsContractFailure.invalid(deviceScope)
            }
            guard let descriptor = descriptorsByExactAlias[entry.key] else {
                unconsumed.append(entry.key)
                continue
            }
            guard seenIDs.insert(descriptor.id).inserted,
                  descriptor.businessOwner == .deviceConnectivity,
                  descriptor.writer == .configuration,
                  descriptor.definition.migration == .explicitAliasMapping else {
                throw M10SettingsContractFailure.invalid(deviceScope)
            }

            let sourceValue = try legacyConfigurationValue(entry.value, for: descriptor.id)
            guard sourceValue.kind == descriptor.valueKind else {
                throw M10SettingsContractFailure.invalid(deviceScope)
            }
            let normalized = try descriptor.normalizedValue(sourceValue)
            if let allowed = descriptor.definition.allowedValues, !allowed.contains(normalized) {
                throw M10SettingsContractFailure.invalid(deviceScope)
            }
            migrated.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: deviceScope),
                value: normalized,
                businessOwner: .deviceConnectivity
            ))
        }

        let stableSettings = migrated.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        let stableUnknownKeys = unconsumed.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return M10ConfigurationMigration(
            settings: stableSettings,
            unconsumedLegacyKeys: stableUnknownKeys
        )
    }

    /// These descriptors describe the M10-owned private DB boundary only. They must not be merged
    /// into the M02 configuration registry or written through ConfigurationPort.
    public static func ownerStateDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let protocolValues = try M10PairingProtocolValue.allCases.map { try SettingValue(string: $0.rawValue) }
        return [
            try SettingDescriptor(
                id: SettingID(lastDiscoveredRemotePairingPortSettingID),
                valueKind: .integer,
                upstreamDefault: .absent,
                aliases: ["lastDiscoveredRemotePairingPort"],
                businessOwner: .deviceConnectivity,
                writer: .deviceConnectivity,
                scopes: [.device],
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                requiresExplicitAuthorization: false,
                valueConstraint: .m10RemotePairingPort
            ),
            try SettingDescriptor(
                id: SettingID(activePairingProtocolSettingID),
                valueKind: .string,
                upstreamDefault: .absent,
                allowedValues: protocolValues,
                aliases: ["activePairingProtocol"],
                businessOwner: .deviceConnectivity,
                writer: .deviceConnectivity,
                scopes: [.device],
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                requiresExplicitAuthorization: false
            ),
            try SettingDescriptor(
                id: SettingID(pairingResetSettingID),
                valueKind: .boolean,
                upstreamDefault: .value(SettingValue(boolean: true)),
                allowedValues: booleans,
                aliases: ["isPairingReset"],
                businessOwner: .deviceConnectivity,
                writer: .deviceConnectivity,
                scopes: [.device],
                migration: .ownerReconstruction,
                effect: .none,
                transition: .none,
                requiresExplicitAuthorization: false
            )
        ]
    }

    public static func migrateOwnerState(
        _ entries: [M10LegacySettingEntry],
        sourceSchema: M10OwnerStateSourceSchema
    ) throws -> M10OwnerStateMigration {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M10SettingsContractFailure.invalid()
        }
        if case .version(let version) = sourceSchema, version != ownerStateSchemaVersion {
            throw M10SettingsContractFailure.invalid()
        }

        var seen = Set<Data>()
        var lastDiscoveredPort: UInt16?
        var activeProtocol: M10PairingProtocolValue?
        var pairingReset = true
        var unconsumed: [String] = []

        for entry in entries {
            guard seen.insert(Data(entry.key.utf8)).inserted else {
                throw M10SettingsContractFailure.invalid()
            }
            switch entry.key {
            case "lastDiscoveredRemotePairingPort":
                guard let integer = entry.value.integerValue, (0...65_535).contains(integer) else {
                    throw M10SettingsContractFailure.invalid()
                }
                lastDiscoveredPort = integer == 0 ? nil : UInt16(integer)
            case "activePairingProtocol":
                guard let raw = entry.value.stringValue else { throw M10SettingsContractFailure.invalid() }
                // The pinned getter treats unknown strings as nil. Keep that conservative fallback;
                // `.unknown` itself remains representable but never maps to a device protocol.
                activeProtocol = M10PairingProtocolValue(rawValue: raw)
            case "isPairingReset":
                guard let value = entry.value.booleanValue else { throw M10SettingsContractFailure.invalid() }
                pairingReset = value
            default:
                unconsumed.append(entry.key)
            }
        }

        return M10OwnerStateMigration(
            state: M10DeviceConnectivityOwnerState(
                lastDiscoveredRemotePairingPort: lastDiscoveredPort,
                activePairingProtocol: activeProtocol,
                isPairingReset: pairingReset
            ),
            unconsumedLegacyKeys: unconsumed.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        )
    }

    public static func isSHA256(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return bytes.count == sha256HexadecimalByteCount && bytes.allSatisfy(isASCIIHexDigit)
    }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    private static func descriptor(
        _ rawID: String,
        alias: String,
        kind: SettingValueKind,
        upstreamDefault: ConfigurationDefault = .absent,
        acceptedOverride: ConfigurationDefault = .absent,
        allowedValues: [SettingValue]? = nil,
        isSensitive: Bool = false,
        valueConstraint: SettingValueConstraint = .none,
        crossFieldConstraints: [SettingCrossFieldConstraint] = []
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: kind,
            upstreamDefault: upstreamDefault,
            acceptedOverride: acceptedOverride,
            allowedValues: allowedValues,
            aliases: [alias],
            businessOwner: .deviceConnectivity,
            writer: .configuration,
            scopes: [.device],
            migration: .explicitAliasMapping,
            effect: .ownerManaged,
            transition: .drain,
            requiresExplicitAuthorization: true,
            isSensitive: isSensitive,
            valueConstraint: valueConstraint,
            crossFieldConstraints: crossFieldConstraints
        )
    }

    private static func legacyConfigurationValue(
        _ value: SettingValue,
        for id: SettingID
    ) throws -> SettingValue {
        guard id.rawValue == remotePairingPortOverrideSettingID,
              let legacyString = value.stringValue else {
            return value
        }
        if legacyString.isEmpty { return SettingValue(integer: 0) }
        let bytes = Array(legacyString.utf8)
        guard !bytes.isEmpty,
              bytes.allSatisfy({ (48...57).contains($0) }),
              let port = Int64(legacyString) else {
            throw M10SettingsContractFailure.invalid()
        }
        return SettingValue(integer: port)
    }
}
