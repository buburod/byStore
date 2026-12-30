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
    case historicalClassification = 116
    // 117 and 118 are already owned by generation-admission state and receipt rows.
    // Keep recovery journal kinds outside that private owner-record type-code range.
    case cleanupDispatch = 119
    case portalCertificateDispatch = 120
    case accountImport = 121
    case providerRegistryActivity = 122
    case providerReset = 123
    case portalMutationDispatch = 124
}

/// A stable key for metadata describing one immutable journal row. Event sequence is part of
/// the key because a single operation can publish multiple committed events.
enum HistoricalRecordSubject: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case operation(OperationID)
    case event(OperationID, EventSequence)

    var operationID: OperationID {
        switch self {
        case .operation(let id), .event(let id, _): id
        }
    }

    var stableIdentity: String {
        switch self {
        case .operation(let id): "operation:\(id.rawValue.uuidString.lowercased())"
        case .event(let id, let sequence):
            "event:\(id.rawValue.uuidString.lowercased()):\(sequence.rawValue)"
        }
    }

    var description: String { "HistoricalRecordSubject(<redacted>)" }
    var debugDescription: String { description }
}

enum HistoricalRelationshipDisposition: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case explicitlyMapped(resources: [JournalRecoveryResourceArchive], resolved: [HistoricalOwnerResolutionEvidence])
    case explicitlyResourceFree
    case ownerVerifiedResolution([HistoricalOwnerResolutionEvidence])
    case legacyUnknown
    case unsupported(schemaVersion: Int64)
    case corrupt
    case missingEvidence
    case conflictingEvidence

    var description: String { "HistoricalRelationshipDisposition(<redacted>)" }
    var debugDescription: String { description }
}

/// A projection of an already-durable PST-0015 receipt. It contains no caller assertion or
/// secret material and cannot itself resolve a journal or event hold.
struct HistoricalOwnerResolutionEvidence: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let resource: JournalRecoveryResourceArchive
    let consumer: String?
    let resolutionAttemptID: UUID
    let owner: String
    let scope: Scope
    let authorityRegistrationID: UUID
    let authorityInstanceID: UUID
    let authorityRegistrationRevision: UInt64
    let inventoryAttestationID: UUID
    let inventoryRevision: UInt64
    let inventoryDigest: String
    let authorizationDigest: String

    var description: String { "HistoricalOwnerResolutionEvidence(<redacted>)" }
    var debugDescription: String { description }

    var stableEvidenceIdentity: String {
        "\(resource.stableIdentity):\(consumer ?? "operation")"
    }

    init(_ resolution: JournalStoredHoldResolution) {
        resource = resolution.resource
        consumer = resolution.consumer
        resolutionAttemptID = resolution.resolutionAttemptID
        owner = resolution.owner
        scope = resolution.scope
        authorityRegistrationID = resolution.authorityRegistrationID
        authorityInstanceID = resolution.authorityInstanceID
        authorityRegistrationRevision = resolution.authorityRegistrationRevision
        inventoryAttestationID = resolution.inventoryAttestationID
        inventoryRevision = resolution.inventoryRevision
        inventoryDigest = resolution.inventoryDigest
        authorizationDigest = resolution.authorizationDigest
    }

    func validate(operation: OperationIdentity) throws {
        guard resolutionAttemptID != .zero,
              authorityRegistrationID != .zero, authorityInstanceID != .zero,
              authorityRegistrationRevision > 0, inventoryAttestationID != .zero,
              inventoryRevision > 0, Self.validDigest(inventoryDigest),
              Self.validDigest(authorizationDigest),
              let resourceValue = try? resource.value(),
              resourceValue.key.partition.owner.rawValue == owner,
              resourceValue.key.partition.scope == scope,
              operation.operationID.rawValue != .zero else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
        if let consumer, CommittedEventConsumerID(rawValue: consumer) == nil {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

struct HistoricalEvidenceFingerprint: Codable, Sendable {
    let version: Int
    let subject: HistoricalRecordSubject
    let sourceOperation: OperationIdentity
    let originalRecordRevision: UInt64
    let originalJournalRevision: UInt64
    let owner: String?
    let scope: Scope
    let generations: ContextGenerations
    let authorityRevision: UInt64
    let registrationID: UUID?
    let registrationInstanceID: UUID?
    let registrationRevision: UInt64?
    let attemptID: UUID
    let sourceDigest: String
    let disposition: HistoricalRelationshipDisposition
}

enum HistoricalClassificationFailure: Error, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case missingOriginalRecord
    case staleClassification
    case incompatibleClassificationVersion(Int)
    case corruptClassification

    var description: String { "HistoricalClassificationFailure(<redacted>)" }
    var debugDescription: String { description }
}

/// Versioned metadata stored in the existing private OwnerRecord table. The source digest
/// binds the decision to the original bytes and record envelope; the source row is never edited.
struct HistoricalClassificationRecord: Codable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let currentVersion = 1

    let version: Int
    let subject: HistoricalRecordSubject
    let sourceOperation: OperationIdentity
    let originalRecordRevision: UInt64
    let originalJournalRevision: UInt64
    let owner: String?
    let scope: Scope
    let generations: ContextGenerations
    let authorityRevision: UInt64
    let authorityRegistrationID: UUID?
    let authorityRegistrationInstanceID: UUID?
    let authorityRegistrationRevision: UInt64?
    let classificationAttemptID: UUID
    let sourceDigest: String
    let evidenceDigest: String
    let disposition: HistoricalRelationshipDisposition
    let appliedStoreRevision: UInt64

    var description: String { "HistoricalClassificationRecord(<redacted>)" }
    var debugDescription: String { description }

    func validate(expectedOperation: OperationIdentity, expectedScope: Scope,
                  rowRevision: UInt64, maximumStoreRevision: UInt64) throws {
        guard version == Self.currentVersion else {
            throw HistoricalClassificationFailure.incompatibleClassificationVersion(version)
        }
        let registrations: [HistoricalOwnerResolutionEvidence]
        let requiresOriginalOwner: Bool
        switch disposition {
        case .explicitlyMapped(let resources, let resolved):
            let identities = Set(resources.map(\.stableIdentity))
            guard !resources.isEmpty, resources.count <= 128, identities.count == resources.count,
                  resolved.count <= 128,
                  Set(resolved.map(\.stableEvidenceIdentity)).count == resolved.count,
                  resolved.allSatisfy({ identities.contains($0.resource.stableIdentity) }) else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
            }
            registrations = resolved
            requiresOriginalOwner = true
        case .ownerVerifiedResolution(let resolved):
            guard !resolved.isEmpty, resolved.count <= 128,
                  Set(resolved.map(\.stableEvidenceIdentity)).count == resolved.count else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
            }
            registrations = resolved
            requiresOriginalOwner = true
        case .explicitlyResourceFree:
            registrations = []
            requiresOriginalOwner = true
        case .legacyUnknown, .unsupported, .corrupt, .missingEvidence, .conflictingEvidence:
            registrations = []
            requiresOriginalOwner = false
        }
        guard subject.operationID == sourceOperation.operationID,
              sourceOperation == expectedOperation, scope == expectedScope,
              scope.installationID == expectedScope.installationID,
              originalRecordRevision > 0, originalRecordRevision == rowRevision,
              authorityRevision > 0,
              classificationAttemptID != .zero,
              Self.validDigest(sourceDigest), Self.validDigest(evidenceDigest),
              appliedStoreRevision > originalRecordRevision,
              appliedStoreRevision <= maximumStoreRevision,
              owner.map({ OperationOwner(rawValue: $0) != nil }) ?? !requiresOriginalOwner,
              (authorityRegistrationID == nil) == (authorityRegistrationInstanceID == nil),
              (authorityRegistrationID == nil) == (authorityRegistrationRevision == nil),
              registrations.allSatisfy({ evidence in
                  guard (try? evidence.validate(operation: expectedOperation)) != nil,
                        let resource = try? evidence.resource.value() else { return false }
                  return resource.key.partition.scope.installationID == scope.installationID
              }) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
        }
        if case .event(_, let sequence) = subject, sequence.rawValue != originalJournalRevision {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
        }
        if case .ownerVerifiedResolution = disposition {
            guard let registrationID = authorityRegistrationID,
                  let instanceID = authorityRegistrationInstanceID,
                  let revision = authorityRegistrationRevision,
                  registrationID != .zero, instanceID != .zero, revision > 0,
                  registrations.allSatisfy({
                      $0.authorityRegistrationID == registrationID
                          && $0.authorityInstanceID == instanceID
                          && $0.authorityRegistrationRevision == revision
                  }) else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
            }
        }
        let fingerprint = HistoricalEvidenceFingerprint(
            version: version, subject: subject, sourceOperation: sourceOperation,
            originalRecordRevision: originalRecordRevision,
            originalJournalRevision: originalJournalRevision, owner: owner, scope: scope,
            generations: generations, authorityRevision: authorityRevision,
            registrationID: authorityRegistrationID,
            registrationInstanceID: authorityRegistrationInstanceID,
            registrationRevision: authorityRegistrationRevision,
            attemptID: classificationAttemptID, sourceDigest: sourceDigest, disposition: disposition
        )
        let expectedEvidenceDigest = SHA256.hash(data: try RecoveryRecordCodec.canonicalEncode(fingerprint))
            .map { String(format: "%02x", $0) }.joined()
        guard expectedEvidenceDigest == evidenceDigest else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: expectedScope)
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

struct HistoricalClassificationReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let record: HistoricalClassificationRecord
    let alreadyCommitted: Bool

    var description: String { "HistoricalClassificationReceipt(<redacted>)" }
    var debugDescription: String { description }
}

struct HistoricalClassificationRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let subject: HistoricalRecordSubject
    let expectedStoreRevision: StoreRevision
    let attemptID: UUID

    var description: String { "HistoricalClassificationRequest(<redacted>)" }
    var debugDescription: String { description }

    init(subject: HistoricalRecordSubject, expectedStoreRevision: StoreRevision, attemptID: UUID) throws {
        guard attemptID != .zero, expectedStoreRevision.value > 0,
              expectedStoreRevision.generations == ContextGenerations(),
              (try? StoreRevision(
                  schemaID: expectedStoreRevision.schemaID,
                  schemaVersion: expectedStoreRevision.schemaVersion,
                  scope: expectedStoreRevision.scope,
                  generations: expectedStoreRevision.generations,
                  value: expectedStoreRevision.value
              )) != nil else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: expectedStoreRevision.scope)
        }
        self.subject = subject
        self.expectedStoreRevision = expectedStoreRevision
        self.attemptID = attemptID
    }
}

@_spi(PrivateStore) public enum RecoveryOwnerApprovalOperation: Hashable, Sendable {
    case holdResolution
    case cleanup
}

/// Composition-only registration for the original business owner. Replacing an owner
/// authority requires a new instance ID and a higher authoritative registration revision.
@_spi(PrivateStore) public struct RecoveryOwnerAuthorityRegistration: Sendable {
    private static let maximumPartitions = 100_000
    public let id: UUID
    public let instanceID: UUID
    public let owner: ProtectedValueOwner
    public let families: Set<RecoveryResourceFamily>
    public let scopes: Set<Scope>
    /// Exact storage partitions owned by this authority. Cleanup composition enumerates
    /// registered roots and Vault partitions from the existing owner registry, never infers
    /// them from a nonempty resource census.
    public let partitions: Set<RecoveryPartition>
    public let operations: Set<RecoveryOwnerApprovalOperation>
    public let registrationRevision: UInt64
    public let port: any ResourceOwnerRecoveryPort

    @_spi(PrivateStore) public init(
        id: UUID,
        instanceID: UUID,
        owner: ProtectedValueOwner,
        families: Set<RecoveryResourceFamily>,
        scopes: Set<Scope>,
        partitions: Set<RecoveryPartition> = [],
        operations: Set<RecoveryOwnerApprovalOperation>,
        registrationRevision: UInt64,
        port: any ResourceOwnerRecoveryPort
    ) throws {
        guard id != .zero, instanceID != .zero, port.owner == owner,
              !families.isEmpty, !scopes.isEmpty, !operations.isEmpty,
              registrationRevision > 0, families.allSatisfy({ $0.owner == owner }),
              scopes.allSatisfy({ $0.installationID == scopes.first?.installationID }),
              partitions.count <= Self.maximumPartitions,
              partitions.allSatisfy({ $0.owner == owner && families.contains($0.family) && scopes.contains($0.scope) }),
              !operations.contains(.cleanup) || !partitions.isEmpty else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput)
        }
        self.id = id
        self.instanceID = instanceID
        self.owner = owner
        self.families = families
        self.scopes = scopes
        self.partitions = partitions
        self.operations = operations
        self.registrationRevision = registrationRevision
        self.port = port
    }
}

struct RecoveryOwnerInventoryEvidence: Sendable {
    let attestationID: UUID
    let revision: UInt64
    let digest: String
}

/// Infrastructure-only authority. A new approval can be committed only with complete,
/// revision-bound pages from the registered owner; an evidence-free instance is accepted only
/// by PrivateStore when reconciling the exact approval already committed earlier.
struct VerifiedOwnerHoldResolutionAuthority: Sendable {
    let registrationID: UUID
    let instanceID: UUID
    let registrationRevision: UInt64
    let owner: ProtectedValueOwner
    let families: Set<RecoveryResourceFamily>
    let scopes: Set<Scope>
    let operations: Set<RecoveryOwnerApprovalOperation>
    let inventoryEvidence: RecoveryOwnerInventoryEvidence?
    let authorizationDigest: String?

    fileprivate init(registration: RecoveryOwnerAuthorityRegistration, request: RecoveryHoldResolutionRequest,
                     inventoryEvidence: RecoveryOwnerInventoryEvidence?) throws {
        registrationID = registration.id
        instanceID = registration.instanceID
        registrationRevision = registration.registrationRevision
        owner = registration.owner
        families = registration.families
        scopes = registration.scopes
        operations = registration.operations
        self.inventoryEvidence = inventoryEvidence
        if let inventoryEvidence {
            authorizationDigest = try JournalStoredHoldResolution.authorizationDigest(
                request: request,
                registrationID: registration.id,
                instanceID: registration.instanceID,
                registrationRevision: registration.registrationRevision,
                inventoryAttestationID: inventoryEvidence.attestationID,
                inventoryRevision: inventoryEvidence.revision,
                inventoryDigest: inventoryEvidence.digest
            )
        } else {
            authorizationDigest = nil
        }
    }

