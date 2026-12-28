import Foundation

private enum ProvisioningContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .authorization,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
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
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: scope
        )
    }

    static func invalid(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(.invalidInput, operation: operation, scope: scope)
    }

    static func stale(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func expired(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func cancelled(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operation: operation,
            scope: scope
        )
    }

    static func incompatible(operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
        make(
            .integrityFailure,
            domain: .security,
            recovery: .contactSupport,
            operation: operation,
            scope: scope
        )
    }
}

private func isProvisioningBundleIdentifier(_ value: String) -> Bool {
    let components = value.split(separator: ".", omittingEmptySubsequences: false)
    guard value.utf8.count <= 255, components.count >= 2 else { return false }
    return components.allSatisfy { component in
        !component.isEmpty && component.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                || byte == 45 || byte == 95
        }
    }
}

private func isProvisioningText(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func accountTeam(for scope: AccountTeamScope) -> AccountTeamKey? {
    scope.teamID.map { AccountTeamKey(accountID: scope.accountID, appleTeamID: $0) }
}

private func isSafeProvisioningTeam(_ team: AppleTeamID) -> Bool {
    let bytes = team.rawValue.utf8
    return (1...128).contains(bytes.count) && bytes.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
    }
}

/// Canonical bundle-relative path. It is a logical bundle path, never a filesystem path or URL.
public struct BundleRelativePath: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumUTF8Count = 512
    public static let maximumComponents = 32

    public let rawValue: String

    public init(rawValue: String) throws {
        let components = rawValue.split(separator: "/", omittingEmptySubsequences: false)
        guard rawValue.utf8.count <= Self.maximumUTF8Count,
              !rawValue.hasPrefix("/"),
              components.count <= Self.maximumComponents,
              !components.isEmpty,
              components.allSatisfy({ component in
                  !component.isEmpty && component != "." && component != ".."
                      && component.utf8.count <= 128
                      && !component.contains("\\")
                      && !component.contains(":")
                      && !component.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else {
            throw ProvisioningContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "BundleRelativePath(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BundleTargetKind: String, CaseIterable, Hashable, Sendable {
    case application
    case appExtension
}

/// App Group authorization is account/team scoped even before the Portal assigns a resource ID.
public struct ProvisioningGroupAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountTeam: AccountTeamKey
    public let identifier: PortalGroupIdentifier

    public init(accountTeam: AccountTeamKey, identifier: PortalGroupIdentifier) throws {
        guard isSafeProvisioningTeam(accountTeam.appleTeamID) else {
            throw ProvisioningContractFailure.invalid()
        }
        self.accountTeam = accountTeam
        self.identifier = identifier
    }

    public var description: String { "ProvisioningGroupAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// One executable authorization target. Original and effective identifiers remain separate values.
public struct BundleTarget: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let path: BundleRelativePath
    public let kind: BundleTargetKind
    public let parentPath: BundleRelativePath?
    public let originalBundleID: OriginalBundleID
    public let effectiveBundleID: EffectiveBundleID
    public let capabilities: [PortalCapabilitySetting]
    public let appGroups: [ProvisioningGroupAuthorization]
    public let entitlements: ProvisioningEntitlements

    public init(
        path: BundleRelativePath,
        kind: BundleTargetKind,
        parentPath: BundleRelativePath? = nil,
        originalBundleID: OriginalBundleID,
        effectiveBundleID: EffectiveBundleID,
        capabilities: [PortalCapabilitySetting] = [],
        appGroups: [ProvisioningGroupAuthorization] = [],
        entitlements: ProvisioningEntitlements
    ) throws {
        let capabilityIDs = capabilities.map(\.identifier)
        guard isProvisioningBundleIdentifier(originalBundleID.rawValue),
              isProvisioningBundleIdentifier(effectiveBundleID.rawValue),
              capabilities.count <= 128,
              Set(capabilityIDs).count == capabilityIDs.count,
              appGroups.count <= 128,
              Set(appGroups).count == appGroups.count else {
            throw ProvisioningContractFailure.invalid()
        }
        switch kind {
        case .application:
            guard parentPath == nil, path.rawValue.hasSuffix(".app") else {
                throw ProvisioningContractFailure.invalid()
            }
        case .appExtension:
            guard let parentPath,
                  path.rawValue.hasPrefix(parentPath.rawValue + "/PlugIns/"),
                  path.rawValue.hasSuffix(".appex") else {
                throw ProvisioningContractFailure.invalid()
            }
        }
        self.path = path
        self.kind = kind
        self.parentPath = parentPath
        self.originalBundleID = originalBundleID
        self.effectiveBundleID = effectiveBundleID
        self.capabilities = capabilities.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        self.appGroups = appGroups.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        self.entitlements = entitlements
    }

    public var description: String { "BundleTarget(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded, typed property-list value. Arbitrary objects and opaque payloads are excluded.
public enum ProvisioningEntitlementValue: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case string(String)
    case boolean(Bool)
    case integer(Int64)
    case strings([String])

    fileprivate var hasValidBounds: Bool {
        switch self {
        case .string(let value): isProvisioningText(value, maximumUTF8Count: 4_096)
        case .boolean, .integer: true
        case .strings(let values):
            values.count <= 256 && values.allSatisfy { isProvisioningText($0, maximumUTF8Count: 1_024) }
        }
    }

    public var description: String { "ProvisioningEntitlementValue(<redacted>)" }
    public var debugDescription: String { description }
}

struct ProvisioningEntitlementsResourceUsage: Hashable, Sendable {
    let semanticBytes: UInt64
    let encodedBytes: UInt64
}

public struct ProvisioningEntitlement: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: String
    public let value: ProvisioningEntitlementValue

    public init(key: String, value: ProvisioningEntitlementValue) throws {
        let bytes = key.utf8
        guard (1...255).contains(bytes.count),
              bytes.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 95
              }),
              value.hasValidBounds else {
            throw ProvisioningContractFailure.invalid()
        }
        self.key = key
        self.value = value
    }

    public var description: String { "ProvisioningEntitlement(<redacted>)" }
    public var debugDescription: String { description }
}

/// Sorted, bounded entitlements approved for one target; no untyped plist dictionary crosses Domain.
public struct ProvisioningEntitlements: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = 128
    public static let maximumEncodedBytes = 65_536

    public let entries: [ProvisioningEntitlement]
    public let semanticByteCount: UInt64
    public let encodedByteCount: UInt64

    public init(entries: [ProvisioningEntitlement]) throws {
        let usage = try Self.measureResourceUsage(entries: entries)
        guard usage.encodedBytes <= UInt64(Self.maximumEncodedBytes) else {
            throw ProvisioningContractFailure.invalid()
        }
        self.entries = entries.sorted { $0.key < $1.key }
        semanticByteCount = usage.semanticBytes
        encodedByteCount = usage.encodedBytes
    }

    /// Measures the canonical binary-plist dictionary after rejecting over-count input and
    /// checking semantic totals with overflow-safe arithmetic. The constructor applies the
    /// encoded-size ceiling to this result before publishing the immutable value.
    static func measureResourceUsage(
        entries: [ProvisioningEntitlement]
    ) throws -> ProvisioningEntitlementsResourceUsage {
        guard entries.count <= Self.maximumEntries else {
            throw ProvisioningContractFailure.invalid()
        }

        var keys = Set<String>()
        keys.reserveCapacity(entries.count)
        var semanticBytes: UInt64 = 0
        for entry in entries {
            guard keys.insert(entry.key).inserted else {
                throw ProvisioningContractFailure.invalid()
            }
            let valueBytes: UInt64
            switch entry.value {
            case .string(let value):
                valueBytes = UInt64(value.utf8.count)
            case .boolean:
                valueBytes = 1
            case .integer:
                valueBytes = UInt64(MemoryLayout<Int64>.size)
            case .strings(let values):
                var collectionBytes: UInt64 = 0
                for value in values {
                    let (next, overflow) = collectionBytes.addingReportingOverflow(UInt64(value.utf8.count))
                    guard !overflow, next <= UInt64(Self.maximumEncodedBytes) else {
                        throw ProvisioningContractFailure.invalid()
                    }
                    collectionBytes = next
                }
                valueBytes = collectionBytes
            }
            let (entryBytes, entryOverflow) = UInt64(entry.key.utf8.count).addingReportingOverflow(valueBytes)
            let (next, totalOverflow) = semanticBytes.addingReportingOverflow(entryBytes)
            guard !entryOverflow, !totalOverflow,
                  next <= UInt64(Self.maximumEncodedBytes) else {
                throw ProvisioningContractFailure.invalid()
            }
            semanticBytes = next
        }

        var propertyList: [String: Any] = [:]
        propertyList.reserveCapacity(entries.count)
        for entry in entries {
            let value: Any
            switch entry.value {
            case .string(let string): value = string
            case .boolean(let boolean): value = NSNumber(value: boolean)
            case .integer(let integer): value = NSNumber(value: integer)
            case .strings(let strings): value = strings
            }
            propertyList[entry.key] = value
        }

        guard PropertyListSerialization.propertyList(propertyList, isValidFor: .binary) else {
            throw ProvisioningContractFailure.invalid()
        }
        let encoded: Data
        do {
            encoded = try PropertyListSerialization.data(fromPropertyList: propertyList, format: .binary, options: 0)
        } catch {
            throw ProvisioningContractFailure.invalid()
        }
        return ProvisioningEntitlementsResourceUsage(
            semanticBytes: semanticBytes,
            encodedBytes: UInt64(encoded.count)
        )
    }

    public func value(for key: String) -> ProvisioningEntitlementValue? {
        entries.first(where: { $0.key == key })?.value
    }

    public func contains(_ required: ProvisioningEntitlements) -> Bool {
        required.entries.allSatisfy { value(for: $0.key) == $0.value }
    }

    public var description: String { "ProvisioningEntitlements(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProfileOverrideReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountTeam: AccountTeamKey
    public let targetPath: BundleRelativePath
    public let profileID: ProfileID

    public init(accountTeam: AccountTeamKey, targetPath: BundleRelativePath, profileID: ProfileID) {
        self.accountTeam = accountTeam
        self.targetPath = targetPath
        self.profileID = profileID
    }

    public var description: String { "ProfileOverrideReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen M07 inputs. Portal snapshots are metadata preconditions, never current Apple authority by themselves.
public struct ProvisionRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumTargets = 65
    public static let maximumPortalSnapshots = 5
    public static let maximumOverrides = 65

    public let scope: AccountTeamScope
    public let expectedDevice: PortalDeviceIdentifier
    public let identity: IdentitySelection
    public let identityReport: IdentityReport
    public let targetGraph: [BundleTarget]
    public let profileOverrides: [ProfileOverrideReference]
    public let portalSnapshots: [PortalSnapshot]
    public let operation: OperationIdentity
    public let context: FrozenContext
    public let deadline: MonotonicDeadline

    public init(
        scope: AccountTeamScope,
        expectedDevice: PortalDeviceIdentifier,
        identity: IdentitySelection,
        identityReport: IdentityReport,
        targetGraph: [BundleTarget],
        profileOverrides: [ProfileOverrideReference] = [],
        portalSnapshots: [PortalSnapshot],
        operation: OperationIdentity,
        context: FrozenContext,
        deadline: MonotonicDeadline
    ) throws {
        guard let accountTeam = accountTeam(for: scope),
              isSafeProvisioningTeam(accountTeam.appleTeamID),
              scope.generations.session != nil,
              context.scope == scope.scope,
              context.generations.account == scope.generations.account,
              context.generations.session == scope.generations.session,
              context.generations.team == scope.generations.team,
              context.operationID == operation.operationID,
              identity.signingKey.accountTeam == accountTeam,
              identityReport.identityID == identity.identityID,
              identityReport.signingKey == identity.signingKey,
              identityReport.keyOwner == identity.keyOwner,
              identityReport.generations.account == scope.generations.account,
              identityReport.generations.team == scope.generations.team,
              identityReport.certificate.certificateID == identity.signingKey.certificateID,
              identityReport.certificate.publicKeyFingerprint == identity.signingKey.publicKeyFingerprint,
              identityReport.certificate.teamClaim == nil || identityReport.certificate.teamClaim == accountTeam,
              (1...Self.maximumTargets).contains(targetGraph.count),
              profileOverrides.count <= Self.maximumOverrides,
              portalSnapshots.count <= Self.maximumPortalSnapshots,
              Set(targetGraph.map(\.path)).count == targetGraph.count,
              Set(targetGraph.map(\.effectiveBundleID)).count == targetGraph.count,
              Set(targetGraph.map(\.originalBundleID)).count == targetGraph.count,
              targetGraph.allSatisfy({ $0.appGroups.allSatisfy({ $0.accountTeam == accountTeam }) }),
              Set(profileOverrides.map(\.targetPath)).count == profileOverrides.count,
              portalSnapshots.allSatisfy({ $0.scope == scope }),
              Set(portalSnapshots.map(\.kind)).count == portalSnapshots.count,
              profileOverrides.allSatisfy({ reference in
                  reference.accountTeam == accountTeam && targetGraph.contains(where: { $0.path == reference.targetPath })
              }) else {
            throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        let applications = targetGraph.filter { $0.kind == .application }
        guard applications.count == 1,
              let application = applications.first,
              targetGraph.allSatisfy({ target in
                  if target.kind == .application { return target == application }
                  return target.parentPath == application.path
                      && target.originalBundleID.rawValue.hasPrefix(application.originalBundleID.rawValue + ".")
                      && target.effectiveBundleID.rawValue.hasPrefix(application.effectiveBundleID.rawValue + ".")
              }),
              profileOverrides.allSatisfy({ reference in targetGraph.contains(where: { $0.path == reference.targetPath }) }) else {
            throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        if let deviceSnapshot = portalSnapshots.first(where: { $0.kind == .device }) {
            let registered = deviceSnapshot.resources.contains { resource in
                guard case .device(let descriptor) = resource else { return false }
                return descriptor.identifier == expectedDevice && descriptor.status == .enabled
            }
            guard registered else {
                throw ProvisioningContractFailure.incompatible(operation: operation, scope: scope.scope)
            }
        } else {
            throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        self.scope = scope
        self.expectedDevice = expectedDevice
        self.identity = identity
        self.identityReport = identityReport
        self.targetGraph = targetGraph.sorted { $0.path.rawValue < $1.path.rawValue }
        self.profileOverrides = profileOverrides.sorted { $0.targetPath.rawValue < $1.targetPath.rawValue }
        self.portalSnapshots = portalSnapshots.sorted { $0.kind.rawValue < $1.kind.rawValue }
        self.operation = operation
        self.context = context
        self.deadline = deadline
    }

    public func validate(session: SessionLease, at now: MonotonicInstant, wallClockNow: Date) throws {
        if Task.isCancelled {
            throw ProvisioningContractFailure.cancelled(operation: operation, scope: scope.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw ProvisioningContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard deadline.instant <= session.deadline.instant else {
            throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .provisioning, at: now)
        try identity.validate(context: context)
        try identityReport.validate(selection: identity, policy: identity.policy, at: wallClockNow)
    }

    public var description: String { "ProvisionRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileBundlePattern: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case exact(EffectiveBundleID)
    /// A wildcard authorizes only descendants of the explicitly approved effective bundle prefix.
    case descendants(of: EffectiveBundleID)

    public func matches(_ bundleID: EffectiveBundleID) -> Bool {
        switch self {
        case .exact(let expected): bundleID == expected
        case .descendants(of: let prefix): bundleID.rawValue.hasPrefix(prefix.rawValue + ".")
        }
    }

    public var description: String { "ProfileBundlePattern(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileSignatureTrust: String, CaseIterable, Hashable, Sendable {
    case unverified
    case cryptographicallyVerified
    case rejected
}

/// Typed verification receipt for the exact immutable CMS digest; it is not Apple authorization evidence.
public struct ProfileTrustEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let profileID: ProfileID
    public let evidenceLevel: EvidenceLevel
    public let verifiedAt: Date

    public init(profileID: ProfileID, evidenceLevel: EvidenceLevel, verifiedAt: Date) throws {
        guard evidenceLevel == .cryptographicallyVerified,
              verifiedAt.timeIntervalSince1970.isFinite else {
            throw ProvisioningContractFailure.invalid()
        }
        self.profileID = profileID
        self.evidenceLevel = evidenceLevel
        self.verifiedAt = verifiedAt
    }

    public var description: String { "ProfileTrustEvidence(<redacted>)" }
    public var debugDescription: String { description }
}

/// Metadata-only ENT-11 view. CMS/profile bytes are held by the M17 protected-file owner.
public struct ProvisioningProfile: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let profileID: ProfileID
    public let profileUUID: UUID
    public let accountTeam: AccountTeamKey
    public let bundlePattern: ProfileBundlePattern
    public let createdAt: Date
    public let expiresAt: Date
    public let certificateIDs: [CertificateID]
    public let deviceIdentifiers: [PortalDeviceIdentifier]
    public let appGroups: [ProvisioningGroupAuthorization]
    public let capabilities: [PortalCapabilityIdentifier]
    public let entitlements: ProvisioningEntitlements
    public let signatureTrust: ProfileSignatureTrust
    public let trustEvidence: ProfileTrustEvidence?
    public let externalRevision: PortalResourceRevision?

    public init(
        profileID: ProfileID,
        profileUUID: UUID,
        accountTeam: AccountTeamKey,
        bundlePattern: ProfileBundlePattern,
        createdAt: Date,
        expiresAt: Date,
        certificateIDs: [CertificateID],
        deviceIdentifiers: [PortalDeviceIdentifier],
        appGroups: [ProvisioningGroupAuthorization],
        capabilities: [PortalCapabilityIdentifier],
        entitlements: ProvisioningEntitlements,
        signatureTrust: ProfileSignatureTrust,
        trustEvidence: ProfileTrustEvidence? = nil,
        externalRevision: PortalResourceRevision? = nil
    ) throws {
        let safeTeamID = accountTeam.appleTeamID.rawValue
        let validBundlePattern: Bool
        switch bundlePattern {
        case .exact(let bundleID), .descendants(of: let bundleID):
            validBundlePattern = isProvisioningBundleIdentifier(bundleID.rawValue)
        }
        let trustEvidenceMatches: Bool
        switch signatureTrust {
        case .cryptographicallyVerified:
            trustEvidenceMatches = trustEvidence?.profileID == profileID
                && trustEvidence?.evidenceLevel == .cryptographicallyVerified
        case .unverified, .rejected:
            trustEvidenceMatches = trustEvidence == nil
        }
        guard trustEvidenceMatches,
              validBundlePattern,
              (1...128).contains(safeTeamID.utf8.count),
              safeTeamID.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
              }),
              createdAt.timeIntervalSince1970.isFinite,
              expiresAt.timeIntervalSince1970.isFinite,
              createdAt < expiresAt,
              (1...32).contains(certificateIDs.count),
              Set(certificateIDs).count == certificateIDs.count,
              deviceIdentifiers.count <= 256,
              Set(deviceIdentifiers).count == deviceIdentifiers.count,
              appGroups.count <= 128,
              Set(appGroups).count == appGroups.count,
              appGroups.allSatisfy({ $0.accountTeam == accountTeam }),
              capabilities.count <= 128,
              Set(capabilities).count == capabilities.count else {
            throw ProvisioningContractFailure.invalid()
        }
        self.profileID = profileID
        self.profileUUID = profileUUID
        self.accountTeam = accountTeam
        self.bundlePattern = bundlePattern
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.certificateIDs = certificateIDs.sorted { $0.digest.hex < $1.digest.hex }
        self.deviceIdentifiers = deviceIdentifiers.sorted { $0.rawValue < $1.rawValue }
        self.appGroups = appGroups.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        self.capabilities = capabilities.sorted { $0.rawValue < $1.rawValue }
        self.entitlements = entitlements
        self.signatureTrust = signatureTrust
        self.trustEvidence = trustEvidence
        self.externalRevision = externalRevision
    }

    public var description: String { "ProvisioningProfile(<redacted>)" }
    public var debugDescription: String { description }
}

public struct BundleProfileAssignment: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let targetPath: BundleRelativePath
    public let profile: ProvisioningProfile

    public init(targetPath: BundleRelativePath, profile: ProvisioningProfile) {
        self.targetPath = targetPath
        self.profile = profile
    }

    public var description: String { "BundleProfileAssignment(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProvisioningEffectOutcome: String, CaseIterable, Hashable, Sendable {
    case noEffect
    case confirmed
    case partial
    case unknown
    case recoveryRequired
    case cancelled
}

public enum ProvisioningRecoveryDisposition: String, CaseIterable, Hashable, Sendable {
    case none
    case reconcileBeforeRetry
    case retainLastGoodAndReconcile
    case ownerActionRequired
}

/// Binds shared effect receipts and observations to the exact M07 attempt and recovery disposition.
public struct ProvisioningReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let outcome: ProvisioningEffectOutcome
    public let certainty: EffectCertainty
    public let recovery: ProvisioningRecoveryDisposition
    public let intents: [OperationEffectIntent]
    public let effects: [EffectReceipt]
    public let observations: [Observation]

    public var requiresReconciliation: Bool {
        outcome == .partial || outcome == .unknown || outcome == .recoveryRequired
    }

    public init(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        outcome: ProvisioningEffectOutcome,
        certainty: EffectCertainty,
        recovery: ProvisioningRecoveryDisposition,
        intents: [OperationEffectIntent] = [],
        effects: [EffectReceipt] = [],
        observations: [Observation] = []
    ) throws {
        guard accountTeam(for: scope).map({ isSafeProvisioningTeam($0.appleTeamID) }) == true,
              intents.count <= 64,
              effects.count <= 64,
              observations.count <= 64,
              Set(intents.map(\.effectID)).count == intents.count,
              Set(effects.map(\.effectID)).count == effects.count,
              intents.allSatisfy({
                  $0.operationID == operation.operationID && $0.attemptID == operation.attemptID
                      && $0.scope == scope.scope && $0.generations == scope.generations
                      && ($0.kind == .profileMutation || $0.kind == .portalMutation)
              }),
              effects.allSatisfy({ receipt in
                  receipt.operationID == operation.operationID
                      && receipt.scope == scope.scope
                      && receipt.generations == scope.generations
                      && intents.contains(where: {
                          $0.effectID == receipt.effectID && $0.subjectIDs == receipt.subjectIDs
                      })
              }),
              observations.allSatisfy({ observation in
                  observation.operationID == operation.operationID
                      && observation.scope == scope.scope
                      && observation.generations == scope.generations
                      && (observation.effectID == nil || intents.contains(where: {
                          $0.effectID == observation.effectID && $0.subjectIDs == observation.subjectIDs
                      }))
              }) else {
            throw ProvisioningContractFailure.stale(operation: operation, scope: scope.scope)
        }
        switch outcome {
        case .noEffect:
            guard certainty == .unavailable, intents.isEmpty, effects.isEmpty, recovery == .none else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        case .confirmed:
            let observationsByEffect = Dictionary(grouping: observations.compactMap { observation in
                observation.effectID.map { ($0, observation) }
            }, by: \.0)
            let requiredObservationsSatisfied = intents.filter(\.requiresObservation).allSatisfy { intent in
                observationsByEffect[intent.effectID, default: []].contains(where: { pair in
                    let observation = pair.1
                    let independentlyObserved = observation.evidence.level == .independentlyObserved
                        || observation.evidence.level == .cryptographicallyVerified
                    let digestMatches = intent.desiredDigest == nil
                        || observation.evidence.actualDigest == intent.desiredDigest
                    return independentlyObserved && digestMatches
                })
            }
            guard certainty == .confirmed, recovery == .none,
                  !intents.isEmpty,
                  effects.count == intents.count,
                  effects.allSatisfy({ $0.certainty == .confirmed }),
                  requiredObservationsSatisfied else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        case .partial:
            guard certainty == .partial, recovery != .none, !intents.isEmpty else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        case .unknown:
            guard certainty == .unknown, recovery != .none, !intents.isEmpty else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        case .recoveryRequired:
            guard (certainty == .partial || certainty == .unknown),
                  recovery != .none, !intents.isEmpty else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        case .cancelled:
            guard certainty == .cancelled, recovery == .none, effects.isEmpty else {
                throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        }
        self.operation = operation
        self.scope = scope
        self.outcome = outcome
        self.certainty = certainty
        self.recovery = recovery
        self.intents = intents
        self.effects = effects
        self.observations = observations
    }

    public var description: String { "ProvisioningReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Exact profile identity is mapped by canonical bundle path; lookup never falls back to the first profile.
public struct ProfileSet: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumAssignments = ProvisionRequest.maximumTargets

    public let scope: AccountTeamScope
    public let operation: OperationIdentity
    public let planRevision: ProfilePlanDigest
    public let revision: UInt64
    public let assignments: [BundleProfileAssignment]
    public let receipt: ProvisioningReceipt

    public var requiresReconciliation: Bool { receipt.requiresReconciliation }
    public var isCompleteEffect: Bool { receipt.outcome == .confirmed }

    public init(
        scope: AccountTeamScope,
        operation: OperationIdentity,
        planRevision: ProfilePlanDigest,
        revision: UInt64,
        assignments: [BundleProfileAssignment],
        receipt: ProvisioningReceipt
    ) throws {
        guard accountTeam(for: scope) != nil,
              revision > 0,
              assignments.count <= Self.maximumAssignments,
              Set(assignments.map(\.targetPath)).count == assignments.count,
              assignments.allSatisfy({ $0.profile.accountTeam == accountTeam(for: scope) }),
              receipt.scope == scope,
              receipt.operation == operation else {
            throw ProvisioningContractFailure.stale(operation: operation, scope: scope.scope)
        }
        self.scope = scope
        self.operation = operation
        self.planRevision = planRevision
        self.revision = revision
        self.assignments = assignments.sorted { $0.targetPath.rawValue < $1.targetPath.rawValue }
        self.receipt = receipt
    }

    public func profile(for path: BundleRelativePath) -> ProvisioningProfile? {
        assignments.first(where: { $0.targetPath == path })?.profile
    }

    public var description: String { "ProfileSet(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileSource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case exactOverride(ProfileID)
    case exactReusableProfile(ProfileID)
    case acquireNew

    public var description: String { "ProfileSource(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProfilePlanEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let targetPath: BundleRelativePath
    public let source: ProfileSource

    public init(targetPath: BundleRelativePath, source: ProfileSource) {
        self.targetPath = targetPath
        self.source = source
    }

    public var description: String { "ProfilePlanEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// Per-bundle authorization preconditions. It freezes the signer and effective identifiers for renewal.
public struct BundleAuthorizationPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let operation: OperationIdentity
    public let planRevision: ProfilePlanDigest
    public let expectedDevice: PortalDeviceIdentifier
    public let identity: IdentitySelection
    public let identityReport: IdentityReport
    public let targets: [BundleTarget]
    public let profileOverrides: [ProfileOverrideReference]
    public let portalSnapshots: [PortalSnapshot]
    public let deadline: MonotonicDeadline

    public init(request: ProvisionRequest, planRevision: ProfilePlanDigest) {
        self.scope = request.scope
        self.operation = request.operation
        self.planRevision = planRevision
        self.expectedDevice = request.expectedDevice
        self.identity = request.identity
        self.identityReport = request.identityReport
        self.targets = request.targetGraph
        self.profileOverrides = request.profileOverrides
        self.portalSnapshots = request.portalSnapshots
        self.deadline = request.deadline
    }

    public var description: String { "BundleAuthorizationPlan(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProvisionPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let authorization: BundleAuthorizationPlan
    public let profileSources: [ProfilePlanEntry]

    public init(authorization: BundleAuthorizationPlan, profileSources: [ProfilePlanEntry]) throws {
        let expectedPaths = Set(authorization.targets.map(\.path))
        guard profileSources.count == authorization.targets.count,
              Set(profileSources.map(\.targetPath)) == expectedPaths else {
            throw ProvisioningContractFailure.invalid(
                operation: authorization.operation,
                scope: authorization.scope.scope
            )
        }
        for entry in profileSources {
            if case .exactOverride(let profileID) = entry.source {
                guard authorization.profileOverrides.contains(where: {
                    $0.targetPath == entry.targetPath && $0.profileID == profileID
                }) else {
                    throw ProvisioningContractFailure.stale(
                        operation: authorization.operation,
                        scope: authorization.scope.scope
                    )
                }
            }
        }
        self.authorization = authorization
        self.profileSources = profileSources.sorted { $0.targetPath.rawValue < $1.targetPath.rawValue }
    }

    public var description: String { "ProvisionPlan(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileValidationIssue: String, CaseIterable, Hashable, Sendable {
    case missingProfile
    case wrongOwner
    case untrustedCMS
    case rejectedCMS
    case wrongDevice
    case wrongCertificate
    case expired
    case notYetValid
    case bundleIdentifierMismatch
    case missingEntitlement
    case missingAppGroup
    case unsupportedCapability
    case overrideMismatch
    case partialEffect
    case unknownOutcome
    case recoveryRequired
}

public struct TargetProfileValidation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let targetPath: BundleRelativePath
    public let profileID: ProfileID?
    public let issues: [ProfileValidationIssue]

    public var isAuthorized: Bool { issues.isEmpty }

    public init(targetPath: BundleRelativePath, profileID: ProfileID?, issues: [ProfileValidationIssue]) throws {
        guard Set(issues).count == issues.count else { throw ProvisioningContractFailure.invalid() }
        self.targetPath = targetPath
        self.profileID = profileID
        self.issues = issues.sorted { $0.rawValue < $1.rawValue }
    }

    public var description: String { "TargetProfileValidation(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProfileValidationOutcome: String, CaseIterable, Hashable, Sendable {
    case authorized
    case incompatible
    case reconciliationRequired
}

/// Deterministic compatibility result. It records metadata checks only and never grants Apple authority.
public struct ProfileValidation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let planRevision: ProfilePlanDigest
    public let profileSetRevision: UInt64
    public let evaluatedAt: Date
    public let outcome: ProfileValidationOutcome
    public let targets: [TargetProfileValidation]

    public var isAuthorized: Bool { outcome == .authorized }

    public init(
        planRevision: ProfilePlanDigest,
        profileSetRevision: UInt64,
        evaluatedAt: Date,
        outcome: ProfileValidationOutcome,
        targets: [TargetProfileValidation]
    ) throws {
        guard profileSetRevision > 0,
              evaluatedAt.timeIntervalSince1970.isFinite,
              targets.count <= ProvisionRequest.maximumTargets,
              Set(targets.map(\.targetPath)).count == targets.count,
              (outcome == .authorized) == targets.allSatisfy(\.isAuthorized),
              outcome != .reconciliationRequired || targets.contains(where: {
                  $0.issues.contains(.partialEffect) || $0.issues.contains(.unknownOutcome) || $0.issues.contains(.recoveryRequired)
              }) else {
            throw ProvisioningContractFailure.invalid()
        }
        self.planRevision = planRevision
        self.profileSetRevision = profileSetRevision
        self.evaluatedAt = evaluatedAt
        self.outcome = outcome
        self.targets = targets.sorted { $0.targetPath.rawValue < $1.targetPath.rawValue }
    }

    public static func evaluate(
        _ profiles: ProfileSet,
        against plan: BundleAuthorizationPlan,
        at now: Date
    ) throws -> Self {
        if Task.isCancelled {
            throw ProvisioningContractFailure.cancelled(operation: plan.operation, scope: plan.scope.scope)
        }
        guard profiles.scope == plan.scope,
              profiles.operation == plan.operation,
              profiles.planRevision == plan.planRevision,
              now.timeIntervalSince1970.isFinite else {
            throw ProvisioningContractFailure.stale(operation: plan.operation, scope: plan.scope.scope)
        }
        try plan.identityReport.validate(selection: plan.identity, policy: plan.identity.policy, at: now)
        let receipt = profiles.receipt
        let reconciliationIssues: [ProfileValidationIssue]
        switch receipt.outcome {
        case .partial:
            reconciliationIssues = [.partialEffect, .recoveryRequired]
        case .unknown:
            reconciliationIssues = [.unknownOutcome, .recoveryRequired]
        case .recoveryRequired:
            reconciliationIssues = [.recoveryRequired]
        case .noEffect, .confirmed, .cancelled:
            reconciliationIssues = receipt.outcome == .cancelled ? [.recoveryRequired] : []
        }
        let results = try plan.targets.map { target -> TargetProfileValidation in
            guard let profile = profiles.profile(for: target.path) else {
                return try TargetProfileValidation(targetPath: target.path, profileID: nil, issues: reconciliationIssues + [.missingProfile])
            }
            var issues = reconciliationIssues
            if profile.accountTeam != accountTeam(for: plan.scope) { issues.append(.wrongOwner) }
            if profile.signatureTrust == .unverified
                || profile.trustEvidence?.profileID != profile.profileID
                || (profile.trustEvidence?.verifiedAt ?? .distantFuture) > now {
                issues.append(.untrustedCMS)
            }
            if profile.signatureTrust == .rejected { issues.append(.rejectedCMS) }
            if profile.expiresAt <= now { issues.append(.expired) }
            if profile.createdAt > now { issues.append(.notYetValid) }
            if !profile.bundlePattern.matches(target.effectiveBundleID) { issues.append(.bundleIdentifierMismatch) }
            if let override = plan.profileOverrides.first(where: { $0.targetPath == target.path }),
               override.profileID != profile.profileID {
                issues.append(.overrideMismatch)
            }
            if !profile.deviceIdentifiers.contains(plan.expectedDevice) { issues.append(.wrongDevice) }
            if !profile.certificateIDs.contains(plan.identityReport.certificate.certificateID) { issues.append(.wrongCertificate) }
            if !profile.entitlements.contains(target.entitlements) { issues.append(.missingEntitlement) }
            if !Set(profile.appGroups).isSuperset(of: target.appGroups) { issues.append(.missingAppGroup) }
            let requiredCapabilities = target.capabilities.filter(\.enabled).map(\.identifier)
            if !Set(profile.capabilities).isSuperset(of: requiredCapabilities) { issues.append(.unsupportedCapability) }
            return try TargetProfileValidation(
                targetPath: target.path,
                profileID: profile.profileID,
                issues: Array(Set(issues))
            )
        }
        let reconciliation = results.contains(where: { $0.issues.contains(where: {
            $0 == .partialEffect || $0 == .unknownOutcome || $0 == .recoveryRequired
        }) })
        let outcome: ProfileValidationOutcome = reconciliation
            ? .reconciliationRequired
            : (results.allSatisfy(\.isAuthorized) ? .authorized : .incompatible)
        return try Self(
            planRevision: plan.planRevision,
            profileSetRevision: profiles.revision,
            evaluatedAt: now,
            outcome: outcome,
            targets: results
        )
    }

    public var description: String { "ProfileValidation(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProfileAssignmentRevision: Hashable, Sendable, Comparable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw ProvisioningContractFailure.invalid() }
        self.rawValue = rawValue
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Installed assignment snapshot. Renewal must retain this exact signer and effective bundle identity.
public struct InstalledProfileBinding: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let application: InstalledApplicationKey
    public let device: PortalDeviceIdentifier
    public let target: BundleTarget
    public let profileID: ProfileID
    public let profileUUID: UUID
    public let identity: IdentitySelection
    public let certificateID: CertificateID
    public let revision: ProfileAssignmentRevision

    public init(
        scope: AccountTeamScope,
        application: InstalledApplicationKey,
        device: PortalDeviceIdentifier,
        target: BundleTarget,
        profileID: ProfileID,
        profileUUID: UUID,
        identity: IdentitySelection,
        certificateID: CertificateID,
        revision: ProfileAssignmentRevision
    ) throws {
        // A distinct extension uses its parent's natural slot. The installed record
        // verifies the exact target path and identifiers when it accepts the binding.
        let belongsToSlot = application.effectiveBundleID == target.effectiveBundleID
            || (target.kind == .appExtension && scope.scope.appID == .installed(application))
        guard let team = accountTeam(for: scope),
              belongsToSlot,
              identity.signingKey.accountTeam == team,
              identity.signingKey.certificateID == certificateID else {
            throw ProvisioningContractFailure.stale(scope: scope.scope)
        }
        self.scope = scope
        self.application = application
        self.device = device
        self.target = target
        self.profileID = profileID
        self.profileUUID = profileUUID
        self.identity = identity
        self.certificateID = certificateID
        self.revision = revision
    }

    public var description: String { "InstalledProfileBinding(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProfileRenewalPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let binding: InstalledProfileBinding
    public let operation: OperationIdentity
    public let authorization: BundleAuthorizationPlan

    public init(binding: InstalledProfileBinding, operation: OperationIdentity, authorization: BundleAuthorizationPlan) throws {
        guard authorization.scope == binding.scope,
              authorization.operation == operation,
              authorization.identity == binding.identity,
              authorization.targets.count == 1,
              authorization.targets.first == binding.target else {
            throw ProvisioningContractFailure.stale(operation: operation, scope: binding.scope.scope)
        }
        self.binding = binding
        self.operation = operation
        self.authorization = authorization
    }

    public var description: String { "ProfileRenewalPlan(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque one-operation reference to staged CMS bytes. It contains no bytes, file path or URL.
public struct ProfileInput: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let referenceID: UUID
    public let expectedDigest: ProfileID
    public let scope: AccountTeamScope
    public let operation: OperationIdentity
    public let deadline: MonotonicDeadline

    public init(
        referenceID: UUID,
        expectedDigest: ProfileID,
        scope: AccountTeamScope,
        operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) throws {
        guard accountTeam(for: scope) != nil else {
            throw ProvisioningContractFailure.invalid(operation: operation, scope: scope.scope)
        }
        self.referenceID = referenceID
        self.expectedDigest = expectedDigest
        self.scope = scope
        self.operation = operation
        self.deadline = deadline
    }

    public func validate(target: BundleTarget, operation: OperationIdentity, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw ProvisioningContractFailure.cancelled(operation: operation, scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw ProvisioningContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard self.operation == operation, target.effectiveBundleID.rawValue.count <= 255 else {
            throw ProvisioningContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "ProfileInput(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ProfileCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let inputReferenceID: UUID
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public let target: BundleTarget
    public let profile: ProvisioningProfile

    public var profileID: ProfileID { profile.profileID }
    public var hasTrustedSignature: Bool { profile.signatureTrust == .cryptographicallyVerified }

    public init(
        input: ProfileInput,
        target: BundleTarget,
        profile: ProvisioningProfile,
        at now: MonotonicInstant
    ) throws {
        try input.validate(target: target, operation: input.operation, at: now)
        guard profile.profileID == input.expectedDigest else {
            throw ProvisioningContractFailure.incompatible(operation: input.operation, scope: input.scope.scope)
        }
        self.inputReferenceID = input.referenceID
        self.operation = input.operation
        self.scope = input.scope
        self.target = target
        self.profile = profile
    }

    public func validateForAssignment(to target: BundleTarget, scope: AccountTeamScope, at now: Date) throws {
        if Task.isCancelled {
            throw ProvisioningContractFailure.cancelled(operation: operation, scope: scope.scope)
        }
        guard self.target == target, self.scope == scope,
              profile.accountTeam == accountTeam(for: scope),
              profile.signatureTrust == .cryptographicallyVerified,
              profile.trustEvidence?.profileID == profile.profileID,
              (profile.trustEvidence?.verifiedAt ?? .distantFuture) <= now,
              profile.expiresAt > now,
              profile.bundlePattern.matches(target.effectiveBundleID) else {
            throw ProvisioningContractFailure.incompatible(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "ProfileCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// Domain-only provisioning contract. Implementations own all external effects and actor isolation.
/// Each method must validate scope/generations and deadlines before and after suspension points,
/// stop starting effects after cancellation, preserve last-good assignments on failure, and return
/// unknown/partial effects with exact attempt-bound reconciliation evidence.
public protocol ProvisioningPort: Sendable {
    func plan(_ request: ProvisionRequest, session: SessionLease) async throws -> ProvisionPlan
    func acquire(_ plan: ProvisionPlan, session: SessionLease) async throws -> ProfileSet
    func validate(_ profiles: ProfileSet, against plan: BundleAuthorizationPlan) async throws -> ProfileValidation
    func renew(_ binding: InstalledProfileBinding, session: SessionLease) async throws -> ProfileRenewalPlan
    func importCandidate(_ input: ProfileInput, target: BundleTarget) async throws -> ProfileCandidate
    func assign(_ candidate: ProfileCandidate, to target: BundleTarget) async throws
}
