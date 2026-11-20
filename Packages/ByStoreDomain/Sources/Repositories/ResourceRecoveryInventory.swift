import Foundation

/// The owner of a registered private resource. A borrower from another module keeps a hold
/// on the resource under its original family; it does not acquire ownership.
public enum RecoveryResourceFamily: String, CaseIterable, Hashable, Sendable {
    case accountCredentials
    case anisetteState
    case signingKeys
    case identityFiles
    case provisioningFiles
    case artifactFiles
    /// References retained by Configuration remain owned by M08's artifact holder.
    case configurationRetainedArtifacts
    case pairingState
    case selfUpdateHandoff
    case backupState
    case accountTransferState
    case diagnosticsExports

    public var owner: ProtectedValueOwner {
        switch self {
        case .accountCredentials: .accounts
        case .anisetteState: .anisette
        case .signingKeys, .identityFiles: .identities
        case .provisioningFiles: .provisioning
        case .artifactFiles, .configurationRetainedArtifacts: .artifacts
        case .pairingState: .pairing
        case .selfUpdateHandoff: .appManagement
        case .backupState: .backup
        case .accountTransferState: .accountTransfer
        case .diagnosticsExports: .diagnostics
        }
    }

    fileprivate var vaultClassification: (ProtectedValuePurpose, SecretProtectionClass)? {
        switch self {
        case .accountCredentials: (.accountCredential, .accountCredential)
        case .anisetteState: (.providerState, .providerState)
        case .signingKeys: (.signingKey, .signingKey)
        case .pairingState: (.pairingCredential, .pairingCredential)
        case .backupState: (.backup, .backupMaterial)
        case .accountTransferState: (.accountTransfer, .transferMaterial)
        case .identityFiles, .provisioningFiles, .artifactFiles, .configurationRetainedArtifacts,
             .selfUpdateHandoff, .diagnosticsExports: nil
        }
    }

    fileprivate var permitsPrivateFiles: Bool {
        self != .accountCredentials && self != .signingKeys
    }
}

public enum RecoveryStorage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case vault
    case files(rootID: UUID)

    public var description: String { "RecoveryStorage(<redacted>)" }
    public var debugDescription: String { description }
}

/// One registered family in an exact storage scope, covering every generation. Optional scope
/// fields are exact identities (including absence), never wildcard filters.
public struct RecoveryPartition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let family: RecoveryResourceFamily
    public let scope: Scope
    public let storage: RecoveryStorage

    public var owner: ProtectedValueOwner { family.owner }

    public init(family: RecoveryResourceFamily, scope: Scope, storage: RecoveryStorage) throws {
        let permitsStorage: Bool
        switch storage {
        case .vault: permitsStorage = family.vaultClassification != nil
        case .files: permitsStorage = family.permitsPrivateFiles
        }
        let validScope: Bool
        switch family {
        case .accountCredentials:
            validScope = scope.accountID != nil && scope.teamID == nil && scope.deviceID == nil
                && scope.appID == nil && scope.sourceID == nil
        case .anisetteState:
            validScope = scope.teamID == nil && scope.deviceID == nil && scope.appID == nil && scope.sourceID == nil
        case .signingKeys, .provisioningFiles:
            validScope = scope.accountID != nil && scope.teamID != nil
        case .pairingState, .selfUpdateHandoff:
            validScope = scope.deviceID != nil
        case .accountTransferState:
            // An encrypted file can precede destination account selection. A vault item cannot.
            validScope = storage != .vault || scope.accountID != nil
        case .identityFiles, .artifactFiles, .configurationRetainedArtifacts, .backupState, .diagnosticsExports:
            validScope = true
        }
        guard permitsStorage, validScope else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.family = family
        self.scope = scope
        self.storage = storage
    }

    public var description: String { "RecoveryPartition(<redacted>)" }
    public var debugDescription: String { description }
}

/// The stable object identity used to check holds across revisions and stage promotion.
public struct RecoveryResourceKey: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let partition: RecoveryPartition
    public let id: UUID

    public var description: String { "RecoveryResourceKey(<redacted>)" }
    public var debugDescription: String { description }
}

/// The exact protected incarnation. The vault digest covers namespace metadata only.
/// File creation identity, digest, root and revision travel in the existing reference.
public struct RecoveryResource: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Reference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case vault(SecretRef, namespaceDigest: SHA256Digest)
        case file(ProtectedFileReference)

        public var description: String { "RecoveryResource.Reference(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let key: RecoveryResourceKey
    public let reference: Reference
    public let generations: ContextGenerations

    public init(partition: RecoveryPartition, reference: Reference) throws {
        let id: UUID
        let generations: ContextGenerations
        switch reference {
        case .vault(let secret, _):
            guard partition.storage == .vault,
                  secret.owner == partition.owner, secret.scope == partition.scope,
                  let (purpose, protectionClass) = partition.family.vaultClassification,
                  secret.purpose == purpose, secret.protectionClass == protectionClass else {
                throw RecoveryContractFailure.make(.invalidInput, scope: partition.scope)
            }
            id = secret.id
            generations = secret.generations
        case .file(let file):
            guard partition.storage == .files(rootID: file.rootID),
                  file.owner == partition.owner, file.scope == partition.scope else {
                throw RecoveryContractFailure.make(.invalidInput, scope: partition.scope)
            }
            id = file.id
            generations = file.generations
        }
        guard StoreRevision.generationsFit(generations, scope: partition.scope) else {
            throw RecoveryContractFailure.make(.invalidInput, scope: partition.scope)
        }
        key = RecoveryResourceKey(partition: partition, id: id)
        self.reference = reference
        self.generations = generations
    }

    public var description: String { "RecoveryResource(<redacted>)" }
    public var debugDescription: String { description }
}