    func covers(_ request: RecoveryHoldResolutionRequest) -> Bool {
        registrationID != .zero && instanceID != .zero && registrationRevision > 0
            && owner == request.owner
            && families.contains(request.resource.key.partition.family)
            && scopes.contains(request.resource.key.partition.scope)
            && operations.contains(.holdResolution)
            && ((inventoryEvidence == nil && authorizationDigest == nil)
                || (inventoryEvidence.map {
                        $0.attestationID != .zero && $0.revision > 0 && Self.validDigest($0.digest)
                    } == true
                    && authorizationDigest.map(Self.validDigest) == true))
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

private struct RecoveryOwnerPageFingerprint: Codable, Sendable {
    let version: Int
    let previousDigest: String
    let registrationID: UUID
    let registrationInstanceID: UUID
    let registrationRevision: UInt64
    let viewID: UUID
    let storeRevision: UInt64
    let pageIndex: UInt64
    let inputCursorID: UUID?
    let inputScannedCount: UInt64
    let entryKeys: [String]
    let endKind: String
    let outputCursorID: UUID?
    let outputScannedCount: UInt64?
    let attestationID: UUID?
    let inventoryRevision: UInt64?
    let totalScanned: UInt64
}

private struct RecoveryOwnerReferenceRevisionFingerprint: Codable, Sendable {
    let schemaID: UUID
    let schemaVersion: UInt32
    let scope: Scope
    let generations: ContextGenerations
    let value: UInt64
}

private struct RecoveryOwnerReferenceFingerprint: Codable, Sendable {
    let resource: JournalRecoveryResourceArchive
    let holder: String
    let sourceKind: String
    let sourceIdentity: String
    let revision: RecoveryOwnerReferenceRevisionFingerprint
}

enum RecoveryOwnerInventoryOrdering {
    static func fingerprint(_ entry: RecoveryOwnerReference) throws -> String {
        let sourceKind: String
        let sourceIdentity: String
        switch entry.source {
        case .committed(let key):
            sourceKind = "committed"
            sourceIdentity = try PrivatePersistenceKey.record(key)
        case .retained(let key):
            sourceKind = "retained"
            sourceIdentity = try PrivatePersistenceKey.record(key)
        case .staged(let operation):
            sourceKind = "staged"
            sourceIdentity = digest(try RecoveryRecordCodec.canonicalEncode(operation))
        case .pendingRecovery(let operation):
            sourceKind = "pendingRecovery"
            sourceIdentity = digest(try RecoveryRecordCodec.canonicalEncode(operation))
        }
        let material = RecoveryOwnerReferenceFingerprint(
            resource: JournalRecoveryResourceArchive(entry.resource),
            holder: entry.holder.rawValue,
            sourceKind: sourceKind,
            sourceIdentity: sourceIdentity,
            revision: RecoveryOwnerReferenceRevisionFingerprint(
                schemaID: entry.committedRevision.schemaID.rawValue,
                schemaVersion: entry.committedRevision.schemaVersion,
                scope: entry.committedRevision.scope,
                generations: entry.committedRevision.generations,
                value: entry.committedRevision.value
            )
        )
        return digest(try RecoveryRecordCodec.canonicalEncode(material))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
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
        let validGenerations: Bool
        if family == .signingKeys {
            validGenerations = generations.session == nil
                && generations.device == nil
                && generations.pairing == nil
                && ((scope.accountID != nil) == (generations.account != nil))
                && ((scope.teamID != nil) == (generations.team != nil))
        } else {
            validGenerations = true
        }
        guard (try? StoreRevision(
                schemaID: StoreSchemaID(rawValue: UUID.zero),
                schemaVersion: 1,
                scope: scope,
                generations: generations,
                value: 1
              )) != nil,
              (try? RecoveryPartition(family: family, scope: scope, storage: partitionStorage)) != nil,
              validGenerations,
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
        return from(reference, family: family)
    }

    static func from(
        _ reference: ProtectedFileReference,
        family: RecoveryResourceFamily
    ) -> Self? {
        guard family.owner == reference.owner else { return nil }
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
        case (.identities, .identityCertificateMaterial): .identityFiles
        case (.pairing, .pairingCredential): .pairingState
        case (.backup, .backup): .backupState
        case (.accountTransfer, .accountTransfer): .accountTransferState
        default: nil
        }
    }

    static func fileFamily(for owner: ProtectedValueOwner) -> Self? {
        switch owner {
        case .anisette: .anisetteState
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
        case .backupOwner(let value):
            for resource in value.heldResources {
                if let identity = try? RecoveryPhysicalResourceIdentity.from(resource) {
                    index.references.insert(identity)
                } else {
                    index.uncertainFamilies.insert(resource.key.partition.family)
                }
            }
        case .artifactOwnership(let value):
            if case .retention = value.subject {
                if !value.retired, let identity = RecoveryPhysicalResourceIdentity.from(
                    value.file, family: .configurationRetainedArtifacts
                ) {
                    index.references.insert(identity)
                }
            } else {
                for file in value.files { index.add(file) }
            }
        case .catalogOwner(_, .cache(let value)):
            index.add(value.file)
        case .catalogOwner:
            break
        case .configurationRetention(let value):
            // The retained reference carries the exact M08 protected-file identity. Keep it in
            // a separate configuration-retention family so a discovery consumer cannot mistake
            // a config hold for general artifact-owner coverage.
            if let identity = RecoveryPhysicalResourceIdentity.from(
                value.protectedFile,
                family: .configurationRetainedArtifacts
            ) {
                index.references.insert(identity)
            } else {
                index.uncertainFamilies.insert(.configurationRetainedArtifacts)
            }
        case .identity:
            // Legacy metadata has no exact protected-key reference, so it remains unresolved.
            index.uncertainFamilies.formUnion([.signingKeys, .identityFiles])
        case .identityKeyBinding(let value):
            // The exact vault reference is protected. Certificate DER still has no owner-bound
            // file mapping, so identity-file release remains conservatively blocked.
            index.add(value.keyReference)
            index.uncertainFamilies.insert(.identityFiles)
        case .identityLifecycle(let value):
            // Lifecycle snapshots add exact operation-owned references. A terminal owner fact
            // does not erase the identity row's separate hold; protected output remains held
            // until M06 records a verified cleanup receipt.
            let resourceStillOwned = value.state != .cleaned
                && !(value.kind == .keyRetirement && value.state == .revoked)
                && !([.pkcs12Import, .certificateAcquisition].contains(value.kind) && value.state == .terminalConfirmed)
            if resourceStillOwned {
                if let keyReference = value.keyReference { index.add(keyReference) }
                if let certificateReference = value.importBinding?.certificateReference ?? value.acquisitionBinding?.certificateReference {
                    index.add(certificateReference)
                }
                if let protectedFile = value.protectedFile { index.add(protectedFile) }
            }
        case .profileSet: index.uncertainFamilies.insert(.provisioningFiles)
        case .provisioningProfile(let value):
            index.add(value.file)
        case .provisioningAuthorization(let value):
            for file in value.files { index.add(file) }
        case .diagnostic(let value):
            if case .retainedExport(let file) = value.content { index.add(file) }
        case .configuration, .teamMembership, .portalAppID, .portalSnapshot, .portalRegistration, .device, .installedApplication,
             .catalogApplication, .operation, .notificationProjection, .widgetProjection,
             .m17DatabaseMaintenance:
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
    /// M04's exact promoted incarnation, including its creation operation and digest.
    /// Older rows carry only the stable physical identity.
    let providerFile: ProtectedFileReference?

    init(identity: RecoveryPhysicalResourceIdentity, holder: StoreOwner, sourceRecordDigest: String,
         sourceRevision: UInt64, operation: OperationIdentity, providerFile: ProtectedFileReference? = nil) {
        version = Self.version
        self.identity = identity
        self.holder = holder
        self.sourceRecordDigest = sourceRecordDigest
        self.sourceRevision = sourceRevision
        self.operation = operation
        self.providerFile = providerFile
    }

    func validate(scope: Scope, generations: ContextGenerations) throws {
        guard version == Self.version,
              recoveryGenerationsFit(generations, scope: scope),
              recoveryGenerationsFit(identity.generations, scope: identity.scope),
              identity.installationID == scope.installationID,
              identity.owner == identity.family.owner,
              providerFile.map({
                  holder == .anisette && identity.family == .anisetteState && $0.revision == 2
                      && $0.scope == scope && $0.generations == generations
                      && RecoveryPhysicalResourceIdentity.from($0) == identity
              }) ?? true,
              sourceRevision > 0, sourceRecordDigest.count == 64,
              sourceRecordDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, identity, holder, sourceRecordDigest, sourceRevision, operation, providerFile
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
        providerFile = try container.decodeIfPresent(ProtectedFileReference.self, forKey: .providerFile)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(providerFile, forKey: .providerFile)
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
    static let version = 2
    let version: Int
    let id: UUID
    let identity: RecoveryPhysicalResourceIdentity
    let operation: OperationIdentity
    let expectedStoreRevision: UInt64
    /// The live recovery view that admitted this reservation. Legacy V1 reservations have no
    /// session binding and remain conservative fences after restoration.
    let recoverySessionID: UUID?
    let state: State

    enum State: String, Codable, Hashable, Sendable { case active }

    init(id: UUID, identity: RecoveryPhysicalResourceIdentity, operation: OperationIdentity,
         expectedStoreRevision: UInt64, recoverySessionID: UUID) {
        version = Self.version
        self.id = id
        self.identity = identity
        self.operation = operation
        self.expectedStoreRevision = expectedStoreRevision
        self.recoverySessionID = recoverySessionID
        state = .active
    }

    func validate(scope: Scope, generations: ContextGenerations) throws {
        let sessionIsValid = (version == 1 && recoverySessionID == nil)
            || (version == Self.version && recoverySessionID != nil
                && recoverySessionID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
        guard (version == 1 || version == Self.version), sessionIsValid,
              state == .active, identity.scope == scope,
              identity.generations == generations, identity.installationID == scope.installationID else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
    }
}

/// Durable, secret-free P18 write-ahead record. The resource archive contains only its stable
/// identity and metadata digests; it never contains a Vault value, path, descriptor, or bearer
/// approval proof. The proof is represented by a digest and is useful only in the live process.
struct ResourceCleanupDispatchRecord: Codable, Hashable, Sendable {
    static let currentVersion = 1

    enum Phase: String, Codable, Hashable, Sendable {
        case proposed
        case authorized
        case pending
        case executing
        case completed
        case failed
        case outcomeUnknown
        case reconciliationRequired

        var requiresReservation: Bool {
            switch self {
            case .pending, .executing, .outcomeUnknown, .reconciliationRequired: true
            case .proposed, .authorized, .completed, .failed: false
            }
        }

        var isTerminal: Bool { self == .completed || self == .failed }
    }

    enum FailureEvidence: Codable, Hashable, Sendable {
        case beforeDispatch
        /// V1 persisted target-intact UUIDs are retained for decode compatibility but
        /// never accepted as settlement proof. New settlements use the digest-bound case.
        case targetIntact(receiptID: UUID)
        case verifiedTargetIntact(receiptID: UUID, evidenceDigest: String)
    }

    let version: Int
    let resource: JournalRecoveryResourceArchive
    let operation: OperationIdentity
    let requestID: UUID
    let recoverySessionID: UUID
    let proposedStoreRevision: UInt64
    /// The installation revision of the single write-ahead executing transition. Older V5
    /// rows may omit it; they remain recoverable as unknown but cannot dispatch or settle.
    let executionStoreRevision: UInt64?
    let phase: Phase
    let journalRevision: UInt64
    let appliedStoreRevision: UInt64
    let attestationDigest: String
    let ownerRegistrationID: UUID?
    let ownerRegistrationInstanceID: UUID?
    let ownerRegistrationRevision: UInt64?
    /// Persistent, non-secret identity and digest for the original owner's single-use grant.
    /// Optional only so pre-correction V5 rows remain readable; such rows cannot mint a new
    /// dispatch authorization.
    let ownerApprovalID: UUID?
    let ownerApprovalDigest: String?
    let authorizationProofDigest: String?
    let reservationID: UUID?
    let reservationStoreRevision: UInt64?
    let completionReceiptID: UUID?
    let completionEvidenceDigest: String?
    let failure: Failure?
    let failureEvidence: FailureEvidence?

    var stableIdentity: String {
        Self.stableIdentity(resource: resource, operation: operation, requestID: requestID)
    }

    func matches(_ request: ResourceCleanupStoreRequest) -> Bool {
        guard request.expectedStoreRevision.value < UInt64.max,
              operation == request.identity.operation,
              requestID == request.identity.requestID.rawValue,
              resource == JournalRecoveryResourceArchive(request.identity.resource),
              recoverySessionID == request.recoverySessionID else { return false }
        let nextRevision = request.expectedStoreRevision.value + 1
        switch request.mutation {
        case .propose(let digest):
            return phase == .proposed && proposedStoreRevision == request.expectedStoreRevision.value
                && appliedStoreRevision == nextRevision && attestationDigest == digest
        case .authorize(let registrationID, let instanceID, let registrationRevision,
                        let approvalID, let approvalDigest, let proofDigest):
            return phase == .authorized && appliedStoreRevision == nextRevision
                && ownerRegistrationID == registrationID
                && ownerRegistrationInstanceID == instanceID
                && ownerRegistrationRevision == registrationRevision
                && ownerApprovalID == approvalID && ownerApprovalDigest == approvalDigest
                && authorizationProofDigest == proofDigest
        case .reserve:
            return phase == .pending && appliedStoreRevision == nextRevision
                && reservationID == operation.attemptID.rawValue
        case .beginDispatch:
            // A matching executing row records the write-ahead boundary, but an unknown
            // outcome must be reconciled before any adapter can be entered.
            return false
        case .complete(let evidence):
            return phase == .completed && appliedStoreRevision == nextRevision
                && completionReceiptID == evidence.receiptID
                && completionEvidenceDigest == evidence.evidenceDigest
        case .fail(let failure, let evidence):
            return phase == .failed && appliedStoreRevision == nextRevision
                && self.failure == failure && failureEvidence == evidence
        case .failTargetIntact(let failure, let evidence):
            return phase == .failed && appliedStoreRevision == nextRevision
                && self.failure == failure
                && failureEvidence == .verifiedTargetIntact(
                    receiptID: evidence.receiptID,
                    evidenceDigest: evidence.evidenceDigest
                )
        case .outcomeUnknown(let failure):
            return phase == .outcomeUnknown && appliedStoreRevision == nextRevision
                && self.failure == failure
        case .requireReconciliation(let failure):
            return phase == .reconciliationRequired && appliedStoreRevision == nextRevision
                && self.failure == failure
        }
    }

    static func stableIdentity(resource: JournalRecoveryResourceArchive, operation: OperationIdentity, requestID: UUID) -> String {
        let material = "\(resource.stableIdentity):\(operation.operationID.rawValue.uuidString.lowercased()):\(operation.attemptID.rawValue.uuidString.lowercased()):\(requestID.uuidString.lowercased())"
        return digest(Data(material.utf8))
    }

    var needsFollowUp: Bool { !phase.isTerminal }

    func validate(
        scope: Scope,
        generations: ContextGenerations,
        rowRevision: UInt64,
        maximumStoreRevision: UInt64
    ) throws -> RecoveryPhysicalResourceIdentity {
        let validPhaseRevision: Bool
        switch phase {
        case .proposed: validPhaseRevision = journalRevision == 1
        case .authorized: validPhaseRevision = journalRevision == 2
        case .pending: validPhaseRevision = journalRevision == 3
        case .executing: validPhaseRevision = journalRevision == 4
        case .outcomeUnknown: validPhaseRevision = journalRevision == 5
        case .reconciliationRequired: validPhaseRevision = journalRevision == 6
        case .completed: validPhaseRevision = journalRevision == 5 || journalRevision == 7
        case .failed: validPhaseRevision = (2...5).contains(journalRevision) || journalRevision == 7
        }

        guard version == Self.currentVersion,
              scope == (try? Scope(installationID: scope.installationID)),
              generations == ContextGenerations(),
              operation.parentOperationID == nil,
              operation.requestID?.rawValue == requestID,
              operation.operationID.rawValue != .zero,
              operation.attemptID.rawValue != .zero,
              requestID != .zero,
              recoverySessionID != .zero,
              journalRevision > 0,
              validPhaseRevision,
              appliedStoreRevision == rowRevision,
              proposedStoreRevision < appliedStoreRevision,
              appliedStoreRevision <= maximumStoreRevision,
              executionStoreRevision.map({ $0 > 0 && $0 <= appliedStoreRevision }) ?? true,
              Self.validDigest(attestationDigest),
              (ownerRegistrationID == nil) == (ownerRegistrationInstanceID == nil),
              (ownerRegistrationID == nil) == (ownerRegistrationRevision == nil),
              (ownerApprovalID == nil) == (ownerApprovalDigest == nil),
              ownerApprovalID.map({ $0 != .zero }) ?? true,
              ownerApprovalDigest.map(Self.validDigest) ?? true else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }

        let decodedResource = try resource.value()
        let cleanupIdentity = try ResourceCleanupIdentity(resource: decodedResource, operation: operation)
        guard cleanupIdentity.requestID.rawValue == requestID,
              decodedResource.key.partition.scope.installationID == scope.installationID,
              resource.family == decodedResource.key.partition.family.rawValue,
              resource.scope == decodedResource.key.partition.scope,
              resource.generations == decodedResource.generations else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
        }
        let physical = try RecoveryPhysicalResourceIdentity.from(decodedResource)

        // A direct proposed → failed transition is a valid pre-authorization terminal
        // outcome (journal revision 2). It must not fabricate owner approval metadata.
        // Every later state follows an authorization transition and retains that exact
        // registration and proof digest, including post-dispatch terminal receipts.
        let failedBeforeAuthorization = phase == .failed
            && journalRevision == 2
            && failureEvidence == .beforeDispatch
        if phase == .proposed || failedBeforeAuthorization {
            guard ownerRegistrationID == nil, ownerRegistrationInstanceID == nil,
                  ownerRegistrationRevision == nil, authorizationProofDigest == nil else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
            }
        } else {
            guard let registrationID = ownerRegistrationID, registrationID != .zero,
                  let instanceID = ownerRegistrationInstanceID, instanceID != .zero,
                  let registrationRevision = ownerRegistrationRevision, registrationRevision > 0,
                  let proofDigest = authorizationProofDigest, Self.validDigest(proofDigest) else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: scope)
            }
        }

        if phase.requiresReservation {
            guard reservationID == operation.attemptID.rawValue,
                  let reservationRevision = reservationStoreRevision,
                  reservationRevision > 0, reservationRevision <= appliedStoreRevision else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        } else {
            guard reservationID == nil, reservationStoreRevision == nil else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        }

        switch phase {
        case .completed:
            guard let completionReceiptID, completionReceiptID != .zero,
                  let completionEvidenceDigest, Self.validDigest(completionEvidenceDigest),
                  executionStoreRevision != nil,
                  failure == nil, failureEvidence == nil else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        case .failed:
            guard completionReceiptID == nil, completionEvidenceDigest == nil, let failure, let failureEvidence,
                  failure.operationID == operation.operationID,
                  failure.attemptID == operation.attemptID,
                  failure.scope == decodedResource.key.partition.scope,
                  Self.validFailure(failure, evidence: failureEvidence, journalRevision: journalRevision) else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        case .outcomeUnknown, .reconciliationRequired:
            guard completionReceiptID == nil, completionEvidenceDigest == nil, let failure,
                  (failure.code == .unknownOutcome || failure.code == .partialEffect),
                  failure.effectCertainty == .unknown
                    || (phase == .reconciliationRequired && failure.effectCertainty == .partial),
                  failure.operationID == operation.operationID,
                  failure.attemptID == operation.attemptID,
                  failure.scope == decodedResource.key.partition.scope else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        default:
            guard completionReceiptID == nil, completionEvidenceDigest == nil,
                  failure == nil, failureEvidence == nil else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation, scope: decodedResource.key.partition.scope)
            }
        }
        if phase == .failed, let failureEvidence, case .verifiedTargetIntact = failureEvidence {
            guard executionStoreRevision != nil else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation,
                                                        scope: decodedResource.key.partition.scope)
            }
        }
        if [.proposed, .authorized, .pending].contains(phase), executionStoreRevision != nil {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation,
                                                    scope: decodedResource.key.partition.scope)
        }
        if phase == .executing, let executionStoreRevision {
            guard executionStoreRevision == appliedStoreRevision else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: operation,
                                                        scope: decodedResource.key.partition.scope)
            }
        }
        return physical
    }

    func receipt(for identity: ResourceCleanupIdentity, storeRevision: StoreRevision) throws -> ResourceCleanupReceipt {
        guard identity.resource == (try resource.value()), identity.operation == operation,
              identity.requestID.rawValue == requestID else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, operation: operation, scope: identity.resource.key.partition.scope)
        }
        let state: ResourceCleanupState
        switch phase {
        case .proposed: state = .proposed
        case .authorized: state = .authorized
        case .pending: state = .pending
        case .executing: state = .executing
        case .completed:
            guard let completionReceiptID else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
            let evidence: ResourceCleanupCompletion.Evidence
            switch identity.resource.reference {
            case .vault: evidence = .vaultDeletion(receiptID: completionReceiptID)
            case .file: evidence = .fileDeletion(receiptID: completionReceiptID)
            }
            state = .completed(try ResourceCleanupCompletion(
                identity: identity, executingJournalRevision: 4, evidence: evidence
            ))
        case .failed:
            guard let failure, let failureEvidence else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
            let converted: ResourceCleanupState.FailureEvidence
            switch failureEvidence {
            case .beforeDispatch: converted = .beforeDispatch
            case .targetIntact(let id), .verifiedTargetIntact(let id, _):
                converted = .targetIntact(receiptID: id)
            }
            state = .failed(failure, evidence: converted)
        case .outcomeUnknown:
            guard let failure else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
            state = .outcomeUnknown(failure)
        case .reconciliationRequired:
            guard let failure else { throw ResourceRecoveryStoreFailure.make(.integrityFailure) }
            state = .reconciliationRequired(failure)
        }
        return try ResourceCleanupReceipt(
            identity: identity,
            journalRevision: journalRevision,
            storeRevision: storeRevision,
            state: state
        )
    }

    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func validFailure(_ failure: Failure, evidence: FailureEvidence, journalRevision: UInt64) -> Bool {
        switch evidence {
        case .beforeDispatch:
            return (2...5).contains(journalRevision)
                && [.unavailable, .cancelled].contains(failure.effectCertainty)
        case .targetIntact:
            return false
        case .verifiedTargetIntact(let receiptID, let evidenceDigest):
            return (journalRevision == 5 || journalRevision == 7)
                && receiptID != .zero && validDigest(evidenceDigest)
                && failure.effectCertainty == .unavailable
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A terminal receipt can be committed only after the recovery authority has verified
/// operation-bound backend evidence. The initializer is private to this file so no caller can
/// settle a cleanup by supplying only a receipt UUID.
struct VerifiedResourceCleanupCompletion: Hashable, Sendable {
    let identity: ResourceCleanupIdentity
    let receiptID: UUID
    let evidenceDigest: String

    fileprivate init(identity: ResourceCleanupIdentity, receiptID: UUID, evidenceDigest: String) {
        self.identity = identity
        self.receiptID = receiptID
        self.evidenceDigest = evidenceDigest
    }

    static func verify(
        _ observation: ResourceCleanupCompletionObservation,
        against record: ResourceCleanupDispatchRecord
    ) throws -> Self {
        let expectedBackend: ResourceCleanupBackendObservation.Backend
        switch observation.identity.resource.reference {
        case .vault: expectedBackend = .vaultMetadata
        case .file: expectedBackend = .protectedFileDescriptor
        }
        guard let executionStoreRevision = record.executionStoreRevision,
              let reservationID = record.reservationID,
              let ownerRegistrationID = record.ownerRegistrationID,
              let ownerRegistrationInstanceID = record.ownerRegistrationInstanceID,
              let ownerRegistrationRevision = record.ownerRegistrationRevision,
              record.phase == .executing || record.phase == .reconciliationRequired,
              observation.identity == (try ResourceCleanupIdentity(
                  resource: record.resource.value(), operation: record.operation
              )),
              observation.backendOperation == record.operation,
              observation.backend == expectedBackend,
              observation.generation == observation.identity.resource.generations,
              observation.receiptID != .zero,
              observation.exactTargetAbsent,
              observation.noPartialRetirement,
              ResourceCleanupDispatchRecord.validDigest(observation.readbackDigest),
              reservationID == record.operation.attemptID.rawValue else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: record.operation,
                                                    scope: record.resource.scope)
        }
        let material = CleanupSettlementEvidenceMaterial(
            version: 1,
            identity: JournalRecoveryResourceArchive(observation.identity.resource),
            operation: record.operation,
            receiptID: observation.receiptID,
            executionStoreRevision: executionStoreRevision,
            reservationID: reservationID,
            ownerRegistrationID: ownerRegistrationID,
            ownerRegistrationInstanceID: ownerRegistrationInstanceID,
            ownerRegistrationRevision: ownerRegistrationRevision,
            backend: observation.backend.rawValue,
            backendOperation: observation.backendOperation,
            generation: observation.generation,
            readbackDigest: observation.readbackDigest,
            targetState: "absent"
        )
        return Self(identity: observation.identity, receiptID: observation.receiptID,
                    evidenceDigest: ResourceCleanupDispatchRecord.digest(
                        try RecoveryRecordCodec.canonicalEncode(material)
                    ))
    }
}

