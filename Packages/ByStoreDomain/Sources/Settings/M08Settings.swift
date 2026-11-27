import Foundation

private enum M08SettingsFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .configuration,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .repairConfiguration,
        scope: SettingScope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: recovery
            ),
            scope: scope?.identity
        )
    }

    static func invalid(scope: SettingScope? = nil) -> Failure {
        make(.invalidInput, scope: scope)
    }

    static func stale(scope: SettingScope) -> Failure {
        make(.staleGeneration, retry: .newAttempt, scope: scope)
    }

    static func cancelled(scope: SettingScope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            scope: scope
        )
    }
}

public enum M08AppExtensionCustomization: String, CaseIterable, Codable, Hashable, Sendable {
    case promptUser = "prompt-user"
    case removeAll = "remove-all"
    case keepAll = "keep-all"
    case useMainProfile = "use-main-profile"
}

public enum M08AppImportSourceMode: String, CaseIterable, Codable, Hashable, Sendable {
    case prompt
    case files
    case url
}

/// M08's user-configurable source checks remain distinct from mandatory structural safety.
/// Disabling VerifyAppOperation policy checks never disables parser, memory, path, key, profile,
/// or peer protections.
public struct M08VerificationPolicy: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let verifyBundleIdentifier: Bool
    public let verifyMinimumOSVersion: Bool
    public let verifyAppVersion: Bool
    public let verifyChecksum: Bool
    public let verifyFileSizePreference: Bool
    public let appVerificationDisabled: Bool
    public let mandatoryStructuralSafetyEnabled: Bool = true

    private let fileSizeSettingWasExplicit: Bool

    fileprivate init(configuration: M08GlobalConfiguration, fileSizeSettingWasExplicit: Bool) {
        let optionalChecksEnabled = !configuration.appVerificationDisabled
        verifyBundleIdentifier = optionalChecksEnabled && configuration.isBundleIDVerificationEnabled
        verifyMinimumOSVersion = optionalChecksEnabled && configuration.isiOSVersionVerificationEnabled
        verifyAppVersion = optionalChecksEnabled && configuration.isAppVersionVerificationEnabled
        verifyChecksum = optionalChecksEnabled && configuration.isChecksumVerificationEnabled
        verifyFileSizePreference = configuration.isFileSizeVerificationEnabled
        appVerificationDisabled = configuration.appVerificationDisabled
        self.fileSizeSettingWasExplicit = fileSizeSettingWasExplicit
    }

    public func shouldVerifyFileSize(expectedSizeAvailable: Bool) -> Bool {
        expectedSizeAvailable
            && !appVerificationDisabled
            && (!fileSizeSettingWasExplicit || verifyFileSizePreference)
    }

    public var description: String { "M08VerificationPolicy(<redacted>)" }
    public var debugDescription: String { description }
}

