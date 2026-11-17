import CryptoKit
import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// Record codes are reserved in the existing M17 OwnerRecord table. Recovery metadata never
/// creates a second authoritative database and contains no credential bytes or filesystem paths.
enum RecoveryRecordKind: Int16, Codable, CaseIterable, Sendable {
    case binding = 110
    case reservation = 113
}

/// Exact logical identity plus a conservative physical conflict key. Until the storage
/// authorities can certify distinct namespaces, root and namespace labels cannot split a fence.
struct RecoveryPhysicalResourceIdentity: Codable, Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible {
    enum Storage: String, Codable, Hashable, Sendable {
        case vault
        case files
    }

    let installationID: InstallationID
    let family: RecoveryResourceFamily
    let owner: ProtectedValueOwner
    let storage: Storage
    let rootID: UUID?
    let namespaceDigest: String?
    let scope: Scope
    let generations: ContextGenerations
    let resourceID: UUID

    init(
        family: RecoveryResourceFamily,
        storage: Storage,
        rootID: UUID? = nil,
        namespaceDigest: String? = nil,
        scope: Scope,
        generations: ContextGenerations,
        resourceID: UUID
    ) throws {
        let partitionStorage: RecoveryStorage = storage == .vault ? .vault : .files(rootID: rootID ?? .zero)
        guard (try? StoreRevision(
                schemaID: StoreSchemaID(rawValue: UUID.zero),
                schemaVersion: 1,
                scope: scope,
                generations: generations,
                value: 1
              )) != nil,
              (try? RecoveryPartition(family: family, scope: scope, storage: partitionStorage)) != nil,
              (storage == .vault ? rootID == nil : namespaceDigest == nil),
              namespaceDigest.map(Self.validDigest) ?? true else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: scope)
        }
        self.installationID = scope.installationID
        self.family = family
        owner = family.owner
        self.storage = storage
        self.rootID = rootID
        self.namespaceDigest = namespaceDigest
        self.scope = scope
        self.generations = generations
        self.resourceID = resourceID
    }

    static func from(_ resource: RecoveryResource) throws -> Self {
        switch resource.reference {
        case .vault(let reference, let digest):
            try Self(
                family: resource.key.partition.family,
                storage: .vault,
                namespaceDigest: digest.hex,
                scope: reference.scope,
                generations: reference.generations,
                resourceID: reference.id
            )
        case .file(let reference):
            try Self(
                family: resource.key.partition.family,
                storage: .files,
                rootID: reference.rootID,
                scope: reference.scope,
                generations: reference.generations,
                resourceID: reference.id
            )
        }
    }

    static func from(_ reference: SecretRef) -> Self? {
        guard let family = RecoveryResourceFamily.family(for: reference) else { return nil }
        return try? Self(
            family: family,
            storage: .vault,
            scope: reference.scope,
            generations: reference.generations,
            resourceID: reference.id
        )
    }

    static func from(_ reference: ProtectedFileReference) -> Self? {
        guard let family = RecoveryResourceFamily.fileFamily(for: reference.owner) else { return nil }
        return try? Self(
            family: family,
            storage: .files,
            rootID: reference.rootID,
            scope: reference.scope,
            generations: reference.generations,
            resourceID: reference.id
        )
    }

    static func fromFileOutput(
        owner: ProtectedValueOwner,
        rootID: UUID?,
        scope: Scope,
        resourceID: UUID,
        generations: ContextGenerations = ContextGenerations()
    ) -> Self? {
        guard let family = RecoveryResourceFamily.fileFamily(for: owner) else { return nil }
        return try? Self(
            family: family,
            storage: .files,
            rootID: rootID,
            scope: scope,
            generations: generations,
            resourceID: resourceID
        )
    }

    func conflicts(with other: Self) -> Bool {
        installationID == other.installationID && storage == other.storage && resourceID == other.resourceID
    }

    var stableIdentity: String {
        let canonical = (try? RecoveryRecordCodec.canonicalEncode(self)) ?? Data()
        return Self.hex(SHA256.hash(data: canonical))
    }

    var description: String { "RecoveryPhysicalResourceIdentity(<redacted>)" }
    var debugDescription: String { description }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private enum CodingKeys: String, CodingKey {
        case installationID, family, owner, storage, rootID, namespaceDigest, scope, generations, resourceID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let family = RecoveryResourceFamily(rawValue: try container.decode(String.self, forKey: .family)),
              let owner = ProtectedValueOwner(rawValue: try container.decode(String.self, forKey: .owner)),
              family.owner == owner else {
            throw DecodingError.dataCorruptedError(forKey: .family, in: container, debugDescription: "Invalid recovery owner binding")
        }
        let installationID = try container.decode(InstallationID.self, forKey: .installationID)
        try self.init(
            family: family,
            storage: container.decode(Storage.self, forKey: .storage),
            rootID: container.decodeIfPresent(UUID.self, forKey: .rootID),
            namespaceDigest: container.decodeIfPresent(String.self, forKey: .namespaceDigest),
            scope: container.decode(Scope.self, forKey: .scope),
            generations: container.decode(ContextGenerations.self, forKey: .generations),
            resourceID: container.decode(UUID.self, forKey: .resourceID)
        )
        guard installationID == self.installationID else {
            throw DecodingError.dataCorruptedError(forKey: .installationID, in: container, debugDescription: "Installation does not match scope")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(installationID, forKey: .installationID)
        try container.encode(family.rawValue, forKey: .family)
        try container.encode(owner.rawValue, forKey: .owner)
        try container.encode(storage, forKey: .storage)
        try container.encodeIfPresent(rootID, forKey: .rootID)
        try container.encodeIfPresent(namespaceDigest, forKey: .namespaceDigest)
        try container.encode(scope, forKey: .scope)
        try container.encode(generations, forKey: .generations)
        try container.encode(resourceID, forKey: .resourceID)
    }
}