struct ResourceCleanupBackendObservation: Hashable, Sendable {
    enum Backend: String, Hashable, Sendable { case vaultMetadata, protectedFileDescriptor }
    enum TargetState: String, Hashable, Sendable { case present, absent, indeterminate }

    let identity: ResourceCleanupIdentity
    let backendOperation: OperationIdentity
    let generation: ContextGenerations
    let receiptID: UUID
    let backend: Backend
    let readbackDigest: String
    let targetState: TargetState
    let noPartialRetirement: Bool

    init(identity: ResourceCleanupIdentity, backendOperation: OperationIdentity,
         generation: ContextGenerations, receiptID: UUID, backend: Backend,
         readbackDigest: String, targetState: TargetState, noPartialRetirement: Bool) {
        self.identity = identity
        self.backendOperation = backendOperation
        self.generation = generation
        self.receiptID = receiptID
        self.backend = backend
        self.readbackDigest = readbackDigest
        self.targetState = targetState
        self.noPartialRetirement = noPartialRetirement
    }
}

struct ResourceCleanupCompletionObservation: Hashable, Sendable {
    let identity: ResourceCleanupIdentity
    let backendOperation: OperationIdentity
    let generation: ContextGenerations
    let receiptID: UUID
    let backend: ResourceCleanupBackendObservation.Backend
    let readbackDigest: String
    let exactTargetAbsent: Bool
    let noPartialRetirement: Bool

    init(_ observation: ResourceCleanupBackendObservation) {
        identity = observation.identity
        backendOperation = observation.backendOperation
        generation = observation.generation
        receiptID = observation.receiptID
        backend = observation.backend
        readbackDigest = observation.readbackDigest
        exactTargetAbsent = observation.targetState == .absent
        noPartialRetirement = observation.noPartialRetirement
    }
}

private struct CleanupSettlementEvidenceMaterial: Codable, Sendable {
    let version: Int
    let identity: JournalRecoveryResourceArchive
    let operation: OperationIdentity
    let receiptID: UUID
    let executionStoreRevision: UInt64
    let reservationID: UUID
    let ownerRegistrationID: UUID
    let ownerRegistrationInstanceID: UUID
    let ownerRegistrationRevision: UInt64
    let backend: String
    let backendOperation: OperationIdentity
    let generation: ContextGenerations
    let readbackDigest: String
    let targetState: String
}