/// M08's immutable projection of the installation-global settings owned and committed by M02.
/// Values are pinned to one validated snapshot revision; constructing a later projection cannot
/// mutate a job that already retained this value.
public struct M08GlobalConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let snapshotID: ConfigSnapshotID
    public let revision: ConfigurationRevision
    public let schemaVersion: UInt32

    public let customizeInfoPlist: Bool
    public let customizeAppIcon: Bool
    public let customizeAppExtensions: M08AppExtensionCustomization
    public let appImportSourceMode: M08AppImportSourceMode
    public let preferResignedIPA: Bool
    public let isExportResignedAppEnabled: Bool
    public let isBundleIDVerificationEnabled: Bool
    public let isiOSVersionVerificationEnabled: Bool
    public let isAppVersionVerificationEnabled: Bool
    public let isChecksumVerificationEnabled: Bool
    public let isFileSizeVerificationEnabled: Bool
    public let appVerificationDisabled: Bool

    private let fileSizeSettingWasExplicit: Bool

    public var verificationPolicy: M08VerificationPolicy {
        M08VerificationPolicy(configuration: self, fileSizeSettingWasExplicit: fileSizeSettingWasExplicit)
    }

    init(
        snapshot: ConfigSnapshot,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) throws {
        guard expectedScope.kind == .global else {
            throw M08SettingsFailure.invalid(scope: expectedScope)
        }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M08Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M08SettingsFailure.stale(scope: expectedScope)
        }

        let registry = try M08Settings.configurationRegistry()
        customizeInfoPlist = try Self.boolean("SET-039", in: snapshot, scope: expectedScope, registry: registry)
        customizeAppIcon = try Self.boolean("SET-044", in: snapshot, scope: expectedScope, registry: registry)
        customizeAppExtensions = try Self.enumeration(
            "SET-048", in: snapshot, scope: expectedScope, registry: registry,
            as: M08AppExtensionCustomization.self
        )
        appImportSourceMode = try Self.enumeration(
            "SET-049", in: snapshot, scope: expectedScope, registry: registry,
            as: M08AppImportSourceMode.self
        )
        preferResignedIPA = try Self.boolean("SET-051", in: snapshot, scope: expectedScope, registry: registry)
        isExportResignedAppEnabled = try Self.boolean("SET-052", in: snapshot, scope: expectedScope, registry: registry)
        isBundleIDVerificationEnabled = try Self.boolean("SET-082", in: snapshot, scope: expectedScope, registry: registry)
        isiOSVersionVerificationEnabled = try Self.boolean("SET-083", in: snapshot, scope: expectedScope, registry: registry)
        isAppVersionVerificationEnabled = try Self.boolean("SET-084", in: snapshot, scope: expectedScope, registry: registry)
        isChecksumVerificationEnabled = try Self.boolean("SET-085", in: snapshot, scope: expectedScope, registry: registry)
        isFileSizeVerificationEnabled = try Self.boolean("SET-086", in: snapshot, scope: expectedScope, registry: registry)
        appVerificationDisabled = try Self.boolean("SET-087", in: snapshot, scope: expectedScope, registry: registry)
        fileSizeSettingWasExplicit = snapshot.setting(try SettingID("SET-086")) != nil

        scope = expectedScope
        snapshotID = snapshot.id
        revision = snapshot.revision
        schemaVersion = snapshot.schemaVersion
    }

    /// SET-086's upstream preference defaults to false. The accepted M08 policy checks a source
    /// declared size by default when one is available, while preserving an explicit user's choice.
    public func shouldVerifyFileSize(expectedSizeAvailable: Bool) -> Bool {
        verificationPolicy.shouldVerifyFileSize(expectedSizeAvailable: expectedSizeAvailable)
    }

    public var description: String { "M08GlobalConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    private static func boolean(
        _ rawID: String,
        in snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> Bool {
        let value = try setting(rawID, in: snapshot, scope: scope, registry: registry)
        guard let result = value.booleanValue else { throw M08SettingsFailure.invalid(scope: scope) }
        return result
    }

    private static func enumeration<Value: RawRepresentable & Sendable>(
        _ rawID: String,
        in snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry,
        as type: Value.Type
    ) throws -> Value where Value.RawValue == String {
        let value = try setting(rawID, in: snapshot, scope: scope, registry: registry)
        guard let raw = value.stringValue, let result = Value(rawValue: raw) else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        return result
    }

    private static func setting(
        _ rawID: String,
        in snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> SettingValue {
        let id = try SettingID(rawID)
        guard let descriptor = registry.descriptor(for: id) else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        if let row = snapshot.setting(id) {
            guard row.identity.scope == scope,
                  row.businessOwner == .artifacts,
                  row.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues?.contains(row.value) ?? true,
                  (try? descriptor.normalizedValue(row.value)) == row.value else {
                throw M08SettingsFailure.invalid(scope: scope)
            }
            return row.value
        }
        guard case .value(let value) = descriptor.effectiveDefault else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        return value
    }
}

/// A frozen job gets this immutable value once at its accepted configuration boundary. It never
/// consults mutable preferences again after construction.
public struct M08FrozenJobConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let configuration: M08GlobalConfiguration

    public init(configuration: M08GlobalConfiguration) {
        self.configuration = configuration
    }

    public var scope: SettingScope { configuration.scope }
    public var snapshotID: ConfigSnapshotID { configuration.snapshotID }
    public var revision: ConfigurationRevision { configuration.revision }

    public var description: String { "M08FrozenJobConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M08ConfigurationSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

public struct M08LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: SettingScope?

    public init(key: String, value: SettingValue, sourceScopeProvenance: SettingScope? = nil) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M08SettingsFailure.invalid()
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M08LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M08ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let scope: SettingScope
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M08LegacySettingEntry]

    fileprivate init(scope: SettingScope, settings: [ConfigurationSetting], unconsumed: [M08LegacySettingEntry]) {
        schemaVersion = M08Settings.configurationSchemaVersion
        self.scope = scope
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M08ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// The two M08 app-scope settings use protected owner data; these descriptors intentionally are
/// not SettingDescriptors and cannot enter the M02 registry or its global ChangePlan.
public enum M08ApplicationSettingKind: String, CaseIterable, Codable, Hashable, Sendable {
    case propertyListDictionary
    case protectedPNGAndBoolean
}

public enum M08ApplicationSettingDefault: String, Hashable, Sendable {
    case absent
    case absentAndDisabled
}

public enum M08ApplicationSettingStorage: String, Hashable, Sendable {
    case ownerDatabaseAndProtectedBytes
}

public enum M08ApplicationSettingPrivacy: String, Hashable, Sendable {
    case privateMetadata
}

public struct M08ApplicationSettingDescriptor: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let aliases: [String]
    public let kind: M08ApplicationSettingKind
    public let defaultValue: M08ApplicationSettingDefault
    public let businessOwner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: SettingScopeKind
    public let storage: M08ApplicationSettingStorage
    public let privacy: M08ApplicationSettingPrivacy
    public let migration: ConfigurationMigrationPolicy
    public let effect: ConfigurationEffect
    public let transition: ConfigurationTransitionRequirement
    public let isSensitive: Bool

    fileprivate init(
        id: String,
        aliases: [String],
        kind: M08ApplicationSettingKind,
        defaultValue: M08ApplicationSettingDefault
    ) throws {
        guard !aliases.isEmpty, Set(aliases).count == aliases.count else {
            throw M08SettingsFailure.invalid()
        }
        self.id = try SettingID(id)
        self.aliases = aliases.sorted()
        self.kind = kind
        self.defaultValue = defaultValue
        businessOwner = .artifacts
        writer = .artifacts
        scope = .application
        storage = .ownerDatabaseAndProtectedBytes
        privacy = .privateMetadata
        migration = .explicitAliasMapping
        effect = .nextOperation
        transition = .none
        isSensitive = true
    }

    public var description: String { "M08ApplicationSettingDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// A plist value is represented without `Any`, preserving the accepted property-list type set and
/// making the value safe to pass between Swift 6 concurrency domains.
struct M08PropertyListResourceUsage: Hashable, Sendable {
    let structuralNodes: UInt64
    let semanticBytes: UInt64
}

public indirect enum M08PropertyListValue: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case string(String)
    case boolean(Bool)
    case integer(Int64)
    case real(Double)
    case date(Date)
    case data(Data)
    case array([M08PropertyListValue])
    case dictionary([String: M08PropertyListValue])

    public var description: String { "M08PropertyListValue(<redacted>)" }
    public var debugDescription: String { description }

    /// Validates complexity and semantic payload before any Foundation graph is allocated.
    /// Container values and dictionary keys count as structural nodes, including empty values.
    func validateResourceBounds(
        maximumStructuralNodes: UInt64 = ArchivePolicy.maximumEntries,
        maximumSemanticBytes: UInt64 = M08Settings.maximumPropertyListSerializedBytes
    ) throws -> M08PropertyListResourceUsage {
        var structuralNodes: UInt64 = 0
        var semanticBytes: UInt64 = 0
        try Self.validate(
            self,
            depth: 1,
            structuralNodes: &structuralNodes,
            semanticBytes: &semanticBytes,
            maximumStructuralNodes: maximumStructuralNodes,
            maximumSemanticBytes: maximumSemanticBytes
        )
        return M08PropertyListResourceUsage(
            structuralNodes: structuralNodes,
            semanticBytes: semanticBytes
        )
    }

    private static func validate(
        _ value: M08PropertyListValue,
        depth: Int,
        structuralNodes: inout UInt64,
        semanticBytes: inout UInt64,
        maximumStructuralNodes: UInt64,
        maximumSemanticBytes: UInt64
    ) throws {
        guard depth <= M08Settings.maximumPropertyListNestingDepth else {
            throw M08SettingsFailure.invalid()
        }
        try addStructuralNodes(1, to: &structuralNodes, maximum: maximumStructuralNodes)
        switch value {
        case .string(let value):
            try addSemanticBytes(UInt64(value.utf8.count), to: &semanticBytes, maximum: maximumSemanticBytes)
        case .boolean:
            try addSemanticBytes(1, to: &semanticBytes, maximum: maximumSemanticBytes)
        case .integer:
            try addSemanticBytes(UInt64(MemoryLayout<Int64>.size), to: &semanticBytes, maximum: maximumSemanticBytes)
        case .real(let value):
            guard value.isFinite else { throw M08SettingsFailure.invalid() }
            try addSemanticBytes(UInt64(MemoryLayout<Double>.size), to: &semanticBytes, maximum: maximumSemanticBytes)
        case .date(let value):
            guard value.timeIntervalSinceReferenceDate.isFinite else { throw M08SettingsFailure.invalid() }
            try addSemanticBytes(UInt64(MemoryLayout<TimeInterval>.size), to: &semanticBytes, maximum: maximumSemanticBytes)
        case .data(let value):
            try addSemanticBytes(UInt64(value.count), to: &semanticBytes, maximum: maximumSemanticBytes)
        case .array(let values):
            try ensureStructuralCapacity(
                UInt64(values.count), current: structuralNodes, maximum: maximumStructuralNodes
            )
            try addSemanticBytes(UInt64(MemoryLayout<UInt64>.size), to: &semanticBytes, maximum: maximumSemanticBytes)
            for value in values {
                try validate(
                    value,
                    depth: depth + 1,
                    structuralNodes: &structuralNodes,
                    semanticBytes: &semanticBytes,
                    maximumStructuralNodes: maximumStructuralNodes,
                    maximumSemanticBytes: maximumSemanticBytes
                )
            }
        case .dictionary(let values):
            let (minimumNodes, overflow) = UInt64(values.count).multipliedReportingOverflow(by: 2)
            guard !overflow else { throw M08SettingsFailure.invalid() }
            try ensureStructuralCapacity(
                minimumNodes, current: structuralNodes, maximum: maximumStructuralNodes
            )
            try addSemanticBytes(UInt64(MemoryLayout<UInt64>.size), to: &semanticBytes, maximum: maximumSemanticBytes)
            for key in values.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                guard let value = values[key] else { throw M08SettingsFailure.invalid() }
                try addStructuralNodes(1, to: &structuralNodes, maximum: maximumStructuralNodes)
                try addSemanticBytes(UInt64(key.utf8.count), to: &semanticBytes, maximum: maximumSemanticBytes)
                try validate(
                    value,
                    depth: depth + 1,
                    structuralNodes: &structuralNodes,
                    semanticBytes: &semanticBytes,
                    maximumStructuralNodes: maximumStructuralNodes,
                    maximumSemanticBytes: maximumSemanticBytes
                )
            }
        }
    }

    private static func addStructuralNodes(_ amount: UInt64, to total: inout UInt64, maximum: UInt64) throws {
        let (next, overflow) = total.addingReportingOverflow(amount)
        guard !overflow, next <= maximum else { throw M08SettingsFailure.invalid() }
        total = next
    }

    private static func ensureStructuralCapacity(_ amount: UInt64, current: UInt64, maximum: UInt64) throws {
        let (minimum, overflow) = current.addingReportingOverflow(amount)
        guard !overflow, minimum <= maximum else { throw M08SettingsFailure.invalid() }
    }

    private static func addSemanticBytes(_ amount: UInt64, to total: inout UInt64, maximum: UInt64) throws {
        let (next, overflow) = total.addingReportingOverflow(amount)
        guard !overflow, next <= maximum else { throw M08SettingsFailure.invalid() }
        total = next
    }

    fileprivate func foundationValue(depth: Int) throws -> Any {
        guard depth <= M08Settings.maximumPropertyListNestingDepth else {
            throw M08SettingsFailure.invalid()
        }
        switch self {
        case .string(let value): return value
        case .boolean(let value): return NSNumber(value: value)
        case .integer(let value): return NSNumber(value: value)
        case .real(let value):
            guard value.isFinite else { throw M08SettingsFailure.invalid() }
            return NSNumber(value: value)
        case .date(let value):
            guard value.timeIntervalSinceReferenceDate.isFinite else { throw M08SettingsFailure.invalid() }
            return value
        case .data(let value): return value
        case .array(let values):
            return try values.map { try $0.foundationValue(depth: depth + 1) }
        case .dictionary(let values):
            var result: [String: Any] = [:]
            result.reserveCapacity(values.count)
            for key in values.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                guard let value = values[key] else { throw M08SettingsFailure.invalid() }
                result[key] = try value.foundationValue(depth: depth + 1)
            }
            return result
        }
    }
}