private extension UUID {
    static let zero = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
}

private extension RecoveryResourceFamily {
    static func family(for reference: SecretRef) -> Self? {
        switch (reference.owner, reference.purpose) {
        case (.accounts, .accountCredential): .accountCredentials
        case (.anisette, .providerState): .anisetteState
        case (.identities, .signingKey): .signingKeys
        case (.pairing, .pairingCredential): .pairingState
        case (.backup, .backup): .backupState
        case (.accountTransfer, .accountTransfer): .accountTransferState
        default: nil
        }
    }

    static func fileFamily(for owner: ProtectedValueOwner) -> Self? {
        switch owner {
        case .identities: .identityFiles
        case .provisioning: .provisioningFiles
        case .artifacts: .artifactFiles
        case .pairing: .pairingState
        case .appManagement: .selfUpdateHandoff
        case .backup: .backupState
        case .accountTransfer: .accountTransferState
        case .diagnostics: .diagnosticsExports
        default: nil
        }
    }
}

struct RecoveryOwnerReferenceIndex: Sendable {
    var references: Set<RecoveryPhysicalResourceIdentity> = []
    var uncertainFamilies: Set<RecoveryResourceFamily> = []
    var uncertainStorage: Set<RecoveryPhysicalResourceIdentity.Storage> = []

    mutating func add(_ reference: SecretRef) {
        if let identity = RecoveryPhysicalResourceIdentity.from(reference) {
            references.insert(identity)
        } else {
            switch reference.owner {
            case .accounts: uncertainFamilies.insert(.accountCredentials)
            case .anisette: uncertainFamilies.insert(.anisetteState)
            case .identities: uncertainFamilies.formUnion([.signingKeys, .identityFiles])
            case .pairing: uncertainFamilies.insert(.pairingState)
            case .accountTransfer: uncertainFamilies.insert(.accountTransferState)
            case .backup: uncertainFamilies.insert(.backupState)
            case .provisioning: uncertainFamilies.insert(.provisioningFiles)
            case .artifacts: uncertainFamilies.insert(.artifactFiles)
            case .appManagement: uncertainFamilies.insert(.selfUpdateHandoff)
            case .diagnostics: uncertainFamilies.insert(.diagnosticsExports)
            case .appPresentation: uncertainFamilies.formUnion(RecoveryResourceFamily.allCases)
            }
        }
    }

