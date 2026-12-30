import Foundation

/// M05 uses the shared journal intent and binds its typed preconditions to the same effect.
public typealias EffectIntent = OperationEffectIntent

enum PortalContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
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
}

private func isBoundedPortalText(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func isSafePortalIdentifier(_ value: String, maximumUTF8Count: Int = 256) -> Bool {
    guard (1...maximumUTF8Count).contains(value.utf8.count) else { return false }
    return value.utf8.allSatisfy { byte in
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 45 || byte == 46 || byte == 58 || byte == 95
    }
}

/// Bounded display text returned by the external Developer Portal.
public struct PortalDisplayName: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isBoundedPortalText(rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "PortalDisplayName(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque compare-and-swap token supplied by the Portal. It is compared for equality only.
public struct PortalResourceRevision: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isSafePortalIdentifier(rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "PortalResourceRevision(<redacted>)" }
    public var debugDescription: String { description }
}

/// Revision evidence carried by a read. An unversioned resource can be present without providing
/// the server token required by an existing-resource conditional command.
public enum PortalResourceVersion: Hashable, Sendable {
    case server(PortalResourceRevision)
    case unversioned
}

/// Local monotonic revision for one cached Portal snapshot stream.
public struct PortalSnapshotRevision: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else { throw PortalContractFailure.invalid() }
        self.rawValue = rawValue
    }
}

/// Team-scoped external identity. A resource ID may be a server ID or a canonical natural key
/// used before the server assigns an ID.
public struct PortalResourceKey: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountTeam: AccountTeamKey
    public let kind: AccountTeamResourceKind
    public let resourceID: AccountTeamResourceID

    public init(
        accountTeam: AccountTeamKey,
        kind: AccountTeamResourceKind,
        resourceID: String
    ) throws {
        guard isSafePortalIdentifier(resourceID),
              isSafePortalIdentifier(accountTeam.appleTeamID.rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.accountTeam = accountTeam
        self.kind = kind
        self.resourceID = AccountTeamResourceID(rawValue: resourceID)
    }

    public init(identity: AccountTeamResourceKey) throws {
        try self.init(
            accountTeam: identity.accountTeam,
            kind: identity.kind,
            resourceID: identity.resourceID.rawValue
        )
    }

    public var identity: AccountTeamResourceKey {
        AccountTeamResourceKey(accountTeam: accountTeam, kind: kind, resourceID: resourceID)
    }

    public var evidenceSubject: EvidenceSubjectID { .accountTeamResource(identity) }

    public func validate(accountTeam expected: AccountTeamKey) throws {
        guard accountTeam == expected else { throw PortalContractFailure.stale() }
    }

    public var description: String { "PortalResourceKey(<redacted>)" }
    public var debugDescription: String { description }
}

/// The five resource collections exposed by CON-M05. Associations are represented in App ID
/// snapshots and mutated with two explicitly typed resource keys.
public enum PortalResourceKind: String, CaseIterable, Hashable, Sendable {
    case device
    case appID
    case appGroup
    case certificate
    case profile

    fileprivate var identityKind: AccountTeamResourceKind {
        switch self {
        case .device: .device
        case .appID: .appID
        case .appGroup: .appGroup
        case .certificate: .certificate
        case .profile: .profile
        }
    }
}

