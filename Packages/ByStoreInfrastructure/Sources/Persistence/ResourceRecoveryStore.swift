import CryptoKit
import Foundation
@_spi(PrivateStore) import ByStoreDomain

/// Record codes are reserved in the existing M17 OwnerRecord table. Recovery metadata never
/// creates a second authoritative database and contains no credential bytes or filesystem paths.
enum RecoveryRecordKind: Int16, Codable, CaseIterable, Sendable {
    case binding = 110
    case reservation = 113
    case journalOperationBinding = 114
    case eventConsumerObligation = 115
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

private struct RecoveryDiscoveryScan<Entry: Hashable & Sendable> {
    let query: RecoveryInventoryQuery
    var afterKey: String?
    var scannedRows: UInt64 = 0
    var emittedCount: UInt64 = 0
    var pending: [Entry] = []
    var exhausted = false
    var issue: RecoveryInventoryIssue?
    var currentCursorID: UUID?
    var cachedInputCursorID: UUID?
    var cachedInputScannedCount: UInt64?
    var cachedPage: RecoveryInventoryPage<Entry>?
    var initialPage: RecoveryInventoryPage<Entry>?
}

private struct RecoveryDiscoveryRegistry<Entry: Hashable & Sendable> {
    var scans: [UUID: RecoveryDiscoveryScan<Entry>] = [:]
    var scanOrder: [UUID] = []
    var cursorToScan: [UUID: UUID] = [:]
    var initialQueryToScan: [RecoveryInventoryQuery: UUID] = [:]

    mutating func retain(_ scan: RecoveryDiscoveryScan<Entry>, for id: UUID) {
        scans[id] = scan
        scanOrder.append(id)
    }

    /// Only completed read-only scans may be evicted. Active cursors and incomplete evidence
    /// remain bound to their original query until the view ends or a new view replaces it.
    mutating func evictOldestCompleted() -> Bool {
        guard let id = scanOrder.first(where: { candidate in
            guard let scan = scans[candidate] else { return false }
            return scan.exhausted && scan.issue == nil && scan.pending.isEmpty
        }), let scan = scans.removeValue(forKey: id) else {
            return false
        }
        scanOrder.removeAll { $0 == id }
        cursorToScan = cursorToScan.filter { $0.value != id }
        if initialQueryToScan[scan.query] == id {
            initialQueryToScan.removeValue(forKey: scan.query)
        }
        return true
    }
}

private struct RecoveryBindingViewSnapshot {
    let revision: StoreRevision
    let bindings: [RecoveryPhysicalResourceIdentity]
}

private struct VaultStorageDiscoveryScan {
    let query: RecoveryInventoryQuery
    var afterAccount: String?
    var emittedCount: UInt64 = 0
    var seenResourceIDs = Set<UUID>()
    var pending: [RecoveryStorageEntry] = []
    var exhausted = false
    var issue: RecoveryInventoryIssue?
    var inventoryRevision: UInt64?
    var leaseEpoch: UInt64?
    var protectionEpoch: UInt64?
    var metadataEpoch: UInt64?
    var currentCursorID: UUID?
    var cachedInputCursorID: UUID?
    var cachedInputScannedCount: UInt64?
    var cachedPage: RecoveryInventoryPage<RecoveryStorageEntry>?
    var initialPage: RecoveryInventoryPage<RecoveryStorageEntry>?
}

private struct VaultStorageDiscoveryRegistry {
    var scans: [UUID: VaultStorageDiscoveryScan] = [:]
    var scanOrder: [UUID] = []
    var cursorToScan: [UUID: UUID] = [:]
    var initialQueryToScan: [RecoveryInventoryQuery: UUID] = [:]

    mutating func retain(_ scan: VaultStorageDiscoveryScan, for id: UUID) {
        scans[id] = scan
        scanOrder.append(id)
    }