    mutating func add(_ reference: ProtectedFileReference) {
        if let identity = RecoveryPhysicalResourceIdentity.from(reference) {
            references.insert(identity)
        } else {
            switch reference.owner {
            case .accounts: uncertainFamilies.insert(.accountCredentials)
            case .anisette: uncertainFamilies.insert(.anisetteState)
            case .identities: uncertainFamilies.formUnion([.signingKeys, .identityFiles])
            case .pairing: uncertainFamilies.insert(.pairingState)
            case .accountTransfer: uncertainFamilies.insert(.accountTransferState)
            case .backup: uncertainFamilies.insert(.backupState)
            case .provisioning: uncertainFamilies.insert(.provisioningFiles)
            case .artifacts: uncertainFamilies.insert(.artifactFiles)
            case .appManagement: uncertainFamilies.insert(.selfUpdateHandoff)
            case .diagnostics: uncertainFamilies.insert(.diagnosticsExports)
            case .appPresentation: uncertainFamilies.formUnion(RecoveryResourceFamily.allCases)
            }
        }
    }

    func conflicts(with reservation: RecoveryPhysicalResourceIdentity, in installation: InstallationID) -> Bool {
        reservation.installationID == installation
            && (uncertainStorage.contains(reservation.storage)
                || uncertainFamilies.contains(reservation.family)
                || references.contains { $0.conflicts(with: reservation) })
    }
}

extension OwnerStoreRecord {
    var recoveryReferenceIndex: RecoveryOwnerReferenceIndex {
        var index = RecoveryOwnerReferenceIndex()
        switch self {
        case .account(let value):
            if let reference = value.credentialReference { index.add(reference) }
        case .session(let value):
            index.add(value.credentialReference)
        case .provider(let value):
            if let reference = value.adiIdentifierReference { index.add(reference) }
            if let reference = value.adiBlobReference { index.add(reference) }
        case .pairing(let value): index.add(value.credential)
        case .artifact, .signingArtifact, .backup:
            // These DTOs contain business-side handles. Their owners have not established
            // that any handle is the protected file ID or that its root is the transfer root.
            index.uncertainStorage.insert(.files)
        case .identity: index.uncertainFamilies.insert(.signingKeys)
        case .profileSet: index.uncertainFamilies.insert(.provisioningFiles)
        case .configuration, .teamMembership, .portalSnapshot, .device, .installedApplication,
             .catalogApplication, .operation, .notificationProjection, .widgetProjection:
            break
        }
        return index
    }
}

struct RecoveryBindingPayload: Codable, Hashable, Sendable {
    static let version = 1
    let version: Int
    let identity: RecoveryPhysicalResourceIdentity
    let holder: StoreOwner
    let sourceRecordDigest: String
    let sourceRevision: UInt64
    let operation: OperationIdentity

    init(identity: RecoveryPhysicalResourceIdentity, holder: StoreOwner, sourceRecordDigest: String,
         sourceRevision: UInt64, operation: OperationIdentity) {
        version = Self.version
        self.identity = identity
        self.holder = holder
        self.sourceRecordDigest = sourceRecordDigest
        self.sourceRevision = sourceRevision
        self.operation = operation
    }