/// Validated bundle identity scoped to the Portal boundary.
public struct PortalBundleIdentifier: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let value: EffectiveBundleID

    public init(rawValue: String) throws {
        let components = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        guard rawValue.utf8.count <= 255,
              components.count >= 2,
              components.allSatisfy({ component in
                  !component.isEmpty && component.utf8.allSatisfy { byte in
                      (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
                          || byte == 45 || byte == 95
                  }
              }) else {
            throw PortalContractFailure.invalid()
        }
        value = EffectiveBundleID(rawValue: rawValue)
    }

    public var rawValue: String { value.rawValue }
    public var description: String { "PortalBundleIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

/// App Group identifiers are explicit and cannot be confused with ordinary bundle identifiers.
public struct PortalGroupIdentifier: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard rawValue.hasPrefix("group."),
              (try? PortalBundleIdentifier(rawValue: String(rawValue.dropFirst("group.".count)))) != nil,
              rawValue.utf8.count <= 261 else {
            throw PortalContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "PortalGroupIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

/// Opaque device identifier. It is never printed or encoded by Portal values.
public struct PortalDeviceIdentifier: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isSafePortalIdentifier(rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "PortalDeviceIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalCapabilityIdentifier: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String

    public init(rawValue: String) throws {
        guard isSafePortalIdentifier(rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.rawValue = rawValue
    }

    public var description: String { "PortalCapabilityIdentifier(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalCapabilitySetting: Hashable, Sendable {
    public let identifier: PortalCapabilityIdentifier
    public let enabled: Bool

    public init(identifier: PortalCapabilityIdentifier, enabled: Bool) {
        self.identifier = identifier
        self.enabled = enabled
    }
}

public enum PortalTeamStatus: String, CaseIterable, Hashable, Sendable {
    case active
    case suspended
    case unknown
}

/// Account-scoped team metadata; this descriptor cannot authorize a later request by itself.
public struct TeamDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountTeam: AccountTeamKey
    public let displayName: PortalDisplayName
    public let kind: AppleTeamKind
    public let program: AppleDeveloperProgram
    public let revision: PortalResourceRevision?
    public let status: PortalTeamStatus

    public init(
        accountTeam: AccountTeamKey,
        displayName: PortalDisplayName,
        kind: AppleTeamKind,
        program: AppleDeveloperProgram,
        revision: PortalResourceRevision? = nil,
        status: PortalTeamStatus = .active
    ) throws {
        guard isSafePortalIdentifier(accountTeam.appleTeamID.rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid()
        }
        self.accountTeam = accountTeam
        self.displayName = displayName
        self.kind = kind
        self.program = program
        self.revision = revision
        self.status = status
    }

    public func validate(session: SessionLease, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PortalContractFailure.cancelled(scope: session.scope.scope) }
        try session.validate(scope: session.scope, purpose: .portalRead, at: now)
        guard accountTeam.accountID == session.scope.accountID,
              isSafePortalIdentifier(accountTeam.appleTeamID.rawValue, maximumUTF8Count: 128),
              session.scope.generations.account == session.reference.accountGeneration else {
            throw PortalContractFailure.stale(scope: session.scope.scope)
        }
    }

    public var description: String { "TeamDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Bounded offset pagination. It carries no credential or opaque authorization token.
public struct PortalPageRequest: Hashable, Sendable {
    public static let maximumPageSize = 100
    public let offset: UInt32
    public let limit: UInt16

    public init(offset: UInt32 = 0, limit: UInt16 = 50) throws {
        guard limit > 0, Int(limit) <= Self.maximumPageSize else {
            throw PortalContractFailure.invalid()
        }
        self.offset = offset
        self.limit = limit
    }

    public func nextOffset(afterCount count: Int) throws -> UInt32 {
        guard count >= 0, count <= Int(limit) else { throw PortalContractFailure.invalid() }
        let (next, overflowed) = offset.addingReportingOverflow(UInt32(count))
        guard !overflowed else { throw PortalContractFailure.invalid() }
        return next
    }
}

/// Immutable, bounded query for one team resource collection and page.
public struct PortalQuery: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let kind: PortalResourceKind
    public let page: PortalPageRequest
    public let deadline: MonotonicDeadline

    public init(
        scope: AccountTeamScope,
        kind: PortalResourceKind,
        page: PortalPageRequest,
        deadline: MonotonicDeadline
    ) throws {
        guard let teamID = scope.teamID,
              isSafePortalIdentifier(teamID.rawValue, maximumUTF8Count: 128) else {
            throw PortalContractFailure.invalid(scope: scope.scope)
        }
        self.scope = scope
        self.kind = kind
        self.page = page
        self.deadline = deadline
    }

    public func validate(session: SessionLease, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw PortalContractFailure.cancelled(scope: scope.scope) }
        guard !deadline.isExpired(at: now) else {
            throw PortalContractFailure.expired(scope: scope.scope)
        }
        guard deadline.instant <= session.deadline.instant else {
            throw PortalContractFailure.invalid(scope: scope.scope)
        }
        try session.validate(scope: scope, purpose: .portalRead, at: now)
    }

    public var description: String { "PortalQuery(<redacted>)" }
    public var debugDescription: String { description }
}

public enum PortalDeviceStatus: String, CaseIterable, Hashable, Sendable {
    case enabled
    case disabled
    case unknown
}

public struct PortalDeviceDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: PortalResourceKey
    public let identifier: PortalDeviceIdentifier
    public let displayName: PortalDisplayName
    public let status: PortalDeviceStatus
    public let version: PortalResourceVersion

    public init(
        key: PortalResourceKey,
        identifier: PortalDeviceIdentifier,
        displayName: PortalDisplayName,
        status: PortalDeviceStatus,
        version: PortalResourceVersion
    ) throws {
        guard key.kind == .device else { throw PortalContractFailure.invalid() }
        self.key = key
        self.identifier = identifier
        self.displayName = displayName
        self.status = status
        self.version = version
    }

    public var description: String { "PortalDeviceDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalAppIDDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let recordID: PortalAppIDRecordID
    public let key: PortalResourceKey
    public let bundleIdentifier: PortalBundleIdentifier
    public let displayName: PortalDisplayName
    public let capabilities: [PortalCapabilitySetting]
    public let appGroupKeys: [PortalResourceKey]
    public let version: PortalResourceVersion
    public let registeredByEffectID: EffectID?

    public init(
        recordID: PortalAppIDRecordID,
        key: PortalResourceKey,
        bundleIdentifier: PortalBundleIdentifier,
        displayName: PortalDisplayName,
        capabilities: [PortalCapabilitySetting],
        appGroupKeys: [PortalResourceKey],
        version: PortalResourceVersion,
        registeredByEffectID: EffectID? = nil
    ) throws {
        let capabilityIDs = capabilities.map(\.identifier)
        guard key.kind == .appID,
              capabilities.count <= 128,
              Set(capabilityIDs).count == capabilityIDs.count,
              appGroupKeys.count <= 128,
              Set(appGroupKeys).count == appGroupKeys.count,
              appGroupKeys.allSatisfy({ $0.kind == .appGroup && $0.accountTeam == key.accountTeam }) else {
            throw PortalContractFailure.invalid()
        }
        self.recordID = recordID
        self.key = key
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.capabilities = capabilities.sorted { $0.identifier.rawValue < $1.identifier.rawValue }
        self.appGroupKeys = appGroupKeys.sorted { $0.resourceID.rawValue < $1.resourceID.rawValue }
        self.version = version
        self.registeredByEffectID = registeredByEffectID
    }

    public var description: String { "PortalAppIDDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalAppGroupDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: PortalResourceKey
    public let identifier: PortalGroupIdentifier
    public let displayName: PortalDisplayName
    public let version: PortalResourceVersion

    public init(
        key: PortalResourceKey,
        identifier: PortalGroupIdentifier,
        displayName: PortalDisplayName,
        version: PortalResourceVersion
    ) throws {
        guard key.kind == .appGroup else { throw PortalContractFailure.invalid() }
        self.key = key
        self.identifier = identifier
        self.displayName = displayName
        self.version = version
    }

    public var description: String { "PortalAppGroupDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public enum PortalCertificateStatus: String, CaseIterable, Hashable, Sendable {
    case active
    case revoked
    case expired
    case unknown
}

public struct PortalCertificateDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: PortalResourceKey
    public let certificateID: CertificateID?
    public let publicKeyFingerprint: PublicKeyFingerprint?
    public let status: PortalCertificateStatus
    public let version: PortalResourceVersion
    public let expiresAt: Date?

    public init(
        key: PortalResourceKey,
        certificateID: CertificateID?,
        publicKeyFingerprint: PublicKeyFingerprint?,
        status: PortalCertificateStatus,
        version: PortalResourceVersion,
        expiresAt: Date?
    ) throws {
        guard key.kind == .certificate else { throw PortalContractFailure.invalid() }
        self.key = key
        self.certificateID = certificateID
        self.publicKeyFingerprint = publicKeyFingerprint
        self.status = status
        self.version = version
        self.expiresAt = expiresAt
    }

    public var description: String { "PortalCertificateDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalProfileDescriptor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let key: PortalResourceKey
    public let profileID: ProfileID?
    public let profileUUID: UUID?
    public let bundleIdentifier: PortalBundleIdentifier?
    public let certificateIDs: [CertificateID]
    public let certificateKeys: [PortalResourceKey]
    public let deviceKeys: [PortalResourceKey]
    public let appGroupKeys: [PortalResourceKey]
    public let version: PortalResourceVersion
    public let expiresAt: Date?

    public init(
        key: PortalResourceKey,
        profileID: ProfileID?,
        profileUUID: UUID?,
        bundleIdentifier: PortalBundleIdentifier?,
        certificateIDs: [CertificateID],
        certificateKeys: [PortalResourceKey],
        deviceKeys: [PortalResourceKey],
        appGroupKeys: [PortalResourceKey],
        version: PortalResourceVersion,
        expiresAt: Date?
    ) throws {
        guard key.kind == .profile,
              certificateIDs.count <= 32,
              Set(certificateIDs).count == certificateIDs.count,
              certificateKeys.count <= 32,
              Set(certificateKeys).count == certificateKeys.count,
              certificateKeys.allSatisfy({ $0.kind == .certificate && $0.accountTeam == key.accountTeam }),
              deviceKeys.count <= 256,
              Set(deviceKeys).count == deviceKeys.count,
              deviceKeys.allSatisfy({ $0.kind == .device && $0.accountTeam == key.accountTeam }),
              appGroupKeys.count <= 128,
              Set(appGroupKeys).count == appGroupKeys.count,
              appGroupKeys.allSatisfy({ $0.kind == .appGroup && $0.accountTeam == key.accountTeam }) else {
            throw PortalContractFailure.invalid()
        }
        self.key = key
        self.profileID = profileID
        self.profileUUID = profileUUID
        self.bundleIdentifier = bundleIdentifier
        self.certificateIDs = certificateIDs
        self.certificateKeys = certificateKeys
        self.deviceKeys = deviceKeys
        self.appGroupKeys = appGroupKeys
        self.version = version
        self.expiresAt = expiresAt
    }

    public var description: String { "PortalProfileDescriptor(<redacted>)" }
    public var debugDescription: String { description }
}

/// Typed Portal resource metadata. No raw service response, credential, key, or profile bytes cross
/// this Domain boundary.
public enum PortalResource: Hashable, Sendable {
    case device(PortalDeviceDescriptor)
    case appID(PortalAppIDDescriptor)
    case appGroup(PortalAppGroupDescriptor)
    case certificate(PortalCertificateDescriptor)
    case profile(PortalProfileDescriptor)

    public var key: PortalResourceKey {
        switch self {
        case .device(let value): value.key
        case .appID(let value): value.key
        case .appGroup(let value): value.key
        case .certificate(let value): value.key
        case .profile(let value): value.key
        }
    }

    public var kind: PortalResourceKind {
        switch self {
        case .device: .device
        case .appID: .appID
        case .appGroup: .appGroup
        case .certificate: .certificate
        case .profile: .profile
        }
    }
}

/// Validated page of typed Portal metadata. Failed or uncertain reads do not replace the caller's
/// last-good snapshot.
public struct PortalSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let kind: PortalResourceKind
    public let revision: PortalSnapshotRevision
    public let page: PortalPageRequest
    public let resources: [PortalResource]
    public let nextPage: PortalPageRequest?
    public let fetchedAt: Date

    public init(
        scope: AccountTeamScope,
        kind: PortalResourceKind,
        revision: PortalSnapshotRevision,
        page: PortalPageRequest,
        resources: [PortalResource],
        nextPage: PortalPageRequest? = nil,
        fetchedAt: Date
    ) throws {
        let team = scope.teamID.map { AccountTeamKey(accountID: scope.accountID, appleTeamID: $0) }
        let expectedNextOffset = try page.nextOffset(afterCount: resources.count)
        guard team != nil,
              resources.count <= PortalPageRequest.maximumPageSize,
              Set(resources.map(\.key)).count == resources.count,
              resources.allSatisfy({
                  $0.kind == kind && $0.key.kind == kind.identityKind && $0.key.accountTeam == team
              }),
              nextPage.map({
                  $0.offset > page.offset && $0.offset == expectedNextOffset && $0.limit == page.limit
              }) ?? true else {
            throw PortalContractFailure.invalid(scope: scope.scope)
        }
        self.scope = scope
        self.kind = kind
        self.revision = revision
        self.page = page
        self.resources = resources
        self.nextPage = nextPage
        self.fetchedAt = fetchedAt
    }

    public func validate(query: PortalQuery, session: SessionLease, at now: MonotonicInstant) throws {
        try query.validate(session: session, at: now)
        guard scope == query.scope,
              kind == query.kind,
              page == query.page,
              scope.generations == session.scope.generations else {
            throw PortalContractFailure.stale(scope: scope.scope)
        }
    }

    public var description: String { "PortalSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalResourcePrecondition: Hashable, Sendable {
    public let key: PortalResourceKey
    public let expectedRevision: PortalResourceRevision?

    public init(key: PortalResourceKey, expectedRevision: PortalResourceRevision?) {
        self.key = key
        self.expectedRevision = expectedRevision
    }
}

/// Exact target evidence from a conditional protocol's preflight. Unknown and present
/// unversioned resources are distinct from an authoritative observation of absence.
public struct PortalResourceRevisionObservation: Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case present(PortalResourceVersion)
        case absent
        case unknown
    }

    public let key: PortalResourceKey
    public let state: State

    public init(key: PortalResourceKey, state: State) {
        self.key = key
        self.state = state
    }
}

public struct PortalRevisionSnapshot: Hashable, Sendable {
    public let scope: AccountTeamScope
    public let resources: [PortalResourceRevisionObservation]
    public let observedAt: Date

    public init(
        scope: AccountTeamScope,
        resources: [PortalResourceRevisionObservation],
        observedAt: Date
    ) throws {
        let team = scope.teamID.map { AccountTeamKey(accountID: scope.accountID, appleTeamID: $0) }
        guard team != nil,
              resources.count <= 2,
              Set(resources.map(\.key)).count == resources.count,
              resources.allSatisfy({ $0.key.accountTeam == team }) else {
            throw PortalContractFailure.invalid(scope: scope.scope)
        }
        self.scope = scope
        self.resources = resources
        self.observedAt = observedAt
    }
}

public enum PortalCertificateUsage: String, Hashable, Sendable {
    case development
    case distribution
}

/// Public, bounded CSR bytes. A CSR carries public key material and proof of possession, not the
/// private key. It is transient, not Codable, and redacted from every description.
public struct CertificateSigningRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumByteCount = 64 * 1024
    public let bytes: Data
    public let digest: SHA256Digest
    public let machineName: PortalDisplayName?
    public let usage: PortalCertificateUsage
    public let expectedPublicKey: PublicKeyFingerprint?

    public init(bytes: Data, digest: SHA256Digest, machineName: PortalDisplayName? = nil,
                usage: PortalCertificateUsage = .development, expectedPublicKey: PublicKeyFingerprint? = nil) throws {
        guard !bytes.isEmpty, bytes.count <= Self.maximumByteCount else {
            throw PortalContractFailure.invalid()
        }
        self.bytes = bytes
        self.digest = digest
        self.machineName = machineName
        self.usage = usage
        self.expectedPublicKey = expectedPublicKey
    }

    public var description: String { "CertificateSigningRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalProfileSpecification: Hashable, Sendable {
    public let appIDKey: PortalResourceKey
    public let certificateKeys: [PortalResourceKey]
    public let deviceKeys: [PortalResourceKey]
    public let appGroupKeys: [PortalResourceKey]
    public let bundleIdentifier: PortalBundleIdentifier
    public let name: PortalDisplayName?
    public let approvedEntitlements: ProvisioningEntitlements?

    public init(
        appIDKey: PortalResourceKey,
        certificateKeys: [PortalResourceKey],
        deviceKeys: [PortalResourceKey],
        appGroupKeys: [PortalResourceKey],
        bundleIdentifier: PortalBundleIdentifier,
        name: PortalDisplayName? = nil,
        approvedEntitlements: ProvisioningEntitlements? = nil
    ) throws {
        let team = appIDKey.accountTeam
        guard appIDKey.kind == .appID,
              !certificateKeys.isEmpty,
              certificateKeys.count <= 32,
              Set(certificateKeys).count == certificateKeys.count,
              certificateKeys.allSatisfy({ $0.kind == .certificate && $0.accountTeam == team }),
              deviceKeys.count <= 256,
              Set(deviceKeys).count == deviceKeys.count,
              deviceKeys.allSatisfy({ $0.kind == .device && $0.accountTeam == team }),
              appGroupKeys.count <= 128,
              Set(appGroupKeys).count == appGroupKeys.count,
              appGroupKeys.allSatisfy({ $0.kind == .appGroup && $0.accountTeam == team }) else {
            throw PortalContractFailure.invalid()
        }
        self.appIDKey = appIDKey
        self.certificateKeys = certificateKeys
        self.deviceKeys = deviceKeys
        self.appGroupKeys = appGroupKeys
        self.bundleIdentifier = bundleIdentifier
        self.name = name
        self.approvedEntitlements = approvedEntitlements
    }
}

/// Closed, typed mutation inputs for the Portal CRUD and association operations.
public enum PortalMutation: Hashable, Sendable {
    case registerDevice(key: PortalResourceKey, identifier: PortalDeviceIdentifier, name: PortalDisplayName)
    case updateDevice(key: PortalResourceKey, identifier: PortalDeviceIdentifier?, name: PortalDisplayName?)
    case disableDevice(key: PortalResourceKey)
    case removeDevice(key: PortalResourceKey)
    case registerAppID(key: PortalResourceKey, bundleID: PortalBundleIdentifier, name: PortalDisplayName, capabilities: [PortalCapabilitySetting])
    case updateAppID(key: PortalResourceKey, name: PortalDisplayName?, capabilities: [PortalCapabilitySetting]?)
    case removeAppID(key: PortalResourceKey)
    case createAppGroup(key: PortalResourceKey, identifier: PortalGroupIdentifier, name: PortalDisplayName)
    case updateAppGroup(key: PortalResourceKey, identifier: PortalGroupIdentifier?, name: PortalDisplayName?)
    case removeAppGroup(key: PortalResourceKey)
    case associateAppGroup(appID: PortalResourceKey, appGroup: PortalResourceKey)
    case dissociateAppGroup(appID: PortalResourceKey, appGroup: PortalResourceKey)
    case submitCertificateCSR(key: PortalResourceKey, request: CertificateSigningRequest)
    case revokeCertificate(key: PortalResourceKey)
    case createProfile(key: PortalResourceKey, specification: PortalProfileSpecification)
    case updateProfile(key: PortalResourceKey, specification: PortalProfileSpecification)
    case removeProfile(key: PortalResourceKey)

    fileprivate var resourceKeys: [PortalResourceKey] {
        switch self {
        case .registerDevice(let key, _, _), .updateDevice(let key, _, _), .disableDevice(let key), .removeDevice(let key),
             .registerAppID(let key, _, _, _), .updateAppID(let key, _, _), .removeAppID(let key),
             .createAppGroup(let key, _, _), .updateAppGroup(let key, _, _), .removeAppGroup(let key),
             .submitCertificateCSR(let key, _), .revokeCertificate(let key),
             .createProfile(let key, _), .updateProfile(let key, _), .removeProfile(let key):
            [key]
        case .associateAppGroup(let appID, let appGroup), .dissociateAppGroup(let appID, let appGroup):
            [appID, appGroup]
        }
    }

    fileprivate var requiredKinds: [AccountTeamResourceKind] {
        switch self {
        case .registerDevice, .updateDevice, .disableDevice, .removeDevice: [.device]
        case .registerAppID, .updateAppID, .removeAppID: [.appID]
        case .createAppGroup, .updateAppGroup, .removeAppGroup: [.appGroup]
        case .associateAppGroup, .dissociateAppGroup: [.appID, .appGroup]
        case .submitCertificateCSR, .revokeCertificate: [.certificate]
        case .createProfile, .updateProfile, .removeProfile: [.profile]
        }
    }

    fileprivate var createsResource: Bool {
        switch self {
        case .registerDevice, .registerAppID, .createAppGroup, .submitCertificateCSR, .createProfile:
            true
        case .updateDevice, .disableDevice, .removeDevice, .updateAppID, .removeAppID, .updateAppGroup, .removeAppGroup,
             .associateAppGroup, .dissociateAppGroup, .revokeCertificate, .updateProfile, .removeProfile:
            false
        }
    }

    fileprivate var existingStateMustMatch: Bool { !createsResource }

    fileprivate var hasValidBoundedPayload: Bool {
        switch self {
        case .registerAppID(_, _, _, let capabilities):
            validCapabilities(capabilities)
        case .updateDevice(_, let identifier, let name):
            identifier != nil || name != nil
        case .updateAppID(_, let name, let capabilities):
            (name != nil || capabilities != nil) && (capabilities.map(validCapabilities) ?? true)
        case .updateAppGroup(_, let identifier, let name):
            identifier != nil || name != nil
        default:
            true
        }
    }

    private func validCapabilities(_ capabilities: [PortalCapabilitySetting]) -> Bool {
        capabilities.count <= 128 && Set(capabilities.map(\.identifier)).count == capabilities.count
    }
}

/// ADR-032. Only the exact operation selected by M05 may opt into observed admission.
/// A policy names the evidence required. It grants no transport or user authority.
public enum PortalObservedPolicy: Hashable, Sendable {
    case create, edit, relationship, profileGeneration

    fileprivate func covers(_ mutation: PortalMutation) -> Bool {
        switch mutation {
        case .registerDevice, .registerAppID, .createAppGroup, .submitCertificateCSR: self == .create
        case .updateDevice, .disableDevice, .removeDevice, .updateAppID, .removeAppID, .updateAppGroup,
             .removeAppGroup, .removeProfile: self == .edit
        case .associateAppGroup, .dissociateAppGroup: self == .relationship
        case .createProfile: self == .create || self == .profileGeneration
        case .updateProfile: self == .edit || self == .profileGeneration
        case .revokeCertificate: false
        }
    }
}

/// M05 supplies a complete authenticated scan. The digest includes the exact operation, route,
/// natural keys, relevant quota, all affected members and prior state, including absence.
/// Partial listings are ineligible. A cached P06 revision cannot substitute for either scan.
@_spi(PortalTransport)
public struct PortalMutationScan: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let snapshot: PortalRevisionSnapshot
    let digest: SHA256Digest
    let requestID: RequestID
    let leaseID: UUID
    let started: MonotonicInstant
    let completed: MonotonicInstant

    public init(snapshot: PortalRevisionSnapshot, digest: SHA256Digest, requestID: RequestID,
                session: SessionLease, started: MonotonicInstant, completed: MonotonicInstant) throws {
        try session.validate(scope: snapshot.scope, purpose: .portalMutation, at: completed)
        guard started <= completed else { throw PortalContractFailure.invalid(scope: snapshot.scope.scope) }
        self.snapshot = snapshot
        self.digest = digest
        self.requestID = requestID
        leaseID = session.leaseID
        self.started = started
        self.completed = completed
    }

    public var description: String { "PortalMutationScan(<redacted>)" }
    public var debugDescription: String { description }
}

/// One immutable write-ahead command. Its exact resource keys, expected revisions and prior-state
/// digest are bound to the same operation attempt and effect ID used by the shared journal.
public struct PortalCommand: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: AccountTeamScope
    public let operation: OperationIdentity
    public let effectID: EffectID
    public let mutation: PortalMutation
    public let preconditions: [PortalResourcePrecondition]
    public let observedPolicy: PortalObservedPolicy?
    public let expectedPriorStateDigest: SHA256Digest?
    public let desiredStateDigest: SHA256Digest

    public var resourceKeys: [PortalResourceKey] { mutation.resourceKeys }

    public init(
        scope: AccountTeamScope,
        operation: OperationIdentity,
        effectID: EffectID,
        mutation: PortalMutation,
        preconditions: [PortalResourcePrecondition],
        expectedPriorStateDigest: SHA256Digest?,
        desiredStateDigest: SHA256Digest,
        observedPolicy: PortalObservedPolicy? = nil
    ) throws {
        let keys = mutation.resourceKeys
        let preconditionKeys = preconditions.map(\.key)
        let team = scope.teamID.map { AccountTeamKey(accountID: scope.accountID, appleTeamID: $0) }
        let correctScope = team.map { owner in keys.allSatisfy { $0.accountTeam == owner } } ?? false
        let needsToken = observedPolicy == nil && mutation.existingStateMustMatch
        let correctRevisions = preconditions.allSatisfy { ($0.expectedRevision != nil) == needsToken }

        guard scope.teamID != nil,
              keys.count == mutation.requiredKinds.count,
              keys.map(\.kind) == mutation.requiredKinds,
              Set(keys).count == keys.count,
              preconditions.count == keys.count,
              Set(preconditionKeys) == Set(keys),
              correctScope,
              correctRevisions,
              observedPolicy?.covers(mutation) ?? true,
              (observedPolicy != nil || mutation.existingStateMustMatch) == (expectedPriorStateDigest != nil),
              mutation.hasValidBoundedPayload else {
            throw PortalContractFailure.invalid(operation: operation, scope: scope.scope)
        }

        for key in keys {
            guard try PortalResourceKey(identity: key.identity) == key else {
                throw PortalContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        }
        switch mutation {
        case .createProfile(_, let specification), .updateProfile(_, let specification):
            guard specification.appIDKey.accountTeam == team,
                  specification.certificateKeys.allSatisfy({ $0.accountTeam == team }),
                  specification.deviceKeys.allSatisfy({ $0.accountTeam == team }),
                  specification.appGroupKeys.allSatisfy({ $0.accountTeam == team }) else {
                throw PortalContractFailure.invalid(operation: operation, scope: scope.scope)
            }
        default:
            break
        }

        self.scope = scope
        self.operation = operation
        self.effectID = effectID
        self.mutation = mutation
        self.observedPolicy = observedPolicy
        self.preconditions = preconditions.sorted {
            if $0.key.kind.rawValue != $1.key.kind.rawValue {
                return $0.key.kind.rawValue < $1.key.kind.rawValue
            }
            return $0.key.resourceID.rawValue < $1.key.resourceID.rawValue
        }
        self.expectedPriorStateDigest = expectedPriorStateDigest
        self.desiredStateDigest = desiredStateDigest
    }

    /// Validates owner, attempt, generation, subject, revision digest and deadline before I/O.
    @_spi(PortalTransport)
    public func validateFrozenBindings(
        session: SessionLease,
        effect: EffectIntent,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw PortalContractFailure.cancelled(operation: operation, scope: scope.scope) }
        try session.validate(scope: scope, purpose: .portalMutation, at: now)
        guard !effect.deadline.isExpired(at: now) else {
            throw PortalContractFailure.expired(operation: operation, scope: scope.scope)
        }
        guard effect.deadline.instant <= session.deadline.instant else {
            throw PortalContractFailure.invalid(operation: operation, scope: scope.scope)
        }

        let team = AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!)
        var expectedSubjects: Set<EvidenceSubjectID> = [.team(team)]
        resourceKeys.forEach { expectedSubjects.insert($0.evidenceSubject) }
        let providedSubjects = Set(effect.subjectIDs)
        guard effect.operationID == operation.operationID,
              effect.attemptID == operation.attemptID,
              effect.effectID == effectID,
              effect.kind == .portalMutation,
              effect.scope == scope.scope,
              effect.generations == scope.generations,
              effect.subjectIDs.count == providedSubjects.count,
              providedSubjects == expectedSubjects,
              effect.priorDigest == expectedPriorStateDigest,
              effect.desiredDigest == desiredStateDigest,
              effect.requiresObservation else {
            throw PortalContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    /// Compares an authoritative preflight result with the frozen request. The transport must
    /// independently establish and enforce the corresponding server-side precondition at submission.
    public func validate(
        current: PortalRevisionSnapshot,
        session: SessionLease,
        effect: EffectIntent,
        at now: MonotonicInstant
    ) throws {
        try validateFrozenBindings(session: session, effect: effect, at: now)
        let actual = Dictionary(uniqueKeysWithValues: current.resources.map { ($0.key, $0.state) })
        guard observedPolicy == nil, current.scope == scope,
              current.scope.generations == session.scope.generations,
              Set(actual.keys) == Set(preconditions.map(\.key)),
              preconditions.allSatisfy({ precondition in
                  if let revision = precondition.expectedRevision {
                      return actual[precondition.key] == .present(.server(revision))
                  }
                  return actual[precondition.key] == .absent
              }) else {
            throw PortalContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    /// Local preflight only. M05 must still establish exact consent, route eligibility, bounded
    /// impact and single-use writer admission immediately before submission. No remote CAS implied.
    @_spi(PortalTransport)
    public func validatePinnedSideSignAdmission(original: PortalMutationScan, fresh: PortalMutationScan,
                                                session: SessionLease, effect: EffectIntent,
                                                at now: MonotonicInstant) throws {
        try validateFrozenBindings(session: session, effect: effect, at: now)
        guard observedPolicy != nil else {
            throw PortalContractFailure.make(.unavailable, domain: .authorization, operation: operation, scope: scope.scope)
        }
        let expected: PortalResourceRevisionObservation.State = mutation.createsResource ? .absent : .present(.unversioned)
        let keys = Set(resourceKeys)
        guard original.requestID != fresh.requestID, original.completed <= fresh.started, fresh.completed <= now,
              [original, fresh].allSatisfy({ scan in
                  scan.leaseID == session.leaseID && scan.snapshot.scope == scope
                      && scan.digest == expectedPriorStateDigest
                      && Set(scan.snapshot.resources.map(\.key)) == keys
                      && scan.snapshot.resources.allSatisfy { $0.state == expected }
              }) else {
            throw PortalContractFailure.stale(operation: operation, scope: scope.scope)
        }
    }

    public var description: String { "PortalCommand(<redacted>)" }
    public var debugDescription: String { description }
}

public enum PortalResourceState: Hashable, Sendable {
    case present(version: PortalResourceVersion, stateDigest: SHA256Digest)
    case absent
    case unknown
}

public struct PortalResourceResult: Hashable, Sendable {
    public let key: PortalResourceKey
    public let state: PortalResourceState
    /// The observed remote identity for a successful creation whose server ID was
    /// assigned at submission. The original effect key remains the receipt subject.
    public let createdResource: PortalResourceKey?

    public init(key: PortalResourceKey, state: PortalResourceState, createdResource: PortalResourceKey? = nil) {
        self.key = key
        self.state = state
        self.createdResource = createdResource
    }
}

/// Mutation receipt retains the shared effect evidence and exact team-scoped keys. Partial or
/// unknown outcomes remain uncertain and must be reconciled before another mutation attempt.
public struct PortalReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let effectID: EffectID
    public let scope: AccountTeamScope
    public let effectReceipt: EffectReceipt
    public let resourceResults: [PortalResourceResult]

    public var certainty: EffectCertainty { effectReceipt.certainty }
    public var requiresReconciliation: Bool { certainty == .partial || certainty == .unknown }

    public init(
        command: PortalCommand,
        effect: EffectIntent,
        effectReceipt: EffectReceipt,
        resourceResults: [PortalResourceResult]
    ) throws {
        let team = command.scope.teamID.map {
            AccountTeamKey(accountID: command.scope.accountID, appleTeamID: $0)
        }
        var expectedSubjects: Set<EvidenceSubjectID> = team.map { [.team($0)] } ?? []
        command.resourceKeys.forEach { expectedSubjects.insert($0.evidenceSubject) }
        let providedSubjects = Set(effect.subjectIDs)
        let resultKeys = resourceResults.map(\.key)
        guard effect.kind == .portalMutation,
              effect.operationID == command.operation.operationID,
              effect.attemptID == command.operation.attemptID,
              effect.effectID == command.effectID,
              effect.scope == command.scope.scope,
              effect.generations == command.scope.generations,
              effect.priorDigest == command.expectedPriorStateDigest,
              effect.desiredDigest == command.desiredStateDigest,
              effect.requiresObservation,
              effect.subjectIDs.count == providedSubjects.count,
              providedSubjects == expectedSubjects,
              effectReceipt.operationID == effect.operationID,
              effectReceipt.effectID == effect.effectID,
              effectReceipt.scope == effect.scope,
              effectReceipt.generations == effect.generations,
              effectReceipt.subjectIDs == effect.subjectIDs,
              effectReceipt.evidence.expectedDigest == effect.desiredDigest,
              Set(resultKeys).count == resultKeys.count,
              Set(resultKeys).isSubset(of: Set(command.resourceKeys)),
              resultKeys.allSatisfy({ $0.accountTeam == team }),
              resourceResults.allSatisfy({ result in
                  guard let created = result.createdResource else { return true }
                  guard case .present = result.state else { return false }
                  return command.mutation.createsResource && created.kind == result.key.kind
                      && created.accountTeam == result.key.accountTeam
              }),
              effectReceipt.certainty == .confirmed || effectReceipt.certainty == .partial
                  || effectReceipt.certainty == .unknown else {
            throw PortalContractFailure.stale(operation: command.operation, scope: command.scope.scope)
        }
        if effectReceipt.certainty == .confirmed {
            guard Set(resultKeys) == Set(command.resourceKeys),
                  effectReceipt.evidence.actualDigest == effect.desiredDigest,
                  resourceResults.allSatisfy({
                      if case .unknown = $0.state { false } else { true }
                  }) else {
                throw PortalContractFailure.invalid(operation: command.operation, scope: command.scope.scope)
            }
        }
        if effectReceipt.certainty == .partial {
            guard !resourceResults.isEmpty else {
                throw PortalContractFailure.invalid(operation: command.operation, scope: command.scope.scope)
            }
        }
        if resourceResults.contains(where: { if case .unknown = $0.state { true } else { false } }) {
            guard effectReceipt.certainty == .partial || effectReceipt.certainty == .unknown else {
                throw PortalContractFailure.invalid(operation: command.operation, scope: command.scope.scope)
            }
        }

        self.operation = command.operation
        self.effectID = command.effectID
        self.scope = command.scope
        self.effectReceipt = effectReceipt
        self.resourceResults = resourceResults.sorted {
            if $0.key.kind.rawValue != $1.key.kind.rawValue {
                return $0.key.kind.rawValue < $1.key.kind.rawValue
            }
            return $0.key.resourceID.rawValue < $1.key.resourceID.rawValue
        }
    }

    public func validate(
        command: PortalCommand,
        effect: EffectIntent,
        current: PortalRevisionSnapshot,
        session: SessionLease,
        at now: MonotonicInstant
    ) throws {
        try command.validate(current: current, session: session, effect: effect, at: now)
        guard operation == command.operation,
              effectID == effect.effectID,
              scope == command.scope,
              effectReceipt.effectID == effect.effectID,
              effectReceipt.certainty == certainty else {
            throw PortalContractFailure.stale(operation: command.operation, scope: command.scope.scope)
        }
    }

    public var description: String { "PortalReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public struct PortalResourceObservation: Hashable, Sendable {
    public let key: PortalResourceKey
    public let state: PortalResourceState

    public init(key: PortalResourceKey, state: PortalResourceState) {
        self.key = key
        self.state = state
    }
}

/// State observed for the resources of a prior effect. A listing is never execution attribution.
/// The originating dispatch receipt is the authority for confirmed execution.
public struct PortalObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let attemptID: AttemptID
    public let observation: Observation
    public let certainty: EffectCertainty
    public let resources: [PortalResourceObservation]

    public var requiresReconciliation: Bool { certainty == .partial || certainty == .unknown }

    public init(
        attemptID: AttemptID,
        observation: Observation,
        certainty: EffectCertainty,
        resources: [PortalResourceObservation]
    ) throws {
        guard certainty != .confirmed,
              resources.count <= 2,
              Set(resources.map(\.key)).count == resources.count,
              resources.allSatisfy({
                  if case .unknown = $0.state {
                      certainty == .unknown || certainty == .partial || certainty == .unavailable
                  } else {
                      true
                  }
              }) else {
            throw PortalContractFailure.invalid(scope: observation.scope)
        }
        self.attemptID = attemptID
        self.observation = observation
        self.certainty = certainty
        self.resources = resources.sorted {
            if $0.key.kind.rawValue != $1.key.kind.rawValue {
                return $0.key.kind.rawValue < $1.key.kind.rawValue
            }
            return $0.key.resourceID.rawValue < $1.key.resourceID.rawValue
        }
    }

    public func validate(intent: EffectIntent, session: SessionLease, at now: MonotonicInstant) throws {
        let operation = OperationIdentity(operationID: intent.operationID, attemptID: intent.attemptID)
        if Task.isCancelled {
            throw PortalContractFailure.cancelled(operation: operation, scope: intent.scope)
        }
        guard !intent.deadline.isExpired(at: now) else {
            throw PortalContractFailure.expired(operation: operation, scope: intent.scope)
        }

        let expectedScope: AccountTeamScope
        do {
            expectedScope = try AccountTeamScope(scope: intent.scope, generations: intent.generations)
        } catch {
            throw PortalContractFailure.stale(operation: operation, scope: intent.scope)
        }
        guard intent.deadline.instant <= session.deadline.instant else {
            throw PortalContractFailure.invalid(operation: operation, scope: intent.scope)
        }
        try session.validate(scope: expectedScope, purpose: .portalRead, at: now)

        let expectedKeys = intent.subjectIDs.compactMap { subject -> AccountTeamResourceKey? in
            guard case .accountTeamResource(let key) = subject else { return nil }
            return key
        }
        let expectedSubjects = Set(intent.subjectIDs)
        let observedSubjects = Set(observation.subjectIDs)
        let expectedTeam = expectedScope.teamID.map {
            AccountTeamKey(accountID: expectedScope.accountID, appleTeamID: $0)
        }
        guard intent.kind == .portalMutation,
              intent.effectID == observation.effectID,
              intent.operationID == observation.operationID,
              intent.attemptID == attemptID,
              intent.scope == observation.scope,
              intent.generations == observation.generations,
              observation.evidence.expectedDigest == intent.desiredDigest,
              intent.subjectIDs.count == expectedSubjects.count,
              expectedSubjects == observedSubjects,
              expectedKeys.count > 0,
              expectedKeys.count <= 2,
              expectedKeys.allSatisfy({ $0.accountTeam == expectedTeam }),
              Set(resources.map(\.key.identity)) == Set(expectedKeys),
              resources.count == expectedKeys.count else {
            throw PortalContractFailure.stale(operation: operation, scope: intent.scope)
        }
    }

    public var description: String { "PortalObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// M05 public boundary. Implementations validate all frozen bindings before I/O and bound
/// read concurrency. The owning writer serializes local dispatch admission for an authorized policy. A sent mutation with a lost reply is
/// reported as unknown and reconciled; it is never blindly repeated. Implementations retain the
/// last-good snapshot until a complete validated result is available.
public protocol PortalPort: Sendable {
    func teams(_ session: SessionLease) async throws -> [TeamDescriptor]
    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot
    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation
}