    mutating func evictOldestCompleted() -> Bool {
        guard let id = scanOrder.first(where: { candidate in
            guard let scan = scans[candidate] else { return false }
            return scan.exhausted && scan.pending.isEmpty && scan.issue == nil
        }), let scan = scans.removeValue(forKey: id) else { return false }
        scanOrder.removeAll { $0 == id }
        cursorToScan = cursorToScan.filter { $0.value != id }
        if initialQueryToScan[scan.query] == id { initialQueryToScan.removeValue(forKey: scan.query) }
        return true
    }
}

/// M17 recovery persistence uses the existing private store. Journal and event discovery is
/// read-only and revision-bound; owner completeness and destructive recovery remain later gates.
public actor ResourceRecoveryStore: PersistenceResourceRecoveryPort,
    RecoveryJournalDiscoveryPort, RecoveryOutboxDiscoveryPort {
    static let maximumRetainedDiscoverySessionsPerProducer = 256
    static let maximumDiscoveryRowsPerPage: UInt64 = 100_000
    private static let maximumVaultRowsScannedPerRequest: UInt64 = 4_096

    private let store: PrivateStore
    private let schema: StoreSchema
    private let clock: any MonotonicClock
    private let vault: ScopedVault?
    private let protectedFiles: ProtectedFileStore?
    private let discoveryRowsPerPage: UInt64
    private let vaultRowsScannedPerRequest: UInt64
    private var activeView: ResourceRecoveryView?
    private var recoveryViewTransitionInProgress = false
    private var discoveryInProgress = false
    private var journalScans = RecoveryDiscoveryRegistry<RecoveryJournalEntry>()
    private var outboxScans = RecoveryDiscoveryRegistry<RecoveryOutboxEntry>()
    private var outboxHoldScans = RecoveryDiscoveryRegistry<RecoveryOutboxHold>()
    private var vaultStorageScans = VaultStorageDiscoveryRegistry()
    private var vaultBindingSnapshot: RecoveryBindingViewSnapshot?
    private var fileBindingSnapshot: RecoveryBindingViewSnapshot?

    public init(
        store: PrivateStore,
        schema: StoreSchema,
        clock: any MonotonicClock,
        vault: ScopedVault? = nil,
        protectedFiles: ProtectedFileStore? = nil
    ) throws {
        guard schema.version == PrivateStore.recoveryWriterSchemaVersion else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.clock = clock
        self.vault = vault
        self.protectedFiles = protectedFiles
        discoveryRowsPerPage = Self.maximumDiscoveryRowsPerPage
        vaultRowsScannedPerRequest = Self.maximumVaultRowsScannedPerRequest
    }

    /// Smaller deterministic budgets let infrastructure tests exercise both bounded journal
    /// and Vault continuation without materializing large persistent fixtures.
    init(store: PrivateStore, schema: StoreSchema, clock: any MonotonicClock,
         discoveryRowsPerPage: UInt64, vault: ScopedVault? = nil,
         vaultRowsScannedPerRequest: UInt64? = nil,
         protectedFiles: ProtectedFileStore? = nil) throws {
        let vaultBudget = vaultRowsScannedPerRequest ?? Self.maximumVaultRowsScannedPerRequest
        guard schema.version == PrivateStore.recoveryWriterSchemaVersion,
              discoveryRowsPerPage > 0, vaultBudget > 0,
              vaultBudget <= Self.maximumVaultRowsScannedPerRequest else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.clock = clock
        self.vault = vault
        self.protectedFiles = protectedFiles
        self.discoveryRowsPerPage = discoveryRowsPerPage
        self.vaultRowsScannedPerRequest = vaultBudget
    }

    var retainedDiscoverySessionCountForTesting: Int {
        journalScans.scans.count + outboxScans.scans.count + outboxHoldScans.scans.count + vaultStorageScans.scans.count
    }

    public func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView {
        guard !recoveryViewTransitionInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        recoveryViewTransitionInProgress = true
        defer { recoveryViewTransitionInProgress = false }

        let installationID = await store.installationIdentity
        guard request.installationID == installationID else {
            throw ResourceRecoveryStoreFailure.make(.userRejected)
        }
        guard !request.deadline.isExpired(at: clock.now()) else {
            throw ResourceRecoveryStoreFailure.make(.deadlineExceeded)
        }
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let view = try ResourceRecoveryView(id: UUID(), revision: revision, deadline: request.deadline)
        let previousView = activeView
        activeView = nil
        journalScans = RecoveryDiscoveryRegistry()
        outboxScans = RecoveryDiscoveryRegistry()
        outboxHoldScans = RecoveryDiscoveryRegistry()
        vaultStorageScans = VaultStorageDiscoveryRegistry()
        vaultBindingSnapshot = nil
        fileBindingSnapshot = nil
        if let previousView {
            await protectedFiles?.endRecoveryInventory(previousView)
        }
        activeView = view
        return view
    }

    public func journalInventory(
        _ request: RecoveryInventoryRequest
    ) async throws -> RecoveryInventoryPage<RecoveryJournalEntry> {
        guard case .journal = request.query.target else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        let result = try await discoveryPage(request, registry: journalScans) { row in
            row.entries.compactMap { entry in
                guard case .journal(let journalEntry) = entry else { return nil }
                return journalEntry
            }
        }
        journalScans = result.registry
        return result.page
    }

    public func outboxEntries(
        _ request: RecoveryInventoryRequest
    ) async throws -> RecoveryInventoryPage<RecoveryOutboxEntry> {
        guard case .outbox = request.query.target else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        let result = try await discoveryPage(request, registry: outboxScans) { row in
            row.entries.compactMap { entry in
                guard case .outbox(let outboxEntry) = entry else { return nil }
                return outboxEntry
            }
        }
        outboxScans = result.registry
        return result.page
    }

    public func outboxInventory(
        _ request: RecoveryInventoryRequest
    ) async throws -> RecoveryInventoryPage<RecoveryOutboxHold> {
        guard case .outbox = request.query.target else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        let result = try await discoveryPage(request, registry: outboxHoldScans) { row in
            row.entries.compactMap { entry in
                guard case .outbox(.hold(let hold)) = entry else { return nil }
                return hold
            }
        }
        outboxHoldScans = result.registry
        return result.page
    }

    public func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> {
        try validate(request.query.view)
        return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
    }

    public func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        guard case .storage(let partition) = request.query.target else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        if partition.storage != .vault {
            return try await protectedFileStoragePage(request, partition: partition)
        }
        let result = try await vaultStorageDiscoveryPage(request, registry: vaultStorageScans)
        vaultStorageScans = result.registry
        return result.page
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
        if activeView == view {
            activeView = nil
            journalScans = RecoveryDiscoveryRegistry()
            outboxScans = RecoveryDiscoveryRegistry()
            outboxHoldScans = RecoveryDiscoveryRegistry()
            vaultStorageScans = VaultStorageDiscoveryRegistry()
            vaultBindingSnapshot = nil
            fileBindingSnapshot = nil
            await protectedFiles?.endRecoveryInventory(view)
        }
    }