/// Typed, bounded property-list overrides. The serialized result is retained by the protected
/// owner store; reserved identity fields remain subject to the later artifact plan validator.
public struct M08PropertyListOverride: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let bundleIdentifier: OriginalBundleID
    public let values: [String: M08PropertyListValue]
    public let serializedByteCount: UInt64
    let structuralNodeCount: UInt64
    let semanticByteCount: UInt64

    public init(bundleIdentifier: OriginalBundleID, values: [String: M08PropertyListValue]) throws {
        guard M08Settings.isValidBundleIdentifier(bundleIdentifier.rawValue),
              UInt64(values.count) <= ArchivePolicy.maximumEntries else {
            throw M08SettingsFailure.invalid()
        }
        let usage = try M08PropertyListValue.dictionary(values).validateResourceBounds()
        let object = try M08PropertyListValue.dictionary(values).foundationValue(depth: 1)
        guard PropertyListSerialization.propertyList(object, isValidFor: .binary) else {
            throw M08SettingsFailure.invalid()
        }
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        guard UInt64(data.count) <= M08Settings.maximumPropertyListSerializedBytes else {
            throw M08SettingsFailure.invalid()
        }
        self.bundleIdentifier = bundleIdentifier
        self.values = values
        serializedByteCount = UInt64(data.count)
        structuralNodeCount = usage.structuralNodes
        semanticByteCount = usage.semanticBytes
    }

    public var description: String { "M08PropertyListOverride(<redacted>)" }
    public var debugDescription: String { description }
}