/// Redacted, adapter-originated observation of the exact target still being intact. Its digest
/// covers the descriptor-relative or metadata-only readback. The store binds it to its original
/// write-ahead receipt before it can release a reservation.
struct ResourceCleanupTargetIntactObservation: Hashable, Sendable {
    enum Backend: String, Hashable, Sendable { case vaultMetadata, protectedFileDescriptor }

    let identity: ResourceCleanupIdentity
    let backendOperation: OperationIdentity
    let generation: ContextGenerations
    let receiptID: UUID
    let backend: Backend
    let readbackDigest: String
    let exactTargetPresent: Bool
    let noPartialRetirement: Bool

    init(
        identity: ResourceCleanupIdentity,
        backendOperation: OperationIdentity,
        generation: ContextGenerations,
        receiptID: UUID,
        backend: Backend,
        readbackDigest: String,
        exactTargetPresent: Bool,
        noPartialRetirement: Bool
    ) {
        self.identity = identity
        self.backendOperation = backendOperation
        self.generation = generation
        self.receiptID = receiptID
        self.backend = backend
        self.readbackDigest = readbackDigest
        self.exactTargetPresent = exactTargetPresent
        self.noPartialRetirement = noPartialRetirement
    }
}

struct VerifiedResourceCleanupTargetIntact: Hashable, Sendable {
    let identity: ResourceCleanupIdentity
    let receiptID: UUID
    let evidenceDigest: String
    let executionStoreRevision: UInt64
    let reservationID: UUID
    let ownerRegistrationID: UUID
    let ownerRegistrationInstanceID: UUID
    let ownerRegistrationRevision: UInt64
    let backendOperation: OperationIdentity
    let generation: ContextGenerations

    fileprivate init(
        identity: ResourceCleanupIdentity,
        receiptID: UUID,
        evidenceDigest: String,
        executionStoreRevision: UInt64,
        reservationID: UUID,
        ownerRegistrationID: UUID,
        ownerRegistrationInstanceID: UUID,
        ownerRegistrationRevision: UInt64,
        backendOperation: OperationIdentity,
        generation: ContextGenerations
    ) {
        self.identity = identity
        self.receiptID = receiptID
        self.evidenceDigest = evidenceDigest
        self.executionStoreRevision = executionStoreRevision
        self.reservationID = reservationID
        self.ownerRegistrationID = ownerRegistrationID
        self.ownerRegistrationInstanceID = ownerRegistrationInstanceID
        self.ownerRegistrationRevision = ownerRegistrationRevision
        self.backendOperation = backendOperation
        self.generation = generation
    }

    static func verify(
        _ observation: ResourceCleanupTargetIntactObservation,
        against record: ResourceCleanupDispatchRecord
    ) throws -> Self {
        let expectedBackend: ResourceCleanupTargetIntactObservation.Backend
        switch observation.identity.resource.reference {
        case .vault:
            expectedBackend = .vaultMetadata
        case .file:
            expectedBackend = .protectedFileDescriptor
        }
        guard let executionStoreRevision = record.executionStoreRevision,
              let reservationID = record.reservationID,
              let ownerRegistrationID = record.ownerRegistrationID,
              let ownerRegistrationInstanceID = record.ownerRegistrationInstanceID,
              let ownerRegistrationRevision = record.ownerRegistrationRevision,
              record.phase == .executing || record.phase == .reconciliationRequired,
              observation.identity == (try ResourceCleanupIdentity(
                  resource: record.resource.value(), operation: record.operation
              )),
              observation.backendOperation == record.operation,
              observation.backend == expectedBackend,
              observation.generation == observation.identity.resource.generations,
              observation.receiptID != .zero,
              observation.exactTargetPresent,
              observation.noPartialRetirement,
              ResourceCleanupDispatchRecord.validDigest(observation.readbackDigest),
              reservationID == record.operation.attemptID.rawValue else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: record.operation,
                                                    scope: record.resource.scope)
        }
        let material = TargetIntactEvidenceMaterial(
            version: 1,
            identity: JournalRecoveryResourceArchive(observation.identity.resource),
            operation: record.operation,
            receiptID: observation.receiptID,
            executionStoreRevision: executionStoreRevision,
            reservationID: reservationID,
            ownerRegistrationID: ownerRegistrationID,
            ownerRegistrationInstanceID: ownerRegistrationInstanceID,
            ownerRegistrationRevision: ownerRegistrationRevision,
            backend: observation.backend.rawValue,
            backendOperation: observation.backendOperation,
            generation: observation.generation,
            readbackDigest: observation.readbackDigest
        )
        let digest = ResourceCleanupDispatchRecord.digest(
            try RecoveryRecordCodec.canonicalEncode(material)
        )
        return Self(
            identity: observation.identity,
            receiptID: observation.receiptID,
            evidenceDigest: digest,
            executionStoreRevision: executionStoreRevision,
            reservationID: reservationID,
            ownerRegistrationID: ownerRegistrationID,
            ownerRegistrationInstanceID: ownerRegistrationInstanceID,
            ownerRegistrationRevision: ownerRegistrationRevision,
            backendOperation: observation.backendOperation,
            generation: observation.generation
        )
    }

    func matches(_ record: ResourceCleanupDispatchRecord, identity requested: ResourceCleanupIdentity) -> Bool {
        identity == requested
            && record.operation == backendOperation
            && record.executionStoreRevision == executionStoreRevision
            && record.reservationID == reservationID
            && record.ownerRegistrationID == ownerRegistrationID
            && record.ownerRegistrationInstanceID == ownerRegistrationInstanceID
            && record.ownerRegistrationRevision == ownerRegistrationRevision
            && generation == identity.resource.generations
            && receiptID != .zero
            && ResourceCleanupDispatchRecord.validDigest(evidenceDigest)
    }
}

private struct TargetIntactEvidenceMaterial: Codable, Sendable {
    let version: Int
    let identity: JournalRecoveryResourceArchive
    let operation: OperationIdentity
    let receiptID: UUID
    let executionStoreRevision: UInt64
    let reservationID: UUID
    let ownerRegistrationID: UUID
    let ownerRegistrationInstanceID: UUID
    let ownerRegistrationRevision: UInt64
    let backend: String
    let backendOperation: OperationIdentity
    let generation: ContextGenerations
    let readbackDigest: String
}

enum ResourceCleanupStoreMutation: Hashable, Sendable {
    case propose(attestationDigest: String)
    case authorize(
        registrationID: UUID,
        instanceID: UUID,
        registrationRevision: UInt64,
        approvalID: UUID,
        approvalDigest: String,
        proofDigest: String
    )
    case reserve
    case beginDispatch
    case complete(VerifiedResourceCleanupCompletion)
    case fail(Failure, evidence: ResourceCleanupDispatchRecord.FailureEvidence)
    case failTargetIntact(Failure, evidence: VerifiedResourceCleanupTargetIntact)
    case outcomeUnknown(Failure)
    case requireReconciliation(Failure)
}

struct ResourceCleanupStoreRequest: Hashable, Sendable {
    let identity: ResourceCleanupIdentity
    let expectedStoreRevision: StoreRevision
    let recoverySessionID: UUID
    let mutation: ResourceCleanupStoreMutation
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
    static func make(
        _ code: FailureCode,
        operation: OperationIdentity? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .persistence,
            code: code,
            phase: .validating,
            retry: code == .unknownOutcome ? .afterReconciliation : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
        ), operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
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

private struct CleanupAttestationMaterial: Codable, Sendable {
    let target: String
    let id: UUID
    let inventoryRevision: UInt64
    let scannedCount: UInt64
}

private struct CleanupProposalFingerprint: Codable, Sendable {
    let version: Int
    let identity: JournalRecoveryResourceArchive
    let operation: OperationIdentity
    let requestID: UUID
    let viewID: UUID
    let storeRevision: UInt64
    let attestations: [CleanupAttestationMaterial]
}

private struct CleanupProposalEvidence: Sendable {
    let proposal: ResourceCleanupProposal
    let trustedProposal: ResourceCleanupProposal
    let digest: String
    let ownerRegistrationID: UUID
    let ownerRegistrationInstanceID: UUID
    let ownerRegistrationRevision: UInt64
    let ownerAttestation: RecoveryInventoryAttestation
    let proposedReceipt: ResourceCleanupReceipt
    let vaultEpochs: ScopedVaultRecoveryEpochs?
    let fileEpochs: ProtectedFileCleanupEpochs?
}

private struct CleanupProposalValidation {
    let digest: String
    let ownerRegistration: RecoveryOwnerAuthorityRegistration
    let ownerAttestation: RecoveryInventoryAttestation
    let trustedProposal: ResourceCleanupProposal
    let vaultEpochs: ScopedVaultRecoveryEpochs?
    let fileEpochs: ProtectedFileCleanupEpochs?
}

private struct CollectedRecoveryInventory<Entry: Hashable & Sendable> {
    let entries: [Entry]
    let terminalAttestation: RecoveryInventoryAttestation
}

private struct RecoveryPartitionPageScan {
    let query: RecoveryInventoryQuery
    let entries: [RecoveryPartition]
    var emittedCount: UInt64 = 0
    var currentCursorID: UUID?
    var cachedInputCursorID: UUID?
    var cachedInputScannedCount: UInt64?
    var cachedPage: RecoveryInventoryPage<RecoveryPartition>?
    var initialPage: RecoveryInventoryPage<RecoveryPartition>?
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
    private static let maximumOwnerAttestationRows: UInt64 = 100_000
    private static let maximumOwnerAttestationPages: UInt64 = 1_024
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
    private var evidenceOperationToken: UUID?
    private var evidenceOperationInProgress: Bool { evidenceOperationToken != nil }
    private var ownerAuthorities: [UUID: RecoveryOwnerAuthorityRegistration] = [:]
    private var retiredOwnerAuthorityIDs = Set<UUID>()
    private var retiredOwnerAuthorityInstances = Set<UUID>()
    private var ownerAuthorityRevisionHighWater: [String: UInt64] = [:]
    private let observesPartialStartupCatalog: Bool
    private var ownerAuthorityCatalogSealed = false
    private var partitionScans: [UUID: RecoveryPartitionPageScan] = [:]
    private var partitionCursorToScan: [UUID: UUID] = [:]
    private var partitionInitialQueryToScan: [RecoveryInventoryQuery: UUID] = [:]
    private var journalScans = RecoveryDiscoveryRegistry<RecoveryJournalEntry>()
    private var outboxScans = RecoveryDiscoveryRegistry<RecoveryOutboxEntry>()
    private var outboxHoldScans = RecoveryDiscoveryRegistry<RecoveryOutboxHold>()
    private var vaultStorageScans = VaultStorageDiscoveryRegistry()
    private var vaultBindingSnapshot: RecoveryBindingViewSnapshot?
    private var fileBindingSnapshot: RecoveryBindingViewSnapshot?
    private var cleanupProposalEvidence: [ResourceCleanupIdentity: CleanupProposalEvidence] = [:]
    private var issuedCleanupAuthorizations: [String: ResourceCleanupAuthorization] = [:]
    private var isolatedCleanupDispatchEnabled = false

    /// Claims the actor-local evidence-operation lane before the caller suspends. Actor
    /// isolation makes the empty-check and token publication indivisible; matching release
    /// prevents a rejected or delayed operation from clearing another operation's claim.
    private func acquireEvidenceOperation() -> UUID? {
        guard evidenceOperationToken == nil else { return nil }
        let token = UUID()
        evidenceOperationToken = token
        return token
    }

    private func releaseEvidenceOperation(_ token: UUID) {
        guard evidenceOperationToken == token else { return }
        evidenceOperationToken = nil
    }

    public init(
        store: PrivateStore,
        schema: StoreSchema,
        clock: any MonotonicClock,
        vault: ScopedVault? = nil,
        protectedFiles: ProtectedFileStore? = nil,
        observesPartialStartupCatalog: Bool = false
    ) throws {
        guard PrivateStore.supportsRecoveryProtocol(schema.version) else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.clock = clock
        self.vault = vault
        self.protectedFiles = protectedFiles
        self.observesPartialStartupCatalog = observesPartialStartupCatalog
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
        guard PrivateStore.supportsRecoveryProtocol(schema.version),
              discoveryRowsPerPage > 0, vaultBudget > 0,
              vaultBudget <= Self.maximumVaultRowsScannedPerRequest else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.clock = clock
        self.vault = vault
        self.protectedFiles = protectedFiles
        self.observesPartialStartupCatalog = false
        self.discoveryRowsPerPage = discoveryRowsPerPage
        self.vaultRowsScannedPerRequest = vaultBudget
    }

    var retainedDiscoverySessionCountForTesting: Int {
        journalScans.scans.count + outboxScans.scans.count + outboxHoldScans.scans.count + vaultStorageScans.scans.count
    }