    func validate(scope: Scope, generations: ContextGenerations) throws {
        guard version == Self.version,
              recoveryGenerationsFit(generations, scope: scope),
              recoveryGenerationsFit(identity.generations, scope: identity.scope),
              identity.installationID == scope.installationID,
              identity.owner == identity.family.owner,
              sourceRevision > 0, sourceRecordDigest.count == 64,
              sourceRecordDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, identity, holder, sourceRecordDigest, sourceRevision, operation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let holder = StoreOwner(rawValue: try container.decode(String.self, forKey: .holder)) else {
            throw DecodingError.dataCorruptedError(forKey: .holder, in: container, debugDescription: "Unknown owner")
        }
        version = try container.decode(Int.self, forKey: .version)
        identity = try container.decode(RecoveryPhysicalResourceIdentity.self, forKey: .identity)
        self.holder = holder
        sourceRecordDigest = try container.decode(String.self, forKey: .sourceRecordDigest)
        sourceRevision = try container.decode(UInt64.self, forKey: .sourceRevision)
        operation = try container.decode(OperationIdentity.self, forKey: .operation)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(identity, forKey: .identity)
        try container.encode(holder.rawValue, forKey: .holder)
        try container.encode(sourceRecordDigest, forKey: .sourceRecordDigest)
        try container.encode(sourceRevision, forKey: .sourceRevision)
        try container.encode(operation, forKey: .operation)
    }
}

private func recoveryGenerationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
    (generations.account == nil || scope.accountID != nil)
        && (generations.session == nil || scope.accountID != nil)
        && (generations.team == nil || (scope.accountID != nil && scope.teamID != nil))
        && (generations.device == nil || scope.deviceID != nil)
        && (generations.pairing == nil || scope.deviceID != nil)
}

struct RecoveryReservationPayload: Codable, Hashable, Sendable {
    static let version = 1
    let version: Int
    let id: UUID
    let identity: RecoveryPhysicalResourceIdentity
    let operation: OperationIdentity
    let expectedStoreRevision: UInt64
    let state: State

    enum State: String, Codable, Hashable, Sendable { case active }

    init(id: UUID, identity: RecoveryPhysicalResourceIdentity, operation: OperationIdentity,
         expectedStoreRevision: UInt64) {
        version = Self.version
        self.id = id
        self.identity = identity
        self.operation = operation
        self.expectedStoreRevision = expectedStoreRevision
        state = .active
    }

    func validate(scope: Scope, generations: ContextGenerations) throws {
        guard version == Self.version, state == .active, identity.scope == scope,
              identity.generations == generations, identity.installationID == scope.installationID else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
    }
}

private struct RecoveryRecordEnvelope: Codable, Hashable, Sendable {
    let format: String
    let version: Int
    let kind: RecoveryRecordKind
    let key: String
    let payload: Data
    let digest: String
}

enum RecoveryRecordCodec {
    static let maximumBytes = 64 * 1_024
    private static let format = "com.bystore.persistence.recovery-record"

