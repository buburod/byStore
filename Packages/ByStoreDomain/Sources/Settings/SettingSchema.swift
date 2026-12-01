import Foundation

private enum SettingSchemaContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .configuration,
        phase: FailurePhase = .validating,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        context: FrozenContext? = nil,
        scope: SettingScope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: recovery
            ),
            operationID: context?.operationID,
            scope: scope?.identity ?? context?.scope
        )
    }

    static func invalid(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, context: context, scope: scope)
    }

    static func stale(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .staleGeneration,
            retry: .newAttempt,
            recovery: .repairConfiguration,
            context: context,
            scope: scope
        )
    }

    static func expired(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context,
            scope: scope
        )
    }

    static func cancelled(context: FrozenContext? = nil, scope: SettingScope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            context: context,
            scope: scope
        )
    }
}

/// Identifies which default a descriptor resolves when a candidate omits a value.
public enum SettingDefaultOrigin: String, CaseIterable, Codable, Hashable, Sendable {
    case upstream
    case acceptedByStoreOverride
}

/// The source of a value in a normalized candidate. Values themselves are deliberately absent
/// from this metadata so that diffs can be safely logged or shown in diagnostics.
public enum SettingValueOrigin: String, CaseIterable, Codable, Hashable, Sendable {
    case existingSnapshot
    case upstreamDefault
    case acceptedByStoreOverride
    case explicitCandidate
}

/// Optional canonicalization/validation performed by the schema before a value is persisted.
/// Rules are value semantics rather than closures so descriptor registries remain immutable,
/// deterministic and `Sendable`.
public enum SettingValueConstraint: String, CaseIterable, Codable, Hashable, Sendable {
    case none
    /// Trim surrounding whitespace, accept an optional `#`, and store uppercase RGB/RGBA hex
    /// without the prefix. The input must contain exactly six or eight ASCII hex digits.
    case rgbOrRgbaHex
    /// Require an accepted M04 HTTPS/WSS endpoint and store its Foundation-normalized URL form.
    case anisetteEndpoint
    /// Validate one of the nine M04 typed override values using its owning contract.
    case anisetteClientInfo
    case anisetteUserAgent
    case anisetteDeviceID
    case anisetteLocalUserID
    case anisetteLocale
    case anisetteTimeZone
    case anisetteXcodeVersion
    case anisetteSerialNumber
    case anisetteRoutingInfo
    /// Validate provider-returned metadata against the source-derived, non-credential field allowlist.
    case anisetteServerHeaderMetadata
    /// Trim an M13 server-address preference and reject an empty value. This does not add a URL
    /// scheme, choose a server, imply consent, or validate/execute a JIT request.
    case developerToolsServerAddress
    /// Match M14's pinned shortcut-name behavior: remove URL path separators, trim whitespace,
    /// cap to 100 extended grapheme clusters, and let the descriptor resolve an empty result to
    /// its declared default. This is a preference normalization only; it never launches a shortcut.
    case backgroundShortcutName
    /// M14's optional cellular shortcut delay. Negative values follow the source setter's
    /// max(0, value) normalization; the upper bound keeps conversion to nanoseconds in UInt64
    /// range for the pinned source's sleep implementation.
    case cellularShortcutDelaySeconds
    /// M10's legacy remote-pairing port: zero means automatic; other values are valid ports.
    case m10RemotePairingPort
    /// Optional EMProxy UDP port. Unlike the remote-pairing legacy sentinel, zero is invalid.
    case m10WireGuardPort
    /// M10's bounded TCP probe timeout in milliseconds.
    case m10DeviceProbeTimeoutMilliseconds
    /// A canonical IPv4 or IPv6 literal; hostnames, zones and CIDR suffixes are not accepted.
    case m10IPAddress
    /// A canonical IPv4/IPv6 route literal with an optional, family-bounded CIDR prefix.
    case m10RouteAddress
    /// A loopback-only IPv4/IPv6 bind address. Broader binds need separately qualified policy.
    case m10LoopbackBindAddress
    /// A bounded map from SHA-256 content digests to exact lowercase boolean strings.
    case m10PairingFileSuppressionMap
    /// A non-empty, bounded Apple client metadata value. Field names are fixed by the
    /// descriptor registry; this validates only the value and never constructs a request.
    case appleClientHeaderValue
    /// A 64-character ASCII hexadecimal Apple App ID key. It is metadata, not a credential.
    case appleAppIDKey