/// The private store's installation-wide committed revision and a process-local recovery view.
/// M17 registers the view while it holds recovery authority. The value alone confers no authority.
public struct ResourceRecoveryView: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let revision: StoreRevision
    public let deadline: MonotonicDeadline

    public init(id: UUID, revision: StoreRevision, deadline: MonotonicDeadline) throws {
        guard revision.isInstallationRevision else {
            throw RecoveryContractFailure.make(.invalidInput, scope: revision.scope)
        }
        self.id = id
        self.revision = revision
        self.deadline = deadline
    }

    public func validate(at now: MonotonicInstant) throws {
        try RecoveryContractFailure.checkDeadline(deadline, at: now, scope: revision.scope)
    }

    public var description: String { "ResourceRecoveryView(<redacted>)" }
    public var debugDescription: String { description }
}

/// Identifies the authoritative producer as well as its filter. Journal and outbox scans filter
/// by the target resource's partition, across operation scopes within the same installation.
public enum RecoveryInventoryTarget: Hashable, Sendable {
    case partitions
    case owner(RecoveryPartition)
    case journal(RecoveryPartition)
    case outbox(RecoveryPartition)
    case storage(RecoveryPartition)

    public var partition: RecoveryPartition? {
        switch self {
        case .partitions: nil
        case .owner(let partition), .journal(let partition), .outbox(let partition), .storage(let partition): partition
        }
    }
}

public struct RecoveryInventoryQuery: Hashable, Sendable {
    public let view: ResourceRecoveryView
    public let target: RecoveryInventoryTarget

    public init(view: ResourceRecoveryView, target: RecoveryInventoryTarget) throws {
        if let partition = target.partition, partition.scope.installationID != view.revision.scope.installationID {
            throw RecoveryContractFailure.make(.invalidInput, scope: view.revision.scope)
        }
        self.view = view
        self.target = target
    }
}

/// Cursor token resolves to a source-owned position in this view. It is only valid for the
/// producer that issued it, for the next page (or an exact retry of that page). Owner-inventory
/// cursors also carry the nonzero authoritative inventory revision pinned by the producer; it
/// must remain unchanged through continuation and match terminal attestation evidence.
public struct RecoveryInventoryCursor: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let query: RecoveryInventoryQuery
    public let scannedCount: UInt64
    public let inventoryRevision: UInt64?

    public init(id: UUID, query: RecoveryInventoryQuery, scannedCount: UInt64, inventoryRevision: UInt64? = nil) throws {
        guard scannedCount > 0, inventoryRevision.map({ $0 > 0 }) ?? true else {
            throw RecoveryContractFailure.make(.invalidInput, scope: query.view.revision.scope)
        }
        self.id = id
        self.query = query
        self.scannedCount = scannedCount
        self.inventoryRevision = inventoryRevision
    }

    public var description: String { "RecoveryInventoryCursor(<redacted>)" }
    public var debugDescription: String { description }
}

public struct RecoveryInventoryRequest: Hashable, Sendable {
    public let query: RecoveryInventoryQuery
    public let after: RecoveryInventoryCursor?

    public init(query: RecoveryInventoryQuery, after: RecoveryInventoryCursor? = nil) throws {
        guard after.map({ $0.query == query }) ?? true else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: query.view.revision.scope)
        }
        self.query = query
        self.after = after
    }
}

/// Terminal evidence for one fully traversed view. The producer records the exact attestation
/// under its registered identity and revision. M17 verifies that evidence against the live
/// producer registration and the view before it can record an orphan proposal.
public struct RecoveryInventoryAttestation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let query: RecoveryInventoryQuery
    public let inventoryRevision: UInt64
    public let scannedCount: UInt64

    public init(id: UUID, query: RecoveryInventoryQuery, inventoryRevision: UInt64, scannedCount: UInt64) {
        self.id = id
        self.query = query
        self.inventoryRevision = inventoryRevision
        self.scannedCount = scannedCount
    }

    public var description: String { "RecoveryInventoryAttestation(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RecoveryInventoryIssue: String, Hashable, Sendable {
    case partial
    case unavailable
    case stale
    case conflicting
    case unknownOwner
    case unsupportedFamily
    case locked
    case accessDenied
    case corrupt
}

