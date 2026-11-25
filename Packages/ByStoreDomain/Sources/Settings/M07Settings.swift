import Foundation

private enum M07SettingsFailure {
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

    static func stale(scope: SettingScope? = nil) -> Failure {
        make(.staleGeneration, retry: .newAttempt, scope: scope)
    }

    static func unavailable(scope: SettingScope? = nil) -> Failure {
        make(.unavailable, retry: .userAction, recovery: .chooseSupportedCapability, scope: scope)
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

public enum M07SettingStorage: String, CaseIterable, Hashable, Sendable {
    case protectedCFGv1JSON
    case ownerDatabase
    case ownerDatabaseAndProtectedFiles
    case sessionMemory
}

public enum M07SettingPrivacy: String, CaseIterable, Hashable, Sendable {
    case privateMetadata
    case integritySensitive
}

public enum M07SettingEffect: String, CaseIterable, Hashable, Sendable {
    case nextOperation
    case ownerManaged
    case session
}

public enum M07SettingMigration: String, CaseIterable, Hashable, Sendable {
    case cfgV1ExactAliasAndType
    case ownerV1RevalidateOrReconstruct
    case none
}

/// Supplementary accepted-contract metadata for the four M02-owned M07 preferences.
public struct M07GlobalSettingContract: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let descriptor: SettingDescriptor
    public let storage: M07SettingStorage
    public let privacy: M07SettingPrivacy
    public let authorizedConsumer: ConfigurationModule
    public let migration: M07SettingMigration

    fileprivate init(_ descriptor: SettingDescriptor) {
        self.descriptor = descriptor
        storage = .protectedCFGv1JSON
        privacy = .privateMetadata
        authorizedConsumer = .provisioning
        migration = .cfgV1ExactAliasAndType
    }

    public var description: String { "M07GlobalSettingContract(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M07ApplicationSettingKind: String, CaseIterable, Hashable, Sendable {
    case profileAssignments
    case optionalBundleIdentifier
    case boolean
    case entitlementOverrides
    case protectedProfileOverrides
}

public enum M07ApplicationSettingDefault: String, CaseIterable, Hashable, Sendable {
    case emptyMap
    case absent
    case falseValue
}

/// Owner-managed app settings deliberately do not conform to SettingDescriptor and cannot enter
/// the installation-global M02 schema or its ChangePlan.
public struct M07ApplicationSettingContract: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let id: SettingID
    public let legacyAliases: [String]
    public let kind: M07ApplicationSettingKind
    public let defaultValue: M07ApplicationSettingDefault
    public let businessOwner: ConfigurationModule
    public let writer: ConfigurationModule
    public let scope: SettingScopeKind
    public let storage: M07SettingStorage
    public let privacy: M07SettingPrivacy
    public let migration: M07SettingMigration
    public let effect: M07SettingEffect
    public let transition: ConfigurationTransitionRequirement

    fileprivate init(
        id: String,
        aliases: [String],
        kind: M07ApplicationSettingKind,
        defaultValue: M07ApplicationSettingDefault,
        storage: M07SettingStorage,
        migration: M07SettingMigration,
        effect: M07SettingEffect
    ) throws {
        guard Set(aliases).count == aliases.count,
              aliases.allSatisfy({ !$0.isEmpty && $0.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes }) else {
            throw M07SettingsFailure.invalid()
        }
        self.id = try SettingID(id)
        legacyAliases = aliases.sorted()
        self.kind = kind
        self.defaultValue = defaultValue
        businessOwner = .provisioning
        writer = .provisioning
        scope = .application
        self.storage = storage
        privacy = storage == .ownerDatabaseAndProtectedFiles ? .integritySensitive : .privateMetadata
        self.migration = migration
        self.effect = effect
        transition = .none
    }

    public var description: String { "M07ApplicationSettingContract(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M07ConfigurationSourceSchema: Hashable, Sendable {
    case unversionedUserDefaults
    case version(UInt32)
}

public struct M07LegacySettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: SettingValue
    public let sourceScopeProvenance: SettingScope?

    public init(key: String, value: SettingValue, sourceScopeProvenance: SettingScope? = nil) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M07SettingsFailure.invalid(scope: sourceScopeProvenance)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M07LegacySettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M07ConfigurationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let schemaVersion: UInt32
    public let scope: SettingScope
    public let settings: [ConfigurationSetting]
    public let unconsumedLegacyEntries: [M07LegacySettingEntry]

    fileprivate init(scope: SettingScope, settings: [ConfigurationSetting], unconsumed: [M07LegacySettingEntry]) {
        schemaVersion = M07Settings.configurationSchemaVersion
        self.scope = scope
        self.settings = settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M07ConfigurationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable installation-global M07 preferences read only through M02's complete-snapshot port.
/// These are requests for a later provisioning operation, not profile or entitlement authority.
public struct M07GlobalConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let scope: SettingScope
    public let snapshotID: ConfigSnapshotID
    public let revision: ConfigurationRevision
    public let schemaVersion: UInt32
    public let requestedEntitlementCustomization: Bool
    public let requestedCustomBundleIdentifier: Bool
    public let requestedCustomProvisioningProfile: Bool
    public let requestedAppGroupIDAutoFix: Bool

    init(snapshot: ConfigSnapshot, expectedScope: SettingScope, expectedRevision: ConfigurationRevision) throws {
        guard expectedScope.kind == .global else { throw M07SettingsFailure.invalid(scope: expectedScope) }
        guard snapshot.scope == expectedScope,
              snapshot.schemaVersion == M07Settings.configurationSchemaVersion,
              snapshot.revision == expectedRevision else {
            throw M07SettingsFailure.stale(scope: expectedScope)
        }
        let registry = try M07Settings.configurationRegistry()
        requestedEntitlementCustomization = try Self.boolean(M07Settings.set041, in: snapshot, scope: expectedScope, registry: registry)
        requestedCustomBundleIdentifier = try Self.boolean(M07Settings.set043, in: snapshot, scope: expectedScope, registry: registry)
        requestedCustomProvisioningProfile = try Self.boolean(M07Settings.set045, in: snapshot, scope: expectedScope, registry: registry)
        requestedAppGroupIDAutoFix = try Self.boolean(M07Settings.set050, in: snapshot, scope: expectedScope, registry: registry)
        scope = expectedScope
        snapshotID = snapshot.id
        revision = snapshot.revision
        schemaVersion = snapshot.schemaVersion
    }

    /// The free-team requirement affects policy only after a caller has revalidated the exact
    /// membership revision in the current operation. Unknown membership remains unresolved.
    public func appGroupIDFixPolicy(
        membership: TeamMembershipSnapshot,
        expectedMembership: TeamMembershipReference
    ) throws -> M07AppGroupIDFixPolicy {
        guard membership.reference == expectedMembership else {
            throw M07SettingsFailure.stale()
        }
        switch membership.program {
        case .free: return .requiredByFreeTeamPolicy
        case .paid: return .requested(requestedAppGroupIDAutoFix)
        case .unknown: return .requiresCurrentTeamClassification
        }
    }

    public var description: String { "M07GlobalConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    private static func boolean(
        _ rawID: String,
        in snapshot: ConfigSnapshot,
        scope: SettingScope,
        registry: SettingDescriptorRegistry
    ) throws -> Bool {
        let id = try SettingID(rawID)
        guard let descriptor = registry.descriptor(for: id) else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        guard let setting = snapshot.setting(id) else {
            guard case .value(let defaultValue) = descriptor.effectiveDefault,
                  let value = defaultValue.booleanValue else {
                throw M07SettingsFailure.invalid(scope: scope)
            }
            return value
        }
        guard setting.identity.scope == scope,
              setting.businessOwner == descriptor.businessOwner,
              descriptor.definition.accepts(SettingChange(identity: setting.identity, action: .set(setting.value))) == nil,
              let value = setting.value.booleanValue else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        return value
    }
}

public enum M07AppGroupIDFixPolicy: Hashable, Sendable {
    case requiredByFreeTeamPolicy
    case requested(Bool)
    case requiresCurrentTeamClassification
}

public enum M07MainProfileCompatibilityEvidence {
    /// This evidence only permits importing a requested preference. It is bound to the M07
    /// application scope, exact profile-plan revision, target paths and profile-set revision. It is
    /// not profile authorization; M07 must revalidate current device/team/certificate/bundle/expiry
    /// and profile bytes at use.
    public struct Evidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let applicationScope: SettingScope
        public let planRevision: ProfilePlanDigest
        public let profileSetRevision: UInt64
        public let targetPaths: [BundleRelativePath]
        public let commonProfileID: ProfileID

        fileprivate init(
            applicationScope: SettingScope,
            planRevision: ProfilePlanDigest,
            profileSetRevision: UInt64,
            targetPaths: [BundleRelativePath],
            commonProfileID: ProfileID
        ) {
            self.applicationScope = applicationScope
            self.planRevision = planRevision
            self.profileSetRevision = profileSetRevision
            self.targetPaths = targetPaths.sorted { $0.rawValue < $1.rawValue }
            self.commonProfileID = commonProfileID
        }

        public var description: String { "M07MainProfileCompatibilityEvidence(<redacted>)" }
        public var debugDescription: String { description }
    }

    public static func evaluate(
        expectedApplicationScope: SettingScope,
        expectedPlanRevision: ProfilePlanDigest,
        expectedTargets: [BundleTarget],
        validation: ProfileValidation
    ) throws -> Evidence {
        let expectedPaths = Set(expectedTargets.map(\.path))
        guard M07ApplicationConfiguration.isApplicationScope(expectedApplicationScope),
              !expectedTargets.isEmpty,
              expectedTargets.count <= ProvisionRequest.maximumTargets,
              expectedTargets.filter({ $0.kind == .application }).count == 1,
              Set(expectedPaths).count == expectedTargets.count,
              validation.planRevision == expectedPlanRevision,
              validation.isAuthorized,
              Set(validation.targets.map(\.targetPath)) == expectedPaths,
              let application = expectedTargets.first(where: { $0.kind == .application }),
              let appProfileID = validation.targets.first(where: { $0.targetPath == application.path })?.profileID,
              validation.targets.allSatisfy({ $0.profileID == appProfileID && $0.isAuthorized }) else {
            throw M07SettingsFailure.unavailable()
        }
        return Evidence(
            applicationScope: expectedApplicationScope,
            planRevision: expectedPlanRevision,
            profileSetRevision: validation.profileSetRevision,
            targetPaths: Array(expectedPaths),
            commonProfileID: appProfileID
        )
    }
}

public struct M07ProfileAssignment: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let bundleIdentifier: EffectiveBundleID
    public let profileUUID: UUID