/// SET-130 retains a reference to protected PNG metadata. The reference is not proof that current
/// protected bytes exist, match the digest, decode as PNG, or are authorized for a signing effect.
/// Those checks belong to the later artifact owner at the point of use.
public struct M08AlternateIconOverride: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let protectedPNG: ArtifactRef?
    public let targetBundleIdentifier: EffectiveBundleID?
    public let pixelWidth: UInt32?
    public let pixelHeight: UInt32?

    public var hasProtectedPNGReference: Bool { protectedPNG != nil }

    public init(
        protectedPNG: ArtifactRef? = nil,
        targetBundleIdentifier: EffectiveBundleID? = nil,
        pixelWidth: UInt32? = nil,
        pixelHeight: UInt32? = nil
    ) throws {
        var validatedTargetBundleIdentifier = targetBundleIdentifier
        if let protectedPNG {
            guard protectedPNG.id.kind.rawValue == "png",
                  protectedPNG.byteCount <= M08Settings.maximumAlternateIconBytes,
                  protectedPNG.manifestID != nil,
                  let targetBundleIdentifier = validatedTargetBundleIdentifier,
                  M08Settings.isValidBundleIdentifier(targetBundleIdentifier.rawValue),
                  let pixelWidth, let pixelHeight,
                  (1...M08Settings.maximumAlternateIconDimension).contains(pixelWidth),
                  (1...M08Settings.maximumAlternateIconDimension).contains(pixelHeight) else {
                throw M08SettingsFailure.invalid()
            }
            validatedTargetBundleIdentifier = targetBundleIdentifier
        } else if targetBundleIdentifier != nil || pixelWidth != nil || pixelHeight != nil {
            throw M08SettingsFailure.invalid()
        }
        self.protectedPNG = protectedPNG
        self.targetBundleIdentifier = validatedTargetBundleIdentifier
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var description: String { "M08AlternateIconOverride(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M08ApplicationConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let schemaVersion: UInt32
    public let propertyListOverrides: [M08PropertyListOverride]?
    public let propertyListSerializedByteCount: UInt64?
    public let alternateIcon: M08AlternateIconOverride

    public init(
        scope: SettingScope,
        revision: ConfigurationRevision,
        schemaVersion: UInt32 = 1,
        propertyListOverrides: [M08PropertyListOverride]? = nil,
        alternateIcon: M08AlternateIconOverride? = nil
    ) throws {
        guard scope.kind == .application,
              schemaVersion == 1,
              (scope.identity.appID != nil),
              scope.providerID == nil,
              UInt64(propertyListOverrides?.count ?? 0) <= ArchivePolicy.maximumEntries,
              propertyListOverrides.map({ Set($0.map(\.bundleIdentifier)).count == $0.count }) ?? true else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        let serializedPropertyListByteCount: UInt64?
        if let propertyListOverrides {
            let count = try Self.serializedPropertyListOverridesByteCount(for: propertyListOverrides)
            guard count <= M08Settings.maximumPropertyListSerializedBytes else {
                throw M08SettingsFailure.invalid(scope: scope)
            }
            serializedPropertyListByteCount = count
        } else {
            serializedPropertyListByteCount = nil
        }
        if let icon = alternateIcon, icon.protectedPNG != nil {
            guard case .installed(let installedKey)? = scope.identity.appID,
                  installedKey.effectiveBundleID == icon.targetBundleIdentifier else {
                throw M08SettingsFailure.stale(scope: scope)
            }
        }
        self.scope = scope
        self.revision = revision
        self.schemaVersion = schemaVersion
        propertyListSerializedByteCount = serializedPropertyListByteCount
        self.propertyListOverrides = propertyListOverrides?.sorted {
            $0.bundleIdentifier.rawValue < $1.bundleIdentifier.rawValue
        }
        self.alternateIcon = try alternateIcon ?? M08AlternateIconOverride()
    }

    /// Measures the complete SET-127 Bundle ID → plist map after aggregate structural and
    /// semantic preflight. Exposed internally so tests can exercise the exact serialized boundary.
    static func serializedPropertyListOverridesByteCount(
        for overrides: [M08PropertyListOverride]
    ) throws -> UInt64 {
        guard UInt64(overrides.count) <= ArchivePolicy.maximumEntries,
              Set(overrides.map(\.bundleIdentifier)).count == overrides.count else {
            throw M08SettingsFailure.invalid()
        }

        var structuralNodes: UInt64 = 1 // Aggregate Bundle ID map.
        var semanticBytes: UInt64 = UInt64(MemoryLayout<UInt64>.size)
        for override in overrides {
            guard M08Settings.isValidBundleIdentifier(override.bundleIdentifier.rawValue) else {
                throw M08SettingsFailure.invalid()
            }
            let (itemNodes, nodeOverflow) = override.structuralNodeCount.addingReportingOverflow(1)
            let (nextNodes, totalNodeOverflow) = structuralNodes.addingReportingOverflow(itemNodes)
            guard !nodeOverflow, !totalNodeOverflow, nextNodes <= ArchivePolicy.maximumEntries else {
                throw M08SettingsFailure.invalid()
            }
            structuralNodes = nextNodes
            try M08Settings.addSemanticBytes(
                UInt64(override.bundleIdentifier.rawValue.utf8.count), to: &semanticBytes
            )
            try M08Settings.addSemanticBytes(override.semanticByteCount, to: &semanticBytes)
        }

        var object: [String: Any] = [:]
        object.reserveCapacity(overrides.count)
        for override in overrides.sorted(by: {
            $0.bundleIdentifier.rawValue.utf8.lexicographicallyPrecedes($1.bundleIdentifier.rawValue.utf8)
        }) {
            object[override.bundleIdentifier.rawValue] = try M08PropertyListValue.dictionary(override.values)
                .foundationValue(depth: 1)
        }
        guard PropertyListSerialization.propertyList(object, isValidFor: .binary) else {
            throw M08SettingsFailure.invalid()
        }
        let data = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        return UInt64(data.count)
    }

    public var description: String { "M08ApplicationConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M08ApplicationConfigurationSourceSchema: Hashable, Sendable {
    case version(UInt32)
}

public enum M08LegacyApplicationSettingValue: Hashable, Sendable {
    case propertyListOverrides([M08PropertyListOverride])
    case protectedPNG(
        ArtifactRef,
        targetBundleIdentifier: EffectiveBundleID,
        pixelWidth: UInt32,
        pixelHeight: UInt32
    )
    case boolean(Bool)
    case opaque(SettingValue)
}

public struct M08LegacyApplicationSettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: M08LegacyApplicationSettingValue
    public let sourceScopeProvenance: SettingScope

    public init(key: String, value: M08LegacyApplicationSettingValue, sourceScopeProvenance: SettingScope) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M08SettingsFailure.invalid(scope: sourceScopeProvenance)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M08LegacyApplicationSettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M08ApplicationConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let configuration: M08ApplicationConfiguration
    public let unconsumedLegacyEntries: [M08LegacyApplicationSettingEntry]

    fileprivate init(configuration: M08ApplicationConfiguration, unconsumed: [M08LegacyApplicationSettingEntry]) {
        self.configuration = configuration
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M08ApplicationConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M08Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let maximumPropertyListSerializedBytes: UInt64 = 1_048_576
    public static let maximumPropertyListNestingDepth = 64
    public static let maximumAlternateIconBytes: UInt64 = 16 * 1_024 * 1_024
    public static let maximumAlternateIconDimension: UInt32 = 4_096

    public static let set039 = "SET-039"
    public static let set044 = "SET-044"
    public static let set048 = "SET-048"
    public static let set049 = "SET-049"
    public static let set051 = "SET-051"
    public static let set052 = "SET-052"
    public static let set082 = "SET-082"
    public static let set083 = "SET-083"
    public static let set084 = "SET-084"
    public static let set085 = "SET-085"
    public static let set086 = "SET-086"
    public static let set087 = "SET-087"
    public static let set127 = "SET-127"
    public static let set130 = "SET-130"

    public static let customizeInfoPlistLegacyAlias = "customizeInfoPlist"
    public static let customizeAppIconLegacyAlias = "customizeAppIcon"
    public static let customizeAppExtensionsLegacyAlias = "customizeAppExtensions"
    public static let appImportSourceModeLegacyAlias = "appImportSourceMode"
    public static let preferResignedIPALegacyAlias = "preferResignedIPA"
    public static let exportResignedAppLegacyAlias = "isExportResignedAppEnabled"
    public static let bundleIDVerificationLegacyAlias = "isBundleIDVerificationEnabled"
    public static let iOSVersionVerificationLegacyAlias = "isiOSVersionVerificationEnabled"
    public static let appVersionVerificationLegacyAlias = "isAppVersionVerificationEnabled"
    public static let checksumVerificationLegacyAlias = "isChecksumVerificationEnabled"
    public static let fileSizeVerificationLegacyAlias = "isFileSizeVerificationEnabled"
    public static let appVerificationDisabledLegacyAlias = "appVerificationDisabled"
    public static let propertyListOverridesLegacyAlias = "customInfoPlistByBundleID"
    public static let alternateIconLegacyAlias = "alternateIconURL"
    public static let hasAlternateIconLegacyAlias = "hasAlternateIcon"

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        let extensions = try M08AppExtensionCustomization.allCases.map { try SettingValue(string: $0.rawValue) }
        let importModes = try M08AppImportSourceMode.allCases.map { try SettingValue(string: $0.rawValue) }

        return [
            try descriptor("SET-039", alias: customizeInfoPlistLegacyAlias, defaultValue: false, values: booleans),
            try descriptor("SET-044", alias: customizeAppIconLegacyAlias, defaultValue: false, values: booleans),
            try SettingDescriptor(
                id: SettingID("SET-048"), valueKind: .string,
                upstreamDefault: .value(try SettingValue(string: M08AppExtensionCustomization.promptUser.rawValue)),
                allowedValues: extensions, aliases: [customizeAppExtensionsLegacyAlias],
                businessOwner: .artifacts, scopes: [.global], migration: .explicitAliasMapping,
                effect: .nextOperation, transition: .none
            ),
            try SettingDescriptor(
                id: SettingID("SET-049"), valueKind: .string,
                upstreamDefault: .value(try SettingValue(string: M08AppImportSourceMode.prompt.rawValue)),
                allowedValues: importModes, aliases: [appImportSourceModeLegacyAlias],
                businessOwner: .artifacts, scopes: [.global], migration: .explicitAliasMapping,
                effect: .nextOperation, transition: .none
            ),
            try descriptor("SET-051", alias: preferResignedIPALegacyAlias, defaultValue: true, values: booleans),
            try descriptor("SET-052", alias: exportResignedAppLegacyAlias, defaultValue: false, values: booleans),
            try descriptor("SET-082", alias: bundleIDVerificationLegacyAlias, defaultValue: true, values: booleans),
            try descriptor("SET-083", alias: iOSVersionVerificationLegacyAlias, defaultValue: true, values: booleans),
            try descriptor("SET-084", alias: appVersionVerificationLegacyAlias, defaultValue: true, values: booleans),
            try descriptor("SET-085", alias: checksumVerificationLegacyAlias, defaultValue: true, values: booleans),
            try descriptor(
                "SET-086", alias: fileSizeVerificationLegacyAlias, defaultValue: false, values: booleans,
                materializeDefaultInSnapshot: false,
                presenceSensitiveScopes: [.global]
            ),
            try descriptor("SET-087", alias: appVerificationDisabledLegacyAlias, defaultValue: false, values: booleans)
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    public static func applicationSettingDescriptors() throws -> [M08ApplicationSettingDescriptor] {
        [
            try M08ApplicationSettingDescriptor(
                id: set127,
                aliases: [propertyListOverridesLegacyAlias],
                kind: .propertyListDictionary,
                defaultValue: .absent
            ),
            try M08ApplicationSettingDescriptor(
                id: set130,
                aliases: [alternateIconLegacyAlias, hasAlternateIconLegacyAlias],
                kind: .protectedPNGAndBoolean,
                defaultValue: .absentAndDisabled
            )
        ]
    }

    /// Uses only M02's complete-snapshot validation boundary. Raw ConfigSnapshot constructors are
    /// internal, and the M08 projection initializer is not public.
    public static func loadGlobalConfiguration(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M08GlobalConfiguration {
        if Task.isCancelled { throw M08SettingsFailure.cancelled(scope: expectedScope) }
        guard expectedScope.kind == .global else { throw M08SettingsFailure.invalid(scope: expectedScope) }
        let snapshot = try await configuration.snapshot(expectedScope)
        if Task.isCancelled { throw M08SettingsFailure.cancelled(scope: expectedScope) }
        return try M08GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    public static func migrateConfiguration(
        sourceSchema: M08ConfigurationSourceSchema,
        targetScope: SettingScope,
        entries: [M08LegacySettingEntry]
    ) throws -> M08ConfigurationMigration {
        guard targetScope.kind == .global else { throw M08SettingsFailure.invalid(scope: targetScope) }
        switch sourceSchema {
        case .unversionedUserDefaults:
            break
        case .version(let version):
            guard version == configurationSchemaVersion else { throw M08SettingsFailure.invalid(scope: targetScope) }
        }
        try validateLegacyResources(entries, scope: targetScope)

        let aliases = Dictionary(uniqueKeysWithValues: try configurationDescriptors().flatMap { descriptor in
            descriptor.aliases.map { ($0, descriptor) }
        })
        var recognized: [SettingID: M08LegacySettingEntry] = [:]
        var unconsumed: [M08LegacySettingEntry] = []
        var seenKeys = Set<String>()
        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M08SettingsFailure.invalid(scope: targetScope)
            }
            if let provenance = entry.sourceScopeProvenance, provenance != targetScope {
                throw M08SettingsFailure.stale(scope: targetScope)
            }
            guard let descriptor = aliases[entry.key] else {
                unconsumed.append(entry)
                continue
            }
            guard recognized[descriptor.id] == nil else { throw M08SettingsFailure.invalid(scope: targetScope) }
            recognized[descriptor.id] = entry
        }

        let descriptors = try configurationDescriptors()
        var settings: [ConfigurationSetting] = []
        for descriptor in descriptors {
            guard let entry = recognized[descriptor.id] else { continue }
            let migrated: SettingValue
            if descriptor.id.rawValue == set048 {
                guard let raw = entry.value.stringValue else { throw M08SettingsFailure.invalid(scope: targetScope) }
                migrated = try SettingValue(string: M08AppExtensionCustomization(rawValue: raw)?.rawValue
                    ?? M08AppExtensionCustomization.promptUser.rawValue)
            } else if descriptor.id.rawValue == set049 {
                guard let raw = entry.value.stringValue else { throw M08SettingsFailure.invalid(scope: targetScope) }
                migrated = try SettingValue(string: M08AppImportSourceMode(rawValue: raw)?.rawValue
                    ?? M08AppImportSourceMode.prompt.rawValue)
            } else {
                guard entry.value.kind == descriptor.valueKind,
                      (try? descriptor.normalizedValue(entry.value)) == entry.value,
                      descriptor.definition.allowedValues?.contains(entry.value) ?? true else {
                    throw M08SettingsFailure.invalid(scope: targetScope)
                }
                migrated = entry.value
            }
            settings.append(ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: targetScope),
                value: migrated,
                businessOwner: .artifacts
            ))
        }
        return M08ConfigurationMigration(scope: targetScope, settings: settings, unconsumed: unconsumed)
    }

    public static func migrateApplicationConfiguration(
        sourceSchema: M08ApplicationConfigurationSourceSchema,
        targetScope: SettingScope,
        revision: ConfigurationRevision,
        entries: [M08LegacyApplicationSettingEntry]
    ) throws -> M08ApplicationConfigurationMigration {
        guard targetScope.kind == .application else { throw M08SettingsFailure.invalid(scope: targetScope) }
        if case .version(let version) = sourceSchema, version != 1 {
            throw M08SettingsFailure.invalid(scope: targetScope)
        }
        try validateLegacyApplicationResources(entries, scope: targetScope)

        var seen = Set<String>()
        var plist: [M08PropertyListOverride]?
        var iconOverride: M08AlternateIconOverride?
        var iconEnabled: Bool?
        var unconsumed: [M08LegacyApplicationSettingEntry] = []
        for entry in entries {
            guard seen.insert(entry.key.lowercased()).inserted else {
                throw M08SettingsFailure.invalid(scope: targetScope)
            }
            guard entry.sourceScopeProvenance == targetScope else {
                throw M08SettingsFailure.stale(scope: targetScope)
            }
            switch entry.key {
            case propertyListOverridesLegacyAlias:
                guard case .propertyListOverrides(let value) = entry.value, plist == nil else {
                    throw M08SettingsFailure.invalid(scope: targetScope)
                }
                plist = value
            case alternateIconLegacyAlias:
                guard case .protectedPNG(
                    let reference,
                    let targetBundleIdentifier,
                    let pixelWidth,
                    let pixelHeight
                ) = entry.value, iconOverride == nil else {
                    throw M08SettingsFailure.invalid(scope: targetScope)
                }
                iconOverride = try M08AlternateIconOverride(
                    protectedPNG: reference,
                    targetBundleIdentifier: targetBundleIdentifier,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight
                )
            case hasAlternateIconLegacyAlias:
                guard case .boolean(let value) = entry.value, iconEnabled == nil else {
                    throw M08SettingsFailure.invalid(scope: targetScope)
                }
                iconEnabled = value
            default:
                unconsumed.append(entry)
            }
        }
        // The legacy flag is checked only for representation consistency; reference presence is
        // not current protected-file or signing-stage authority.
        guard iconEnabled == nil || iconEnabled == (iconOverride?.hasProtectedPNGReference ?? false) else {
            throw M08SettingsFailure.invalid(scope: targetScope)
        }
        let configuration = try M08ApplicationConfiguration(
            scope: targetScope,
            revision: revision,
            propertyListOverrides: plist,
            alternateIcon: iconOverride
        )
        return M08ApplicationConfigurationMigration(configuration: configuration, unconsumed: unconsumed)
    }

    private static func descriptor(
        _ id: String,
        alias: String,
        defaultValue: Bool,
        values: [SettingValue],
        materializeDefaultInSnapshot: Bool = true,
        presenceSensitiveScopes: Set<SettingScopeKind> = []
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: SettingID(id), valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: defaultValue)),
            materializeDefaultInSnapshot: materializeDefaultInSnapshot,
            allowedValues: values, aliases: [alias], businessOwner: .artifacts,
            writer: .configuration, scopes: [.global], migration: .explicitAliasMapping,
            effect: .nextOperation, transition: .none, requiresExplicitAuthorization: true,
            presenceSensitiveScopes: presenceSensitiveScopes
        )
    }

    fileprivate static func isValidBundleIdentifier(_ rawValue: String) -> Bool {
        let components = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard rawValue.utf8.count <= 255, components.count >= 2 else { return false }
        return components.allSatisfy { component in
            !component.isEmpty && component.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 95
            }
        }
    }

    private static func validateLegacyResources(_ entries: [M08LegacySettingEntry], scope: SettingScope) throws {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        var total = 0
        for entry in entries {
            let provenanceBytes = entry.sourceScopeProvenance.map {
                $0.identity.installationID.rawValue.uuidString.utf8.count
            } ?? 0
            let (entryBytes, overflowA) = entry.key.utf8.count.addingReportingOverflow(entry.value.boundedUTF8ByteCount)
            let (withProvenance, overflowB) = entryBytes.addingReportingOverflow(provenanceBytes)
            let (next, overflowC) = total.addingReportingOverflow(withProvenance)
            guard !overflowA, !overflowB, !overflowC,
                  next <= ConfigSnapshot.maximumCompatibilityBytes else {
                throw M08SettingsFailure.invalid(scope: scope)
            }
            total = next
        }
    }

    private static func validateLegacyApplicationResources(
        _ entries: [M08LegacyApplicationSettingEntry],
        scope: SettingScope
    ) throws {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        var retainedBytes: UInt64 = 0
        try add(try applicationScopeByteCount(scope), to: &retainedBytes, scope: scope)
        var compatibilityBytes: UInt64 = 0
        let recognizedAliases = Set([
            propertyListOverridesLegacyAlias,
            alternateIconLegacyAlias,
            hasAlternateIconLegacyAlias
        ])
        for entry in entries {
            guard entry.sourceScopeProvenance == scope else { throw M08SettingsFailure.stale(scope: scope) }
            let keyBytes = UInt64(entry.key.utf8.count)
            try add(keyBytes, to: &retainedBytes, scope: scope)
            var valueBytes: UInt64 = 0
            switch entry.value {
            case .propertyListOverrides(let values):
                guard UInt64(values.count) <= ArchivePolicy.maximumEntries else {
                    throw M08SettingsFailure.invalid(scope: scope)
                }
                for item in values {
                    let itemBytes = UInt64(item.bundleIdentifier.rawValue.utf8.count)
                        .addingReportingOverflow(item.serializedByteCount)
                    guard !itemBytes.overflow else { throw M08SettingsFailure.invalid(scope: scope) }
                    try add(itemBytes.partialValue, to: &retainedBytes, scope: scope)
                    let (nextValueBytes, overflow) = valueBytes.addingReportingOverflow(itemBytes.partialValue)
                    guard !overflow else { throw M08SettingsFailure.invalid(scope: scope) }
                    valueBytes = nextValueBytes
                }
            case .protectedPNG(let reference, let targetBundleIdentifier, _, _):
                guard reference.byteCount <= maximumAlternateIconBytes else {
                    throw M08SettingsFailure.invalid(scope: scope)
                }
                let referenceBytes = try referenceRetainedByteCount(reference)
                let targetBytes = UInt64(targetBundleIdentifier.rawValue.utf8.count)
                let (combined, overflow) = referenceBytes.addingReportingOverflow(targetBytes)
                guard !overflow else { throw M08SettingsFailure.invalid(scope: scope) }
                try add(combined, to: &retainedBytes, scope: scope)
                valueBytes = combined
            case .boolean:
                try add(1, to: &retainedBytes, scope: scope)
                valueBytes = 1
            case .opaque(let value):
                valueBytes = UInt64(value.boundedUTF8ByteCount)
                try add(valueBytes, to: &retainedBytes, scope: scope)
            }
            if !recognizedAliases.contains(entry.key) {
                let scopeBytes = try applicationScopeByteCount(entry.sourceScopeProvenance)
                let sum1 = keyBytes.addingReportingOverflow(valueBytes)
                let sum2 = sum1.partialValue.addingReportingOverflow(scopeBytes)
                let sum3 = compatibilityBytes.addingReportingOverflow(sum2.partialValue)
                guard !sum1.overflow, !sum2.overflow, !sum3.overflow,
                      sum3.partialValue <= ConfigSnapshot.maximumCompatibilityBytes else {
                    throw M08SettingsFailure.invalid(scope: scope)
                }
                compatibilityBytes = sum3.partialValue
            }
        }
    }

    private static func referenceRetainedByteCount(_ reference: ArtifactRef) throws -> UInt64 {
        guard reference.byteCount <= maximumAlternateIconBytes else {
            throw M08SettingsFailure.invalid()
        }
        let manifestBytes = reference.manifestID.map { $0.digest.bytes.count } ?? 0
        let components = [
            reference.byteCount,
            UInt64(reference.id.digest.digest.bytes.count),
            UInt64(reference.id.kind.rawValue.utf8.count),
            UInt64(reference.storageReferenceID.uuidString.utf8.count),
            UInt64(manifestBytes)
        ]
        var total: UInt64 = 0
        for component in components {
            let (next, overflow) = total.addingReportingOverflow(component)
            guard !overflow else { throw M08SettingsFailure.invalid() }
            total = next
        }
        return total
    }

    private static func applicationScopeByteCount(_ scope: SettingScope) throws -> UInt64 {
        let identity = scope.identity
        let identifiers = [
            identity.installationID.rawValue.uuidString,
            identity.accountID?.rawValue.uuidString,
            identity.teamID?.rawValue,
            identity.deviceID?.rawValue.uuidString,
            identity.sourceID?.rawValue.uuidString
        ].compactMap { $0 }
        var count: UInt64 = 0
        for identifier in identifiers {
            let (next, overflow) = count.addingReportingOverflow(UInt64(identifier.utf8.count))
            guard !overflow else { throw M08SettingsFailure.invalid(scope: scope) }
            count = next
        }
        if let appID = identity.appID {
            let appIdentifiers: [String]
            switch appID {
            case .installed(let key):
                appIdentifiers = [key.deviceID.rawValue.uuidString, key.effectiveBundleID.rawValue]
            case .catalog(let key):
                appIdentifiers = [key.sourceID.rawValue.uuidString, key.originalBundleID.rawValue]
            case .portal(let key):
                appIdentifiers = [
                    key.accountTeam.accountID.rawValue.uuidString,
                    key.accountTeam.appleTeamID.rawValue,
                    key.resourceID.rawValue
                ]
            }
            for identifier in appIdentifiers {
                let (next, overflow) = count.addingReportingOverflow(UInt64(identifier.utf8.count))
                guard !overflow else { throw M08SettingsFailure.invalid(scope: scope) }
                count = next
            }
        }
        return count
    }

    fileprivate static func addSemanticBytes(_ amount: UInt64, to total: inout UInt64) throws {
        let (next, overflow) = total.addingReportingOverflow(amount)
        guard !overflow, next <= maximumPropertyListSerializedBytes else {
            throw M08SettingsFailure.invalid()
        }
        total = next
    }

    private static func add(_ amount: UInt64, to total: inout UInt64, scope: SettingScope) throws {
        let (next, overflow) = total.addingReportingOverflow(amount)
        guard !overflow, next <= ArchivePolicy.maximumExpandedBytes else {
            throw M08SettingsFailure.invalid(scope: scope)
        }
        total = next
    }
}