    public func normalize(_ value: SettingValue) throws -> SettingValue {
        switch self {
        case .none:
            return value
        case .rgbOrRgbaHex:
            guard let raw = value.stringValue else { throw SettingSchemaContractFailure.invalid() }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            let bytes = Array(digits.utf8)
            guard bytes.count == 6 || bytes.count == 8,
                  bytes.allSatisfy(Self.isASCIIHexDigit) else {
                throw SettingSchemaContractFailure.invalid()
            }
            return try SettingValue(string: digits.uppercased())
        case .anisetteEndpoint:
            guard let raw = value.stringValue,
                  let url = URL(string: raw),
                  let endpoint = try? ProviderEndpoint(url: url) else {
                throw SettingSchemaContractFailure.invalid()
            }
            return try SettingValue(string: endpoint.url.absoluteString)
        case .anisetteClientInfo:
            return try Self.validatedAnisetteOverride(value, field: .clientInfo)
        case .anisetteUserAgent:
            return try Self.validatedAnisetteOverride(value, field: .userAgent)
        case .anisetteDeviceID:
            return try Self.validatedAnisetteOverride(value, field: .customDeviceID)
        case .anisetteLocalUserID:
            return try Self.validatedAnisetteOverride(value, field: .customLocalUserID)
        case .anisetteLocale:
            return try Self.validatedAnisetteOverride(value, field: .customLocale)
        case .anisetteTimeZone:
            return try Self.validatedAnisetteOverride(value, field: .customTimeZone)
        case .anisetteXcodeVersion:
            return try Self.validatedAnisetteOverride(value, field: .customXcodeVersion)
        case .anisetteSerialNumber:
            return try Self.validatedAnisetteOverride(value, field: .customSerialNumber)
        case .anisetteRoutingInfo:
            return try Self.validatedAnisetteOverride(value, field: .customRoutingInfo)
        case .anisetteServerHeaderMetadata:
            return try ProviderSettings.validatedServerHeaderMetadata(value)
        case .developerToolsServerAddress:
            guard let raw = value.stringValue else { throw SettingSchemaContractFailure.invalid() }
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { throw SettingSchemaContractFailure.invalid() }
            return try SettingValue(string: normalized)
        case .backgroundShortcutName:
            guard let raw = value.stringValue else { throw SettingSchemaContractFailure.invalid() }
            var normalized = raw
                .components(separatedBy: CharacterSet.controlCharacters)
                .joined()
                .replacingOccurrences(of: "/", with: "")
                .replacingOccurrences(of: ":", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if normalized.count > 100 {
                normalized = String(normalized.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return try SettingValue(string: normalized)
        case .cellularShortcutDelaySeconds:
            guard let raw = value.decimalValue,
                  raw <= Self.maximumCellularShortcutDelaySeconds else {
                throw SettingSchemaContractFailure.invalid()
            }
            return try SettingValue(decimal: max(0, raw))
        case .m10RemotePairingPort:
            guard let port = value.integerValue, (0...65_535).contains(port) else {
                throw SettingSchemaContractFailure.invalid()
            }
            return value
        case .m10WireGuardPort:
            guard let port = value.integerValue, (1...65_535).contains(port) else {
                throw SettingSchemaContractFailure.invalid()
            }
            return value
        case .m10DeviceProbeTimeoutMilliseconds:
            guard let timeout = value.integerValue, (50...10_000).contains(timeout) else {
                throw SettingSchemaContractFailure.invalid()
            }
            return value
        case .m10IPAddress, .m10RouteAddress, .m10LoopbackBindAddress:
            guard let raw = value.stringValue else { throw SettingSchemaContractFailure.invalid() }
            if self == .m10RouteAddress, raw.isEmpty {
                // The source contract explicitly uses an empty route override as automatic.
                return value
            }
            let normalized: String?
            switch self {
            case .m10IPAddress:
                normalized = M10AddressLiteral.normalized(raw, allowCIDR: false, loopbackOnly: false)
            case .m10RouteAddress:
                normalized = M10AddressLiteral.normalized(raw, allowCIDR: true, loopbackOnly: false)
            case .m10LoopbackBindAddress:
                normalized = M10AddressLiteral.normalized(raw, allowCIDR: false, loopbackOnly: true)
            default:
                normalized = nil
            }
            guard let normalized else { throw SettingSchemaContractFailure.invalid() }
            return try SettingValue(string: normalized)
        case .m10PairingFileSuppressionMap:
            guard let map = value.stringMapValue,
                  map.entries.count <= M10Settings.maximumPairingFileSuppressionEntries else {
                throw SettingSchemaContractFailure.invalid()
            }
            var normalizedEntries: [SettingMapEntry] = []
            normalizedEntries.reserveCapacity(map.entries.count)
            for entry in map.entries {
                let bytes = Array(entry.key.utf8)
                guard bytes.count == M10Settings.sha256HexadecimalByteCount,
                      bytes.allSatisfy(Self.isASCIIHexDigit),
                      entry.value == "true" || entry.value == "false" else {
                    throw SettingSchemaContractFailure.invalid()
                }
                normalizedEntries.append(try SettingMapEntry(
                    key: entry.key.lowercased(),
                    value: entry.value
                ))
            }
            do {
                return SettingValue(stringMap: try SettingStringMap(entries: normalizedEntries))
            } catch {
                throw SettingSchemaContractFailure.invalid()
            }
        case .appleClientHeaderValue:
            guard let raw = value.stringValue,
                  !raw.isEmpty,
                  !raw.contains("\r"),
                  !raw.contains("\n") else {
                throw SettingSchemaContractFailure.invalid()
            }
            // SettingValue already enforces the shared UTF-8 size and control-character
            // bounds. Preserve whitespace and all other accepted bytes without normalization.
            return value
        case .appleAppIDKey:
            guard let raw = value.stringValue else {
                throw SettingSchemaContractFailure.invalid()
            }
            let bytes = Array(raw.utf8)
            guard bytes.count == 64, bytes.allSatisfy(Self.isASCIIHexDigit) else {
                throw SettingSchemaContractFailure.invalid()
            }
            // Hexadecimal casing is accepted and preserved exactly as entered.
            return value
        }
    }

    /// The upstream implementation converts seconds to UInt64 nanoseconds before sleeping.
    /// Keep the accepted input below that exact representational limit, with integer division
    /// leaving room for Double rounding at the conversion boundary.
    static let maximumCellularShortcutDelaySeconds = Double(UInt64.max / 1_000_000_000)

    private static func validatedAnisetteOverride(
        _ value: SettingValue,
        field: ProviderOverrideField
    ) throws -> SettingValue {
        guard let raw = value.stringValue,
              let headerValue = try? ProviderHeaderValue(rawValue: raw),
              (try? ProviderHeaderOverrides(entries: [
                  ProviderHeaderOverrides.Entry(field: field, value: headerValue)
              ])) != nil else {
            throw SettingSchemaContractFailure.invalid()
        }
        return value
    }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    fileprivate var supportsIPv6AddressValues: Bool {
        switch self {
        case .m10IPAddress, .m10RouteAddress, .m10LoopbackBindAddress:
            true
        default:
            false
        }
    }

    fileprivate func containsIPv6Address(_ value: SettingValue) -> Bool {
        guard supportsIPv6AddressValues,
              let raw = value.stringValue,
              !(self == .m10RouteAddress && raw.isEmpty),
              let parsed = M10AddressLiteral.parse(
                  raw,
                  allowCIDR: self == .m10RouteAddress,
                  loopbackOnly: self == .m10LoopbackBindAddress
              ) else {
            return false
        }
        return parsed.family == .ipv6
    }
}

/// A relationship between settings that must hold for the complete normalized candidate.
/// Descriptor-level rules travel with their owner settings when M02 assembles the combined schema.
public enum SettingCrossFieldConstraint: Hashable, Sendable {
    /// An IPv6 address value is accepted only while the referenced Boolean setting is true.
    case ipv6AddressRequiresEnabledSetting(SettingID)
}

/// A descriptor is the M02-owned schema wrapper around the existing SettingDefinition contract.
/// Owner tasks supply concrete definitions, legacy aliases and any explicitly accepted byStore
/// default override; this task does not register owner-family settings itself.
public struct SettingDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumAliases = 32
    public static let maximumAliasBytes = 256

    public let definition: SettingDefinition
    public let aliases: [String]
    public let upstreamDefault: ConfigurationDefault
    public let acceptedOverride: ConfigurationDefault
    /// Whether M02 stores the effective default as a row when an explicit value is absent.
    /// Most settings retain the established materialized-default behavior. A setting whose
    /// consumer distinguishes absence from an explicit value may keep upstream-default
    /// resolution virtual while preserving an explicitly saved value.
    public let materializeDefaultInSnapshot: Bool
    /// Scopes which retain absence for inheritance while materializing defaults in other scopes.
    public let nonMaterializedDefaultScopes: Set<SettingScopeKind>
    public let isSensitive: Bool
    public let valueConstraint: SettingValueConstraint
    public let crossFieldConstraints: [SettingCrossFieldConstraint]

    public var id: SettingID { definition.id }
    public var valueKind: SettingValueKind { definition.valueKind }
    public var businessOwner: ConfigurationModule { definition.businessOwner }
    public var writer: ConfigurationModule { definition.writer }
    public var scopes: Set<SettingScopeKind> { definition.scopes }

    public func materializesDefault(in scope: SettingScopeKind) -> Bool {
        materializeDefaultInSnapshot
            && scopes.contains(scope)
            && !nonMaterializedDefaultScopes.contains(scope)
    }

    /// The effective default is the only default a reset or absent candidate may apply.
    public var effectiveDefault: ConfigurationDefault {
        switch acceptedOverride {
        case .absent:
            return upstreamDefault
        case .value:
            return acceptedOverride
        }
    }

    public var defaultOrigin: SettingDefaultOrigin? {
        switch effectiveDefault {
        case .absent:
            return nil
        case .value:
            switch acceptedOverride {
            case .absent:
                return .upstream
            case .value:
                return .acceptedByStoreOverride
            }
        }
    }

    public init(
        definition: SettingDefinition,
        aliases: [String] = [],
        upstreamDefault: ConfigurationDefault? = nil,
        acceptedOverride: ConfigurationDefault = .absent,
        materializeDefaultInSnapshot: Bool = true,
        nonMaterializedDefaultScopes: Set<SettingScopeKind> = [],
        isSensitive: Bool = false,
        valueConstraint: SettingValueConstraint = .none,
        crossFieldConstraints: [SettingCrossFieldConstraint] = []
    ) throws {
        let sourceDefault = upstreamDefault ?? definition.defaultValue
        try Self.validateDefault(sourceDefault, for: definition, constraint: valueConstraint)
        try Self.validateDefault(acceptedOverride, for: definition, constraint: valueConstraint)
        try Self.validateAliases(aliases, canonicalID: definition.id)
        let virtualScopes = materializeDefaultInSnapshot ? nonMaterializedDefaultScopes : definition.scopes
        guard virtualScopes.isSubset(of: definition.scopes),
              definition.presenceSensitiveScopes.isSubset(of: virtualScopes) else {
            throw SettingSchemaContractFailure.invalid()
        }
        try Self.validateCrossFieldConstraints(
            crossFieldConstraints,
            settingID: definition.id,
            valueKind: definition.valueKind,
            valueConstraint: valueConstraint
        )

        self.definition = definition
        self.aliases = Array(Set(aliases)).sorted()
        self.upstreamDefault = sourceDefault
        self.acceptedOverride = acceptedOverride
        self.materializeDefaultInSnapshot = materializeDefaultInSnapshot
        self.nonMaterializedDefaultScopes = nonMaterializedDefaultScopes
        self.isSensitive = isSensitive
        self.valueConstraint = valueConstraint
        self.crossFieldConstraints = crossFieldConstraints
    }

    public init(
        id: SettingID,
        valueKind: SettingValueKind,
        upstreamDefault: ConfigurationDefault = .absent,
        acceptedOverride: ConfigurationDefault = .absent,
        materializeDefaultInSnapshot: Bool = true,
        nonMaterializedDefaultScopes: Set<SettingScopeKind> = [],
        allowedValues: [SettingValue]? = nil,
        aliases: [String] = [],
        businessOwner: ConfigurationModule,
        writer: ConfigurationModule = .configuration,
        scopes: Set<SettingScopeKind>,
        migration: ConfigurationMigrationPolicy,
        effect: ConfigurationEffect,
        transition: ConfigurationTransitionRequirement,
        requiresExplicitAuthorization: Bool = true,
        presenceSensitiveScopes: Set<SettingScopeKind> = [],
        isSensitive: Bool = false,
        valueConstraint: SettingValueConstraint = .none,
        crossFieldConstraints: [SettingCrossFieldConstraint] = []
    ) throws {
        let effectiveDefault: ConfigurationDefault
        switch acceptedOverride {
        case .absent:
            effectiveDefault = upstreamDefault
        case .value:
            effectiveDefault = acceptedOverride
        }
        let definition = try SettingDefinition(
            id: id,
            valueKind: valueKind,
            defaultValue: effectiveDefault,
            allowedValues: allowedValues,
            businessOwner: businessOwner,
            writer: writer,
            scopes: scopes,
            migration: migration,
            effect: effect,
            transition: transition,
            requiresExplicitAuthorization: requiresExplicitAuthorization,
            presenceSensitiveScopes: presenceSensitiveScopes
        )
        try self.init(
            definition: definition,
            aliases: aliases,
            upstreamDefault: upstreamDefault,
            acceptedOverride: acceptedOverride,
            materializeDefaultInSnapshot: materializeDefaultInSnapshot,
            nonMaterializedDefaultScopes: nonMaterializedDefaultScopes,
            isSensitive: isSensitive,
            valueConstraint: valueConstraint,
            crossFieldConstraints: crossFieldConstraints
        )
    }

    public func accepts(_ identity: SettingIdentity, action: SettingChangeAction) -> ConfigurationValidationIssueCode? {
        if let issue = definition.accepts(SettingChange(identity: identity, action: action)) {
            return issue
        }
        guard case .set(let value) = action else { return nil }
        guard let normalized = try? valueConstraint.normalize(value), normalized == value else {
            return .valueNotAllowed
        }
        if let allowedValues = definition.allowedValues, !allowedValues.contains(normalized) {
            return .valueNotAllowed
        }
        return nil
    }

    public func normalizedValue(_ value: SettingValue) throws -> SettingValue {
        guard value.kind == valueKind else { throw SettingSchemaContractFailure.invalid() }
        let normalized = try valueConstraint.normalize(value)
        if valueConstraint == .backgroundShortcutName,
           normalized.stringValue?.isEmpty == true {
            guard case .value(let defaultValue) = effectiveDefault,
                  defaultValue.kind == .string,
                  let fallback = defaultValue.stringValue,
                  !fallback.isEmpty else {
                throw SettingSchemaContractFailure.invalid()
            }
            return defaultValue
        }
        return normalized
    }

    private static func validateDefault(
        _ value: ConfigurationDefault,
        for definition: SettingDefinition,
        constraint: SettingValueConstraint
    ) throws {
        guard case .value(let settingValue) = value else { return }
        guard settingValue.kind == definition.valueKind,
              (try? constraint.normalize(settingValue)) == settingValue,
              definition.allowedValues.map({ $0.contains(settingValue) }) ?? true else {
            throw SettingSchemaContractFailure.invalid()
        }
    }

    private static func validateAliases(_ aliases: [String], canonicalID: SettingID) throws {
        let canonical = canonicalID.rawValue.lowercased()
        let normalized = aliases.map { $0.lowercased() }
        guard aliases.count <= Self.maximumAliases,
              Set(normalized).count == aliases.count,
              aliases.allSatisfy({ alias in
                  !alias.isEmpty
                      && alias.utf8.count <= Self.maximumAliasBytes
                      && !alias.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                      && !alias.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains)
                      && alias.lowercased() != canonical
              }) else {
            throw SettingSchemaContractFailure.invalid()
        }
    }

    private static func validateCrossFieldConstraints(
        _ constraints: [SettingCrossFieldConstraint],
        settingID: SettingID,
        valueKind: SettingValueKind,
        valueConstraint: SettingValueConstraint
    ) throws {
        guard constraints.count <= 8, Set(constraints).count == constraints.count else {
            throw SettingSchemaContractFailure.invalid()
        }
        for constraint in constraints {
            switch constraint {
            case .ipv6AddressRequiresEnabledSetting(let enabledSettingID):
                guard enabledSettingID != settingID,
                      valueKind == .string,
                      valueConstraint.supportsIPv6AddressValues else {
                    throw SettingSchemaContractFailure.invalid()
                }
            }
        }
    }

    public var description: String { "SettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SettingIdentifierResolution: Hashable, Sendable {
    public let id: SettingID
    public let usedAlias: Bool

    public init(id: SettingID, usedAlias: Bool) {
        self.id = id
        self.usedAlias = usedAlias
    }
}

/// An immutable registry. Registration is copy-on-write through `adding`, which keeps owner
/// family registration deterministic and prevents a shared mutable global schema.
public struct SettingDescriptorRegistry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumDescriptors = ConfigSnapshot.maximumSettings

    public let descriptors: [SettingDescriptor]

    public init(descriptors: [SettingDescriptor] = []) throws {
        guard descriptors.count <= Self.maximumDescriptors else {
            throw SettingSchemaContractFailure.invalid()
        }
        var identifiers = Set<SettingID>()
        var aliases = Set<String>()
        var descriptorsByID: [SettingID: SettingDescriptor] = [:]
        for descriptor in descriptors {
            guard identifiers.insert(descriptor.id).inserted else {
                throw SettingSchemaContractFailure.invalid()
            }
            descriptorsByID[descriptor.id] = descriptor
            let canonical = descriptor.id.rawValue.lowercased()
            guard aliases.insert(canonical).inserted else {
                throw SettingSchemaContractFailure.invalid()
            }
            for alias in descriptor.aliases {
                let normalized = alias.lowercased()
                guard aliases.insert(normalized).inserted else {
                    throw SettingSchemaContractFailure.invalid()
                }
            }
        }
        for descriptor in descriptors {
            for constraint in descriptor.crossFieldConstraints {
                switch constraint {
                case .ipv6AddressRequiresEnabledSetting(let enabledSettingID):
                    guard let enabledSetting = descriptorsByID[enabledSettingID],
                          enabledSetting.valueKind == .boolean,
                          enabledSetting.businessOwner == descriptor.businessOwner,
                          enabledSetting.writer == descriptor.writer,
                          enabledSetting.scopes == descriptor.scopes else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                }
            }
        }
        self.descriptors = descriptors.sorted { $0.id.rawValue < $1.id.rawValue }
    }

    public func adding(_ descriptor: SettingDescriptor) throws -> Self {
        try Self(descriptors: descriptors + [descriptor])
    }

    public func descriptor(for id: SettingID) -> SettingDescriptor? {
        descriptors.first { $0.id == id }
    }

    public func resolve(_ rawIdentifier: String) -> SettingIdentifierResolution? {
        let normalized = rawIdentifier.lowercased()
        for descriptor in descriptors {
            if descriptor.id.rawValue.lowercased() == normalized {
                return SettingIdentifierResolution(id: descriptor.id, usedAlias: false)
            }
            if descriptor.aliases.contains(where: { $0.lowercased() == normalized }) {
                return SettingIdentifierResolution(id: descriptor.id, usedAlias: true)
            }
        }
        return nil
    }

    public var description: String { "SettingDescriptorRegistry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingCandidateAction: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    case set(SettingCandidateValue)
    case reset

    public var description: String { "SettingCandidateAction(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded, Codable representation of an untrusted typed value. It uses a tagged encoding so
/// integer and decimal leaves cannot silently coerce into one another during import.
public enum SettingCandidateValue: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    case boolean(Bool)
    case integer(Int64)
    case decimal(Double)
    case string(String)
    case date(Date)
    case stringList([String])
    case stringMap([String: String])

    public var kind: SettingValueKind {
        switch self {
        case .boolean: .boolean
        case .integer: .integer
        case .decimal: .decimal
        case .string: .string
        case .date: .date
        case .stringList: .stringList
        case .stringMap: .stringMap
        }
    }

    public init(settingValue: SettingValue) throws {
        switch settingValue.kind {
        case .boolean:
            self = .boolean(settingValue.booleanValue ?? false)
        case .integer:
            self = .integer(settingValue.integerValue ?? 0)
        case .decimal:
            guard let value = settingValue.decimalValue else { throw SettingSchemaContractFailure.invalid() }
            self = .decimal(value)
        case .string:
            guard let value = settingValue.stringValue else { throw SettingSchemaContractFailure.invalid() }
            self = .string(value)
        case .date:
            guard let value = settingValue.dateValue else { throw SettingSchemaContractFailure.invalid() }
            self = .date(value)
        case .stringList:
            guard let value = settingValue.stringListValue else { throw SettingSchemaContractFailure.invalid() }
            self = .stringList(value)
        case .stringMap:
            guard let map = settingValue.stringMapValue else { throw SettingSchemaContractFailure.invalid() }
            self = .stringMap(Dictionary(uniqueKeysWithValues: map.entries.map { ($0.key, $0.value) }))
        }
    }

    public func settingValue() throws -> SettingValue {
        switch self {
        case .boolean(let value):
            return SettingValue(boolean: value)
        case .integer(let value):
            return SettingValue(integer: value)
        case .decimal(let value):
            return try SettingValue(decimal: value)
        case .string(let value):
            return try SettingValue(string: value)
        case .date(let value):
            return try SettingValue(date: value)
        case .stringList(let value):
            return try SettingValue(stringList: value)
        case .stringMap(let value):
            let entries = try value.keys.sorted().map { key in
                try SettingMapEntry(key: key, value: value[key] ?? "")
            }
            return try SettingValue(stringMap: SettingStringMap(entries: entries))
        }
    }

    private enum CodingKeys: String, CodingKey { case type, value }

    public init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self),
           let type = try? container.decode(String.self, forKey: .type) {
            switch type {
            case SettingValueKind.boolean.rawValue:
                self = .boolean(try container.decode(Bool.self, forKey: .value))
            case SettingValueKind.integer.rawValue:
                self = .integer(try container.decode(Int64.self, forKey: .value))
            case SettingValueKind.decimal.rawValue:
                let value = try container.decode(Double.self, forKey: .value)
                guard value.isFinite else { throw SettingSchemaContractFailure.invalid() }
                self = .decimal(value)
            case SettingValueKind.string.rawValue:
                let value = try container.decode(String.self, forKey: .value)
                guard Self.isValidSettingString(value) else {
                    throw SettingSchemaContractFailure.invalid()
                }
                self = .string(value)
            case SettingValueKind.date.rawValue:
                let seconds = try container.decode(Double.self, forKey: .value)
                guard seconds.isFinite else { throw SettingSchemaContractFailure.invalid() }
                self = .date(Date(timeIntervalSinceReferenceDate: seconds))
            case SettingValueKind.stringList.rawValue:
                var valuesContainer = try container.nestedUnkeyedContainer(forKey: .value)
                if let count = valuesContainer.count, count > SettingValue.maximumListCount {
                    throw SettingSchemaContractFailure.invalid()
                }
                var values: [String] = []
                values.reserveCapacity(min(valuesContainer.count ?? 0, SettingValue.maximumListCount))
                while !valuesContainer.isAtEnd {
                    guard values.count < SettingValue.maximumListCount else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                    let value = try valuesContainer.decode(String.self)
                    guard Self.isValidSettingString(value) else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                    values.append(value)
                }
                self = .stringList(values)
            case SettingValueKind.stringMap.rawValue:
                let valuesContainer = try container.nestedContainer(
                    keyedBy: DynamicCodingKey.self,
                    forKey: .value
                )
                guard valuesContainer.allKeys.count <= SettingStringMap.maximumEntries else {
                    throw SettingSchemaContractFailure.invalid()
                }
                var values: [String: String] = [:]
                values.reserveCapacity(valuesContainer.allKeys.count)
                var byteCount = 0
                for key in valuesContainer.allKeys {
                    guard Self.isValidMapKey(key.stringValue) else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                    let value = try valuesContainer.decode(String.self, forKey: key)
                    guard value.utf8.count <= SettingMapEntry.maximumValueBytes,
                          !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                    byteCount += key.stringValue.utf8.count + value.utf8.count
                    guard byteCount <= SettingStringMap.maximumUTF8Bytes else {
                        throw SettingSchemaContractFailure.invalid()
                    }
                    values[key.stringValue] = value
                }
                self = .stringMap(values)
            default:
                throw SettingSchemaContractFailure.invalid()
            }
            _ = try settingValue()
            return
        }
        throw SettingSchemaContractFailure.invalid()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind.rawValue, forKey: .type)
        switch self {
        case .boolean(let value): try container.encode(value, forKey: .value)
        case .integer(let value): try container.encode(value, forKey: .value)
        case .decimal(let value):
            guard value.isFinite else { throw SettingSchemaContractFailure.invalid() }
            try container.encode(value, forKey: .value)
        case .string(let value): try container.encode(value, forKey: .value)
        case .date(let value):
            let seconds = value.timeIntervalSinceReferenceDate
            guard seconds.isFinite else { throw SettingSchemaContractFailure.invalid() }
            try container.encode(seconds, forKey: .value)
        case .stringList(let value): try container.encode(value, forKey: .value)
        case .stringMap(let value): try container.encode(value, forKey: .value)
        }
    }