    public init(bundleIdentifier: EffectiveBundleID, profileUUID: UUID) throws {
        guard M07Settings.isValidBundleIdentifier(bundleIdentifier.rawValue) else {
            throw M07SettingsFailure.invalid()
        }
        self.bundleIdentifier = bundleIdentifier
        self.profileUUID = profileUUID
    }

    public var description: String { "M07ProfileAssignment(<redacted>)" }
    public var debugDescription: String { description }
}

/// Entitlement values are bounded typed hints. Their presence does not grant a capability;
/// the later profile validator must prove each override is authorized.
public struct M07EntitlementOverride: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let bundleIdentifier: EffectiveBundleID
    public let requestedEntitlements: ProvisioningEntitlements

    public init(bundleIdentifier: EffectiveBundleID, requestedEntitlements: ProvisioningEntitlements) throws {
        guard M07Settings.isValidBundleIdentifier(bundleIdentifier.rawValue) else {
            throw M07SettingsFailure.invalid()
        }
        self.bundleIdentifier = bundleIdentifier
        self.requestedEntitlements = requestedEntitlements
    }

    public var description: String { "M07EntitlementOverride(<redacted>)" }
    public var debugDescription: String { description }
}

/// A reference to protected profile bytes. It is not proof that the bytes remain available,
/// have valid CMS, or are compatible with a current device, team, certificate, or target.
public struct M07ProtectedProfileOverride: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let bundleIdentifier: EffectiveBundleID
    public let protectedProfile: ArtifactRef

    public init(bundleIdentifier: EffectiveBundleID, protectedProfile: ArtifactRef) throws {
        guard M07Settings.isValidBundleIdentifier(bundleIdentifier.rawValue),
              protectedProfile.id.kind.rawValue == "mobileprovision",
              protectedProfile.byteCount <= ArchivePolicy.maximumEntryExpandedBytes else {
            throw M07SettingsFailure.invalid()
        }
        self.bundleIdentifier = bundleIdentifier
        self.protectedProfile = protectedProfile
    }

    public var description: String { "M07ProtectedProfileOverride(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable app-scoped owner values. The five fields are persisted by M07/M17 in production;
/// this Domain contract does not add a store or imply that any reference is current authority.
public struct M07ApplicationConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let schemaVersion: UInt32 = 1
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let schemaVersion: UInt32
    public let assignedProfileHints: [M07ProfileAssignment]
    public let customBundleIdentifier: EffectiveBundleID?
    public let requestsMainProfileReuse: Bool
    /// `nil` means no saved override; an empty collection remains an explicit saved value.
    public let entitlementOverrides: [M07EntitlementOverride]?
    /// `nil` means no saved profile override; an empty collection remains an explicit saved value.
    public let protectedProfileOverrides: [M07ProtectedProfileOverride]?
    public let entitlementSemanticBytes: UInt64

    public init(
        scope: SettingScope,
        revision: ConfigurationRevision,
        schemaVersion: UInt32 = Self.schemaVersion,
        assignedProfileHints: [M07ProfileAssignment] = [],
        customBundleIdentifier: EffectiveBundleID? = nil,
        requestsMainProfileReuse: Bool = false,
        entitlementOverrides: [M07EntitlementOverride]? = nil,
        protectedProfileOverrides: [M07ProtectedProfileOverride]? = nil
    ) throws {
        guard Self.isApplicationScope(scope),
              schemaVersion == Self.schemaVersion,
              assignedProfileHints.count <= ProvisionRequest.maximumOverrides,
              Set(assignedProfileHints.map(\.bundleIdentifier)).count == assignedProfileHints.count,
              customBundleIdentifier.map({ M07Settings.isValidBundleIdentifier($0.rawValue) }) ?? true,
              (entitlementOverrides?.count ?? 0) <= ProvisionRequest.maximumTargets,
              Set(entitlementOverrides?.map(\.bundleIdentifier) ?? []).count == (entitlementOverrides?.count ?? 0),
              (protectedProfileOverrides?.count ?? 0) <= ProvisionRequest.maximumTargets,
              Set(protectedProfileOverrides?.map(\.bundleIdentifier) ?? []).count == (protectedProfileOverrides?.count ?? 0) else {
            throw M07SettingsFailure.invalid(scope: scope)
        }

        let entitlementUsage = try Self.measureEntitlementOverrides(entitlementOverrides ?? [], scope: scope)
        guard entitlementUsage.serializedBytes <= M07Settings.maximumAggregateEntitlementBytes else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        let maximumProfileReferenceBytes = ArchivePolicy.maximumEntryExpandedBytes
        guard (protectedProfileOverrides ?? []).allSatisfy({ $0.protectedProfile.byteCount <= maximumProfileReferenceBytes }) else {
            throw M07SettingsFailure.invalid(scope: scope)
        }

        self.scope = scope
        self.revision = revision
        self.schemaVersion = schemaVersion
        self.assignedProfileHints = assignedProfileHints.sorted {
            $0.bundleIdentifier.rawValue.utf8.lexicographicallyPrecedes($1.bundleIdentifier.rawValue.utf8)
        }
        self.customBundleIdentifier = customBundleIdentifier
        self.requestsMainProfileReuse = requestsMainProfileReuse
        self.entitlementOverrides = entitlementOverrides?.sorted {
            $0.bundleIdentifier.rawValue.utf8.lexicographicallyPrecedes($1.bundleIdentifier.rawValue.utf8)
        }
        self.protectedProfileOverrides = protectedProfileOverrides?.sorted {
            $0.bundleIdentifier.rawValue.utf8.lexicographicallyPrecedes($1.bundleIdentifier.rawValue.utf8)
        }
        entitlementSemanticBytes = entitlementUsage.semanticBytes
    }

    public func profileHint(for bundleIdentifier: EffectiveBundleID) -> UUID? {
        assignedProfileHints.first(where: { $0.bundleIdentifier == bundleIdentifier })?.profileUUID
    }

    public var description: String { "M07ApplicationConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    fileprivate static func isApplicationScope(_ scope: SettingScope) -> Bool {
        guard scope.kind == .application,
              scope.providerID == nil,
              scope.identity.appID != nil else { return false }
        return true
    }

    /// Measures the complete Bundle ID → entitlement plist after bounded structural and
    /// semantic preflight. The same 1 MiB cap used by the SET-127/128 plist family applies
    /// to both retained semantic content and the canonical binary-plist representation.
    static func measureEntitlementOverrides(
        _ overrides: [M07EntitlementOverride],
        scope: SettingScope
    ) throws -> M07EntitlementResourceUsage {
        guard overrides.count <= ProvisionRequest.maximumTargets,
              Set(overrides.map(\.bundleIdentifier)).count == overrides.count else {
            throw M07SettingsFailure.invalid(scope: scope)
        }

        var semanticBytes: UInt64 = UInt64(MemoryLayout<UInt64>.size) // Aggregate root dictionary.
        var structuralNodes: UInt64 = 1

        func add(_ amount: UInt64, to total: inout UInt64, maximum: UInt64) throws {
            let (next, overflow) = total.addingReportingOverflow(amount)
            guard !overflow, next <= maximum else { throw M07SettingsFailure.invalid(scope: scope) }
            total = next
        }

        for override in overrides {
            let bundleBytes = UInt64(override.bundleIdentifier.rawValue.utf8.count)
            // Target key and per-target entitlement dictionary container.
            try add(1, to: &structuralNodes, maximum: ArchivePolicy.maximumEntries)
            try add(1, to: &structuralNodes, maximum: ArchivePolicy.maximumEntries)
            try add(bundleBytes, to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
            try add(UInt64(MemoryLayout<UInt64>.size), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)

            for entry in override.requestedEntitlements.entries {
                // Dictionary key and its value are separate structural nodes.
                try add(2, to: &structuralNodes, maximum: ArchivePolicy.maximumEntries)
                try add(UInt64(entry.key.utf8.count), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)

                switch entry.value {
                case .string(let value):
                    try add(UInt64(value.utf8.count), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
                case .boolean:
                    try add(1, to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
                case .integer:
                    try add(UInt64(MemoryLayout<Int64>.size), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
                case .strings(let values):
                    // Array container and each string element count even when strings are empty
                    // (the value type currently rejects empty strings, but the accounting is
                    // intentionally defined for every element independently).
                    try add(1, to: &structuralNodes, maximum: ArchivePolicy.maximumEntries)
                    try add(UInt64(values.count), to: &structuralNodes, maximum: ArchivePolicy.maximumEntries)
                    try add(UInt64(MemoryLayout<UInt64>.size), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
                    for value in values {
                        try add(UInt64(value.utf8.count), to: &semanticBytes, maximum: M07Settings.maximumAggregateEntitlementBytes)
                    }
                }
            }
        }

        guard M08Settings.maximumPropertyListNestingDepth >= 4 else {
            throw M07SettingsFailure.invalid(scope: scope)
        }

        var propertyList: [String: Any] = [:]
        propertyList.reserveCapacity(overrides.count)
        for override in overrides {
            var values: [String: Any] = [:]
            values.reserveCapacity(override.requestedEntitlements.entries.count)
            for entry in override.requestedEntitlements.entries {
                let value: Any
                switch entry.value {
                case .string(let string): value = string
                case .boolean(let boolean): value = NSNumber(value: boolean)
                case .integer(let integer): value = NSNumber(value: integer)
                case .strings(let strings): value = strings
                }
                values[entry.key] = value
            }
            propertyList[override.bundleIdentifier.rawValue] = values
        }

        guard PropertyListSerialization.propertyList(propertyList, isValidFor: .binary) else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        let encoded: Data
        do {
            encoded = try PropertyListSerialization.data(fromPropertyList: propertyList, format: .binary, options: 0)
        } catch {
            throw M07SettingsFailure.invalid(scope: scope)
        }

        return M07EntitlementResourceUsage(
            semanticBytes: semanticBytes,
            structuralNodes: structuralNodes,
            serializedBytes: UInt64(encoded.count)
        )
    }
}

struct M07EntitlementResourceUsage: Hashable, Sendable {
    let semanticBytes: UInt64
    let structuralNodes: UInt64
    let serializedBytes: UInt64
}

public enum M07ApplicationLegacyValue: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    case profileAssignments([M07ProfileAssignment])
    case optionalBundleIdentifier(String?)
    case boolean(Bool)
    case entitlementOverrides([M07EntitlementOverride])
    case protectedProfileOverrides([M07ProtectedProfileOverride])
    case opaque(SettingValue)

    public var description: String { "M07ApplicationLegacyValue(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M07LegacyApplicationSettingEntry: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let key: String
    public let value: M07ApplicationLegacyValue
    public let sourceScopeProvenance: SettingScope?

    public init(key: String, value: M07ApplicationLegacyValue, sourceScopeProvenance: SettingScope?) throws {
        guard !key.isEmpty,
              key.utf8.count <= ConfigurationCompatibilityEntry.maximumKeyBytes,
              !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw M07SettingsFailure.invalid(scope: sourceScopeProvenance)
        }
        self.key = key
        self.value = value
        self.sourceScopeProvenance = sourceScopeProvenance
    }

    public var description: String { "M07LegacyApplicationSettingEntry(<redacted>)" }
    public var debugDescription: String { description }
}

public enum M07ApplicationSourceSchema: Hashable, Sendable {
    case configurationV1(UInt32)
    case ownerV1(UInt32)
}

public struct M07ApplicationMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let configuration: M07ApplicationConfiguration
    public let unconsumedLegacyEntries: [M07LegacyApplicationSettingEntry]

    fileprivate init(configuration: M07ApplicationConfiguration, unconsumed: [M07LegacyApplicationSettingEntry]) {
        self.configuration = configuration
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M07ApplicationMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M07OwnerStateMigration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let assignedProfileHints: [M07ProfileAssignment]
    public let scope: SettingScope
    public let revision: ConfigurationRevision
    public let unconsumedLegacyEntries: [M07LegacyApplicationSettingEntry]

    fileprivate init(
        assignedProfileHints: [M07ProfileAssignment],
        scope: SettingScope,
        revision: ConfigurationRevision,
        unconsumed: [M07LegacyApplicationSettingEntry]
    ) {
        self.assignedProfileHints = assignedProfileHints.sorted {
            $0.bundleIdentifier.rawValue.utf8.lexicographicallyPrecedes($1.bundleIdentifier.rawValue.utf8)
        }
        self.scope = scope
        self.revision = revision
        unconsumedLegacyEntries = unconsumed.sorted {
            $0.key.utf8.lexicographicallyPrecedes($1.key.utf8)
        }
    }

    public var description: String { "M07OwnerStateMigration(<redacted>)" }
    public var debugDescription: String { description }
}

public struct M07ProvisioningSessionPreferences: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let appendTeamID: Bool
    public let context: FrozenContext

    public init(appendTeamID: Bool = true, context: FrozenContext) {
        self.appendTeamID = appendTeamID
        self.context = context
    }

    public var description: String { "M07ProvisioningSessionPreferences(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen operation inputs keep later preference revisions from changing an accepted operation.
/// They preserve requests only; provisioning authorization remains a separate validation boundary.
/// Identity components present in both the operation context and owner scope must agree. When the
/// context omits an owner-scope component (as account/team operation contexts may omit app identity),
/// the operation-plan builder must bind the captured app scope and owner revision to its exact graph.
public struct M07FrozenProvisioningConfiguration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let global: M07GlobalConfiguration
    public let application: M07ApplicationConfiguration
    public let session: M07ProvisioningSessionPreferences
    public let context: FrozenContext

    public init(
        global: M07GlobalConfiguration,
        application: M07ApplicationConfiguration,
        session: M07ProvisioningSessionPreferences,
        context: FrozenContext,
        expectedApplicationScope: SettingScope
    ) throws {
        guard application.scope == expectedApplicationScope,
              M07ApplicationConfiguration.isApplicationScope(expectedApplicationScope),
              Self.hasNoConflictingIdentity(expectedApplicationScope.identity, context.scope),
              global.scope.identity.installationID == context.scope.installationID,
              application.scope.identity.installationID == context.scope.installationID,
              global.revision == context.configurationRevision,
              session.context == context else {
            throw M07SettingsFailure.stale(scope: expectedApplicationScope)
        }
        self.global = global
        self.application = application
        self.session = session
        self.context = context
    }

    public var description: String { "M07FrozenProvisioningConfiguration(<redacted>)" }
    public var debugDescription: String { description }

    private static func hasNoConflictingIdentity(_ expected: Scope, _ context: Scope) -> Bool {
        func matchesIfKnown<T: Equatable>(_ expectedValue: T?, _ contextValue: T?) -> Bool {
            guard let expectedValue, let contextValue else { return true }
            return expectedValue == contextValue
        }

        return matchesIfKnown(expected.accountID, context.accountID)
            && matchesIfKnown(expected.teamID, context.teamID)
            && matchesIfKnown(expected.deviceID, context.deviceID)
            && matchesIfKnown(expected.appID, context.appID)
            && matchesIfKnown(expected.sourceID, context.sourceID)
    }
}

public enum M07Settings {
    public static let configurationSchemaVersion = SettingSchema.v1Version
    public static let applicationSchemaVersion = M07ApplicationConfiguration.schemaVersion
    /// SET-128 shares the accepted SET-127 property-list aggregate ceiling.
    public static let maximumAggregateEntitlementBytes = M08Settings.maximumPropertyListSerializedBytes

    public static let set041 = "SET-041"
    public static let set043 = "SET-043"
    public static let set045 = "SET-045"
    public static let set050 = "SET-050"
    public static let set110 = "SET-110"
    public static let set125 = "SET-125"
    public static let set126 = "SET-126"
    public static let set128 = "SET-128"
    public static let set129 = "SET-129"
    public static let set131 = "SET-131"

    public static let customizeEntitlementsLegacyAlias = "customizeEntitlements"
    public static let customizeAppIdLegacyAlias = "customizeAppId"
    public static let customizeProvisioningProfileLegacyAlias = "customizeProvisioningProfile"
    public static let autoFixAppGroupIDsLegacyAlias = "autoFixAppGroupIDs"
    public static let assignedAppProvisioningProfilesLegacyAlias = "assignedAppProvisioningProfiles"
    public static let customBundleIdentifierLegacyAlias = "customBundleIdentifier"
    public static let useMainProfileLegacyAlias = "useMainProfile"
    /// No historical string-key source exists for SET-128/129; their CFG-v1 records use IDs.
    public static let customEntitlementsCanonicalKey = set128
    public static let customProfileCanonicalKey = set129

    public static func configurationDescriptors() throws -> [SettingDescriptor] {
        let booleans = [SettingValue(boolean: false), SettingValue(boolean: true)]
        return [
            try globalDescriptor(set041, alias: customizeEntitlementsLegacyAlias, defaultValue: false, values: booleans),
            try globalDescriptor(set043, alias: customizeAppIdLegacyAlias, defaultValue: false, values: booleans),
            try globalDescriptor(set045, alias: customizeProvisioningProfileLegacyAlias, defaultValue: false, values: booleans),
            try globalDescriptor(set050, alias: autoFixAppGroupIDsLegacyAlias, defaultValue: true, values: booleans)
        ]
    }

    public static func configurationRegistry() throws -> SettingDescriptorRegistry {
        try SettingDescriptorRegistry(descriptors: configurationDescriptors())
    }

    public static func configurationSchema() throws -> SettingSchema {
        try SettingSchema(registry: configurationRegistry())
    }

    public static func globalSettingContracts() throws -> [M07GlobalSettingContract] {
        try configurationDescriptors().map(M07GlobalSettingContract.init)
    }

    public static func applicationSettingContracts() throws -> [M07ApplicationSettingContract] {
        [
            try appContract(set110, aliases: [assignedAppProvisioningProfilesLegacyAlias], kind: .profileAssignments,
                            defaultValue: .emptyMap, storage: .ownerDatabase,
                            migration: .ownerV1RevalidateOrReconstruct, effect: .ownerManaged),
            try appContract(set125, aliases: [customBundleIdentifierLegacyAlias], kind: .optionalBundleIdentifier,
                            defaultValue: .absent, storage: .ownerDatabase,
                            migration: .cfgV1ExactAliasAndType, effect: .nextOperation),
            try appContract(set126, aliases: [useMainProfileLegacyAlias], kind: .boolean,
                            defaultValue: .falseValue, storage: .ownerDatabase,
                            migration: .cfgV1ExactAliasAndType, effect: .nextOperation),
            try appContract(set128, aliases: [], kind: .entitlementOverrides,
                            defaultValue: .absent, storage: .ownerDatabaseAndProtectedFiles,
                            migration: .cfgV1ExactAliasAndType, effect: .nextOperation),
            try appContract(set129, aliases: [], kind: .protectedProfileOverrides,
                            defaultValue: .absent, storage: .ownerDatabaseAndProtectedFiles,
                            migration: .cfgV1ExactAliasAndType, effect: .nextOperation)
        ]
    }

    /// Public delivery uses only M02's ConfigurationPort complete-snapshot boundary. No public
    /// initializer accepts a caller-created ConfigSnapshot.
    public static func loadGlobalConfiguration(
        from configuration: any ConfigurationPort,
        expectedScope: SettingScope,
        expectedRevision: ConfigurationRevision
    ) async throws -> M07GlobalConfiguration {
        if Task.isCancelled { throw M07SettingsFailure.cancelled(scope: expectedScope) }
        guard expectedScope.kind == .global else { throw M07SettingsFailure.invalid(scope: expectedScope) }
        let snapshot = try await configuration.snapshot(expectedScope)
        if Task.isCancelled { throw M07SettingsFailure.cancelled(scope: expectedScope) }
        return try M07GlobalConfiguration(
            snapshot: snapshot,
            expectedScope: expectedScope,
            expectedRevision: expectedRevision
        )
    }

    public static func migrateConfiguration(
        sourceSchema: M07ConfigurationSourceSchema,
        targetScope: SettingScope,
        entries: [M07LegacySettingEntry]
    ) throws -> M07ConfigurationMigration {
        guard targetScope.kind == .global else { throw M07SettingsFailure.invalid(scope: targetScope) }
        switch sourceSchema {
        case .unversionedUserDefaults: break
        case .version(let version):
            guard version == configurationSchemaVersion else { throw M07SettingsFailure.invalid(scope: targetScope) }
        }
        try validateGlobalLegacyResources(entries, scope: targetScope)

        let descriptors = try configurationDescriptors()
        var aliasMap: [String: SettingDescriptor] = [:]
        for descriptor in descriptors {
            for alias in descriptor.aliases { aliasMap[alias] = descriptor }
        }
        var seenKeys = Set<String>()
        var recognized = [SettingID: M07LegacySettingEntry]()
        var unconsumed = [M07LegacySettingEntry]()
        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            if let provenance = entry.sourceScopeProvenance, provenance != targetScope {
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            guard let descriptor = aliasMap[entry.key] else {
                unconsumed.append(entry)
                continue
            }
            guard recognized[descriptor.id] == nil,
                  entry.value.kind == descriptor.valueKind,
                  descriptor.definition.allowedValues?.contains(entry.value) ?? true else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            recognized[descriptor.id] = entry
        }
        let settings = descriptors.compactMap { descriptor -> ConfigurationSetting? in
            guard let entry = recognized[descriptor.id] else { return nil }
            return ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: targetScope),
                value: entry.value,
                businessOwner: .provisioning
            )
        }
        return M07ConfigurationMigration(scope: targetScope, settings: settings, unconsumed: unconsumed)
    }

    public static func migrateOwnerState(
        sourceSchema: M07ApplicationSourceSchema,
        targetScope: SettingScope,
        revision: ConfigurationRevision,
        entries: [M07LegacyApplicationSettingEntry]
    ) throws -> M07OwnerStateMigration {
        try validateApplicationSource(sourceSchema, expected: .ownerV1, scope: targetScope)
        try validateOwnerLegacyResources(entries, scope: targetScope)

        var seenKeys = Set<String>()
        var assignments: [M07ProfileAssignment] = []
        var recognized = false
        var unconsumed: [M07LegacyApplicationSettingEntry] = []
        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            guard entry.sourceScopeProvenance == targetScope else {
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            guard entry.key == assignedAppProvisioningProfilesLegacyAlias else {
                guard case .opaque = entry.value else {
                    throw M07SettingsFailure.invalid(scope: targetScope)
                }
                unconsumed.append(entry)
                continue
            }
            guard !recognized, case .profileAssignments(let value) = entry.value else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            recognized = true
            assignments = value
        }
        let validated = try M07ApplicationConfiguration(
            scope: targetScope,
            revision: revision,
            assignedProfileHints: assignments
        )
        return M07OwnerStateMigration(
            assignedProfileHints: validated.assignedProfileHints,
            scope: targetScope,
            revision: revision,
            unconsumed: unconsumed
        )
    }

    public static func migrateApplicationConfiguration(
        sourceSchema: M07ApplicationSourceSchema,
        targetScope: SettingScope,
        revision: ConfigurationRevision,
        entries: [M07LegacyApplicationSettingEntry],
        expectedPlanRevision: ProfilePlanDigest? = nil,
        expectedTargetPaths: [BundleRelativePath]? = nil,
        expectedProfileSetRevision: UInt64? = nil,
        mainProfileCompatibility: M07MainProfileCompatibilityEvidence.Evidence? = nil
    ) throws -> M07ApplicationMigration {
        try validateApplicationSource(sourceSchema, expected: .configurationV1, scope: targetScope)
        try validateOwnerLegacyResources(entries, scope: targetScope)

        var seenKeys = Set<String>()
        var seenSettings = Set<String>()
        var customBundleIdentifier: EffectiveBundleID?
        var useMainProfile = false
        var entitlementOverrides: [M07EntitlementOverride]?
        var profileOverrides: [M07ProtectedProfileOverride]?
        var unconsumed: [M07LegacyApplicationSettingEntry] = []
        var profileReuseWasPresent = false

        for entry in entries {
            guard seenKeys.insert(entry.key.lowercased()).inserted else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            if let provenance = entry.sourceScopeProvenance, provenance != targetScope {
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            if entry.sourceScopeProvenance == nil {
                // Owner-scoped compatibility data cannot be attached to a caller-selected app.
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            guard let settingID = applicationSettingID(for: entry.key) else {
                guard case .opaque = entry.value else {
                    throw M07SettingsFailure.invalid(scope: targetScope)
                }
                unconsumed.append(entry)
                continue
            }
            guard seenSettings.insert(settingID).inserted else {
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
            switch (settingID, entry.value) {
            case (set125, .optionalBundleIdentifier(let rawValue)):
                if let rawValue {
                    guard isValidBundleIdentifier(rawValue) else { throw M07SettingsFailure.invalid(scope: targetScope) }
                    customBundleIdentifier = EffectiveBundleID(rawValue: rawValue)
                }
            case (set126, .boolean(let value)):
                useMainProfile = value
                profileReuseWasPresent = true
            case (set128, .entitlementOverrides(let value)):
                entitlementOverrides = value
            case (set129, .protectedProfileOverrides(let value)):
                profileOverrides = value
            default:
                throw M07SettingsFailure.invalid(scope: targetScope)
            }
        }

        if profileReuseWasPresent, useMainProfile {
            guard let mainProfileCompatibility else {
                throw M07SettingsFailure.unavailable(scope: targetScope)
            }
            guard mainProfileCompatibility.applicationScope == targetScope else {
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            guard let expectedProfileSetRevision, expectedProfileSetRevision > 0 else {
                throw M07SettingsFailure.unavailable(scope: targetScope)
            }
            guard mainProfileCompatibility.profileSetRevision == expectedProfileSetRevision else {
                throw M07SettingsFailure.stale(scope: targetScope)
            }
            guard let expectedPlanRevision,
                  let expectedTargetPaths,
                  Set(expectedTargetPaths).count == expectedTargetPaths.count,
                  mainProfileCompatibility.planRevision == expectedPlanRevision,
                  mainProfileCompatibility.targetPaths == expectedTargetPaths.sorted(by: {
                      $0.rawValue.utf8.lexicographicallyPrecedes($1.rawValue.utf8)
                  }),
                  mainProfileCompatibility.profileSetRevision > 0 else {
                throw M07SettingsFailure.unavailable(scope: targetScope)
            }
        }

        let configuration = try M07ApplicationConfiguration(
            scope: targetScope,
            revision: revision,
            customBundleIdentifier: customBundleIdentifier,
            requestsMainProfileReuse: useMainProfile,
            entitlementOverrides: entitlementOverrides,
            protectedProfileOverrides: profileOverrides
        )
        return M07ApplicationMigration(configuration: configuration, unconsumed: unconsumed)
    }

    public static func validateExtensionBundleIdentifier(
        _ child: EffectiveBundleID,
        parent: EffectiveBundleID
    ) throws {
        guard isValidBundleIdentifier(child.rawValue),
              isValidBundleIdentifier(parent.rawValue),
              child.rawValue.hasPrefix(parent.rawValue + ".") else {
            throw M07SettingsFailure.invalid()
        }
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

    private static func globalDescriptor(
        _ rawID: String,
        alias: String,
        defaultValue: Bool,
        values: [SettingValue]
    ) throws -> SettingDescriptor {
        try SettingDescriptor(
            id: SettingID(rawID),
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: defaultValue)),
            allowedValues: values,
            aliases: [alias],
            businessOwner: .provisioning,
            writer: .configuration,
            scopes: [.global],
            migration: .explicitAliasMapping,
            effect: .nextOperation,
            transition: .none,
            requiresExplicitAuthorization: true,
            isSensitive: true
        )
    }

    private static func appContract(
        _ rawID: String,
        aliases: [String],
        kind: M07ApplicationSettingKind,
        defaultValue: M07ApplicationSettingDefault,
        storage: M07SettingStorage,
        migration: M07SettingMigration,
        effect: M07SettingEffect
    ) throws -> M07ApplicationSettingContract {
        try M07ApplicationSettingContract(
            id: rawID,
            aliases: aliases,
            kind: kind,
            defaultValue: defaultValue,
            storage: storage,
            migration: migration,
            effect: effect
        )
    }

    private static func applicationSettingID(for rawKey: String) -> String? {
        switch rawKey {
        case customBundleIdentifierLegacyAlias, set125: return set125
        case useMainProfileLegacyAlias, set126: return set126
        case customEntitlementsCanonicalKey: return set128
        case customProfileCanonicalKey: return set129
        default: return nil
        }
    }

    private enum ExpectedApplicationSource { case configurationV1, ownerV1 }

    private static func validateApplicationSource(
        _ sourceSchema: M07ApplicationSourceSchema,
        expected: ExpectedApplicationSource,
        scope: SettingScope
    ) throws {
        guard M07ApplicationConfiguration.isApplicationScope(scope) else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        let version: UInt32?
        switch (expected, sourceSchema) {
        case (.configurationV1, .configurationV1(let value)), (.ownerV1, .ownerV1(let value)):
            version = value
        default:
            version = nil
        }
        guard version == Self.applicationSchemaVersion else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
    }

    private static func validateGlobalLegacyResources(
        _ entries: [M07LegacySettingEntry],
        scope: SettingScope
    ) throws {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        var total = 0
        for entry in entries {
            let (base, firstOverflow) = entry.key.utf8.count.addingReportingOverflow(entry.value.boundedUTF8ByteCount)
            let (withProvenance, secondOverflow) = base.addingReportingOverflow(
                entry.sourceScopeProvenance.map(scopeSemanticByteCount) ?? 0
            )
            let (next, thirdOverflow) = total.addingReportingOverflow(withProvenance)
            guard !firstOverflow, !secondOverflow, !thirdOverflow,
                  next <= ConfigSnapshot.maximumCompatibilityBytes else {
                throw M07SettingsFailure.invalid(scope: scope)
            }
            total = next
        }
    }

    private static func validateOwnerLegacyResources(
        _ entries: [M07LegacyApplicationSettingEntry],
        scope: SettingScope
    ) throws {
        guard entries.count <= ConfigSnapshot.maximumCompatibilityEntries else {
            throw M07SettingsFailure.invalid(scope: scope)
        }
        var compatibilityBytes = 0
        for entry in entries {
            let provenanceBytes = entry.sourceScopeProvenance.map(scopeSemanticByteCount) ?? 0
            let opaqueBytes: Int
            if case .opaque(let value) = entry.value {
                opaqueBytes = value.boundedUTF8ByteCount
            } else {
                opaqueBytes = 0
            }
            let (base, firstOverflow) = entry.key.utf8.count.addingReportingOverflow(opaqueBytes)
            let (withProvenance, secondOverflow) = base.addingReportingOverflow(provenanceBytes)
            let (next, thirdOverflow) = compatibilityBytes.addingReportingOverflow(withProvenance)
            guard !firstOverflow, !secondOverflow, !thirdOverflow,
                  next <= ConfigSnapshot.maximumCompatibilityBytes else {
                throw M07SettingsFailure.invalid(scope: scope)
            }
            compatibilityBytes = next
            switch entry.value {
            case .profileAssignments(let values):
                guard values.count <= ProvisionRequest.maximumOverrides,
                      Set(values.map(\.bundleIdentifier)).count == values.count else {
                    throw M07SettingsFailure.invalid(scope: scope)
                }
            case .entitlementOverrides(let values):
                guard values.count <= ProvisionRequest.maximumTargets,
                      Set(values.map(\.bundleIdentifier)).count == values.count else {
                    throw M07SettingsFailure.invalid(scope: scope)
                }
                _ = try M07ApplicationConfiguration(
                    scope: scope,
                    revision: ConfigurationRevision(rawValue: 0),
                    entitlementOverrides: values
                )
            case .protectedProfileOverrides(let values):
                guard values.count <= ProvisionRequest.maximumTargets,
                      Set(values.map(\.bundleIdentifier)).count == values.count else {
                    throw M07SettingsFailure.invalid(scope: scope)
                }
            case .optionalBundleIdentifier(let value):
                guard value.map(isValidBundleIdentifier) ?? true else { throw M07SettingsFailure.invalid(scope: scope) }
            case .boolean, .opaque:
                break
            }
        }
    }

    private static func scopeSemanticByteCount(_ scope: SettingScope) -> Int {
        var result: UInt64 = 0
        func add(_ count: UInt64) {
            let (next, overflow) = result.addingReportingOverflow(count)
            result = overflow ? UInt64.max : next
        }
        add(36) // Installation UUID.
        if scope.identity.accountID != nil { add(36) }
        if let team = scope.identity.teamID { add(UInt64(team.rawValue.utf8.count)) }
        if scope.identity.deviceID != nil { add(36) }
        if scope.identity.sourceID != nil { add(36) }
        if let appID = scope.identity.appID {
            switch appID {
            case .installed(let key):
                add(36)
                add(UInt64(key.effectiveBundleID.rawValue.utf8.count))
            case .catalog(let key):
                add(36)
                add(UInt64(key.originalBundleID.rawValue.utf8.count))
            case .portal:
                add(36)
                add(UInt64(scope.identity.teamID?.rawValue.utf8.count ?? 0))
            }
        }
        return result > UInt64(Int.max) ? Int.max : Int(result)
    }
}