    /// Registers an original business owner after its production dependency is available.
    /// The ordinary application initializer registers none, so hold release stays unavailable
    /// until M01 supplies an actual owner implementation.
    @_spi(PrivateStore) public func registerOwnerAuthority(
        _ registration: RecoveryOwnerAuthorityRegistration
    ) throws {
        guard !ownerAuthorityCatalogSealed, !evidenceOperationInProgress, activeView == nil,
              !ownerAuthorities.keys.contains(registration.id),
              !retiredOwnerAuthorityIDs.contains(registration.id),
              !retiredOwnerAuthorityInstances.contains(registration.instanceID),
              !ownerAuthorities.values.contains(where: { $0.instanceID == registration.instanceID }) else {
            throw ResourceRecoveryStoreFailure.make(.userRejected)
        }
        for current in ownerAuthorities.values {
            let overlappingFamilies = current.families.intersection(registration.families)
            let overlappingScopes = current.scopes.intersection(registration.scopes)
            let overlappingOperations = current.operations.intersection(registration.operations)
            guard current.owner != registration.owner
                    || overlappingFamilies.isEmpty || overlappingScopes.isEmpty || overlappingOperations.isEmpty else {
                throw ResourceRecoveryStoreFailure.make(.userRejected)
            }
        }
        let revisionKeys = registration.families.flatMap { family in
            registration.scopes.map { scope in
                (Self.ownerAuthorityRevisionKey(owner: registration.owner, family: family, scope: scope), scope)
            }
        }
        guard revisionKeys.allSatisfy({ registration.registrationRevision > ownerAuthorityRevisionHighWater[$0.0, default: 0] }) else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: registration.scopes.first)
        }
        for (key, _) in revisionKeys { ownerAuthorityRevisionHighWater[key] = registration.registrationRevision }
        ownerAuthorities[registration.id] = registration
    }

    /// Reuse the registered original producers in the app's read-only startup coordinator.
    @_spi(PrivateStore) public func startupOwnerParticipants() -> [any ResourceOwnerRecoveryPort] {
        ownerAuthorities.values.map(\.port)
    }

    /// Marks the injected owner registrations as the complete partition catalog for this
    /// composition. The caller must pass the exact registration set it just installed; an
    /// unsealed or partially registered composition never returns an empty inventory.
    @_spi(PrivateStore) public func sealOwnerAuthorityCatalog(expectedRegistrationIDs: Set<UUID>) throws {
        guard !ownerAuthorityCatalogSealed, !evidenceOperationInProgress, activeView == nil,
              !expectedRegistrationIDs.isEmpty,
              expectedRegistrationIDs == Set(ownerAuthorities.keys),
              ownerAuthorities.values.allSatisfy({ !$0.partitions.isEmpty }) else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        ownerAuthorityCatalogSealed = true
    }

    /// Enables dispatch only for package-local isolated contract fixtures. There is no public
    /// production activation API; VAL-0054 and owner authorization remain separate conditions.
    func enableIsolatedCleanupDispatchForValidation() throws {
        guard activeView == nil, !ownerAuthorityCatalogSealed, !evidenceOperationInProgress,
              !discoveryInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        isolatedCleanupDispatchEnabled = true
    }

    @_spi(PrivateStore) public func removeOwnerAuthority(_ id: UUID) throws {
        guard !evidenceOperationInProgress, activeView == nil,
              let removed = ownerAuthorities.removeValue(forKey: id) else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        retiredOwnerAuthorityIDs.insert(id)
        retiredOwnerAuthorityInstances.insert(removed.instanceID)
        ownerAuthorityCatalogSealed = false
    }

    public func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView {
        guard !recoveryViewTransitionInProgress, !evidenceOperationInProgress else {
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
        partitionScans = [:]
        partitionCursorToScan = [:]
        partitionInitialQueryToScan = [:]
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

    /// Persists a classification of an exact immutable journal/outbox record. The decision is
    /// derived inside PrivateStore from the original record, its existing mapping, and any
    /// durable PST-0015 receipts; callers cannot submit a claimed relationship or owner proof.
    func classifyHistoricalRecord(
        _ request: HistoricalClassificationRequest
    ) async throws -> HistoricalClassificationReceipt {
        guard activeView == nil, !recoveryViewTransitionInProgress,
              !discoveryInProgress, !evidenceOperationInProgress,
              request.expectedStoreRevision.schemaID == schema.id,
              request.expectedStoreRevision.schemaVersion == schema.version else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: request.expectedStoreRevision.scope)
        }
        guard let operationToken = acquireEvidenceOperation() else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: request.expectedStoreRevision.scope)
        }
        defer { releaseEvidenceOperation(operationToken) }
        let installationID = await store.installationIdentity
        let installationScope = try Scope(installationID: installationID)
        guard request.expectedStoreRevision.scope == installationScope,
              request.expectedStoreRevision.generations == ContextGenerations() else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: request.expectedStoreRevision.scope)
        }
        return try await store.persistHistoricalClassification(request, schema: schema)
    }

    func historicalClassification(
        for subject: HistoricalRecordSubject
    ) async throws -> HistoricalClassificationRecord? {
        guard !discoveryInProgress, !evidenceOperationInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        return try await store.readHistoricalClassification(subject, schema: schema)
    }

    public func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> {
        guard case .partitions = request.query.target else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput, scope: request.query.view.revision.scope)
        }
        guard !discoveryInProgress, !evidenceOperationInProgress else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
        }
        let view = request.query.view
        try validate(view)
        guard ownerAuthorityCatalogSealed || (observesPartialStartupCatalog && !ownerAuthorities.isEmpty) else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unavailable))
        }
        discoveryInProgress = true
        defer { discoveryInProgress = false }
        let before = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard before == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
        }

        if let cursor = request.after {
            guard let scanID = partitionCursorToScan[cursor.id],
                  var scan = partitionScans[scanID], scan.query == request.query else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
            }
            if scan.cachedInputCursorID == cursor.id,
               scan.cachedInputScannedCount == cursor.scannedCount,
               let cached = scan.cachedPage {
                return cached
            }
            guard scan.currentCursorID == cursor.id, cursor.scannedCount == scan.emittedCount else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
            }
            let page = try makePartitionPage(request, scan: &scan)
            scan.cachedInputCursorID = cursor.id
            scan.cachedInputScannedCount = cursor.scannedCount
            scan.cachedPage = page
            if case .next(let next) = page.end {
                scan.currentCursorID = next.id
                partitionCursorToScan[next.id] = scanID
            } else {
                scan.currentCursorID = nil
            }
            partitionScans[scanID] = scan
            partitionCursorToScan[cursor.id] = scanID
            let after = try await store.recoveryStoreRevision(schema: schema)
            try validate(view)
            guard after == view.revision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
            }
            return page
        }

        if let scanID = partitionInitialQueryToScan[request.query],
           let scan = partitionScans[scanID], let page = scan.initialPage {
            return page
        }
        let entries = Set(ownerAuthorities.values.flatMap(\.partitions))
            .filter { $0.scope.installationID == view.revision.scope.installationID }
            .sorted { Self.partitionSortKey($0) < Self.partitionSortKey($1) }
        let scanID = UUID()
        var scan = RecoveryPartitionPageScan(query: request.query, entries: entries)
        let page = try makePartitionPage(request, scan: &scan)
        scan.initialPage = page
        if case .next(let cursor) = page.end {
            scan.currentCursorID = cursor.id
            partitionCursorToScan[cursor.id] = scanID
        }
        partitionScans[scanID] = scan
        partitionInitialQueryToScan[request.query] = scanID
        let after = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard after == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: view.revision.scope)
        }
        return page
    }

    private func makePartitionPage(
        _ request: RecoveryInventoryRequest,
        scan: inout RecoveryPartitionPageScan
    ) throws -> RecoveryInventoryPage<RecoveryPartition> {
        let start = request.after?.scannedCount ?? 0
        guard start == scan.emittedCount, start <= UInt64(scan.entries.count) else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: request.query.view.revision.scope)
        }
        let remaining = UInt64(scan.entries.count) - start
        let count = min(UInt64(RecoveryInventoryPage<RecoveryPartition>.capacity), remaining)
        let (endOffset, overflow) = start.addingReportingOverflow(count)
        guard !overflow, endOffset <= UInt64(Int.max) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: request.query.view.revision.scope)
        }
        let pageEntries = Array(scan.entries[Int(start)..<Int(endOffset)])
        scan.emittedCount = endOffset
        if endOffset < UInt64(scan.entries.count) {
            let cursor = try RecoveryInventoryCursor(
                id: UUID(), query: request.query, scannedCount: endOffset
            )
            return try RecoveryInventoryPage(request: request, entries: pageEntries, end: .next(cursor))
        }
        guard ownerAuthorityCatalogSealed, !scan.entries.isEmpty else {
            return try RecoveryInventoryPage(request: request, entries: pageEntries, end: .incomplete(.partial))
        }
        let attestation = RecoveryInventoryAttestation(
            id: UUID(), query: request.query,
            inventoryRevision: request.query.view.revision.value,
            scannedCount: endOffset
        )
        return try RecoveryInventoryPage(request: request, entries: pageEntries, end: .complete(attestation))
    }

    private static func partitionSortKey(_ partition: RecoveryPartition) -> String {
        let scopeDigest = digest((try? RecoveryRecordCodec.canonicalEncode(partition.scope)) ?? Data())
        let storageKey: String
        switch partition.storage {
        case .vault: storageKey = "vault"
        case .files(let rootID): storageKey = "files:\(rootID.uuidString.lowercased())"
        }
        return "\(partition.family.rawValue)|\(scopeDigest)|\(storageKey)"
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

    private func collectRecoveryPages<Entry: Hashable & Sendable>(
        query: RecoveryInventoryQuery,
        fetch: (RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<Entry>
    ) async throws -> CollectedRecoveryInventory<Entry> {
        var request = try RecoveryInventoryRequest(query: query)
        var entries: [Entry] = []
        var seenEntries = Set<Entry>()
        var seenCursors = Set<UUID>()
        var scanned: UInt64 = 0
        var pageCount = 0
        while true {
            guard pageCount < Self.maximumOwnerAttestationPages else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: query.view.revision.scope)
            }
            try validate(query.view)
            let page = try await fetch(request)
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: query.view.revision.scope)
            }
            try validate(query.view)
            guard page.request == request else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: query.view.revision.scope)
            }
            let (nextScanned, overflow) = scanned.addingReportingOverflow(UInt64(page.entries.count))
            guard !overflow, nextScanned <= Self.maximumOwnerAttestationRows else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: query.view.revision.scope)
            }
            for entry in page.entries {
                guard seenEntries.insert(entry).inserted else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: query.view.revision.scope)
                }
                entries.append(entry)
            }
            scanned = nextScanned
            pageCount += 1
            switch page.end {
            case .next(let cursor):
                guard cursor.query == query, cursor.scannedCount == scanned,
                      seenCursors.insert(cursor.id).inserted else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: query.view.revision.scope)
                }
                request = try RecoveryInventoryRequest(query: query, after: cursor)
            case .complete(let attestation):
                guard attestation.query == query,
                      attestation.scannedCount == scanned,
                      attestation.id != .zero,
                      query.acceptsTerminalInventoryRevision(attestation.inventoryRevision) else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: query.view.revision.scope)
                }
                return CollectedRecoveryInventory(entries: entries, terminalAttestation: attestation)
            case .incomplete(let issue):
                let code: FailureCode = issue == .stale ? .staleGeneration
                    : (issue == .corrupt || issue == .conflicting ? .integrityFailure : .unavailable)
                throw ResourceRecoveryStoreFailure.make(code, scope: query.view.revision.scope)
            }
        }
    }

    private func cleanupProposalEvidence(
        for proposal: ResourceCleanupProposal
    ) async throws -> CleanupProposalValidation {
        let identity = proposal.identity
        let scope = identity.resource.key.partition.scope
        let view = proposal.view
        try validate(view)
        let epochsAtStart = await adapterEpochs()
        guard ownerAuthorityCatalogSealed,
              proposal.attestations.count == 5,
              Set(proposal.attestations.map(\.id)).count == proposal.attestations.count,
              proposal.attestations.allSatisfy({
                  $0.id != .zero && $0.query.view == view && $0.inventoryRevision > 0
              }) else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope)
        }
        let partition = identity.resource.key.partition
        let requiredTargets: Set<RecoveryInventoryTarget> = [
            .partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition)
        ]
        guard Set(proposal.attestations.map(\.query.target)) == requiredTargets else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope)
        }

        let partitionQuery = try RecoveryInventoryQuery(view: view, target: .partitions)
        let partitionScan = try await collectRecoveryPages(query: partitionQuery) { request in
            try await self.partitions(request)
        }
        guard !partitionScan.entries.isEmpty,
              partitionScan.entries.count <= Self.maximumOwnerAttestationPages,
              partitionScan.entries.contains(partition),
              Set(partitionScan.entries).count == partitionScan.entries.count else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }

        let physical = try RecoveryPhysicalResourceIdentity.from(identity.resource)
        var attestations = [partitionScan.terminalAttestation]
        var exactStorageMatches = 0
        var ownerAttestation: RecoveryInventoryAttestation?
        var ownerRegistration: RecoveryOwnerAuthorityRegistration?
        var targetAttestations: Set<RecoveryInventoryAttestation> = [partitionScan.terminalAttestation]
        var totalRows: UInt64 = UInt64(partitionScan.entries.count)

        for registeredPartition in partitionScan.entries.sorted(by: {
            Self.partitionSortKey($0) < Self.partitionSortKey($1)
        }) {
            try validate(view)
            let matchingRegistrations = ownerAuthorities.values.filter {
                $0.owner == registeredPartition.owner
                    && $0.families.contains(registeredPartition.family)
                    && $0.scopes.contains(registeredPartition.scope)
                    && $0.partitions.contains(registeredPartition)
            }
            guard matchingRegistrations.count == 1, let registration = matchingRegistrations.first else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation,
                                                        scope: registeredPartition.scope)
            }

            let ownerQuery = try RecoveryInventoryQuery(view: view, target: .owner(registeredPartition))
            let ownerScan = try await collectRecoveryPages(query: ownerQuery) { request in
                try await registration.port.inventory(request)
            }
            attestations.append(ownerScan.terminalAttestation)
            if registeredPartition == partition { targetAttestations.insert(ownerScan.terminalAttestation) }
            for reference in ownerScan.entries {
                let referenceIdentity = try RecoveryPhysicalResourceIdentity.from(reference.resource)
                if referenceIdentity.conflicts(with: physical) {
                    throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
                }
            }
            if registeredPartition == partition {
                guard registration.operations.contains(.cleanup) else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
                ownerRegistration = registration
                ownerAttestation = ownerScan.terminalAttestation
            }

            let journalQuery = try RecoveryInventoryQuery(view: view, target: .journal(registeredPartition))
            let journalScan = try await collectRecoveryPages(query: journalQuery) { request in
                try await self.journalInventory(request)
            }
            attestations.append(journalScan.terminalAttestation)
            if registeredPartition == partition { targetAttestations.insert(journalScan.terminalAttestation) }
            for entry in journalScan.entries {
                switch entry {
                case .operationHold(let hold):
                    if try RecoveryPhysicalResourceIdentity.from(hold.resource).conflicts(with: physical) {
                        throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
                    }
                case .incompleteCleanup(let receipt):
                    if !receipt.state.isTerminal,
                       try RecoveryPhysicalResourceIdentity.from(receipt.identity.resource).conflicts(with: physical) {
                        throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
                    }
                case .unknownLegacy:
                    // An unmapped historical row in any registered partition could still
                    // refer to this shared physical resource; it is never evidence of absence.
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
            }

            let outboxQuery = try RecoveryInventoryQuery(view: view, target: .outbox(registeredPartition))
            let outboxScan = try await collectRecoveryPages(query: outboxQuery) { request in
                try await self.outboxEntries(request)
            }
            attestations.append(outboxScan.terminalAttestation)
            if registeredPartition == partition { targetAttestations.insert(outboxScan.terminalAttestation) }
            for entry in outboxScan.entries {
                switch entry {
                case .hold(let hold):
                    if try RecoveryPhysicalResourceIdentity.from(hold.resource).conflicts(with: physical) {
                        throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
                    }
                case .unknownLegacy:
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
            }

            let storageQuery = try RecoveryInventoryQuery(view: view, target: .storage(registeredPartition))
            let storageScan = try await collectRecoveryPages(query: storageQuery) { request in
                try await self.storageInventory(request)
            }
            attestations.append(storageScan.terminalAttestation)
            if registeredPartition == partition { targetAttestations.insert(storageScan.terminalAttestation) }
            for candidate in storageScan.entries {
                let candidatePhysical = try RecoveryPhysicalResourceIdentity.from(candidate.resource)
                if candidatePhysical.conflicts(with: physical) {
                    guard candidate.resource == identity.resource,
                          candidate.generation == .current,
                          candidate.lease == .unleased,
                          candidate == proposal.candidate else {
                        throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
                    }
                    exactStorageMatches += 1
                }
            }

            for count in [UInt64(ownerScan.entries.count), UInt64(journalScan.entries.count),
                          UInt64(outboxScan.entries.count), UInt64(storageScan.entries.count)] {
                let (next, overflow) = totalRows.addingReportingOverflow(count)
                guard !overflow, next <= Self.maximumOwnerAttestationRows else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
                totalRows = next
            }
        }

        guard exactStorageMatches == 1,
              let ownerRegistration, let ownerAttestation,
              attestations.count == partitionScan.entries.count * 4 + 1 else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        try validate(view)
        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        guard currentRevision == view.revision,
              await adapterEpochs() == epochsAtStart else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        let sorted = attestations.map { attestation in
            CleanupAttestationMaterial(
                target: Self.attestationTargetKey(attestation.query.target),
                id: attestation.id,
                inventoryRevision: attestation.inventoryRevision,
                scannedCount: attestation.scannedCount
            )
        }.sorted {
            if $0.target != $1.target { return $0.target < $1.target }
            if $0.inventoryRevision != $1.inventoryRevision { return $0.inventoryRevision < $1.inventoryRevision }
            return $0.id.uuidString < $1.id.uuidString
        }
        let fingerprint = CleanupProposalFingerprint(
            version: 1,
            identity: JournalRecoveryResourceArchive(identity.resource),
            operation: identity.operation,
            requestID: identity.requestID.rawValue,
            viewID: view.id,
            storeRevision: view.revision.value,
            attestations: sorted
        )
        let digest = Self.digest(try RecoveryRecordCodec.canonicalEncode(fingerprint))
        guard targetAttestations.count == 5 else {
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope)
        }
        let trustedProposal = try ResourceCleanupProposal(
            identity: identity,
            view: view,
            candidate: proposal.candidate,
            attestations: targetAttestations
        )
        return CleanupProposalValidation(
            digest: digest,
            ownerRegistration: ownerRegistration,
            ownerAttestation: ownerAttestation,
            trustedProposal: trustedProposal,
            vaultEpochs: epochsAtStart.vault,
            fileEpochs: epochsAtStart.files
        )
    }

    private static func attestationTargetKey(_ target: RecoveryInventoryTarget) -> String {
        switch target {
        case .partitions: return "partitions"
        case .owner(let partition): return "owner|\(partitionSortKey(partition))"
        case .journal(let partition): return "journal|\(partitionSortKey(partition))"
        case .outbox(let partition): return "outbox|\(partitionSortKey(partition))"
        case .storage(let partition): return "storage|\(partitionSortKey(partition))"
        }
    }

    private func adapterEpochs() async -> (vault: ScopedVaultRecoveryEpochs?, files: ProtectedFileCleanupEpochs?) {
        let vaultEpochs = await vault?.recoveryMetadataEpochs()
        let fileEpochs = await protectedFiles?.cleanupEpochs()
        return (vaultEpochs, fileEpochs)
    }

    private static func successor(of revision: StoreRevision, schema: StoreSchema) throws -> StoreRevision {
        guard revision.value < UInt64.max else {
            throw ResourceRecoveryStoreFailure.make(.invariantViolation, scope: revision.scope)
        }
        return try StoreRevision(
            schemaID: schema.id, schemaVersion: schema.version,
            scope: revision.scope, generations: revision.generations, value: revision.value + 1
        )
    }

    /// Reconciles only an exact V5 transition whose row records the single successor revision
    /// and every mutation identity. It never retries a transition and never accepts a later or
    /// merely similar receipt as the outcome of an unknown save.
    private func transitionCleanupExactly(
        _ request: ResourceCleanupStoreRequest
    ) async throws -> ResourceCleanupDispatchRecord {
        do {
            return try await store.transitionCleanupDispatch(request, schema: schema)
        } catch let failure as Failure where failure.code == .unknownOutcome {
            guard request.expectedStoreRevision.value < UInt64.max,
                  let loaded = try await store.readCleanupDispatchRecord(request.identity, schema: schema),
                  loaded.record.appliedStoreRevision == request.expectedStoreRevision.value + 1,
                  loaded.record.recoverySessionID == request.recoverySessionID,
                  loaded.record.matches(request) else {
                throw failure
            }
            return loaded.record
        }
    }

    private func receipt(
        for record: ResourceCleanupDispatchRecord,
        identity: ResourceCleanupIdentity
    ) async throws -> ResourceCleanupReceipt {
        let installationID = await store.installationIdentity
        let revision = try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: Scope(installationID: installationID),
            generations: ContextGenerations(),
            value: record.appliedStoreRevision
        )
        return try record.receipt(for: identity, storeRevision: revision)
    }

    public func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt {
        let identity = proposal.identity
        let scope = identity.resource.key.partition.scope
        guard !evidenceOperationInProgress, ownerAuthorityCatalogSealed,
              proposal.view == activeView,
              cleanupProposalEvidence[identity] != nil
                || cleanupProposalEvidence.count < Self.maximumRetainedDiscoverySessionsPerProducer else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        try validate(proposal.view)
        let existingProposal = try await cleanupProposalEvidence(for: proposal)
        let registration = existingProposal.ownerRegistration
        let expected = proposal.view.revision
        guard try await store.recoveryStoreRevision(schema: schema) == expected else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        let request = ResourceCleanupStoreRequest(
            identity: identity,
            expectedStoreRevision: expected,
            recoverySessionID: proposal.view.id,
            mutation: .propose(attestationDigest: existingProposal.digest)
        )
        let record = try await transitionCleanupExactly(request)
        let receipt = try await self.receipt(for: record, identity: identity)
        try proposal.validate(proposed: receipt, authorizationDeadline: proposal.view.deadline, at: clock.now())
        let epochs = await adapterEpochs()
        guard epochs == (existingProposal.vaultEpochs, existingProposal.fileEpochs) else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        cleanupProposalEvidence[identity] = CleanupProposalEvidence(
            proposal: proposal, trustedProposal: existingProposal.trustedProposal,
            digest: existingProposal.digest,
            ownerRegistrationID: registration.id,
            ownerRegistrationInstanceID: registration.instanceID,
            ownerRegistrationRevision: registration.registrationRevision,
            ownerAttestation: existingProposal.ownerAttestation,
            proposedReceipt: receipt,
            vaultEpochs: epochs.vault,
            fileEpochs: epochs.files
        )
        return receipt
    }

    public func authorizeCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupAuthorization {
        let identity = proposal.identity
        let scope = identity.resource.key.partition.scope
        guard !evidenceOperationInProgress,
              let evidence = cleanupProposalEvidence[identity],
              evidence.proposal.identity == proposal.identity,
              evidence.proposal.view == proposal.view,
              evidence.proposal.candidate == proposal.candidate,
              evidence.proposedReceipt == proposed,
              proposal.view == activeView else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        guard let operationToken = acquireEvidenceOperation() else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        defer { releaseEvidenceOperation(operationToken) }
        try evidence.trustedProposal.validate(proposed: proposed, authorizationDeadline: deadline, at: clock.now())
        try validate(proposal.view)
        guard await adapterEpochs() == (evidence.vaultEpochs, evidence.fileEpochs) else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        guard currentRevision == proposed.storeRevision,
              let loaded = try await store.readCleanupDispatchRecord(identity, schema: schema),
              loaded.record.phase == .proposed,
              loaded.record.attestationDigest == evidence.digest,
              loaded.storeRevision == currentRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        guard let registration = ownerAuthorities[evidence.ownerRegistrationID],
              registration.instanceID == evidence.ownerRegistrationInstanceID,
              registration.registrationRevision == evidence.ownerRegistrationRevision,
              registration.owner == identity.resource.key.partition.owner,
              registration.operations.contains(.cleanup) else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
        }
        guard !deadline.isExpired(at: clock.now()) else {
            throw ResourceRecoveryStoreFailure.make(.deadlineExceeded, operation: identity.operation, scope: scope)
        }
        let ownerResult = try await registration.port.approveCleanup(
            evidence.trustedProposal, proposed: proposed, deadline: deadline
        )
        guard !deadline.isExpired(at: clock.now()) else {
            throw ResourceRecoveryStoreFailure.make(.deadlineExceeded, operation: identity.operation, scope: scope)
        }
        try validate(proposal.view)
        guard await adapterEpochs() == (evidence.vaultEpochs, evidence.fileEpochs),
              ownerAuthorities[registration.id]?.instanceID == registration.instanceID,
              ownerAuthorities[registration.id]?.registrationRevision == registration.registrationRevision else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
        }
        guard case .approved(let approval) = ownerResult,
              approval.identity == identity,
              approval.proposedReceipt == proposed,
              approval.ownerAttestation == evidence.ownerAttestation,
              approval.ownerAuthorityRevision == registration.registrationRevision,
              approval.deadline == deadline else {
            if case .declined = ownerResult {
                throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
            }
            throw ResourceRecoveryStoreFailure.make(.integrityFailure, operation: identity.operation, scope: scope)
        }

        guard issuedCleanupAuthorizations.count < Self.maximumRetainedDiscoverySessionsPerProducer else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        var proof = Data(count: 32)
        for index in proof.indices { proof[index] = UInt8.random(in: .min ... .max) }
        let proofDigest = Self.digest(proof)
        let expected = try await store.recoveryStoreRevision(schema: schema)
        guard expected == proposed.storeRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        let authorizationRequest = ResourceCleanupStoreRequest(
            identity: identity,
            expectedStoreRevision: expected,
            recoverySessionID: proposal.view.id,
            mutation: .authorize(
                registrationID: registration.id,
                instanceID: registration.instanceID,
                registrationRevision: registration.registrationRevision,
                approvalID: approval.approvalID,
                approvalDigest: approval.evidenceDigest,
                proofDigest: proofDigest
            )
        )
        let authorizedRecord = try await transitionCleanupExactly(authorizationRequest)
        let receipt = try await self.receipt(for: authorizedRecord, identity: identity)
        let authorization = try ResourceCleanupAuthorization(
            proof: proof,
            proposal: evidence.trustedProposal,
            receipt: receipt,
            ownerApprovalDigest: approval.evidenceDigest,
            deadline: deadline,
            issuedAt: clock.now()
        )
        issuedCleanupAuthorizations[proofDigest] = authorization
        return authorization
    }

    public func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt {
        let identity = authorization.receipt.identity
        let scope = identity.resource.key.partition.scope
        let proofDigest = Self.digest(authorization.proofBytes)
        guard isolatedCleanupDispatchEnabled,
              !evidenceOperationInProgress, !discoveryInProgress, !recoveryViewTransitionInProgress,
              let issued = issuedCleanupAuthorizations[proofDigest], issued == authorization,
              let evidence = cleanupProposalEvidence[identity],
              evidence.proposal.identity == identity,
              evidence.proposal.view.id == authorization.viewID,
              evidence.proposedReceipt.identity == identity,
              authorization.ownerAttestation == evidence.ownerAttestation,
              authorization.receipt.state == .authorized,
              authorization.receipt.storeRevision.value > evidence.proposal.view.revision.value else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }

        // Claim before adapterEpochs() or any other relevant await. Actor reentrancy permits a
        // second caller to enter while the first is suspended, so ownership must already have a
        // unique token and only that token's defer may release the lane.
        guard let operationToken = acquireEvidenceOperation() else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        defer { releaseEvidenceOperation(operationToken) }

        let trustedProposal = evidence.trustedProposal
        try trustedProposal.validate(
            proposed: evidence.proposedReceipt,
            authorizationDeadline: authorization.deadline,
            at: clock.now()
        )
        try authorization.validate(current: authorization.receipt, at: clock.now())
        try validate(evidence.proposal.view)
        guard await adapterEpochs() == (evidence.vaultEpochs, evidence.fileEpochs) else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }

        let registrationID = evidence.ownerRegistrationID
        let instanceID = evidence.ownerRegistrationInstanceID
        let registrationRevision = evidence.ownerRegistrationRevision
        guard let registration = ownerAuthorities[registrationID],
              registration.instanceID == instanceID,
              registration.registrationRevision == registrationRevision,
              registration.owner == identity.resource.key.partition.owner,
              registration.operations.contains(.cleanup) else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, operation: identity.operation, scope: scope)
        }

        let storeRevision = try await store.recoveryStoreRevision(schema: schema)
        try validate(evidence.proposal.view)
        guard let loaded = try await store.readCleanupDispatchRecord(identity, schema: schema),
              loaded.storeRevision == storeRevision,
              loaded.record.attestationDigest == evidence.digest,
              loaded.record.recoverySessionID == evidence.proposal.view.id,
              loaded.record.ownerRegistrationID == registrationID,
              loaded.record.ownerRegistrationInstanceID == instanceID,
              loaded.record.ownerRegistrationRevision == registrationRevision,
              loaded.record.ownerApprovalID != nil,
              loaded.record.ownerApprovalDigest == authorization.ownerApprovalDigest,
              loaded.record.authorizationProofDigest == proofDigest,
              loaded.record.appliedStoreRevision == storeRevision.value,
              loaded.record.phase == .authorized || loaded.record.phase == .pending
                || loaded.record.phase == .executing else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }

        let persistedAuthorizationRevision = authorization.receipt.storeRevision.value
        let expectedRecordRevision: UInt64
        switch loaded.record.phase {
        case .authorized:
            expectedRecordRevision = persistedAuthorizationRevision
        case .pending:
            guard persistedAuthorizationRevision < UInt64.max else {
                throw ResourceRecoveryStoreFailure.make(.invariantViolation, operation: identity.operation, scope: scope)
            }
            expectedRecordRevision = persistedAuthorizationRevision + 1
        case .executing:
            guard persistedAuthorizationRevision <= UInt64.max - 2 else {
                throw ResourceRecoveryStoreFailure.make(.invariantViolation, operation: identity.operation, scope: scope)
            }
            expectedRecordRevision = persistedAuthorizationRevision + 2
        default:
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        guard loaded.record.appliedStoreRevision == expectedRecordRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }

        if Task.isCancelled || authorization.deadline.isExpired(at: clock.now()) {
            throw ResourceRecoveryStoreFailure.make(
                Task.isCancelled ? .cancelled : .deadlineExceeded,
                operation: identity.operation,
                scope: scope
            )
        }

        var current = loaded.record
        if current.phase == .authorized {
            let reserveRequest = ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: storeRevision,
                recoverySessionID: current.recoverySessionID,
                mutation: .reserve
            )
            current = try await transitionCleanupExactly(reserveRequest)
        }

        if current.phase == .pending {
            let currentRevision = try await store.recoveryStoreRevision(schema: schema)
            guard currentRevision.value == current.appliedStoreRevision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
            }
            let executeRequest = ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: currentRevision,
                recoverySessionID: current.recoverySessionID,
                mutation: .beginDispatch
            )
            current = try await transitionCleanupExactly(executeRequest)
        }

        guard current.phase == .executing,
              current.executionStoreRevision == current.appliedStoreRevision,
              await adapterEpochs() == (evidence.vaultEpochs, evidence.fileEpochs),
              ownerAuthorities[registrationID]?.instanceID == instanceID,
              ownerAuthorities[registrationID]?.registrationRevision == registrationRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }

        // The executing receipt is durable. Consume the process-local proof before crossing the
        // backend boundary; a possibly entered adapter is never invoked again by this authority.
        issuedCleanupAuthorizations.removeValue(forKey: proofDigest)
        cleanupProposalEvidence.removeValue(forKey: identity)

        let invocation = await store.invokeReservedCleanup(identity, executing: current, schema: schema) { admission in
            switch identity.resource.reference {
            case .vault:
                guard let vault = self.vault, let epochs = evidence.vaultEpochs else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
                return try await vault.dispatchReservedCleanup(
                    identity, deadline: authorization.deadline, expectedEpochs: epochs, admission: admission
                )
            case .file(let file):
                guard let files = self.protectedFiles, let epochs = evidence.fileEpochs else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
                }
                return try await files.dispatchReservedCleanup(
                    identity, expectedRevision: file.revision, deadline: authorization.deadline,
                    expectedEpochs: epochs, admission: admission
                )
            }
        }

        let mutation: ResourceCleanupStoreMutation
        switch invocation {
        case .denied(let failure):
            let notDispatched = Self.cleanupNotDispatchedFailure(for: identity, cancelled: failure.effectCertainty == .cancelled)
            mutation = .fail(notDispatched, evidence: .beforeDispatch)
        case .uncertain:
            mutation = .outcomeUnknown(Self.unknownCleanupFailure(for: identity))
        case .observed(let observation):
            do {
                if observation.targetState == .absent, observation.noPartialRetirement {
                    let verified = try VerifiedResourceCleanupCompletion.verify(
                        ResourceCleanupCompletionObservation(observation), against: current
                    )
                    mutation = .complete(verified)
                } else if observation.targetState == .present, observation.noPartialRetirement {
                    let verified = try VerifiedResourceCleanupTargetIntact.verify(
                        ResourceCleanupTargetIntactObservation(
                            identity: observation.identity,
                            backendOperation: observation.backendOperation,
                            generation: observation.generation,
                            receiptID: observation.receiptID,
                            backend: observation.backend == .vaultMetadata ? .vaultMetadata : .protectedFileDescriptor,
                            readbackDigest: observation.readbackDigest,
                            exactTargetPresent: true,
                            noPartialRetirement: observation.noPartialRetirement
                        ),
                        against: current
                    )
                    let intactFailure = ResourceRecoveryStoreFailure.make(
                        .unavailable, operation: identity.operation, scope: scope
                    )
                    mutation = .failTargetIntact(intactFailure, evidence: verified)
                } else {
                    mutation = .outcomeUnknown(Self.unknownCleanupFailure(for: identity))
                }
            } catch {
                mutation = .outcomeUnknown(Self.unknownCleanupFailure(for: identity))
            }
        }

        let latestRevision = try await store.recoveryStoreRevision(schema: schema)
        guard let latest = try await store.readCleanupDispatchRecord(identity, schema: schema),
              latest.record == current else {
            throw ResourceRecoveryStoreFailure.make(.unknownOutcome, operation: identity.operation, scope: scope)
        }
        let settlement = ResourceCleanupStoreRequest(
            identity: identity,
            expectedStoreRevision: latestRevision,
            recoverySessionID: current.recoverySessionID,
            mutation: mutation
        )
        let settled = try await transitionCleanupExactly(settlement)
        return try await receipt(for: settled, identity: identity)
    }
    public func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt? {
        try validate(view)
        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard currentRevision == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation,
                                                    scope: identity.resource.key.partition.scope)
        }
        guard let loaded = try await store.readCleanupDispatchRecord(identity, schema: schema) else { return nil }
        guard loaded.storeRevision == currentRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation,
                                                    scope: identity.resource.key.partition.scope)
        }
        return try loaded.record.receipt(for: identity, storeRevision: loaded.storeRevision)
    }

    public func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt {
        let scope = identity.resource.key.partition.scope
        guard !evidenceOperationInProgress, !discoveryInProgress, !recoveryViewTransitionInProgress else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        guard let operationToken = acquireEvidenceOperation() else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation, scope: scope)
        }
        defer { releaseEvidenceOperation(operationToken) }
        try validate(view)
        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard currentRevision == view.revision,
              let loaded = try await store.readCleanupDispatchRecord(identity, schema: schema),
              loaded.storeRevision == currentRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation, scope: scope)
        }
        let prior = loaded.record

        switch prior.phase {
        case .executing:
            // A persisted executing phase may have crossed the external boundary. Persist
            // uncertainty first; no adapter is ever invoked again for this attempt.
            let request = ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: currentRevision,
                recoverySessionID: prior.recoverySessionID,
                mutation: .outcomeUnknown(Self.unknownCleanupFailure(for: identity))
            )
            let unknown = try await transitionCleanupExactly(request)
            return try await receipt(for: unknown, identity: identity)

        case .outcomeUnknown:
            // Once unknown, the only next state is reconciliation-required. The following
            // observation is read-only and cannot redispatch the possibly completed effect.
            let request = ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: currentRevision,
                recoverySessionID: prior.recoverySessionID,
                mutation: .requireReconciliation(prior.failure ?? Self.unknownCleanupFailure(for: identity))
            )
            let required = try await transitionCleanupExactly(request)
            return try await settleCleanupFromIndependentReadback(required, identity: identity, deadline: view.deadline)

        case .reconciliationRequired:
            return try await settleCleanupFromIndependentReadback(prior, identity: identity, deadline: view.deadline)

        case .pending:
            // Reservation is durable, but .executing was never committed, so the adapter
            // boundary was not entered. Restart cannot reuse the process-local owner proof.
            let request = ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: currentRevision,
                recoverySessionID: prior.recoverySessionID,
                mutation: .fail(
                    Self.cleanupNotDispatchedFailure(for: identity, cancelled: false),
                    evidence: .beforeDispatch
                )
            )
            let failed = try await transitionCleanupExactly(request)
            return try await receipt(for: failed, identity: identity)

        case .proposed, .authorized, .completed, .failed:
            return try await receipt(for: prior, identity: identity)
        }
    }

    private func settleCleanupFromIndependentReadback(
        _ record: ResourceCleanupDispatchRecord,
        identity: ResourceCleanupIdentity,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupReceipt {
        guard record.phase == .reconciliationRequired else {
            throw ResourceRecoveryStoreFailure.make(.invariantViolation, operation: identity.operation,
                                                    scope: identity.resource.key.partition.scope)
        }
        let observationResult = await store.observeReservedCleanup(
            identity, reconciliation: record, schema: schema
        ) { admission in
            switch identity.resource.reference {
            case .vault:
                guard let vault = self.vault else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation,
                                                            scope: identity.resource.key.partition.scope)
                }
                return try await vault.observeReservedCleanup(identity, deadline: deadline, admission: admission)
            case .file:
                guard let files = self.protectedFiles else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, operation: identity.operation,
                                                            scope: identity.resource.key.partition.scope)
                }
                return try await files.observeReservedCleanup(identity, deadline: deadline, admission: admission)
            }
        }

        guard case .observed(let observation) = observationResult else {
            return try await receipt(for: record, identity: identity)
        }

        let mutation: ResourceCleanupStoreMutation
        do {
            if observation.targetState == .absent, observation.noPartialRetirement {
                let verified = try VerifiedResourceCleanupCompletion.verify(
                    ResourceCleanupCompletionObservation(observation), against: record
                )
                mutation = .complete(verified)
            } else if observation.targetState == .present, observation.noPartialRetirement {
                let intact = try VerifiedResourceCleanupTargetIntact.verify(
                    ResourceCleanupTargetIntactObservation(
                        identity: observation.identity,
                        backendOperation: observation.backendOperation,
                        generation: observation.generation,
                        receiptID: observation.receiptID,
                        backend: observation.backend == .vaultMetadata ? .vaultMetadata : .protectedFileDescriptor,
                        readbackDigest: observation.readbackDigest,
                        exactTargetPresent: true,
                        noPartialRetirement: observation.noPartialRetirement
                    ),
                    against: record
                )
                mutation = .failTargetIntact(
                    ResourceRecoveryStoreFailure.make(
                        .unavailable, operation: identity.operation, scope: identity.resource.key.partition.scope
                    ),
                    evidence: intact
                )
            } else {
                return try await receipt(for: record, identity: identity)
            }
        } catch {
            return try await receipt(for: record, identity: identity)
        }

        let latestRevision = try await store.recoveryStoreRevision(schema: schema)
        guard let latest = try await store.readCleanupDispatchRecord(identity, schema: schema),
              latest.record == record,
              latest.storeRevision == latestRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, operation: identity.operation,
                                                    scope: identity.resource.key.partition.scope)
        }
        let request = ResourceCleanupStoreRequest(
            identity: identity,
            expectedStoreRevision: latestRevision,
            recoverySessionID: record.recoverySessionID,
            mutation: mutation
        )
        let settled = try await transitionCleanupExactly(request)
        return try await receipt(for: settled, identity: identity)
    }
    private static func cleanupNotDispatchedFailure(
        for identity: ResourceCleanupIdentity,
        cancelled: Bool
    ) -> Failure {
        let code: FailureCode = cancelled ? .cancelled : .unavailable
        let certainty: EffectCertainty = cancelled ? .cancelled : .unavailable
        return Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: code,
                phase: .acquiring,
                retry: .never,
                effectCertainty: certainty,
                recoveryAction: .none
            ),
            operationID: identity.operation.operationID,
            attemptID: identity.operation.attemptID,
            scope: identity.resource.key.partition.scope
        )
    }

    private static func unknownCleanupFailure(for identity: ResourceCleanupIdentity) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .unknownOutcome,
                phase: .observing,
                retry: .afterReconciliation,
                effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            ),
            operationID: identity.operation.operationID,
            attemptID: identity.operation.attemptID,
            scope: identity.resource.key.partition.scope
        )
    }

    public func resolveHold(_ approval: RecoveryHoldResolutionApproval) async throws -> RecoveryHoldResolutionReceipt {
        let request = approval.request
        let scope = request.resource.key.partition.scope
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        guard approval.approvingOwner == request.owner,
              request.owner == request.resource.key.partition.owner else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: scope)
        }
        let partition = request.resource.key.partition
        let matches = ownerAuthorities.values.filter { registration in
            registration.owner == request.owner
                && registration.families.contains(partition.family)
                && registration.scopes.contains(partition.scope)
                && registration.operations.contains(.holdResolution)
        }
        guard matches.count == 1, let registration = matches.first else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: scope)
        }

        // A durable receipt is reconciled only while the same registered producer identity and
        // registration revision remain active. The evidence-free proof cannot authorize a new
        // write; PrivateStore accepts it only when an exact prior resolution row exists.
        let reconciliationAuthority = try VerifiedOwnerHoldResolutionAuthority(
            registration: registration,
            request: request,
            inventoryEvidence: nil
        )
        if let prior = try await reconcilePriorHoldResolution(
            approval, authority: reconciliationAuthority, registration: registration
        ) {
            return prior
        }

        guard let operationToken = acquireEvidenceOperation() else {
            // A concurrent exact retry may arrive while another admitted operation owns the
            // lane. Reconcile only the existing durable row; this path cannot create a resolution.
            if let prior = try await reconcilePriorHoldResolution(
                approval, authority: reconciliationAuthority, registration: registration
            ) {
                return prior
            }
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: scope)
        }
        defer { releaseEvidenceOperation(operationToken) }

        // Recheck after acquiring the write lane. A competing exact request may have committed
        // between the initial read-only lookup and lane acquisition.
        if let prior = try await reconcilePriorHoldResolution(
            approval, authority: reconciliationAuthority, registration: registration
        ) {
            return prior
        }
        guard ownerAuthorities[registration.id]?.instanceID == registration.instanceID,
              ownerAuthorities[registration.id]?.registrationRevision == registration.registrationRevision else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: scope)
        }

        guard let view = activeView else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: scope)
        }
        try validate(view)
        guard view.revision == request.expectedStoreRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: scope)
        }

        try await validateStorageLease(for: request.resource, view: view)
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        let inventoryEvidence = try await attestOwnerInventory(for: request, view: view, registration: registration)
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        try validate(view)
        let currentRevision = try await store.recoveryStoreRevision(schema: schema)
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        guard currentRevision == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: scope)
        }

        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        let authorized = try await registration.port.authorizeHoldResolution(request)
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        try validate(view)
        guard authorized == approval, authorized.request == request,
              authorized.approvingOwner == registration.owner,
              ownerAuthorities[registration.id]?.instanceID == registration.instanceID,
              ownerAuthorities[registration.id]?.registrationRevision == registration.registrationRevision else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: scope)
        }
        let authority = try VerifiedOwnerHoldResolutionAuthority(
            registration: registration,
            request: request,
            inventoryEvidence: inventoryEvidence
        )
        guard authority.covers(request) else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: scope)
        }
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        guard let receipt = try await store.resolveRecoveryHold(
            approval, authority: authority, view: view, schema: schema
        ) else {
            throw ResourceRecoveryStoreFailure.make(.invariantViolation, scope: scope)
        }
        return receipt
    }

    /// Reads only an exact, previously committed owner-hold receipt. PrivateStore's nil-view
    /// path cannot create a resolution; the active registration is revalidated after suspension.
    private func reconcilePriorHoldResolution(
        _ approval: RecoveryHoldResolutionApproval,
        authority: VerifiedOwnerHoldResolutionAuthority,
        registration: RecoveryOwnerAuthorityRegistration
    ) async throws -> RecoveryHoldResolutionReceipt? {
        guard let prior = try await store.resolveRecoveryHold(
            approval, authority: authority, view: nil, schema: schema
        ) else {
            return nil
        }
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: approval.request.resource.key.partition.scope)
        }
        guard ownerAuthorities[registration.id]?.instanceID == registration.instanceID,
              ownerAuthorities[registration.id]?.registrationRevision == registration.registrationRevision else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: approval.request.resource.key.partition.scope)
        }
        return prior
    }

    private func validateStorageLease(for resource: RecoveryResource, view: ResourceRecoveryView) async throws {
        let partition = resource.key.partition
        let query = try RecoveryInventoryQuery(view: view, target: .storage(partition))
        var pageRequest = try RecoveryInventoryRequest(query: query)
        var scanned: UInt64 = 0
        var pages: UInt64 = 0
        var foundExactResource = false
        var cursorIDs = Set<UUID>()

        while true {
            guard pages < Self.maximumOwnerAttestationPages else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
            }
            try validate(view)
            let page = try await storageInventory(pageRequest)
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            try validate(view)
            guard page.request == pageRequest else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
            }
            let (nextScanned, overflow) = scanned.addingReportingOverflow(UInt64(page.entries.count))
            guard !overflow, nextScanned <= Self.maximumOwnerAttestationRows else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
            }
            for entry in page.entries {
                guard entry.resource.key.partition == partition else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
                }
                let physical = try RecoveryPhysicalResourceIdentity.from(entry.resource)
                let expectedPhysical = try RecoveryPhysicalResourceIdentity.from(resource)
                if physical.conflicts(with: expectedPhysical), entry.resource != resource {
                    throw ResourceRecoveryStoreFailure.make(.userRejected, scope: partition.scope)
                }
                if entry.resource == resource {
                    guard !foundExactResource, entry.generation == .current, entry.lease == .unleased,
                          entry.state != .staged else {
                        throw ResourceRecoveryStoreFailure.make(.userRejected, scope: partition.scope)
                    }
                    foundExactResource = true
                }
            }
            scanned = nextScanned
            pages += 1
            switch page.end {
            case .next(let cursor):
                guard cursor.query == query, cursor.scannedCount == scanned,
                      cursorIDs.insert(cursor.id).inserted else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                pageRequest = try RecoveryInventoryRequest(query: query, after: cursor)
            case .complete(let attestation):
                guard attestation.query == query, attestation.scannedCount == scanned,
                      attestation.inventoryRevision > 0, foundExactResource else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
                }
                return
            case .incomplete(let issue):
                let code: FailureCode = issue == .stale ? .staleGeneration : (issue == .corrupt ? .integrityFailure : .unavailable)
                throw ResourceRecoveryStoreFailure.make(code, scope: partition.scope)
            }
        }
    }

    private func attestOwnerInventory(
        for hold: RecoveryHoldResolutionRequest,
        view: ResourceRecoveryView,
        registration: RecoveryOwnerAuthorityRegistration
    ) async throws -> RecoveryOwnerInventoryEvidence {
        let partition = hold.resource.key.partition
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        var pageRequest = try RecoveryInventoryRequest(query: query)
        var pageIndex: UInt64 = 0
        var totalScanned: UInt64 = 0
        var previousFingerprint: String?
        var previousDigest = String(repeating: "0", count: 64)
        var cursorIDs = Set<UUID>()
        var ownerInventoryRevision: UInt64?

        while true {
            guard pageIndex < Self.maximumOwnerAttestationPages else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
            }
            try validate(view)
            let currentRevision = try await store.recoveryStoreRevision(schema: schema)
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            guard currentRevision == view.revision else {
                throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
            }
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            let page = try await registration.port.inventory(pageRequest)
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
            }
            try validate(view)
            guard page.request == pageRequest else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
            }

            let inputCursorID = pageRequest.after?.id
            let inputScannedCount = pageRequest.after?.scannedCount ?? 0
            let fingerprints = try page.entries.map { entry -> String in
                guard entry.resource.key.partition == partition,
                      entry.resource.key.partition.family.owner == registration.owner,
                      entry.committedRevision.schemaID == view.revision.schemaID,
                      entry.committedRevision.schemaVersion == view.revision.schemaVersion,
                      entry.committedRevision.scope.installationID == view.revision.scope.installationID,
                      entry.committedRevision.value > 0 else {
                    throw ResourceRecoveryStoreFailure.make(.userRejected, scope: partition.scope)
                }
                return try RecoveryOwnerInventoryOrdering.fingerprint(entry)
            }
            guard zip(fingerprints, fingerprints.dropFirst()).allSatisfy({ $0 < $1 }),
                  fingerprints.first.map({ first in previousFingerprint.map { $0 < first } ?? true }) ?? true else {
                throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
            }
            if let last = fingerprints.last { previousFingerprint = last }

            let (nextTotal, overflow) = totalScanned.addingReportingOverflow(UInt64(fingerprints.count))
            guard !overflow, nextTotal <= Self.maximumOwnerAttestationRows else {
                throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
            }
            totalScanned = nextTotal
            let endKind: String
            let outputCursorID: UUID?
            let outputScannedCount: UInt64?
            let attestationID: UUID?
            let inventoryRevision: UInt64?
            switch page.end {
            case .next(let cursor):
                guard cursor.query == query, cursor.scannedCount == totalScanned,
                      cursorIDs.insert(cursor.id).inserted else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                guard let cursorRevision = cursor.inventoryRevision, cursorRevision > 0 else {
                    throw ResourceRecoveryStoreFailure.make(.unavailable, scope: partition.scope)
                }
                if let ownerInventoryRevision, ownerInventoryRevision != cursorRevision {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                if let inputCursor = pageRequest.after, inputCursor.inventoryRevision != cursorRevision {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                ownerInventoryRevision = cursorRevision
                endKind = "next"
                outputCursorID = cursor.id
                outputScannedCount = cursor.scannedCount
                attestationID = nil
                inventoryRevision = cursorRevision
                pageRequest = try RecoveryInventoryRequest(query: query, after: cursor)
            case .complete(let attestation):
                guard attestation.query == query, attestation.scannedCount == totalScanned,
                      attestation.inventoryRevision > 0, attestation.id != .zero else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
                }
                if let ownerInventoryRevision, ownerInventoryRevision != attestation.inventoryRevision {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                if let inputCursor = pageRequest.after,
                   inputCursor.inventoryRevision != attestation.inventoryRevision {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                ownerInventoryRevision = attestation.inventoryRevision
                endKind = "complete"
                outputCursorID = nil
                outputScannedCount = nil
                attestationID = attestation.id
                inventoryRevision = attestation.inventoryRevision
            case .incomplete(let issue):
                let code: FailureCode = issue == .stale ? .staleGeneration : (issue == .corrupt ? .integrityFailure : .unavailable)
                throw ResourceRecoveryStoreFailure.make(code, scope: partition.scope)
            }

            let transcript = RecoveryOwnerPageFingerprint(
                version: 1,
                previousDigest: previousDigest,
                registrationID: registration.id,
                registrationInstanceID: registration.instanceID,
                registrationRevision: registration.registrationRevision,
                viewID: view.id,
                storeRevision: view.revision.value,
                pageIndex: pageIndex,
                inputCursorID: inputCursorID,
                inputScannedCount: inputScannedCount,
                entryKeys: fingerprints,
                endKind: endKind,
                outputCursorID: outputCursorID,
                outputScannedCount: outputScannedCount,
                attestationID: attestationID,
                inventoryRevision: inventoryRevision,
                totalScanned: totalScanned
            )
            previousDigest = Self.digest(try RecoveryRecordCodec.canonicalEncode(transcript))
            pageIndex += 1

            if case .complete = page.end {
                try validate(view)
                let finalRevision = try await store.recoveryStoreRevision(schema: schema)
                guard !Task.isCancelled else {
                    throw ResourceRecoveryStoreFailure.make(.cancelled, scope: partition.scope)
                }
                guard finalRevision == view.revision else {
                    throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: partition.scope)
                }
                guard let attestationID, let inventoryRevision else {
                    throw ResourceRecoveryStoreFailure.make(.integrityFailure, scope: partition.scope)
                }
                return RecoveryOwnerInventoryEvidence(
                    attestationID: attestationID,
                    revision: inventoryRevision,
                    digest: previousDigest
                )
            }
        }
    }

    private static func ownerAuthorityRevisionKey(
        owner: ProtectedValueOwner,
        family: RecoveryResourceFamily,
        scope: Scope
    ) -> String {
        let bytes = (try? RecoveryRecordCodec.canonicalEncode(scope)) ?? Data()
        return "\(owner.rawValue)|\(family.rawValue)|\(digest(bytes))"
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func endRecovery(_ view: ResourceRecoveryView) async {
        if activeView == view {
            activeView = nil
            journalScans = RecoveryDiscoveryRegistry()
            partitionScans = [:]
            partitionCursorToScan = [:]
            partitionInitialQueryToScan = [:]
            outboxScans = RecoveryDiscoveryRegistry()
            outboxHoldScans = RecoveryDiscoveryRegistry()
            vaultStorageScans = VaultStorageDiscoveryRegistry()
            vaultBindingSnapshot = nil
            fileBindingSnapshot = nil
            await protectedFiles?.endRecoveryInventory(view)
        }
    }

    /// Reserves an unheld resource from the current recovery session. Persistence rechecks
    /// the exact holds at the revision CAS. A successful reservation ends the old view.
    func reserveRecoveryResource(
        _ identity: RecoveryPhysicalResourceIdentity,
        id: UUID,
        operation: OperationIdentity,
        in view: ResourceRecoveryView
    ) async throws -> StoreRevision {
        try validate(view)
        guard identity.installationID == view.revision.scope.installationID,
              identity.scope.installationID == view.revision.scope.installationID,
              !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(
                Task.isCancelled ? .cancelled : .invalidInput,
                scope: identity.scope
            )
        }
        let current = try await store.recoveryStoreRevision(schema: schema)
        try validate(view)
        guard current == view.revision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: identity.scope)
        }
        let committed = try await store.reserveRecoveryResource(
            identity,
            id: id,
            operation: operation,
            expectedStoreRevision: view.revision,
            recoverySessionID: view.id,
            schema: schema,
            requiresUnheldResource: true
        )
        await endRecovery(view)
        return committed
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
                    bindings: bindings.exactMappedIdentities.filter { $0.storage == .files }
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
                    bindings: bindings.exactMappedIdentities.filter { $0.storage == .vault }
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
                  let foundScan = updated.scans[found], foundScan.query == request.query,
                  let inventoryRevision = foundScan.inventoryRevision,
                  cursor.inventoryRevision == inventoryRevision else {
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
            guard let inventoryRevision = scan.inventoryRevision else {
                scan.issue = .unavailable
                end = .incomplete(.unavailable)
                return (try RecoveryInventoryPage(request: request, entries: entries, end: end), scan)
            }
            end = .next(try RecoveryInventoryCursor(
                id: UUID(), query: request.query, scannedCount: total, inventoryRevision: inventoryRevision
            ))
        }
        return (try RecoveryInventoryPage(request: request, entries: entries, end: end), scan)
    }
}