    private func protectedFileStoragePage(
        _ request: RecoveryInventoryRequest,
        partition: RecoveryPartition
    ) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        let view = request.query.view
        guard !discoveryInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
        }
        discoveryInProgress = true
        defer { discoveryInProgress = false }
        try validate(view)
        guard case .files = partition.storage,
              partition.scope.installationID == view.revision.scope.installationID else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: partition.scope)
        }
        guard let protectedFiles else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
        }

        let before = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard before == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
        }
        if let cached = fileBindingSnapshot {
            guard cached.revision == view.revision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
        } else {
            do {
                let bindings = try await store.recoveryBindingSnapshot(schema: schema, expectedRevision: view.revision)
                try validate(view)
                let afterRead = try await store.recoveryStoreRevision(schema: schema)
                try validate(view)
                guard afterRead == view.revision else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                fileBindingSnapshot = RecoveryBindingViewSnapshot(
                    revision: view.revision,
                    bindings: bindings.map(\.identity).filter { $0.storage == .files }
                )
            } catch let failure as Failure where failure.code == .integrityFailure {
                return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.corrupt))
            }
        }
        guard let snapshot = fileBindingSnapshot, snapshot.revision == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
        }
        let page = try await protectedFiles.recoveryStorageInventoryPage(
            request, registeredBindings: snapshot.bindings
        )
        try validate(view)
        let after = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard after == view.revision else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.stale))
        }
        return page
    }

    private func discoveryPage<Entry: Hashable & Sendable>(
        _ request: RecoveryInventoryRequest,
        registry: RecoveryDiscoveryRegistry<Entry>,
        map: (PrivateJournalRecoveryRow) -> [Entry]
    ) async throws -> (page: RecoveryInventoryPage<Entry>, registry: RecoveryDiscoveryRegistry<Entry>) {
        let view = request.query.view
        // Actor reentrancy across the Core Data awaits would otherwise let concurrent scans
        // publish stale copies of the same value registry. Reject overlap explicitly; callers
        // can retry against the same revision-bound query.
        guard !discoveryInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: view.revision.scope)
        }
        discoveryInProgress = true
        defer { discoveryInProgress = false }
        try validate(view)
        guard let partition = request.query.target.partition,
              partition.scope.installationID == view.revision.scope.installationID else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: view.revision.scope)
        }

        let liveRevision = try await store.recoveryStoreRevision(schema: schema)
        guard liveRevision.scope.installationID == view.revision.scope.installationID,
              liveRevision.schemaID == view.revision.schemaID,
              liveRevision.schemaVersion == view.revision.schemaVersion,
              liveRevision.value == view.revision.value else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
        }
        if Task.isCancelled {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
        }

        var updated = registry
        let scanID: UUID
        if let cursor = request.after {
            guard let found = updated.cursorToScan[cursor.id], var scan = updated.scans[found],
                  scan.query == request.query else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            scanID = found
            if scan.cachedInputCursorID == cursor.id,
               scan.cachedInputScannedCount == cursor.scannedCount,
               let cached = scan.cachedPage {
                return (cached, updated)
            }
            guard scan.currentCursorID == cursor.id, cursor.scannedCount == scan.emittedCount else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            if let previousInput = scan.cachedInputCursorID {
                updated.cursorToScan.removeValue(forKey: previousInput)
            }
            scan.cachedInputCursorID = cursor.id
            let pageAndScan = try await buildDiscoveryPage(request, scan: scan, partition: partition, map: map)
            var nextScan = pageAndScan.scan
            nextScan.cachedInputCursorID = cursor.id
            nextScan.cachedInputScannedCount = cursor.scannedCount
            nextScan.cachedPage = pageAndScan.page
            if case .next(let next) = pageAndScan.page.end {
                nextScan.currentCursorID = next.id
                updated.cursorToScan[next.id] = scanID
            } else {
                nextScan.currentCursorID = nil
            }
            updated.scans[scanID] = nextScan
            updated.cursorToScan[cursor.id] = scanID
            return (pageAndScan.page, updated)
        }

        if let existingID = updated.initialQueryToScan[request.query],
           let existing = updated.scans[existingID], let page = existing.initialPage {
            return (page, updated)
        }
        scanID = UUID()
        if updated.scans.count >= Self.maximumRetainedDiscoverySessionsPerProducer,
           !updated.evictOldestCompleted() {
            let unavailable = try RecoveryInventoryPage<Entry>(request: request, entries: [], end: .incomplete(.unavailable))
            return (unavailable, updated)
        }
        let initial = RecoveryDiscoveryScan<Entry>(query: request.query)
        let pageAndScan = try await buildDiscoveryPage(request, scan: initial, partition: partition, map: map)
        var nextScan = pageAndScan.scan
        nextScan.initialPage = pageAndScan.page
        if case .next(let next) = pageAndScan.page.end {
            nextScan.currentCursorID = next.id
            updated.cursorToScan[next.id] = scanID
        }
        updated.retain(nextScan, for: scanID)
        updated.initialQueryToScan[request.query] = scanID
        return (pageAndScan.page, updated)
    }

    private func buildDiscoveryPage<Entry: Hashable & Sendable>(
        _ request: RecoveryInventoryRequest,
        scan initialScan: RecoveryDiscoveryScan<Entry>,
        partition: RecoveryPartition,
        map: (PrivateJournalRecoveryRow) -> [Entry]
    ) async throws -> (page: RecoveryInventoryPage<Entry>, scan: RecoveryDiscoveryScan<Entry>) {
        var scan = initialScan
        var entries: [Entry] = []
        var rowsScannedThisPage: UInt64 = 0
        let capacity = RecoveryInventoryPage<Entry>.capacity
        if !scan.pending.isEmpty {
            let count = min(capacity, scan.pending.count)
            entries.append(contentsOf: scan.pending.prefix(count))
            scan.pending.removeFirst(count)
        }
        while entries.count < capacity, !scan.exhausted, scan.issue == nil {
            if Task.isCancelled {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            if rowsScannedThisPage >= discoveryRowsPerPage {
                if entries.isEmpty {
                    // Empty continuation pages are forbidden by the accepted cursor contract.
                    // One exhaustion probe permits an exact-limit empty inventory to complete;
                    // finding another row remains an explicit partial result.
                    let probe = try await store.readNextJournalRecoveryRow(
                        target: request.query.target,
                        expectedStoreRevision: request.query.view.revision.value,
                        afterKey: scan.afterKey,
                        schema: schema
                    )
                    try validate(request.query.view)
                    if Task.isCancelled {
                        throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
                    }
                    guard probe.storeRevision == request.query.view.revision.value else {
                        throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                    }
                    if probe.key == nil, probe.exhausted, !probe.incomplete {
                        scan.exhausted = true
                    } else {
                        scan.issue = .partial
                    }
                }
                break
            }
            let row = try await store.readNextJournalRecoveryRow(
                target: request.query.target,
                expectedStoreRevision: request.query.view.revision.value,
                afterKey: scan.afterKey,
                schema: schema
            )
            try validate(request.query.view)
            if Task.isCancelled {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            guard row.storeRevision == request.query.view.revision.value else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            if let key = row.key {
                guard scan.afterKey.map({ key > $0 }) ?? true else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
                }
                scan.afterKey = key
                let (nextRows, overflow) = scan.scannedRows.addingReportingOverflow(1)
                guard !overflow else { throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope) }
                scan.scannedRows = nextRows
                rowsScannedThisPage += 1
            }
            scan.pending.append(contentsOf: map(row))
            if row.incomplete { scan.issue = .partial }
            if row.exhausted { scan.exhausted = true }
            if !scan.pending.isEmpty {
                let count = min(capacity - entries.count, scan.pending.count)
                entries.append(contentsOf: scan.pending.prefix(count))
                scan.pending.removeFirst(count)
            }
        }

        let (total, overflow) = scan.emittedCount.addingReportingOverflow(UInt64(entries.count))
        guard !overflow else { throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope) }
        scan.emittedCount = total
        let end: RecoveryInventoryPageEnd
        if let issue = scan.issue {
            end = .incomplete(issue)
        } else if scan.exhausted && scan.pending.isEmpty {
            end = .complete(RecoveryInventoryAttestation(
                id: UUID(), query: request.query, inventoryRevision: request.query.view.revision.value,
                scannedCount: total
            ))
        } else {
            guard !entries.isEmpty else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
            }
            end = .next(try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: total))
        }
        return (try RecoveryInventoryPage(request: request, entries: entries, end: end), scan)
    }

    private func validate(_ view: ResourceRecoveryView) throws {
        try view.validate(at: clock.now())
        guard !recoveryViewTransitionInProgress, activeView == view else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
        }
    }

    private func vaultStorageDiscoveryPage(
        _ request: RecoveryInventoryRequest,
        registry: VaultStorageDiscoveryRegistry
    ) async throws -> (page: RecoveryInventoryPage<RecoveryStorageEntry>, registry: VaultStorageDiscoveryRegistry) {
        let view = request.query.view
        guard !discoveryInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: view.revision.scope)
        }
        discoveryInProgress = true
        defer { discoveryInProgress = false }

        try validate(view)
        guard case .storage(let partition) = request.query.target,
              partition.storage == .vault,
              partition.scope.installationID == view.revision.scope.installationID else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: view.revision.scope)
        }

        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard currentRevision == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
        }
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
        }
        guard let vault else {
            return (try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable)), registry)
        }

        if let cached = vaultBindingSnapshot {
            guard cached.revision == view.revision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
        } else {
            do {
                let bindings = try await store.recoveryBindingSnapshot(schema: schema, expectedRevision: view.revision)
                try validate(view)
                let afterRead = try await store.recoveryStoreRevision(schema: schema)
                try validate(view)
                guard afterRead == view.revision else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                vaultBindingSnapshot = RecoveryBindingViewSnapshot(
                    revision: view.revision,
                    bindings: bindings.map(\.identity).filter { $0.storage == .vault }
                )
            } catch let failure as Failure where failure.code == .integrityFailure {
                return (try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.corrupt)), registry)
            }
        }
        guard let bindingSnapshot = vaultBindingSnapshot,
              bindingSnapshot.revision == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
        }

        var updated = registry
        let scanID: UUID
        var scan: VaultStorageDiscoveryScan
        if let cursor = request.after {
            guard let found = updated.cursorToScan[cursor.id],
                  let foundScan = updated.scans[found], foundScan.query == request.query else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            scanID = found
            scan = foundScan
            if scan.cachedInputCursorID == cursor.id,
               scan.cachedInputScannedCount == cursor.scannedCount,
               let cached = scan.cachedPage {
                let epochs = await vault.recoveryMetadataEpochs()
                try validate(view)
                guard epochs.lease == scan.leaseEpoch,
                      epochs.protection == scan.protectionEpoch,
                      epochs.metadata == scan.metadataEpoch else {
                    scan.issue = .stale
                    let stale = try RecoveryInventoryPage<RecoveryStorageEntry>(request: request, entries: [], end: .incomplete(.stale))
                    scan.cachedPage = stale
                    updated.scans[scanID] = scan
                    return (stale, updated)
                }
                return (cached, updated)
            }
            guard scan.currentCursorID == cursor.id, cursor.scannedCount == scan.emittedCount else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            if let previousInput = scan.cachedInputCursorID {
                updated.cursorToScan.removeValue(forKey: previousInput)
            }
            scan.cachedInputCursorID = cursor.id
        } else {
            if let existingID = updated.initialQueryToScan[request.query],
               let existing = updated.scans[existingID], let cached = existing.initialPage {
                let epochs = await vault.recoveryMetadataEpochs()
                try validate(view)
                guard epochs.lease == existing.leaseEpoch,
                      epochs.protection == existing.protectionEpoch,
                      epochs.metadata == existing.metadataEpoch else {
                    var staleScan = existing
                    staleScan.issue = .stale
                    let stale = try RecoveryInventoryPage<RecoveryStorageEntry>(request: request, entries: [], end: .incomplete(.stale))
                    staleScan.initialPage = stale
                    updated.scans[existingID] = staleScan
                    return (stale, updated)
                }
                return (cached, updated)
            }
            guard updated.scans.count < Self.maximumRetainedDiscoverySessionsPerProducer
                    || updated.evictOldestCompleted() else {
                return (try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable)), updated)
            }
            scanID = UUID()
            scan = VaultStorageDiscoveryScan(query: request.query)
        }

        let built = try await buildVaultStoragePage(
            request, scan: scan, partition: partition,
            registeredBindings: bindingSnapshot.bindings, vault: vault
        )
        try validate(view)
        var nextScan = built.scan
        if request.after == nil { nextScan.initialPage = built.page }
        if let input = request.after {
            nextScan.cachedInputCursorID = input.id
            nextScan.cachedInputScannedCount = input.scannedCount
            nextScan.cachedPage = built.page
        }
        if case .next(let next) = built.page.end {
            nextScan.currentCursorID = next.id
            updated.cursorToScan[next.id] = scanID
        } else {
            nextScan.currentCursorID = nil
        }
        if request.after == nil {
            updated.retain(nextScan, for: scanID)
            updated.initialQueryToScan[request.query] = scanID
        } else {
            updated.scans[scanID] = nextScan
            if let input = request.after { updated.cursorToScan[input.id] = scanID }
        }
        return (built.page, updated)
    }

    private func buildVaultStoragePage(
        _ request: RecoveryInventoryRequest,
        scan initialScan: VaultStorageDiscoveryScan,
        partition: RecoveryPartition,
        registeredBindings: [RecoveryPhysicalResourceIdentity],
        vault: ScopedVault
    ) async throws -> (page: RecoveryInventoryPage<RecoveryStorageEntry>, scan: VaultStorageDiscoveryScan) {
        var scan = initialScan
        var entries: [RecoveryStorageEntry] = []
        var scannedThisPage: UInt64 = 0

        while entries.count < RecoveryInventoryPage<RecoveryStorageEntry>.capacity,
              !scan.exhausted, scan.issue == nil,
              scannedThisPage < vaultRowsScannedPerRequest {
            try validate(request.query.view)
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }

            let remainingBudget = min(
                UInt64(RecoveryInventoryPage<RecoveryStorageEntry>.capacity - entries.count),
                vaultRowsScannedPerRequest - scannedThisPage
            )
            guard remainingBudget > 0 else { scan.issue = .partial; break }
            let metadataPage = try await vault.recoveryMetadataInventoryPage(
                partition: partition,
                registeredBindings: registeredBindings,
                afterAccount: scan.afterAccount,
                limit: Int(remainingBudget)
            )
            guard metadataPage.revision > 0 || metadataPage.issue != nil else {
                scan.issue = .corrupt
                break
            }
            if let prior = scan.inventoryRevision, prior != metadataPage.revision {
                scan.issue = .stale
                break
            }
            if let prior = scan.leaseEpoch, prior != metadataPage.leaseEpoch {
                scan.issue = .stale
                break
            }
            if let prior = scan.protectionEpoch, prior != metadataPage.protectionEpoch {
                scan.issue = .stale
                break
            }
            if let prior = scan.metadataEpoch, prior != metadataPage.metadataEpoch {
                scan.issue = .stale
                break
            }
            scan.inventoryRevision = metadataPage.revision > 0 ? metadataPage.revision : scan.inventoryRevision
            scan.leaseEpoch = metadataPage.leaseEpoch
            scan.protectionEpoch = metadataPage.protectionEpoch
            scan.metadataEpoch = metadataPage.metadataEpoch

            let (nextPageScanned, pageScannedOverflow) = scannedThisPage.addingReportingOverflow(metadataPage.scannedCount)
            guard !pageScannedOverflow else {
                scan.issue = .corrupt
                break
            }
            scannedThisPage = nextPageScanned

            if let issue = metadataPage.issue { scan.issue = issue }
            if let account = metadataPage.nextAccount {
                guard account != scan.afterAccount,
                      scan.afterAccount.map({ account > $0 }) ?? true else {
                    scan.issue = .stale
                    break
                }
                scan.afterAccount = account
            } else {
                scan.exhausted = true
            }

            for entry in metadataPage.entries {
                guard entry.resource.key.partition == partition,
                      scan.seenResourceIDs.insert(entry.resource.key.id).inserted else {
                    scan.issue = .conflicting
                    continue
                }
                entries.append(entry)
                if entries.count == RecoveryInventoryPage<RecoveryStorageEntry>.capacity { break }
            }

            let epochs = await vault.recoveryMetadataEpochs()
            try validate(request.query.view)
            if epochs.lease != metadataPage.leaseEpoch
                || epochs.protection != metadataPage.protectionEpoch
                || epochs.metadata != metadataPage.metadataEpoch {
                scan.issue = .stale
                break
            }
            if metadataPage.nextAccount == nil { scan.exhausted = true }
        }

        let (total, overflow) = (request.after?.scannedCount ?? 0).addingReportingOverflow(UInt64(entries.count))
        guard !overflow else { throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope) }
        scan.emittedCount = total
        let end: RecoveryInventoryPageEnd
        if let issue = scan.issue {
            end = .incomplete(issue)
        } else if scan.exhausted {
            guard let inventoryRevision = scan.inventoryRevision else {
                return (try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable)), scan)
            }
            end = .complete(RecoveryInventoryAttestation(
                id: UUID(), query: request.query, inventoryRevision: inventoryRevision, scannedCount: total
            ))
        } else if entries.isEmpty {
            scan.issue = .partial
            end = .incomplete(.partial)
        } else {
            end = .next(try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: total))
        }
        return (try RecoveryInventoryPage(request: request, entries: entries, end: end), scan)
    }
}