    static func key(kind: RecoveryRecordKind, identity: String) -> String {
        let digest = SHA256.hash(data: Data("\(kind.rawValue):\(identity)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "!bystore-recovery-v1!\(kind.rawValue)!\(digest)"
    }

    static func encode<T: Codable & Sendable>(_ value: T, kind: RecoveryRecordKind, key: String) throws -> Data {
        guard validKey(key, kind: kind) else { throw ResourceRecoveryStoreFailure.make(.invalidInput) }
        let payload = try canonicalEncode(value)
        let unsigned = RecoveryRecordEnvelope(format: format, version: 1, kind: kind, key: key,
                                              payload: payload, digest: "")
        let digest = SHA256.hash(data: try canonicalEncode(unsigned)).map { String(format: "%02x", $0) }.joined()
        let bytes = try canonicalEncode(RecoveryRecordEnvelope(format: format, version: 1, kind: kind,
                                                                key: key, payload: payload, digest: digest))
        guard bytes.count <= maximumBytes else { throw ResourceRecoveryStoreFailure.make(.invalidInput) }
        return bytes
    }

    static func decode<T: Codable & Sendable>(_ type: T.Type, from bytes: Data,
                                              kind: RecoveryRecordKind, key: String) throws -> T {
        guard bytes.count <= maximumBytes, validKey(key, kind: kind) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure)
        }
        let envelope = try canonicalDecode(RecoveryRecordEnvelope.self, from: bytes)
        guard envelope.format == format, envelope.version == 1, envelope.kind == kind,
              envelope.key == key, envelope.digest.count == 64 else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure)
        }
        let unsigned = RecoveryRecordEnvelope(format: envelope.format, version: envelope.version,
                                              kind: envelope.kind, key: envelope.key,
                                              payload: envelope.payload, digest: "")
        let expected = SHA256.hash(data: try canonicalEncode(unsigned)).map { String(format: "%02x", $0) }.joined()
        guard expected == envelope.digest else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
        return try canonicalDecode(type, from: envelope.payload)
    }

    static func canonicalEncode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func canonicalDecode<T: Decodable & Encodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            let value = try JSONDecoder().decode(type, from: data)
            guard try canonicalEncode(value) == data else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
            return value
        } catch {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure)
        }
    }

    private static func validKey(_ value: String, kind: RecoveryRecordKind) -> Bool {
        let prefix = "!bystore-recovery-v1!\(kind.rawValue)!"
        guard value.hasPrefix(prefix) else { return false }
        let suffix = value.dropFirst(prefix.count)
        return suffix.count == 64 && suffix.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

enum ResourceRecoveryStoreFailure {
    static func make(_ code: FailureCode, scope: Scope? = nil) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .persistence,
            code: code,
            phase: .validating,
            retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
        ), scope: scope)
    }
}

/// M17's bounded recovery surface. This position stores identities and reservation fences only;
/// inventory completeness, owner approvals, journal/outbox discovery and cleanup stay unavailable
/// until their later canonical tasks provide authoritative producers.
public actor ResourceRecoveryStore: PersistenceResourceRecoveryPort {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let clock: any MonotonicClock
    private var activeView: ResourceRecoveryView?

    public init(store: PrivateStore, schema: StoreSchema, clock: any MonotonicClock) throws {
        guard schema.version == PrivateStore.recoveryWriterSchemaVersion else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.clock = clock
    }

    public func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView {
        let installationID = await store.installationIdentity
        guard request.installationID == installationID else {
            throw ResourceRecoveryStoreFailure.make(.userRejected)
        }
        guard !request.deadline.isExpired(at: clock.now()) else {
            throw ResourceRecoveryStoreFailure.make(.deadlineExceeded)
        }
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let view = try ResourceRecoveryView(id: UUID(), revision: revision, deadline: request.deadline)
        activeView = view
        return view
    }

    public func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> {
        try validate(request.query.view)
        return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
    }

    public func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        try validate(request.query.view)
        return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
    }

    public func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt {
        throw ResourceRecoveryStoreFailure.make(.unavailable, scope: proposal.identity.resource.key.partition.scope)
    }

    public func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt {
        throw ResourceRecoveryStoreFailure.make(.unavailable, scope: authorization.receipt.identity.resource.key.partition.scope)
    }

    public func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt? {
        try validate(view)
        throw ResourceRecoveryStoreFailure.make(.unavailable, scope: identity.resource.key.partition.scope)
    }

    public func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt {
        try validate(view)
        throw ResourceRecoveryStoreFailure.make(.unavailable, scope: identity.resource.key.partition.scope)
    }

    public func resolveHold(_ approval: RecoveryHoldResolutionApproval) async throws -> RecoveryHoldResolutionReceipt {
        throw ResourceRecoveryStoreFailure.make(.unavailable, scope: approval.request.resource.key.partition.scope)
    }

    public func endRecovery(_ view: ResourceRecoveryView) async {
        if activeView == view { activeView = nil }
    }

    private func validate(_ view: ResourceRecoveryView) throws {
        try view.validate(at: clock.now())
        guard activeView == view else { throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope) }
    }
}