public enum RecoveryInventoryPageEnd: Hashable, Sendable {
    case next(RecoveryInventoryCursor)
    case complete(RecoveryInventoryAttestation)
    case incomplete(RecoveryInventoryIssue)
}

/// Every producer is bounded to 128 entries per page. Only the terminal, producer-attested
/// page can close the inventory, including an empty inventory.
public struct RecoveryInventoryPage<Entry: Hashable & Sendable>: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static var capacity: Int { 128 }

    public let request: RecoveryInventoryRequest
    public let entries: [Entry]
    public let end: RecoveryInventoryPageEnd

    public init(request: RecoveryInventoryRequest, entries: [Entry], end: RecoveryInventoryPageEnd) throws {
        let scope = request.query.view.revision.scope
        guard entries.count <= Self.capacity, Set(entries).count == entries.count else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        let (total, overflow) = (request.after?.scannedCount ?? 0).addingReportingOverflow(UInt64(entries.count))
        guard !overflow else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        switch end {
        case .next(let cursor):
            guard !entries.isEmpty, cursor.query == request.query, cursor.scannedCount == total,
                  cursor.id != request.after?.id else {
                throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
            }
            if case .owner = request.query.target {
                guard let revision = cursor.inventoryRevision, revision > 0,
                      request.after.map({ $0.inventoryRevision == revision }) ?? true else {
                    throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
                }
            }
        case .complete(let attestation):
            guard attestation.query == request.query, attestation.scannedCount == total else {
                throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
            }
            if case .owner = request.query.target {
                guard attestation.id != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
                      attestation.inventoryRevision > 0,
                      request.after.map({ $0.inventoryRevision == attestation.inventoryRevision }) ?? true else {
                    throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
                }
            }
        case .incomplete:
            break
        }
        self.request = request
        self.entries = entries
        self.end = end
    }

    public var description: String { "RecoveryInventoryPage(<redacted>)" }
    public var debugDescription: String { description }
}

/// A durable link created by an owner transaction. A narrower holder scope may protect a
/// shared resource, and the holder's revision remains in that scope's own CAS lane.
public struct RecoveryOwnerReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Source: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case committed(StoreRecordKey)
        case staged(OperationIdentity)
        case pendingRecovery(OperationIdentity)
        case retained(StoreRecordKey)

        public var description: String { "RecoveryOwnerReference.Source(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let resource: RecoveryResource
    public let holder: StoreOwner
    public let source: Source
    public let committedRevision: StoreRevision

    public init(resource: RecoveryResource, holder: StoreOwner, source: Source, committedRevision: StoreRevision) throws {
        guard committedRevision.scope.installationID == resource.key.partition.scope.installationID,
              committedRevision.value > 0 else {
            throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
        }
        switch source {
        case .committed(let key), .retained(let key):
            guard key.owner == holder else {
                throw RecoveryContractFailure.make(.userRejected, scope: resource.key.partition.scope)
            }
        case .staged, .pendingRecovery:
            break
        }
        self.resource = resource
        self.holder = holder
        self.source = source
        self.committedRevision = committedRevision
    }

    public var description: String { "RecoveryOwnerReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// Metadata from an exact protected record, with independently checked generation and lease
/// state. Lease uncertainty (including an in-flight borrower) prevents cleanup.
public struct RecoveryStorageEntry: Hashable, Sendable {
    public enum State: Hashable, Sendable { case stored, staged, promoted }
    public enum Generation: Hashable, Sendable { case current, stale, unavailable }
    public enum Lease: Hashable, Sendable { case unleased, activeOrDraining, unavailable }

    public let resource: RecoveryResource
    public let state: State
    public let generation: Generation
    public let lease: Lease

    public init(resource: RecoveryResource, state: State, generation: Generation, lease: Lease) throws {
        switch (resource.reference, state) {
        case (.vault, .stored):
            break
        case (.file(let file), .staged) where file.revision == 1:
            break
        case (.file(let file), .promoted) where file.revision > 1:
            break
        default:
            throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
        }
        self.resource = resource
        self.state = state
        self.generation = generation
        self.lease = lease
    }
}

extension StoreRevision {
    var isInstallationRevision: Bool {
        scope == (try? Scope(installationID: scope.installationID)) && generations == ContextGenerations()
    }

    func hasSameInstallationAndSchema(as other: Self) -> Bool {
        scope.installationID == other.scope.installationID
            && schemaID == other.schemaID && schemaVersion == other.schemaVersion
    }
}

enum RecoveryContractFailure {
    static func checkDeadline(_ deadline: MonotonicDeadline, at now: MonotonicInstant, scope: Scope? = nil) throws {
        if Task.isCancelled { throw make(.cancelled, scope: scope) }
        if deadline.isExpired(at: now) { throw make(.deadlineExceeded, scope: scope) }
    }

    static func make(_ code: FailureCode, scope: Scope? = nil) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : .persistence,
                code: code,
                phase: .validating,
                retry: .never,
                effectCertainty: code == .cancelled ? .cancelled : .unavailable,
                recoveryAction: .none
            ),
            scope: scope
        )
    }
}