/// Exact M04 reset evidence in the existing M17 recovery table. The original owner
/// references remain opaque; neither ADI bytes nor runtime handles become durable here.
struct ProviderResetStoreRecord: Codable, Hashable, Sendable {
    let reservation: ADIResetReservation
    let priorOperation: OperationIdentity
    let providerFingerprint: String
    let revision: UInt64
    let receipt: ADIResetReceipt?
    let retiredRevision: UInt64?

    var references: [SecretRef] {
        [reservation.referencedIdentifier, reservation.referencedADI].compactMap { $0 }
    }

    static func key(for attempt: AttemptID) -> String {
        RecoveryRecordCodec.key(kind: .providerReset, identity: attempt.rawValue.uuidString.lowercased())
    }

    var key: String { Self.key(for: reservation.request.operation.attemptID) }

    func validateIdentity(maximumRevision: UInt64) throws {
        try reservation.validateIdentity()
        guard revision > 0, revision <= maximumRevision,
              providerFingerprint.utf8.count == 64,
              providerFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw reservation.request.failure(.integrityFailure)
        }
        if let receipt {
            try receipt.validateIdentity()
            guard receipt.reservation == reservation else { throw reservation.request.failure(.integrityFailure) }
            if let retiredRevision {
                _ = try ADIRetirementReceipt(reset: receipt, storeRevision: retiredRevision)
                guard retiredRevision == revision else { throw reservation.request.failure(.integrityFailure) }
            } else {
                guard receipt.storeRevision == revision else { throw reservation.request.failure(.integrityFailure) }
            }
        } else if retiredRevision != nil {
            throw reservation.request.failure(.integrityFailure)
        }
    }
}