    public var description: String { "SettingCandidateValue(<redacted>)" }
    public var debugDescription: String { description }

    private static func isValidSettingString(_ value: String) -> Bool {
        value.utf8.count <= SettingValue.maximumStringBytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func isValidMapKey(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= SettingMapEntry.maximumKeyBytes
            && value.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).contains($0)
            }
    }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}

public struct SettingCandidateEntry: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumIdentifierBytes = 256

    public let identifier: String
    public let action: SettingCandidateAction

    public init(identifier: String, action: SettingCandidateAction) throws {
        guard !identifier.isEmpty,
              identifier.utf8.count <= Self.maximumIdentifierBytes,
              !identifier.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !identifier.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains) else {
            throw SettingSchemaContractFailure.invalid()
        }
        self.identifier = identifier
        self.action = action
    }

    public init(identifier: String, value: SettingCandidateValue) throws {
        try self.init(identifier: identifier, action: .set(value))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            identifier: container.decode(String.self, forKey: .identifier),
            action: container.decode(SettingCandidateAction.self, forKey: .action)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case identifier
        case action
    }

    public static func reset(_ identifier: String) throws -> Self {
        try Self(identifier: identifier, action: .reset)
    }

    public var description: String { "SettingCandidateEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// An immutable candidate. Duplicate entries are intentionally retained so validation can report
/// a deterministic error instead of silently selecting one value.
public struct ConfigurationCandidate: Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = ConfigDraft.maximumChanges
    public static let currentSchemaVersion: UInt32 = 1

    public let schemaVersion: UInt32
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let context: FrozenContext?
    public let entries: [SettingCandidateEntry]

    public init(
        schemaVersion: UInt32 = Self.currentSchemaVersion,
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        context: FrozenContext? = nil,
        entries: [SettingCandidateEntry]
    ) throws {
        guard schemaVersion > 0,
              baseSnapshotID.scope == scope.identity,
              entries.count <= Self.maximumEntries,
              context.map({ $0.scope == scope.identity && $0.configurationRevision == baseSnapshotID.revision }) ?? true else {
            throw SettingSchemaContractFailure.invalid(context: context, scope: scope)
        }
        self.schemaVersion = schemaVersion
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.context = context
        self.entries = entries
    }

    public init(draft: ConfigDraft) throws {
        let entries = try draft.changes.map { change in
            switch change.action {
            case .set(let value):
                return try SettingCandidateEntry(
                    identifier: change.identity.id.rawValue,
                    value: SettingCandidateValue(settingValue: value)
                )
            case .reset:
                return try SettingCandidateEntry.reset(change.identity.id.rawValue)
            }
        }
        try self.init(
            scope: draft.scope,
            baseSnapshotID: draft.baseSnapshotID,
            context: draft.context,
            entries: entries
        )
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var entriesContainer = try container.nestedUnkeyedContainer(forKey: .entries)
        if let count = entriesContainer.count, count > Self.maximumEntries {
            throw SettingSchemaContractFailure.invalid()
        }
        var entries: [SettingCandidateEntry] = []
        entries.reserveCapacity(min(entriesContainer.count ?? 0, Self.maximumEntries))
        while !entriesContainer.isAtEnd {
            guard entries.count < Self.maximumEntries else {
                throw SettingSchemaContractFailure.invalid()
            }
            entries.append(try entriesContainer.decode(SettingCandidateEntry.self))
        }
        try self.init(
            schemaVersion: container.decode(UInt32.self, forKey: .schemaVersion),
            scope: container.decode(SettingScope.self, forKey: .scope),
            baseSnapshotID: container.decode(ConfigSnapshotID.self, forKey: .baseSnapshotID),
            context: container.decodeIfPresent(FrozenContext.self, forKey: .context),
            entries: entries
        )
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, scope, baseSnapshotID, context, entries }

    public var description: String { "ConfigurationCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingSchemaIssueCode: String, CaseIterable, Codable, Hashable, Sendable {
    case unsupportedSchemaVersion
    case unknownIdentifier
    case invalidIdentifier
    case duplicateIdentifier
    case aliasConflict
    case wrongScope
    case wrongWriter
    case wrongValueType
    case valueNotAllowed
    case missingValue
    case existingValueTypeMismatch
    case existingOwnerMismatch
    case existingUnknownIdentifier
    case existingWrongWriter
    case existingWrongScope
    case existingValueNotAllowed
}

public struct SettingSchemaIssue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: SettingSchemaIssueCode
    public let identifier: String
    public let settingID: SettingID?

    public init(code: SettingSchemaIssueCode, identifier: String, settingID: SettingID? = nil) {
        self.code = code
        self.identifier = identifier
        self.settingID = settingID
    }

    public var description: String { "SettingSchemaIssue(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingDiffKind: String, CaseIterable, Codable, Hashable, Sendable {
    case added
    case updated
    case removed
}

/// A diff contains only stable IDs, kinds and origins. It never stores old or new values.
public struct SettingRedactedDiffEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let settingID: SettingID
    public let kind: SettingDiffKind
    public let oldKind: SettingValueKind?
    public let newKind: SettingValueKind?
    public let oldOrigin: SettingValueOrigin?
    public let newOrigin: SettingValueOrigin?

    public init(
        settingID: SettingID,
        kind: SettingDiffKind,
        oldKind: SettingValueKind?,
        newKind: SettingValueKind?,
        oldOrigin: SettingValueOrigin?,
        newOrigin: SettingValueOrigin?
    ) {
        self.settingID = settingID
        self.kind = kind
        self.oldKind = oldKind
        self.newKind = newKind
        self.oldOrigin = oldOrigin
        self.newOrigin = newOrigin
    }

    public var description: String { "SettingRedactedDiffEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct SettingRedactedDiff: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let entries: [SettingRedactedDiffEntry]

    public init(entries: [SettingRedactedDiffEntry]) {
        self.entries = entries.sorted { $0.settingID.rawValue < $1.settingID.rawValue }
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var description: String { "SettingRedactedDiff(<redacted>)" }
    public var debugDescription: String { description }
}

public enum SettingSchemaValidationStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case valid
    case invalid
}

/// Pure validation evidence. `proposedSnapshot` is present only after every candidate entry and
/// every default has passed; no active or durable state is mutated by this type.
public struct SettingSchemaValidation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let status: SettingSchemaValidationStatus
    public let scope: SettingScope
    public let baseSnapshotID: ConfigSnapshotID
    public let proposedSnapshotID: ConfigSnapshotID?
    public let proposedSnapshot: ConfigSnapshot?
    public let normalizedChanges: [SettingChange]
    public let issues: [SettingSchemaIssue]
    public let diff: SettingRedactedDiff

    public var isValid: Bool { status == .valid && proposedSnapshot != nil && issues.isEmpty }

    fileprivate init(
        status: SettingSchemaValidationStatus,
        scope: SettingScope,
        baseSnapshotID: ConfigSnapshotID,
        proposedSnapshotID: ConfigSnapshotID?,
        proposedSnapshot: ConfigSnapshot?,
        normalizedChanges: [SettingChange],
        issues: [SettingSchemaIssue],
        diff: SettingRedactedDiff
    ) {
        self.status = status
        self.scope = scope
        self.baseSnapshotID = baseSnapshotID
        self.proposedSnapshotID = proposedSnapshotID
        self.proposedSnapshot = proposedSnapshot
        self.normalizedChanges = normalizedChanges
        self.issues = issues
        self.diff = diff
    }

    public var description: String { "SettingSchemaValidation(<redacted>)" }
    public var debugDescription: String { description }
}

