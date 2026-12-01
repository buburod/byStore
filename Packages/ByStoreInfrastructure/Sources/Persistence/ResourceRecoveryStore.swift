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
}

/// Composition-only registration for the original business owner. Replacing an owner
/// authority requires a new instance ID and a higher authoritative registration revision.
@_spi(PrivateStore) public struct RecoveryOwnerAuthorityRegistration: Sendable {
    public let id: UUID
    public let instanceID: UUID
    public let owner: ProtectedValueOwner
    public let families: Set<RecoveryResourceFamily>
    public let scopes: Set<Scope>
    public let operations: Set<RecoveryOwnerApprovalOperation>
    public let registrationRevision: UInt64
    public let port: any ResourceOwnerRecoveryPort

    @_spi(PrivateStore) public init(
        id: UUID,
        instanceID: UUID,
        owner: ProtectedValueOwner,
        families: Set<RecoveryResourceFamily>,
        scopes: Set<Scope>,
        operations: Set<RecoveryOwnerApprovalOperation>,
        registrationRevision: UInt64,
        port: any ResourceOwnerRecoveryPort
    ) throws {
        guard id != .zero, instanceID != .zero, port.owner == owner,
              !families.isEmpty, !scopes.isEmpty, !operations.isEmpty,
              registrationRevision > 0, families.allSatisfy({ $0.owner == owner }),
              scopes.allSatisfy({ $0.installationID == scopes.first?.installationID }) else {
            throw ResourceRecoveryStoreFailure.make(.invalidInput)
        }
        self.id = id
        self.instanceID = instanceID
        self.owner = owner
        self.families = families
        self.scopes = scopes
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
        case .identity: index.uncertainFamilies.insert(.signingKeys)
        case .profileSet: index.uncertainFamilies.insert(.provisioningFiles)
        case .configuration, .teamMembership, .portalSnapshot, .device, .installedApplication,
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
    private var evidenceOperationInProgress = false
    private var ownerAuthorities: [UUID: RecoveryOwnerAuthorityRegistration] = [:]
    private var retiredOwnerAuthorityIDs = Set<UUID>()
    private var retiredOwnerAuthorityInstances = Set<UUID>()
    private var ownerAuthorityRevisionHighWater: [String: UInt64] = [:]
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
        guard PrivateStore.supportsRecoveryProtocol(schema.version) else {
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
        guard !evidenceOperationInProgress, activeView == nil,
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

    @_spi(PrivateStore) public func removeOwnerAuthority(_ id: UUID) throws {
        guard !evidenceOperationInProgress, activeView == nil,
              let removed = ownerAuthorities.removeValue(forKey: id) else {
            throw ResourceRecoveryStoreFailure.make(.unavailable)
        }
        retiredOwnerAuthorityIDs.insert(id)
        retiredOwnerAuthorityInstances.insert(removed.instanceID)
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
        let installationID = await store.installationIdentity
        let installationScope = try Scope(installationID: installationID)
        guard request.expectedStoreRevision.scope == installationScope,
              request.expectedStoreRevision.generations == ContextGenerations() else {
            throw ResourceRecoveryStoreFailure.make(.userRejected, scope: request.expectedStoreRevision.scope)
        }
        evidenceOperationInProgress = true
        defer { evidenceOperationInProgress = false }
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
        let request = approval.request
        let scope = request.resource.key.partition.scope
        guard !Task.isCancelled else {
            throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
        }
        guard !evidenceOperationInProgress, approval.approvingOwner == request.owner,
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
        if let prior = try await store.resolveRecoveryHold(
            approval, authority: reconciliationAuthority, view: nil, schema: schema
        ) {
            guard !Task.isCancelled else {
                throw ResourceRecoveryStoreFailure.make(.cancelled, scope: scope)
            }
            guard ownerAuthorities[registration.id]?.instanceID == registration.instanceID,
                  ownerAuthorities[registration.id]?.registrationRevision == registration.registrationRevision else {
                throw ResourceRecoveryStoreFailure.make(.userRejected, scope: scope)
            }
            return prior
        }

        guard let view = activeView else {
            throw ResourceRecoveryStoreFailure.make(.unavailable, scope: scope)
        }
        try validate(view)
        guard view.revision == request.expectedStoreRevision else {
            throw ResourceRecoveryStoreFailure.make(.staleGeneration, scope: scope)
        }

        evidenceOperationInProgress = true
        defer { evidenceOperationInProgress = false }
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
                    sourceIdentity = Self.digest(try RecoveryRecordCodec.canonicalEncode(operation))
                case .pendingRecovery(let operation):
                    sourceKind = "pendingRecovery"
                    sourceIdentity = Self.digest(try RecoveryRecordCodec.canonicalEncode(operation))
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
                return Self.digest(try RecoveryRecordCodec.canonicalEncode(material))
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
            outboxScans = RecoveryDiscoveryRegistry()
            outboxHoldScans = RecoveryDiscoveryRegistry()
            vaultStorageScans = VaultStorageDiscoveryRegistry()
            vaultBindingSnapshot = nil
            fileBindingSnapshot = nil
            await protectedFiles?.endRecoveryInventory(view)
        }
    }

    /// Persists a conservative physical fence only from the currently registered recovery
    /// session. A successful reservation advances the installation revision and ends the old
    /// view; callers must start a fresh view before any further recovery decision.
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
            schema: schema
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