/// CFG-v1 schema validation and descriptor registry. This type is deliberately synchronous and
/// side-effect free; orchestration and durable writes belong to CFG-0002 and CFG-0003.
public struct SettingSchema: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let v1Version: UInt32 = 1

    public let version: UInt32
    public let registry: SettingDescriptorRegistry

    public init(version: UInt32 = Self.v1Version, registry: SettingDescriptorRegistry) throws {
        guard version == Self.v1Version else { throw SettingSchemaContractFailure.invalid() }
        self.version = version
        self.registry = registry
    }

    public init(descriptors: [SettingDescriptor] = []) throws {
        try self.init(registry: SettingDescriptorRegistry(descriptors: descriptors))
    }

    public func registering(_ descriptor: SettingDescriptor) throws -> Self {
        try Self(registry: registry.adding(descriptor))
    }

    /// Returns value-free issues found when validating a persisted snapshot against this complete
    /// schema. ConfigurationSnapshot enforces generic shape only; M02 calls this at its read
    /// boundary before exposing persisted values to setting owners.
    public func validateSnapshot(_ snapshot: ConfigSnapshot) -> [SettingSchemaIssue] {
        var issues = snapshotSettingIssues(snapshot)
        if snapshot.schemaVersion != version {
            issues.append(SettingSchemaIssue(code: .unsupportedSchemaVersion, identifier: "current"))
        }

        var normalized = snapshot.settings
        for descriptor in registry.descriptors where descriptor.scopes.contains(snapshot.scope.kind) {
            guard normalized.first(where: { $0.identity.id == descriptor.id }) == nil,
                  case .value(let value) = descriptor.effectiveDefault else { continue }
            normalized.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: snapshot.scope),
                value: value,
                businessOwner: descriptor.businessOwner
            ))
        }
        issues.append(contentsOf: crossFieldIssues(in: normalized))
        return sorted(issues)
    }

    public func validate(
        _ candidate: ConfigurationCandidate,
        against current: ConfigSnapshot,
        expectedRevision: UInt64? = nil,
        currentGenerations: ContextGenerations,
        at now: Date
    ) throws -> SettingSchemaValidation {
        if Task.isCancelled {
            throw SettingSchemaContractFailure.cancelled(context: candidate.context, scope: candidate.scope)
        }
        if let context = candidate.context, context.isExpired(at: now) {
            throw SettingSchemaContractFailure.expired(context: context, scope: candidate.scope)
        }
        if candidate.schemaVersion != version || current.schemaVersion != version {
            let identifier = candidate.schemaVersion == version ? "current" : "candidate"
            return SettingSchemaValidation(
                status: .invalid,
                scope: candidate.scope,
                baseSnapshotID: candidate.baseSnapshotID,
                proposedSnapshotID: nil,
                proposedSnapshot: nil,
                normalizedChanges: [],
                issues: [SettingSchemaIssue(code: .unsupportedSchemaVersion, identifier: identifier)],
                diff: SettingRedactedDiff(entries: [])
            )
        }
        // A schema candidate is an authorization-bound transaction, not a detached value
        // patch.  The frozen context and independently supplied generation evidence are
        // therefore mandatory, just as they are for ConfigDraft.  Treat missing evidence as
        // stale rather than accepting an unbound candidate.
        guard let context = candidate.context,
              current.scope == candidate.scope,
              current.id == candidate.baseSnapshotID,
              expectedRevision.map({ $0 == current.revision.rawValue }) ?? true,
              context.scope == candidate.scope.identity,
              context.configurationRevision == current.revision,
              context.hasCurrentGenerations(currentGenerations) else {
            throw SettingSchemaContractFailure.stale(context: candidate.context, scope: candidate.scope)
        }

        var issues: [SettingSchemaIssue] = []
        if candidate.schemaVersion != version {
            issues.append(SettingSchemaIssue(
                code: .unsupportedSchemaVersion,
                identifier: "schema"
            ))
        }

        // ConfigSnapshot validates only generic shape. Validate every materialized row against
        // the complete schema before accepting even an unrelated candidate.
        issues.append(contentsOf: snapshotSettingIssues(current))

        var resolvedEntries: [(index: Int, raw: String, resolution: SettingIdentifierResolution, action: SettingCandidateAction)] = []
        var seenIDs: [SettingID: (index: Int, raw: String, usedAlias: Bool)] = [:]
        var normalizedValues: [SettingID: SettingValue] = [:]
        for (index, entry) in candidate.entries.enumerated() {
            guard let resolution = registry.resolve(entry.identifier),
                  let descriptor = registry.descriptor(for: resolution.id) else {
                issues.append(SettingSchemaIssue(code: .unknownIdentifier, identifier: entry.identifier))
                continue
            }
            if let previous = seenIDs[resolution.id] {
                let code: SettingSchemaIssueCode = previous.usedAlias || resolution.usedAlias
                    ? .aliasConflict
                    : .duplicateIdentifier
                issues.append(SettingSchemaIssue(code: code, identifier: entry.identifier, settingID: resolution.id))
                continue
            }
            seenIDs[resolution.id] = (index, entry.identifier, resolution.usedAlias)
            resolvedEntries.append((index, entry.identifier, resolution, entry.action))

            guard descriptor.scopes.contains(candidate.scope.kind) else {
                issues.append(SettingSchemaIssue(code: .wrongScope, identifier: entry.identifier, settingID: resolution.id))
                continue
            }
            if descriptor.writer != .configuration {
                issues.append(SettingSchemaIssue(code: .wrongWriter, identifier: entry.identifier, settingID: resolution.id))
                continue
            }
            if let existing = current.setting(resolution.id), existing.businessOwner != descriptor.businessOwner {
                issues.append(SettingSchemaIssue(code: .existingOwnerMismatch, identifier: entry.identifier, settingID: resolution.id))
                continue
            }
            if let existing = current.setting(resolution.id), existing.value.kind != descriptor.valueKind {
                issues.append(SettingSchemaIssue(code: .existingValueTypeMismatch, identifier: entry.identifier, settingID: resolution.id))
                continue
            }
            if case .set(let rawValue) = entry.action {
                guard rawValue.kind == descriptor.valueKind else {
                    issues.append(SettingSchemaIssue(code: .wrongValueType, identifier: entry.identifier, settingID: resolution.id))
                    continue
                }
                guard let sourceValue = try? rawValue.settingValue() else {
                    issues.append(SettingSchemaIssue(code: .wrongValueType, identifier: entry.identifier, settingID: resolution.id))
                    continue
                }
                guard let value = try? descriptor.normalizedValue(sourceValue) else {
                    issues.append(SettingSchemaIssue(code: .valueNotAllowed, identifier: entry.identifier, settingID: resolution.id))
                    continue
                }
                normalizedValues[resolution.id] = value
                if let allowed = descriptor.definition.allowedValues {
                    if !allowed.contains(value) {
                        issues.append(SettingSchemaIssue(code: .valueNotAllowed, identifier: entry.identifier, settingID: resolution.id))
                    }
                }
            }
        }

        var normalized = current.settings
        var changes: [SettingChange] = []
        for item in resolvedEntries.sorted(by: { $0.index < $1.index }) {
            guard let descriptor = registry.descriptor(for: item.resolution.id),
                  descriptor.scopes.contains(candidate.scope.kind),
                  descriptor.writer == .configuration else { continue }
            let identity = SettingIdentity(id: descriptor.id, scope: candidate.scope)
            switch item.action {
            case .set(let rawValue):
                guard rawValue.kind == descriptor.valueKind,
                      let value = normalizedValues[descriptor.id] else { continue }
                let change = SettingChange.set(value, for: identity)
                changes.append(change)
                let setting = ConfigurationSetting(identity: identity, value: value, businessOwner: descriptor.businessOwner)
                if let index = normalized.firstIndex(where: { $0.identity.id == descriptor.id }) {
                    normalized[index] = setting
                } else {
                    normalized.append(setting)
                }
            case .reset:
                let change = SettingChange.reset(identity)
                changes.append(change)
                switch descriptor.effectiveDefault {
                case .absent:
                    normalized.removeAll { $0.identity.id == descriptor.id }
                case .value(let value):
                    if descriptor.materializesDefault(in: candidate.scope.kind) {
                        let setting = ConfigurationSetting(identity: identity, value: value, businessOwner: descriptor.businessOwner)
                        if let index = normalized.firstIndex(where: { $0.identity.id == descriptor.id }) {
                            normalized[index] = setting
                        } else {
                            normalized.append(setting)
                        }
                    } else {
                        normalized.removeAll { $0.identity.id == descriptor.id }
                    }
                }
            }
        }

        // Materialize defaults for registered settings configured to store them when absent.
        // Non-materialized defaults still participate in cross-field validation below; leaving
        // their row absent preserves the distinction between a source default and explicit intent.
        // This is normalization, not a write: the caller still submits any resulting plan through
        // the owning port.
        for descriptor in registry.descriptors where descriptor.scopes.contains(candidate.scope.kind) {
            guard normalized.first(where: { $0.identity.id == descriptor.id }) == nil else { continue }
            if descriptor.materializesDefault(in: candidate.scope.kind),
               case .value(let value) = descriptor.effectiveDefault {
                let identity = SettingIdentity(id: descriptor.id, scope: candidate.scope)
                normalized.append(ConfigurationSetting(identity: identity, value: value, businessOwner: descriptor.businessOwner))
            }
        }

        // Owner-declared relationships validate the fully merged snapshot, including inherited
        // values and defaults, before M02 can form a commit plan. Projection-side checks remain a
        // defense in depth for corrupted or legacy snapshots that bypassed CFG-v1 validation.
        var normalizedForConstraints = normalized
        for descriptor in registry.descriptors where descriptor.scopes.contains(candidate.scope.kind) {
            guard normalizedForConstraints.first(where: { $0.identity.id == descriptor.id }) == nil,
                  case .value(let value) = descriptor.effectiveDefault else { continue }
            normalizedForConstraints.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: candidate.scope),
                value: value,
                businessOwner: descriptor.businessOwner
            ))
        }
        issues.append(contentsOf: crossFieldIssues(in: normalizedForConstraints))

        let sortedIssues = sorted(issues)
        guard sortedIssues.isEmpty else {
            return SettingSchemaValidation(
                status: .invalid,
                scope: candidate.scope,
                baseSnapshotID: candidate.baseSnapshotID,
                proposedSnapshotID: nil,
                proposedSnapshot: nil,
                normalizedChanges: [],
                issues: sortedIssues,
                diff: SettingRedactedDiff(entries: [])
            )
        }

        let nextRevision: ConfigurationRevision
        do {
            nextRevision = try current.revision.successor()
        } catch {
            throw SettingSchemaContractFailure.make(.invariantViolation, context: candidate.context, scope: candidate.scope)
        }
        let proposedID = ConfigSnapshotID(scope: candidate.scope.identity, schemaVersion: version, revision: nextRevision)
        let proposed = try ConfigSnapshot(
            id: proposedID,
            scope: candidate.scope,
            settings: normalized,
            compatibilityEntries: current.compatibilityEntries,
            applicationLaunchState: current.applicationLaunchState,
            providerRegistry: current.providerRegistry
        )
        let explicitCandidateIDs = Set(resolvedEntries.compactMap { item -> SettingID? in
            guard case .set = item.action else { return nil }
            return item.resolution.id
        })
        return SettingSchemaValidation(
            status: .valid,
            scope: candidate.scope,
            baseSnapshotID: candidate.baseSnapshotID,
            proposedSnapshotID: proposedID,
            proposedSnapshot: proposed,
            normalizedChanges: changes,
            issues: [],
            diff: redactedDiff(
                from: current,
                to: proposed,
                explicitCandidateIDs: explicitCandidateIDs
            )
        )
    }

    private func snapshotSettingIssues(_ snapshot: ConfigSnapshot) -> [SettingSchemaIssue] {
        var issues: [SettingSchemaIssue] = []
        for existing in snapshot.settings {
            guard let descriptor = registry.descriptor(for: existing.identity.id) else {
                issues.append(SettingSchemaIssue(
                    code: .existingUnknownIdentifier,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            guard descriptor.scopes.contains(snapshot.scope.kind) else {
                issues.append(SettingSchemaIssue(
                    code: .existingWrongScope,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            guard descriptor.writer == .configuration else {
                issues.append(SettingSchemaIssue(
                    code: .existingWrongWriter,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            guard existing.businessOwner == descriptor.businessOwner else {
                issues.append(SettingSchemaIssue(
                    code: .existingOwnerMismatch,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            guard existing.value.kind == descriptor.valueKind else {
                issues.append(SettingSchemaIssue(
                    code: .existingValueTypeMismatch,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            if let allowed = descriptor.definition.allowedValues, !allowed.contains(existing.value) {
                issues.append(SettingSchemaIssue(
                    code: .existingValueNotAllowed,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
                continue
            }
            if (try? descriptor.normalizedValue(existing.value)) != existing.value {
                issues.append(SettingSchemaIssue(
                    code: .existingValueNotAllowed,
                    identifier: existing.identity.id.rawValue,
                    settingID: existing.identity.id
                ))
            }
        }
        return issues
    }

    private func crossFieldIssues(in settings: [ConfigurationSetting]) -> [SettingSchemaIssue] {
        var issues: [SettingSchemaIssue] = []
        for descriptor in registry.descriptors {
            guard let setting = settings.first(where: { $0.identity.id == descriptor.id }) else { continue }
            for constraint in descriptor.crossFieldConstraints {
                switch constraint {
                case .ipv6AddressRequiresEnabledSetting(let enabledSettingID):
                    guard descriptor.valueConstraint.containsIPv6Address(setting.value),
                          settings.first(where: { $0.identity.id == enabledSettingID })?.value.booleanValue != true else {
                        continue
                    }
                    issues.append(SettingSchemaIssue(
                        code: .valueNotAllowed,
                        identifier: descriptor.id.rawValue,
                        settingID: descriptor.id
                    ))
                }
            }
        }
        return issues
    }

    private func sorted(_ issues: [SettingSchemaIssue]) -> [SettingSchemaIssue] {
        issues.sorted { ($0.identifier, $0.code.rawValue) < ($1.identifier, $1.code.rawValue) }
    }

    public func validate(
        candidate: ConfigurationCandidate,
        against current: ConfigSnapshot,
        expectedRevision: UInt64? = nil,
        currentGenerations: ContextGenerations,
        at now: Date
    ) throws -> SettingSchemaValidation {
        try validate(
            candidate,
            against: current,
            expectedRevision: expectedRevision,
            currentGenerations: currentGenerations,
            at: now
        )
    }

    public func redactedDiff(
        from old: ConfigSnapshot,
        to new: ConfigSnapshot,
        explicitCandidateIDs: Set<SettingID> = []
    ) -> SettingRedactedDiff {
        var ids = Set(old.settings.map { $0.identity.id })
        ids.formUnion(new.settings.map { $0.identity.id })
        let entries = ids.compactMap { id -> SettingRedactedDiffEntry? in
            let before = old.setting(id)
            let after = new.setting(id)
            guard before?.value != after?.value else { return nil }
            let kind: SettingDiffKind
            switch (before, after) {
            case (nil, .some): kind = .added
            case (.some, nil): kind = .removed
            case (.some, .some): kind = .updated
            case (nil, nil): return nil
            }
            let descriptor = registry.descriptor(for: id)
            return SettingRedactedDiffEntry(
                settingID: id,
                kind: kind,
                oldKind: before?.value.kind,
                newKind: after?.value.kind,
                oldOrigin: before.map { _ in .existingSnapshot },
                newOrigin: after.map { setting in
                    guard let descriptor else { return .existingSnapshot }
                    if explicitCandidateIDs.contains(id) {
                        return .explicitCandidate
                    }
                    if case .value(let defaultValue) = descriptor.effectiveDefault, defaultValue == setting.value {
                        return descriptor.defaultOrigin == .acceptedByStoreOverride
                            ? .acceptedByStoreOverride
                            : .upstreamDefault
                    }
                    return .explicitCandidate
                }
            )
        }
        return SettingRedactedDiff(entries: entries)
    }

    public var description: String { "SettingSchema(<redacted>)" }
    public var debugDescription: String { description }
}

// Compatibility aliases make the output contract explicit without introducing parallel models.
public typealias SettingSchemaRegistry = SettingDescriptorRegistry
public typealias ConfigurationSettingDescriptor = SettingDescriptor
public typealias ConfigurationSchemaCandidate = ConfigurationCandidate
public typealias ConfigurationSchemaValidation = SettingSchemaValidation
public typealias ConfigurationRedactedDiff = SettingRedactedDiff
