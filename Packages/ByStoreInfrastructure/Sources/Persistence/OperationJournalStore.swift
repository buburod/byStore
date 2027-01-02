import Foundation
import CryptoKit
@_spi(PrivateStore) import ByStoreDomain

/// Infrastructure adapter for the M17 operation-journal transaction implemented by PrivateStore.
/// The journal shares the existing private Core Data store and never owns a second database.
public actor OperationJournalStore {
    private let store: PrivateStore
    private let schema: StoreSchema

    public init(store: PrivateStore, schema: StoreSchema) {
        self.store = store
        self.schema = schema
    }

    public func journal(_ command: JournalCommand, owner: OperationOwner) async throws -> JournalReceipt {
        try await execute(command, owner: owner, recovery: nil)
    }

    public func journal(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata
    ) async throws -> JournalReceipt {
        try recovery.validate(command: command, owner: owner)
        return try await execute(command, owner: owner, recovery: recovery)
    }

    func commitAppInstallation(
        _ command: JournalCommand, recovery: JournalRecoveryMetadata, publication: AppInstallationPublication
    ) async throws -> JournalReceipt {
        try await execute(command, owner: .appManagement, recovery: recovery, appInstallation: publication)
    }

    func commitAppRecovery(
        _ command: JournalCommand, recovery: JournalRecoveryMetadata, publication: AppRecoveryPublication
    ) async throws -> JournalReceipt {
        try await execute(command, owner: .appManagement, recovery: recovery, appRecovery: publication)
    }

    private func execute(
        _ command: JournalCommand,
        owner: OperationOwner,
        recovery: JournalRecoveryMetadata?,
        appInstallation: AppInstallationPublication? = nil,
        appRecovery: AppRecoveryPublication? = nil
    ) async throws -> JournalReceipt {
        if let recovery, !PrivateStore.supportsRecoveryProtocol(schema.version) {
            switch (recovery.operationResources, recovery.eventResources) {
            case (.unchanged, .notApplicable), (.unchanged, .preserve):
                break
            default:
                // A legacy writer cannot reopen recovery binding or consumer rows.
                throw JournalInfrastructureFailure.make(.unavailable, operationID: command.operationID,
                                                        scope: Self.scope(of: command))
            }
        }
        do {
            let readiness = try await store.open(schema)
            let receipt: JournalReceipt
            switch readiness {
            case .ready:
                receipt = try await store.journalTransaction(
                    command,
                    owner: owner,
                    recovery: recovery,
                    appInstallation: appInstallation,
                    appRecovery: appRecovery,
                    schema: schema
                )
            case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
                throw failure
            case .unsupportedSchema, .migrationRequired:
                throw JournalInfrastructureFailure.make(
                    .unavailable,
                    operationID: command.operationID,
                    scope: Self.scope(of: command)
                )
            }
            if Self.mayChangeCommittedEvents(command) {
                await store.signalCommittedEventChange(command.operationID)
            }
            return receipt
        } catch {
            if Self.mayChangeCommittedEvents(command) {
                await store.signalCommittedEventChange(command.operationID)
            }
            throw error
        }
    }

    func observeCommittedChanges(for operationID: OperationID) async throws -> CommittedEventChangeSubscription {
        try await store.observeCommittedEventChanges(for: operationID)
    }

    func detachCommittedChanges(_ subscriptionID: UUID) async {
        await store.detachCommittedEventChanges(subscriptionID)
    }

#if DEBUG
    func committedEventChangeRegistrationCountForTesting(operationID: OperationID) async -> Int {
        await store.committedEventChangeRegistrationCountForTesting(operationID: operationID)
    }

    func waitForCommittedEventChangeRegistrationForTesting(
        operationID: OperationID,
        atLeast count: Int
    ) async {
        await store.waitForCommittedEventChangeRegistrationForTesting(operationID: operationID, atLeast: count)
    }

    func finishCommittedEventObserverForTesting(
        operationID: OperationID,
        registrationNumber: Int
    ) async {
        await store.finishCommittedEventObserverForTesting(
            operationID: operationID,
            registrationNumber: registrationNumber
        )
    }

    func waitForNoCommittedEventObserversForTesting(operationID: OperationID) async {
        await store.waitForNoCommittedEventObserversForTesting(operationID: operationID)
    }
#endif

    func readCommittedEventPage(
        _ request: CommittedEventReplayRequest,
        limit: Int
    ) async throws -> CommittedEventReplayStoragePage {
        let readiness = try await store.open(schema)
        switch readiness {
        case .ready:
            return try await store.readCommittedEventPage(request, limit: limit, schema: schema)
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
            throw failure
        case .unsupportedSchema, .migrationRequired:
            throw CommittedEventOutboxFailure.make(.unavailable, operationID: request.operationID, scope: request.scope)
        }
    }

    func readConsumerAcknowledgement(
        _ request: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID
    ) async throws -> EventSequence? {
        let readiness = try await store.open(schema)
        switch readiness {
        case .ready:
            return try await store.readConsumerAcknowledgement(request, consumer: consumer, schema: schema)
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
            throw failure
        case .unsupportedSchema, .migrationRequired:
            throw CommittedEventOutboxFailure.make(.unavailable, operationID: request.operationID, scope: request.scope)
        }
    }

    func acknowledgeConsumerEvent(
        _ event: CommittedOperationEvent,
        request: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID
    ) async throws -> CommittedEventConsumerAcknowledgementResult {
        let readiness = try await store.open(schema)
        switch readiness {
        case .ready:
            return try await store.acknowledgeConsumerEvent(event, request: request, consumer: consumer, schema: schema)
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
            throw failure
        case .unsupportedSchema, .migrationRequired:
            throw CommittedEventOutboxFailure.make(.unavailable, operationID: request.operationID, scope: request.scope)
        }
    }

    func acknowledgeConsumerSnapshot(
        _ snapshot: OperationSnapshot,
        request: CommittedEventReplayRequest,
        consumer: CommittedEventConsumerID
    ) async throws -> CommittedEventConsumerAcknowledgementResult {
        guard consumer.recoveryMode == .snapshotReplaceable else {
            throw CommittedEventOutboxFailure.make(
                .userRejected,
                operationID: request.operationID,
                attemptID: snapshot.attemptID,
                scope: request.scope
            )
        }
        let readiness = try await store.open(schema)
        switch readiness {
        case .ready:
            return try await store.acknowledgeConsumerSnapshot(snapshot, request: request, consumer: consumer, schema: schema)
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure):
            throw failure
        case .unsupportedSchema, .migrationRequired:
            throw CommittedEventOutboxFailure.make(.unavailable, operationID: request.operationID, scope: request.scope)
        }
    }

#if DEBUG
    func removeCommittedEventForTesting(operationID: OperationID, revision: EventSequence) async throws {
        try await store.removeCommittedEventForTesting(operationID: operationID, revision: revision)
    }
#endif

    public var description: String { "OperationJournalStore(<private>)" }
    public var debugDescription: String { description }

    private static func scope(of command: JournalCommand) -> Scope? {
        switch command {
        case .admit(let plan, _), .admitBackupChild(let plan, _, _): plan.context.scope
        case .authorizeBackupChild(_, let childPlan, _): childPlan.context.scope
        case .transition(let before, _, _): before.scope
        case .commitOutcome(let event, _): event.terminalSnapshot?.scope
        case .saveRecoveryProposal(let plan): plan.scope
        case .publishOutbox(let event): event.terminalSnapshot?.scope
        case .read(_, let scope, _, _): scope
        }
    }

    private static func mayChangeCommittedEvents(_ command: JournalCommand) -> Bool {
        switch command {
        case .transition, .commitOutcome, .publishOutbox: true
        case .admit, .authorizeBackupChild, .admitBackupChild, .saveRecoveryProposal, .read: false
        }
    }
}

enum JournalInfrastructureFailure {
    static func make(
        _ code: FailureCode,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        scope: Scope? = nil,
        certainty: EffectCertainty = .unavailable
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: code,
                phase: .committing,
                retry: code == .unknownOutcome ? .afterReconciliation : .never,
                effectCertainty: certainty,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
            ),
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }
}

enum JournalRecordKind: Int16, Codable, Sendable {
    case operation = 101
    case requestIndex = 102
    case conflictLock = 103
    case committedEvent = 104
    case outbox = 105
    case recoveryProposal = 106
    case parentLockCapability = 107
    case consumerAcknowledgement = 108
    case cellularRestoration = 109
}

struct JournalStorageEnvelope: Codable, Sendable {
    static let identifier = "com.bystore.operation-journal"
    static let currentVersion: Int64 = 1

    let formatIdentifier: String
    let version: Int64
    let kind: Int16
    let payload: Data

    init(kind: JournalRecordKind, payload: Data) {
        formatIdentifier = Self.identifier
        version = Self.currentVersion
        self.kind = kind.rawValue
        self.payload = payload
    }

    func validate(kind expectedKind: JournalRecordKind) throws {
        guard formatIdentifier == Self.identifier,
              version == Self.currentVersion,
              kind == expectedKind.rawValue,
              payload.count <= PrivateStore.maximumEncodedRecordBytes else {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
    }
}

struct JournalStoredOperation: Codable, Sendable {
    let operationID: OperationID
    let requestID: RequestID
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let snapshot: Data
    let lockKey: JournalConflictKey?
    let installedState: JournalInstalledStateArchive?
    let lastTransactionID: String?
}

struct JournalStoredRequestIndex: Codable, Sendable {
    let requestID: RequestID
    let operationID: OperationID
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let planVersion: JournalPlanVersionArchive
}

struct JournalConflictKey: Codable, Hashable, Sendable {
    let installationID: InstallationID
    let deviceID: DeviceID
    let effectiveBundleID: EffectiveBundleID
}

struct JournalLockChild: Codable, Hashable, Sendable {
    let operationID: OperationID
    let attemptID: AttemptID
    let owner: String
    let state: String
}

struct JournalStoredConflictLock: Codable, Sendable {
    let key: JournalConflictKey
    let lockID: UUID
    let rootOperationID: OperationID
    let rootAttemptID: AttemptID
    let rootOwner: String
    let rootKind: String
    let rootScope: Scope
    let rootGenerations: ContextGenerations
    let rootState: String
    let inheritedChildren: [JournalLockChild]
    let releaseRequested: Bool
}

struct JournalStoredOutbox: Codable, Sendable {
    let operationID: OperationID
    let revision: EventSequence
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let committedEvent: Data
    let installedState: JournalInstalledStateArchive?
    /// Nil is a legacy row whose installed artifact links were never attested.
    let installationHolds: [JournalInstalledArtifactHold]?
}

struct JournalInstalledArtifactHold: Codable, Hashable, Sendable {
    let artifactID: ArtifactID
    let manifestID: ManifestID
    let file: ProtectedFileReference

    init(_ hold: InstalledArtifactHold) {
        artifactID = hold.artifactID
        manifestID = hold.manifestID
        file = hold.file
    }

    static func ordered(_ holds: [InstalledArtifactHold]) -> [Self] {
        holds.map(Self.init).sorted { $0.sortKey < $1.sortKey }
    }

    var sortKey: (String, String, String) {
        (file.id.uuidString, artifactID.kind.rawValue, manifestID.digest.hex)
    }

    func resource() throws -> RecoveryResource {
        let partition = try RecoveryPartition(family: .artifactFiles, scope: file.scope,
                                              storage: .files(rootID: file.rootID))
        return try RecoveryResource(partition: partition, reference: .file(file))
    }
}

struct JournalStoredCommittedEvent: Codable, Sendable {
    let operationID: OperationID
    let revision: EventSequence
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let archive: Data
}

struct JournalStoredRecoveryProposal: Codable, Sendable {
    let operationID: OperationID
    let owner: String
    let planID: UUID
    let scope: Scope
    let generations: ContextGenerations
    let plan: Data
    /// Proposals from older writers have no process binding and confer no approval.
    let processIncarnation: UUID?
    var approval: JournalStoredRecoveryApproval?
}

struct JournalStoredRecoveryApproval: Codable, Hashable, Sendable {
    let id: UUID
    let expiresAt: UInt64
    var consumedRevision: EventSequence?

    init(_ authorization: RecoveryAuthorization, consumedRevision: EventSequence? = nil) {
        id = authorization.id
        expiresAt = authorization.expiresAt.instant.uptimeNanoseconds
        self.consumedRevision = consumedRevision
    }
}

/// Secret-free persistent representation of an exact protected reference.
struct JournalRecoveryResourceArchive: Codable, Hashable, Sendable {
    let version: Int
    let family: String
    let storage: String
    let rootID: UUID?
    let resourceID: UUID
    let scope: Scope
    let generations: ContextGenerations
    let digest: String?
    let namespaceDigest: String?
    let resourceOperation: OperationIdentity?
    let byteCount: UInt64?
    let resourceRevision: UInt64?
    let purpose: String?
    let protectionClass: String?

    var stableIdentity: String {
        (try? RecoveryRecordCodec.canonicalEncode(self).base64EncodedString()) ?? "invalid"
    }

    init(_ resource: RecoveryResource) {
        version = 1
        family = resource.key.partition.family.rawValue
        resourceID = resource.key.id
        scope = resource.key.partition.scope
        generations = resource.generations
        switch resource.reference {
        case .vault(let secret, let namespaceDigest):
            storage = "vault"
            rootID = nil
            digest = nil
            self.namespaceDigest = namespaceDigest.hex
            resourceOperation = nil
            byteCount = nil
            resourceRevision = nil
            purpose = secret.purpose.rawValue
            protectionClass = secret.protectionClass.rawValue
        case .file(let file):
            storage = "files"
            rootID = file.rootID
            digest = file.digest.hex
            self.namespaceDigest = nil
            resourceOperation = file.operation
            byteCount = file.byteCount
            resourceRevision = file.revision
            purpose = nil
            protectionClass = nil
        }
    }

    func value() throws -> RecoveryResource {
        guard version == 1, let family = RecoveryResourceFamily(rawValue: family) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, scope: scope)
        }
        switch storage {
        case "vault":
            guard rootID == nil, digest == nil, let namespaceDigest,
                  let purpose = ProtectedValuePurpose(rawValue: purpose ?? ""),
                  let protectionClass = SecretProtectionClass(rawValue: protectionClass ?? ""),
                  Self.vaultClassification(for: family)?.0 == purpose,
                  Self.vaultClassification(for: family)?.1 == protectionClass else {
                throw JournalInfrastructureFailure.make(.integrityFailure, scope: scope)
            }
            let partition = try RecoveryPartition(family: family, scope: scope, storage: .vault)
            let reference = SecretRef(id: resourceID, owner: family.owner, purpose: purpose,
                                      scope: scope, generations: generations, protectionClass: protectionClass)
            return try RecoveryResource(partition: partition,
                                        reference: .vault(reference, namespaceDigest: SHA256Digest(hex: namespaceDigest)))
        case "files":
            guard let rootID, let digest, let resourceOperation, let byteCount, let resourceRevision,
                  purpose == nil, protectionClass == nil, namespaceDigest == nil else {
                throw JournalInfrastructureFailure.make(.integrityFailure, scope: scope)
            }
            let partition = try RecoveryPartition(family: family, scope: scope, storage: .files(rootID: rootID))
            let reference = try ProtectedFileReference(id: resourceID, rootID: rootID, owner: family.owner,
                                                       operation: resourceOperation, scope: scope, generations: generations,
                                                       digest: SHA256Digest(hex: digest), byteCount: byteCount,
                                                       revision: resourceRevision)
            return try RecoveryResource(partition: partition, reference: .file(reference))
        default:
            throw JournalInfrastructureFailure.make(.integrityFailure, scope: scope)
        }
    }

    private static func vaultClassification(for family: RecoveryResourceFamily) -> (ProtectedValuePurpose, SecretProtectionClass)? {
        switch family {
        case .accountCredentials: (.accountCredential, .accountCredential)
        case .anisetteState: (.providerState, .providerState)
        case .signingKeys: (.signingKey, .signingKey)
        case .identityFiles: (.identityCertificateMaterial, .identityCertificateMaterial)
        case .pairingState: (.pairingCredential, .pairingCredential)
        case .backupState: (.backup, .backupMaterial)
        case .accountTransferState: (.accountTransfer, .transferMaterial)
        case .provisioningFiles, .artifactFiles, .configurationRetainedArtifacts,
             .selfUpdateHandoff, .diagnosticsExports: nil
        }
    }
}

enum JournalRecoveryBindingState: String, Codable, Sendable { case bound, resourceFree, ownerResolved }

/// Durable evidence for one exact owner-approved hold resolution. The approval material is
/// represented only by stable digests and identities; it never contains protected bytes.
struct JournalStoredHoldResolution: Codable, Hashable, Sendable {
    let version: Int
    let resource: JournalRecoveryResourceArchive
    let consumer: String?
    let resolutionAttemptID: UUID
    let owner: String
    let scope: Scope
    let expectedStoreRevision: UInt64
    let appliedStoreRevision: UInt64
    let authorityRegistrationID: UUID
    let authorityInstanceID: UUID
    let authorityRegistrationRevision: UInt64
    let inventoryAttestationID: UUID
    let inventoryRevision: UInt64
    let inventoryDigest: String
    let authorizationDigest: String

    func validate(operation: OperationIdentity, parentScope: Scope,
                  resource expectedResource: JournalRecoveryResourceArchive, expectedConsumer: String?) throws {
        let decoded = try resource.value()
        guard version == 1, resource == expectedResource, consumer == expectedConsumer,
              resolutionAttemptID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
              scope == decoded.key.partition.scope, scope.installationID == parentScope.installationID,
              owner == decoded.key.partition.owner.rawValue,
              expectedStoreRevision > 0, appliedStoreRevision > expectedStoreRevision,
              authorityRegistrationID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
              authorityInstanceID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
              inventoryAttestationID != UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
              authorityRegistrationRevision > 0, inventoryRevision > 0,
              Self.validDigest(inventoryDigest), Self.validDigest(authorizationDigest) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: parentScope)
        }
    }

    static func authorizationDigest(
        request: RecoveryHoldResolutionRequest,
        registrationID: UUID,
        instanceID: UUID,
        registrationRevision: UInt64,
        inventoryAttestationID: UUID,
        inventoryRevision: UInt64,
        inventoryDigest: String
    ) throws -> String {
        let operation: OperationIdentity
        let subjectKind: String
        let eventRevision: UInt64?
        let consumer: String?
        switch request.subject {
        case .operation(let identity):
            operation = identity
            subjectKind = "operation"
            eventRevision = nil
            consumer = nil
        case .event(let identity, let revision, let value):
            operation = identity
            subjectKind = "event"
            eventRevision = revision.rawValue
            consumer = value.rawValue
        }
        let material = JournalHoldResolutionFingerprint(
            version: 1,
            operation: operation,
            subjectKind: subjectKind,
            eventRevision: eventRevision,
            consumer: consumer,
            owner: request.owner.rawValue,
            resource: JournalRecoveryResourceArchive(request.resource),
            schemaID: request.expectedStoreRevision.schemaID.rawValue.uuidString.lowercased(),
            schemaVersion: request.expectedStoreRevision.schemaVersion,
            revisionScope: request.expectedStoreRevision.scope,
            generations: request.expectedStoreRevision.generations,
            revisionValue: request.expectedStoreRevision.value,
            attemptID: request.resolutionAttemptID,
            registrationID: registrationID,
            instanceID: instanceID,
            registrationRevision: registrationRevision,
            inventoryAttestationID: inventoryAttestationID,
            inventoryRevision: inventoryRevision,
            inventoryDigest: inventoryDigest
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = SHA256.hash(data: try encoder.encode(material))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

private struct JournalHoldResolutionFingerprint: Codable {
    let version: Int
    let operation: OperationIdentity
    let subjectKind: String
    let eventRevision: UInt64?
    let consumer: String?
    let owner: String
    let resource: JournalRecoveryResourceArchive
    let schemaID: String
    let schemaVersion: UInt32
    let revisionScope: Scope
    let generations: ContextGenerations
    let revisionValue: UInt64
    let attemptID: UUID
    let registrationID: UUID
    let instanceID: UUID
    let registrationRevision: UInt64
    let inventoryAttestationID: UUID
    let inventoryRevision: UInt64
    let inventoryDigest: String
}

struct JournalStoredOperationBindings: Codable, Sendable {
    static let currentVersion = 2
    let version: Int
    let operation: OperationIdentity
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let operationRevision: UInt64
    let operationState: String
    let appliedStoreRevision: UInt64
    let state: JournalRecoveryBindingState
    /// Only populated by legacy record-wide resolutions in v1 records.
    let resolutionAttemptID: UUID?
    let resources: [JournalRecoveryResourceArchive]
    /// Nil is accepted only when decoding a v1 record. Legacy resolution markers are not
    /// treated as proof that any individual resource hold was released.
    let resolutions: [JournalStoredHoldResolution]?

    init(version: Int = Self.currentVersion, operation: OperationIdentity, owner: String, scope: Scope,
         generations: ContextGenerations, operationRevision: UInt64, operationState: String,
         appliedStoreRevision: UInt64, state: JournalRecoveryBindingState,
         resolutionAttemptID: UUID? = nil, resources: [JournalRecoveryResourceArchive],
         resolutions: [JournalStoredHoldResolution]? = []) {
        self.version = version
        self.operation = operation
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.operationRevision = operationRevision
        self.operationState = operationState
        self.appliedStoreRevision = appliedStoreRevision
        self.state = state
        self.resolutionAttemptID = resolutionAttemptID
        self.resources = resources
        self.resolutions = resolutions
    }

    func validate() throws {
        let keys = try resources.map { try $0.value().key }
        let resourceSet = Set(resources)
        let resolutionResources = resolutions?.map(\.resource) ?? []
        let resolvedResources = Set(resolutionResources)
        let fullyResolvedV2 = version == Self.currentVersion && resolutions != nil
            && resolvedResources.count == resolutionResources.count && resolvedResources == resourceSet
        guard version == 1 || version == Self.currentVersion, OperationOwner(rawValue: owner) != nil,
              OperationState(rawValue: operationState) != nil, Self.generationsFit(generations, scope: scope),
              appliedStoreRevision > 0, resources.count <= 128, Set(keys).count == keys.count,
              (state == .bound && !resources.isEmpty) || (state == .resourceFree && resources.isEmpty)
                  || (version == 1 && state == .ownerResolved && !resources.isEmpty && resolutionAttemptID != nil)
                  || (state == .ownerResolved && !resources.isEmpty && fullyResolvedV2),
              resources.allSatisfy({ $0.scope.installationID == scope.installationID }) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
        }
        if version == Self.currentVersion {
            guard resolutionAttemptID == nil, let resolutions, resolutions.count <= resources.count else {
                throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
            }
            let identities = resolutions.map(\.resource)
            let attemptIDs = resolutions.map(\.resolutionAttemptID)
            let resolvedSet = Set(identities)
            guard resolvedSet.count == identities.count, Set(attemptIDs).count == attemptIDs.count,
                  resolvedSet.isSubset(of: resourceSet),
                  (state != .ownerResolved || resolvedSet == resourceSet),
                  (state != .bound || resolvedSet != resourceSet) else {
                throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
            }
            for resolution in resolutions {
                try resolution.validate(operation: operation, parentScope: scope,
                                        resource: resolution.resource, expectedConsumer: nil)
            }
        }
    }

    private static func generationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
        (try? StoreRevision(schemaID: StoreSchemaID(rawValue: UUID()), schemaVersion: 1,
                            scope: scope, generations: generations, value: 1)) != nil
    }
}

struct JournalStoredEventObligation: Codable, Hashable, Sendable {
    let resource: JournalRecoveryResourceArchive
    let consumer: String

    init(_ hold: RecoveryOutboxHold) {
        resource = JournalRecoveryResourceArchive(hold.resource)
        consumer = hold.consumer.rawValue
    }

    func hold(operation: OperationIdentity, owner: OperationOwner, scope: Scope,
              generations: ContextGenerations, eventRevision: EventSequence,
              delivery: RecoveryOutboxHold.Delivery) throws -> RecoveryOutboxHold {
        guard let consumer = ByStoreDomain.CommittedEventConsumerID(rawValue: consumer) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
        }
        return try RecoveryOutboxHold(resource: resource.value(), owner: owner, operation: operation,
                                      scope: scope, generations: generations, eventRevision: eventRevision,
                                      consumer: consumer, delivery: delivery)
    }
}

enum JournalStoredEventObligationState: String, Codable, Sendable { case mapped, resourceFree, ownerResolved }

struct JournalStoredEventObligationIdentity: Hashable, Sendable {
    let resource: JournalRecoveryResourceArchive
    let consumer: String
}

struct JournalStoredEventObligations: Codable, Sendable {
    static let currentVersion = 2
    let version: Int
    let operation: OperationIdentity
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let eventRevision: UInt64
    let appliedStoreRevision: UInt64
    let state: JournalStoredEventObligationState
    let resolutionAttemptID: UUID?
    let obligations: [JournalStoredEventObligation]
    let resolutions: [JournalStoredHoldResolution]?

    init(version: Int = Self.currentVersion, operation: OperationIdentity, owner: String, scope: Scope,
         generations: ContextGenerations, eventRevision: UInt64, appliedStoreRevision: UInt64,
         state: JournalStoredEventObligationState, resolutionAttemptID: UUID? = nil,
         obligations: [JournalStoredEventObligation], resolutions: [JournalStoredHoldResolution]? = []) {
        self.version = version
        self.operation = operation
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.eventRevision = eventRevision
        self.appliedStoreRevision = appliedStoreRevision
        self.state = state
        self.resolutionAttemptID = resolutionAttemptID
        self.obligations = obligations
        self.resolutions = resolutions
    }

    func validate() throws {
        let identities = obligations.map { "\($0.resource.stableIdentity):\($0.consumer)" }
        let obligationSet = Set(obligations.map {
            JournalStoredEventObligationIdentity(resource: $0.resource, consumer: $0.consumer)
        })
        let resolvedIdentities = resolutions?.compactMap { value in
            value.consumer.map { JournalStoredEventObligationIdentity(resource: value.resource, consumer: $0) }
        } ?? []
        let resolvedIdentitySet = Set(resolvedIdentities)
        let fullyResolvedV2 = version == Self.currentVersion && resolutions != nil
            && resolvedIdentitySet.count == resolvedIdentities.count && resolvedIdentitySet == obligationSet
        guard version == 1 || version == Self.currentVersion, OperationOwner(rawValue: owner) != nil,
              Self.generationsFit(generations, scope: scope), eventRevision > 0,
              appliedStoreRevision > 0, obligations.count <= 128, Set(identities).count == identities.count,
              (state == .mapped && !obligations.isEmpty) || (state == .resourceFree && obligations.isEmpty)
                  || (version == 1 && state == .ownerResolved && !obligations.isEmpty && resolutionAttemptID != nil)
                  || (state == .ownerResolved && !obligations.isEmpty && fullyResolvedV2) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
        }
        for obligation in obligations {
            guard ByStoreDomain.CommittedEventConsumerID(rawValue: obligation.consumer) != nil,
                  try obligation.resource.value().key.partition.scope.installationID == scope.installationID else {
                throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
            }
        }
        if version == Self.currentVersion {
            guard resolutionAttemptID == nil, let resolutions, resolutions.count <= obligations.count,
                  resolutions.allSatisfy({ $0.consumer != nil }) else {
                throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
            }
            let resolved = resolutions.compactMap { value in
                value.consumer.map { JournalStoredEventObligationIdentity(resource: value.resource, consumer: $0) }
            }
            let attemptIDs = resolutions.map(\.resolutionAttemptID)
            let resolvedSet = Set(resolved)
            guard resolvedSet.count == resolutions.count, Set(attemptIDs).count == attemptIDs.count,
                  resolvedSet.isSubset(of: obligationSet),
                  (state != .ownerResolved || resolvedSet == obligationSet),
                  (state != .mapped || resolvedSet != obligationSet) else {
                throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operation.operationID, scope: scope)
            }
            for resolution in resolutions {
                try resolution.validate(operation: operation, parentScope: scope,
                                        resource: resolution.resource, expectedConsumer: resolution.consumer)
            }
        }
    }

    private static func generationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
        (try? StoreRevision(schemaID: StoreSchemaID(rawValue: UUID()), schemaVersion: 1,
                            scope: scope, generations: generations, value: 1)) != nil
    }
}

enum PrivateJournalRecoveryEntry: Sendable {
    case journal(RecoveryJournalEntry)
    case outbox(RecoveryOutboxEntry)
}

struct PrivateJournalRecoveryRow: Sendable {
    let key: String?
    let entries: [PrivateJournalRecoveryEntry]
    let incomplete: Bool
    let storeRevision: UInt64
    let exhausted: Bool
}

/// Persisted authority metadata contains only a one-way digest of the bearer proof.
struct JournalStoredParentLockCapability: Codable, Sendable {
    let proofDigest: Data
    let parentOperationID: OperationID
    let parentAttemptID: AttemptID
    let parentPlanVersion: JournalPlanVersionArchive
    let childOperationID: OperationID
    let childAttemptID: AttemptID
    let childRequestID: RequestID
    let childPlanVersion: JournalPlanVersionArchive
    let owner: String
    let scope: Scope
    let generations: ContextGenerations
    let conflictKey: JournalConflictKey
    let lockID: UUID
    let expiresAtUptimeNanoseconds: UInt64
    let processIncarnation: UUID
    let consumed: Bool
}

enum JournalStorageCodec {
    static let maximumEncodedBytes = PrivateStore.maximumEncodedRecordBytes

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= maximumEncodedBytes else {
            throw JournalInfrastructureFailure.make(.invalidInput)
        }
        return bytes
    }

    static func decode<T: Codable>(_ type: T.Type, from bytes: Data) throws -> T {
        guard bytes.count <= maximumEncodedBytes else {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
        do {
            let value = try JSONDecoder().decode(type, from: bytes)
            guard try encode(value) == bytes else {
                throw JournalInfrastructureFailure.make(.integrityFailure)
            }
            return value
        } catch {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
    }

    static func fingerprint(_ namespace: String, _ identity: String) -> String {
        let digest = SHA256.hash(data: Data("\(namespace)|\(identity)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func operationKey(_ installationID: InstallationID, _ operationID: OperationID) -> String {
        fingerprint("operation-v1-\(installationID.rawValue.uuidString)", operationID.rawValue.uuidString)
    }

    static func requestKey(
        _ installationID: InstallationID,
        _ requestID: RequestID
    ) -> String {
        fingerprint(
            "request-v1-\(installationID.rawValue.uuidString)",
            requestID.rawValue.uuidString
        )
    }

    static func lockKey(_ key: JournalConflictKey) throws -> String {
        fingerprint("lock-v1-\(key.installationID.rawValue.uuidString)", try encode(key).base64EncodedString())
    }

    static func eventKey(_ operationID: OperationID, _ revision: EventSequence) -> String {
        fingerprint("event-v1-\(operationID.rawValue.uuidString)", String(revision.rawValue))
    }

    static func outboxKey(_ operationID: OperationID, _ revision: EventSequence) -> String {
        fingerprint("outbox-v1-\(operationID.rawValue.uuidString)", String(revision.rawValue))
    }

    static func recoveryKey(_ operationID: OperationID, _ planID: UUID) -> String {
        fingerprint("recovery-v1-\(operationID.rawValue.uuidString)", planID.uuidString)
    }

    static func parentLockCapabilityKey(
        _ parentOperationID: OperationID,
        _ childOperationID: OperationID,
        _ childAttemptID: AttemptID
    ) -> String {
        fingerprint(
            "parent-lock-capability-v1-\(parentOperationID.rawValue.uuidString)",
            "\(childOperationID.rawValue.uuidString)|\(childAttemptID.rawValue.uuidString)"
        )
    }

    static func consumerAcknowledgementKey(
        installationID: InstallationID,
        consumer: CommittedEventConsumerID,
        owner: OperationOwner,
        operationID: OperationID,
        scope: Scope,
        generations: ContextGenerations
    ) throws -> String {
        let identity = [
            consumer.rawValue,
            owner.rawValue,
            operationID.rawValue.uuidString,
            try JournalStorageCodec.encode(scope).base64EncodedString(),
            try JournalStorageCodec.encode(generations).base64EncodedString()
        ].joined(separator: "|")
        return fingerprint("consumer-ack-v1-\(installationID.rawValue.uuidString)", identity)
    }

    static func snapshot(_ value: OperationSnapshot) throws -> Data {
        try PrivateStore.encodeJournalSnapshot(value)
    }

    static func snapshot(from bytes: Data) throws -> OperationSnapshot {
        try PrivateStore.decodeJournalSnapshot(bytes)
    }

    static func installedState(_ value: AppInstalledStateSnapshot) throws -> JournalInstalledStateArchive {
        try JournalInstalledStateArchive(value)
    }

    static func installedState(from value: JournalInstalledStateArchive?) throws -> AppInstalledStateSnapshot? {
        try value?.reconstruct()
    }

    static func committedEvent(
        before: OperationSnapshot,
        event: OperationEvent,
        committedSnapshot: OperationSnapshot
    ) throws -> Data {
        try encode(JournalCommittedEventArchive(
            before: snapshot(before),
            event: JournalOperationEventArchive(event),
            committedSnapshot: snapshot(committedSnapshot)
        ))
    }

    static func committedEvent(from bytes: Data) throws -> CommittedOperationEvent {
        try decode(JournalCommittedEventArchive.self, from: bytes).reconstruct()
    }

    static func committedEventDigest(_ value: CommittedOperationEvent) throws -> Data {
        let identity = JournalCommittedEventIdentityArchive(
            owner: value.owner.rawValue,
            event: JournalOperationEventArchive(value.event),
            committedRevision: value.committedRevision,
            attemptID: value.attemptID,
            generations: value.generations,
            effectCertainty: value.effectCertainty,
            terminalSnapshot: try value.terminalSnapshot.map(snapshot)
        )
        return Data(SHA256.hash(data: try encode(identity)))
    }

    static func planIdentityMatches(_ lhs: OperationPlan, _ rhs: OperationPlan) -> Bool {
        lhs == rhs
    }

    static func operationIdentity(_ snapshot: OperationSnapshot) -> OperationIdentity {
        OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID)
    }
}

struct JournalInstalledStateArchive: Codable, Hashable, Sendable {
    let operationID: OperationID
    let scope: Scope
    let generations: ContextGenerations
    let key: InstalledApplicationKey
    let presence: String
    let currentRecord: Data?
    let lastKnownGoodRecord: Data?
    let observedAt: Date
    let evidence: RedactedEvidence

    init(_ value: AppInstalledStateSnapshot) throws {
        operationID = value.operationID
        scope = value.scope
        generations = value.generations
        key = value.key
        presence = String(describing: value.presence)
        currentRecord = try value.currentRecord.map(PrivateStore.encodeJournalInstalledRecord)
        lastKnownGoodRecord = try value.lastKnownGoodRecord.map(PrivateStore.encodeJournalInstalledRecord)
        observedAt = value.observedAt
        evidence = value.evidence
    }

    func reconstruct() throws -> AppInstalledStateSnapshot {
        let presenceValue: InstalledApplicationPresence
        switch presence {
        case "present": presenceValue = .present
        case "absent": presenceValue = .absent
        case "partial": presenceValue = .partial
        case "unknown": presenceValue = .unknown
        default: throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operationID, scope: scope)
        }
        return try AppInstalledStateSnapshot(
            operationID: operationID,
            scope: scope,
            generations: generations,
            key: key,
            presence: presenceValue,
            currentRecord: try currentRecord.map(PrivateStore.decodeJournalInstalledRecord),
            lastKnownGoodRecord: try lastKnownGoodRecord.map(PrivateStore.decodeJournalInstalledRecord),
            observedAt: observedAt,
            evidence: evidence
        )
    }
}

private struct JournalCommittedEventArchive: Codable, Sendable {
    let before: Data
    let event: JournalOperationEventArchive
    let committedSnapshot: Data

    func reconstruct() throws -> CommittedOperationEvent {
        let prior = try JournalStorageCodec.snapshot(from: before)
        let acceptedEvent = try event.reconstruct()
        let committed = try JournalStorageCodec.snapshot(from: committedSnapshot)
        return try CommittedOperationEvent(before: prior, event: acceptedEvent, committedSnapshot: committed)
    }
}

/// Stable event identity digest retained in the consumer acknowledgement after event pruning.
/// It binds the exact reducer event and its committed envelope without retaining the full prior
/// and resulting snapshots in the acknowledgement record.
private struct JournalCommittedEventIdentityArchive: Codable, Sendable {
    let owner: String
    let event: JournalOperationEventArchive
    let committedRevision: EventSequence
    let attemptID: AttemptID
    let generations: ContextGenerations
    let effectCertainty: EffectCertainty?
    let terminalSnapshot: Data?
}

struct JournalPlanVersionArchive: Codable, Hashable, Sendable {
    let revision: UInt64
    let digest: Data

    init(_ value: OperationPlanVersion) {
        revision = value.revision
        digest = value.digest.bytes
    }

    func reconstruct() throws -> OperationPlanVersion {
        OperationPlanVersion(revision: revision, digest: try ByStoreDomain.SHA256Digest(bytes: digest))
    }
}

private struct JournalDigestArchive: Codable, Sendable {
    let bytes: Data

    init(_ value: ByStoreDomain.SHA256Digest) { bytes = value.bytes }

    func reconstruct() throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: bytes)
    }
}

private struct JournalOperationEventArchive: Codable, Sendable {
    let operationID: OperationID
    let attemptID: AttemptID
    let expectedRevision: EventSequence
    let payload: JournalOperationEventPayloadArchive

    init(_ value: OperationEvent) {
        operationID = value.operationID
        attemptID = value.attemptID
        expectedRevision = value.expectedRevision
        payload = JournalOperationEventPayloadArchive(value.payload)
    }

    func reconstruct() throws -> OperationEvent {
        OperationEvent(
            operationID: operationID,
            attemptID: attemptID,
            expectedRevision: expectedRevision,
            payload: try payload.reconstruct()
        )
    }
}

private struct JournalOperationEventPayloadArchive: Codable, Sendable {
    let kind: String
    let state: String?
    let transitionEvidence: JournalTransitionEvidenceArchive?
    let phase: String?
    let progress: JournalProgressArchive?
    let intent: JournalEffectIntentArchive?
    let effectID: EffectID?
    let attemptID: AttemptID?
    let uptimeNanoseconds: UInt64?
    let receipt: EffectReceipt?
    let observation: Observation?

    init(_ value: OperationEventPayload) {
        switch value {
        case .transition(let state, let evidence):
            kind = "transition"; self.state = state.rawValue
            transitionEvidence = JournalTransitionEvidenceArchive(evidence)
            phase = nil; progress = nil; intent = nil; effectID = nil; attemptID = nil
            uptimeNanoseconds = nil; receipt = nil; observation = nil
        case .phaseUpdated(let value):
            kind = "phase"; state = nil; transitionEvidence = nil; phase = value.rawValue
            progress = nil; intent = nil; effectID = nil; attemptID = nil
            uptimeNanoseconds = nil; receipt = nil; observation = nil
        case .progressUpdated(let value):
            kind = "progress"; state = nil; transitionEvidence = nil; phase = nil
            progress = JournalProgressArchive(value); intent = nil; effectID = nil; attemptID = nil
            uptimeNanoseconds = nil; receipt = nil; observation = nil
        case .effectIntended(let value, let at):
            kind = "effectIntended"; state = nil; transitionEvidence = nil; phase = nil; progress = nil
            intent = JournalEffectIntentArchive(value); effectID = nil; attemptID = nil
            uptimeNanoseconds = at.uptimeNanoseconds; receipt = nil; observation = nil
        case .effectSubmitted(let effectID, let attemptID, let at):
            kind = "effectSubmitted"; state = nil; transitionEvidence = nil; phase = nil; progress = nil; intent = nil
            self.effectID = effectID; self.attemptID = attemptID
            uptimeNanoseconds = at.uptimeNanoseconds; receipt = nil; observation = nil
        case .effectAcknowledged(let value, let attemptID):
            kind = "effectAcknowledged"; state = nil; transitionEvidence = nil; phase = nil; progress = nil; intent = nil
            effectID = nil; self.attemptID = attemptID; uptimeNanoseconds = nil
            receipt = value; observation = nil
        case .effectObserved(let value, let attemptID):
            kind = "effectObserved"; state = nil; transitionEvidence = nil; phase = nil; progress = nil; intent = nil
            effectID = nil; self.attemptID = attemptID; uptimeNanoseconds = nil
            receipt = nil; observation = value
        case .effectMarkedUnknown(let effectID, let attemptID):
            kind = "effectUnknown"; state = nil; transitionEvidence = nil; phase = nil; progress = nil; intent = nil
            self.effectID = effectID; self.attemptID = attemptID; uptimeNanoseconds = nil
            receipt = nil; observation = nil
        case .effectCompensated(let value, let attemptID):
            kind = "effectCompensated"; state = nil; transitionEvidence = nil; phase = nil; progress = nil; intent = nil
            effectID = nil; self.attemptID = attemptID; uptimeNanoseconds = nil
            receipt = nil; observation = value
        }
    }

    func reconstruct() throws -> OperationEventPayload {
        switch kind {
        case "transition":
            guard let state, let value = OperationState(rawValue: state), let transitionEvidence,
                  phase == nil, progress == nil, intent == nil, effectID == nil, attemptID == nil,
                  uptimeNanoseconds == nil, receipt == nil, observation == nil else { throw invalid() }
            return .transition(to: value, evidence: try transitionEvidence.reconstruct())
        case "phase":
            guard let phase, let value = OperationPhase(rawValue: phase), state == nil,
                  transitionEvidence == nil, progress == nil, intent == nil, effectID == nil, attemptID == nil,
                  uptimeNanoseconds == nil, receipt == nil, observation == nil else { throw invalid() }
            return .phaseUpdated(value)
        case "progress":
            guard let progress, state == nil, transitionEvidence == nil, phase == nil, intent == nil,
                  effectID == nil, attemptID == nil, uptimeNanoseconds == nil, receipt == nil, observation == nil else {
                throw invalid()
            }
            return .progressUpdated(try progress.reconstruct())
        case "effectIntended":
            guard let intent, let uptimeNanoseconds, state == nil, transitionEvidence == nil, phase == nil,
                  progress == nil, effectID == nil, attemptID == nil, receipt == nil, observation == nil else {
                throw invalid()
            }
            return .effectIntended(try intent.reconstruct(), at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds))
        case "effectSubmitted":
            guard let effectID, let attemptID, let uptimeNanoseconds, state == nil, transitionEvidence == nil,
                  phase == nil, progress == nil, intent == nil, receipt == nil, observation == nil else { throw invalid() }
            return .effectSubmitted(effectID: effectID, attemptID: attemptID, at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds))
        case "effectAcknowledged":
            guard let receipt, let attemptID, state == nil, transitionEvidence == nil, phase == nil,
                  progress == nil, intent == nil, effectID == nil, uptimeNanoseconds == nil, observation == nil else {
                throw invalid()
            }
            return .effectAcknowledged(receipt, attemptID: attemptID)
        case "effectObserved":
            guard let observation, let attemptID, state == nil, transitionEvidence == nil, phase == nil,
                  progress == nil, intent == nil, effectID == nil, uptimeNanoseconds == nil, receipt == nil else {
                throw invalid()
            }
            return .effectObserved(observation, attemptID: attemptID)
        case "effectUnknown":
            guard let effectID, let attemptID, state == nil, transitionEvidence == nil, phase == nil, progress == nil,
                  intent == nil, uptimeNanoseconds == nil, receipt == nil, observation == nil else { throw invalid() }
            return .effectMarkedUnknown(effectID: effectID, attemptID: attemptID)
        case "effectCompensated":
            guard let observation, let attemptID, state == nil, transitionEvidence == nil, phase == nil,
                  progress == nil, intent == nil, effectID == nil, uptimeNanoseconds == nil, receipt == nil else {
                throw invalid()
            }
            return .effectCompensated(observation, attemptID: attemptID)
        default:
            throw invalid()
        }
    }

    private func invalid() -> Failure {
        JournalInfrastructureFailure.make(.integrityFailure)
    }
}

private struct JournalProgressArchive: Codable, Sendable {
    let completedUnits: UInt64
    let totalUnits: UInt64?
    let sequence: EventSequence
    let estimatedWeight: UInt64?

    init(_ value: OperationProgress) {
        completedUnits = value.completedUnits
        totalUnits = value.totalUnits
        sequence = value.sequence
        estimatedWeight = value.estimatedWeight
    }

    func reconstruct() throws -> OperationProgress {
        try OperationProgress(
            completedUnits: completedUnits,
            totalUnits: totalUnits,
            sequence: sequence,
            estimatedWeight: estimatedWeight
        )
    }
}

private struct JournalEffectIntentArchive: Codable, Sendable {
    let operationID: OperationID
    let effectID: EffectID
    let attemptID: AttemptID
    let planRevision: UInt64
    let planDigest: Data
    let kind: String
    let scope: Scope
    let generations: ContextGenerations
    let subjectIDs: [EvidenceSubjectID]
    let desiredDigest: Data?
    let priorDigest: Data?
    let deadlineUptimeNanoseconds: UInt64
    let requiresObservation: Bool

    init(_ value: OperationEffectIntent) {
        operationID = value.operationID
        effectID = value.effectID
        attemptID = value.attemptID
        planRevision = value.planVersion.revision
        planDigest = value.planVersion.digest.bytes
        kind = value.kind.rawValue
        scope = value.scope
        generations = value.generations
        subjectIDs = value.subjectIDs
        desiredDigest = value.desiredDigest?.bytes
        priorDigest = value.priorDigest?.bytes
        deadlineUptimeNanoseconds = value.deadline.instant.uptimeNanoseconds
        requiresObservation = value.requiresObservation
    }

    func reconstruct() throws -> OperationEffectIntent {
        guard let kind = OperationEffectKind(rawValue: kind) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operationID, scope: scope)
        }
        return OperationEffectIntent(
            operationID: operationID,
            effectID: effectID,
            attemptID: attemptID,
            planVersion: OperationPlanVersion(
                revision: planRevision,
                digest: try ByStoreDomain.SHA256Digest(bytes: planDigest)
            ),
            kind: kind,
            scope: scope,
            generations: generations,
            subjectIDs: subjectIDs,
            desiredDigest: try desiredDigest.map(ByStoreDomain.SHA256Digest.init(bytes:)),
            priorDigest: try priorDigest.map(ByStoreDomain.SHA256Digest.init(bytes:)),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptimeNanoseconds)),
            requiresObservation: requiresObservation
        )
    }
}

private struct JournalTransitionEvidenceArchive: Codable, Sendable {
    let kind: String
    let failure: Failure?
    let prerequisite: JournalPrerequisiteArchive?
    let readiness: JournalReadinessArchive?
    let admission: JournalAdmissionArchive?
    let resolution: JournalResolutionArchive?
    let commit: JournalCommitArchive?
    let resume: JournalResumeArchive?
    let recoveryResume: JournalRecoveryResumeArchive?
    let recoveryReason: String?
    let generations: ContextGenerations?
    let uptimeNanoseconds: UInt64?
    let pendingCallCount: UInt64?

    init(_ value: OperationTransitionEvidence) {
        switch value {
        case .planAdmitted(let evidence):
            kind = "planAdmitted"; failure = nil; prerequisite = nil; readiness = nil
            admission = JournalAdmissionArchive(evidence); resolution = nil; commit = nil
            resume = nil; recoveryResume = nil; recoveryReason = nil; generations = nil
            uptimeNanoseconds = nil; pendingCallCount = nil
        case .invalidPlan(let value):
            kind = "invalidPlan"; failure = value; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .cancelledBeforeStart:
            kind = "cancelledBeforeStart"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .prerequisiteUnavailable(let value):
            kind = "prerequisiteUnavailable"; failure = nil; prerequisite = JournalPrerequisiteArchive(value)
            readiness = nil; admission = nil; resolution = nil; commit = nil; resume = nil
            recoveryResume = nil; recoveryReason = nil; generations = nil; uptimeNanoseconds = nil
            pendingCallCount = nil
        case .readiness(let value):
            kind = "readiness"; failure = nil; prerequisite = nil; readiness = JournalReadinessArchive(value)
            admission = nil; resolution = nil; commit = nil; resume = nil; recoveryResume = nil
            recoveryReason = nil; generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .planInvalidated(let value):
            kind = "planInvalidated"; failure = value; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .prerequisiteResolved(let value):
            kind = "prerequisiteResolved"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = JournalResolutionArchive(value); commit = nil; resume = nil; recoveryResume = nil
            recoveryReason = nil; generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .prerequisiteRejected(let value):
            kind = "prerequisiteRejected"; failure = value; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .deadlineExceeded(let at):
            kind = "deadlineExceeded"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = at.uptimeNanoseconds; pendingCallCount = nil
        case .safeBoundary(let prerequisite, let currentGenerations, let at, let pendingCallCount):
            kind = "safeBoundary"; failure = nil; self.prerequisite = JournalPrerequisiteArchive(prerequisite)
            readiness = nil; admission = nil; resolution = nil; commit = nil; resume = nil
            recoveryResume = nil; recoveryReason = nil; generations = currentGenerations
            uptimeNanoseconds = at.uptimeNanoseconds; self.pendingCallCount = pendingCallCount
        case .cancellationRequested:
            kind = "cancellationRequested"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .callsDrained:
            kind = "callsDrained"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .knownFailure(let value):
            kind = "knownFailure"; failure = value; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .committed(let receipt, let at):
            kind = "committed"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = JournalCommitArchive(receipt); resume = nil; recoveryResume = nil
            recoveryReason = nil; generations = nil; uptimeNanoseconds = at.uptimeNanoseconds
            pendingCallCount = nil
        case .processRestarted:
            kind = "processRestarted"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .localCheckpointResumable(let value):
            kind = "localCheckpointResumable"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = JournalResumeArchive(value); recoveryResume = nil
            recoveryReason = nil; generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .cancelledWithoutExternalEffects:
            kind = "cancelledWithoutExternalEffects"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .irrecoverableInputLost(let value):
            kind = "irrecoverableInputLost"; failure = value; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .uncertainOutcome(let value):
            kind = "uncertainOutcome"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = value.rawValue
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .beginObserveOnlyReconciliation:
            kind = "beginObserveOnlyReconciliation"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .recoveryResolvedForNewAttempt(let value):
            kind = "recoveryResolvedForNewAttempt"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = JournalRecoveryResumeArchive(value)
            recoveryReason = nil; generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .recoveryCancelled:
            kind = "recoveryCancelled"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = nil
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        case .reconciliationIncomplete(let value):
            kind = "reconciliationIncomplete"; failure = nil; prerequisite = nil; readiness = nil; admission = nil
            resolution = nil; commit = nil; resume = nil; recoveryResume = nil; recoveryReason = value.rawValue
            generations = nil; uptimeNanoseconds = nil; pendingCallCount = nil
        }
    }

    func reconstruct() throws -> OperationTransitionEvidence {
        switch kind {
        case "planAdmitted": guard let admission, only(["admission"]) else { throw invalid() }; return .planAdmitted(try admission.reconstruct())
        case "invalidPlan": guard let failure, only(["failure"]) else { throw invalid() }; return .invalidPlan(failure)
        case "cancelledBeforeStart": guard only([]) else { throw invalid() }; return .cancelledBeforeStart
        case "prerequisiteUnavailable": guard let prerequisite, only(["prerequisite"]) else { throw invalid() }; return .prerequisiteUnavailable(try prerequisite.reconstruct())
        case "readiness": guard let readiness, only(["readiness"]) else { throw invalid() }; return .readiness(try readiness.reconstruct())
        case "planInvalidated": guard let failure, only(["failure"]) else { throw invalid() }; return .planInvalidated(failure)
        case "prerequisiteResolved": guard let resolution, only(["resolution"]) else { throw invalid() }; return .prerequisiteResolved(try resolution.reconstruct())
        case "prerequisiteRejected": guard let failure, only(["failure"]) else { throw invalid() }; return .prerequisiteRejected(failure)
        case "deadlineExceeded": guard let uptimeNanoseconds, only(["uptimeNanoseconds"]) else { throw invalid() }; return .deadlineExceeded(at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds))
        case "safeBoundary":
            guard let prerequisite, let generations, let uptimeNanoseconds, let pendingCallCount,
                  only(["prerequisite", "generations", "uptimeNanoseconds", "pendingCallCount"]) else { throw invalid() }
            return .safeBoundary(
                prerequisite: try prerequisite.reconstruct(),
                currentGenerations: generations,
                at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds),
                pendingCallCount: pendingCallCount
            )
        case "cancellationRequested": guard only([]) else { throw invalid() }; return .cancellationRequested
        case "callsDrained": guard only([]) else { throw invalid() }; return .callsDrained
        case "knownFailure": guard let failure, only(["failure"]) else { throw invalid() }; return .knownFailure(failure)
        case "committed": guard let commit, let uptimeNanoseconds, only(["commit", "uptimeNanoseconds"]) else { throw invalid() }; return .committed(try commit.reconstruct(), at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds))
        case "processRestarted": guard only([]) else { throw invalid() }; return .processRestarted
        case "localCheckpointResumable": guard let resume, only(["resume"]) else { throw invalid() }; return .localCheckpointResumable(try resume.reconstruct())
        case "cancelledWithoutExternalEffects": guard only([]) else { throw invalid() }; return .cancelledWithoutExternalEffects
        case "irrecoverableInputLost": guard let failure, only(["failure"]) else { throw invalid() }; return .irrecoverableInputLost(failure)
        case "uncertainOutcome":
            guard let raw = recoveryReason, let value = OperationRecoveryReason(rawValue: raw), only(["recoveryReason"]) else { throw invalid() }
            return .uncertainOutcome(value)
        case "beginObserveOnlyReconciliation": guard only([]) else { throw invalid() }; return .beginObserveOnlyReconciliation
        case "recoveryResolvedForNewAttempt": guard let recoveryResume, only(["recoveryResume"]) else { throw invalid() }; return .recoveryResolvedForNewAttempt(try recoveryResume.reconstruct())
        case "recoveryCancelled": guard only([]) else { throw invalid() }; return .recoveryCancelled
        case "reconciliationIncomplete":
            guard let raw = recoveryReason, let value = OperationRecoveryReason(rawValue: raw), only(["recoveryReason"]) else { throw invalid() }
            return .reconciliationIncomplete(value)
        default: throw invalid()
        }
    }

    private func only(_ allowed: Set<String>) -> Bool {
        var present = Set<String>()
        if failure != nil { present.insert("failure") }
        if prerequisite != nil { present.insert("prerequisite") }
        if readiness != nil { present.insert("readiness") }
        if admission != nil { present.insert("admission") }
        if resolution != nil { present.insert("resolution") }
        if commit != nil { present.insert("commit") }
        if resume != nil { present.insert("resume") }
        if recoveryResume != nil { present.insert("recoveryResume") }
        if recoveryReason != nil { present.insert("recoveryReason") }
        if generations != nil { present.insert("generations") }
        if uptimeNanoseconds != nil { present.insert("uptimeNanoseconds") }
        if pendingCallCount != nil { present.insert("pendingCallCount") }
        return present == allowed
    }

    private func invalid() -> Failure { JournalInfrastructureFailure.make(.integrityFailure) }
}

private struct JournalPrerequisiteArchive: Codable, Sendable {
    let kind: String
    let decision: JournalDecisionRequestArchive?

    init(_ value: OperationPrerequisite) {
        switch value {
        case .accountSession: kind = "accountSession"; decision = nil
        case .teamSelection: kind = "teamSelection"; decision = nil
        case .deviceReadiness: kind = "deviceReadiness"; decision = nil
        case .runtimeBudget: kind = "runtimeBudget"; decision = nil
        case .capability: kind = "capability"; decision = nil
        case .foregroundInteraction(let request): kind = "foregroundInteraction"; decision = JournalDecisionRequestArchive(request)
        }
    }

    func reconstruct() throws -> OperationPrerequisite {
        switch kind {
        case "accountSession" where decision == nil: .accountSession
        case "teamSelection" where decision == nil: .teamSelection
        case "deviceReadiness" where decision == nil: .deviceReadiness
        case "runtimeBudget" where decision == nil: .runtimeBudget
        case "capability" where decision == nil: .capability
        case "foregroundInteraction" where decision != nil: .foregroundInteraction(try decision!.reconstruct())
        default: throw JournalInfrastructureFailure.make(.integrityFailure)
        }
    }
}

private struct JournalDecisionRequestArchive: Codable, Sendable {
    let id: DecisionID
    let operationID: OperationID
    let attemptID: AttemptID
    let generations: ContextGenerations
    let deadlineUptimeNanoseconds: UInt64
    let choices: [String]

    init(_ value: DecisionRequest) {
        id = value.id; operationID = value.operationID; attemptID = value.attemptID
        generations = value.generations; deadlineUptimeNanoseconds = value.deadline.instant.uptimeNanoseconds
        choices = value.choices.map(\.rawValue)
    }

    func reconstruct() throws -> DecisionRequest {
        let choices = try choices.map { raw -> DecisionChoice in
            guard let value = DecisionChoice(rawValue: raw) else { throw JournalInfrastructureFailure.make(.integrityFailure) }
            return value
        }
        return try DecisionRequest(
            id: id,
            operationID: operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadlineUptimeNanoseconds)),
            choices: choices
        )
    }
}

private struct JournalDecisionAnswerArchive: Codable, Sendable {
    let requestID: DecisionID
    let operationID: OperationID
    let attemptID: AttemptID
    let generations: ContextGenerations
    let choice: String

    init(_ value: DecisionAnswer) {
        requestID = value.requestID; operationID = value.operationID; attemptID = value.attemptID
        generations = value.generations; choice = value.choice.rawValue
    }

    func reconstruct() throws -> DecisionAnswer {
        guard let value = DecisionChoice(rawValue: choice) else { throw JournalInfrastructureFailure.make(.integrityFailure) }
        return DecisionAnswer(requestID: requestID, operationID: operationID, attemptID: attemptID, generations: generations, choice: value)
    }
}

private struct JournalDecisionContextArchive: Codable, Sendable {
    let operationID: OperationID
    let attemptID: AttemptID
    let generations: ContextGenerations
    let consumedRequestIDs: [DecisionID]

    init(_ value: DecisionValidationContext) {
        operationID = value.operationID; attemptID = value.attemptID; generations = value.generations
        consumedRequestIDs = value.consumedRequestIDs.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
    }

    func reconstruct() throws -> DecisionValidationContext {
        guard Set(consumedRequestIDs).count == consumedRequestIDs.count,
              consumedRequestIDs == consumedRequestIDs.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) else {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
        return DecisionValidationContext(
            operationID: operationID,
            attemptID: attemptID,
            generations: generations,
            consumedRequestIDs: Set(consumedRequestIDs)
        )
    }
}

private struct JournalResolutionArchive: Codable, Sendable {
    let currentGenerations: ContextGenerations
    let uptimeNanoseconds: UInt64
    let answer: JournalDecisionAnswerArchive?
    let decisionContext: JournalDecisionContextArchive?

    init(_ value: OperationPrerequisiteResolutionEvidence) {
        currentGenerations = value.currentGenerations
        uptimeNanoseconds = value.at.uptimeNanoseconds
        answer = value.answer.map(JournalDecisionAnswerArchive.init)
        decisionContext = value.decisionContext.map(JournalDecisionContextArchive.init)
    }

    func reconstruct() throws -> OperationPrerequisiteResolutionEvidence {
        OperationPrerequisiteResolutionEvidence(
            currentGenerations: currentGenerations,
            at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds),
            answer: try answer?.reconstruct(),
            decisionContext: try decisionContext?.reconstruct()
        )
    }
}

private struct JournalGuardArchive: Codable, Sendable {
    let kind: String
    let failure: Failure?

    init(_ value: OperationGuardResult) {
        switch value {
        case .satisfied: kind = "satisfied"; failure = nil
        case .unavailable: kind = "unavailable"; failure = nil
        case .rejected(let value): kind = "rejected"; failure = value
        }
    }

    func reconstruct() throws -> OperationGuardResult {
        switch kind {
        case "satisfied" where failure == nil: .satisfied
        case "unavailable" where failure == nil: .unavailable
        case "rejected" where failure != nil: .rejected(failure!)
        default: throw JournalInfrastructureFailure.make(.integrityFailure)
        }
    }
}

private struct JournalReadinessArchive: Codable, Sendable {
    let dependencies: JournalGuardArchive
    let conflictLock: JournalGuardArchive
    let preconditions: JournalGuardArchive
    let currentGenerations: ContextGenerations
    let uptimeNanoseconds: UInt64

    init(_ value: OperationReadinessEvidence) {
        dependencies = JournalGuardArchive(value.dependencies)
        conflictLock = JournalGuardArchive(value.conflictLock)
        preconditions = JournalGuardArchive(value.preconditions)
        currentGenerations = value.currentGenerations
        uptimeNanoseconds = value.at.uptimeNanoseconds
    }

    func reconstruct() throws -> OperationReadinessEvidence {
        OperationReadinessEvidence(
            dependencies: try dependencies.reconstruct(),
            conflictLock: try conflictLock.reconstruct(),
            preconditions: try preconditions.reconstruct(),
            currentGenerations: currentGenerations,
            at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds)
        )
    }
}

private struct JournalAdmissionArchive: Codable, Sendable {
    let requestID: RequestID
    let version: JournalPlanVersionArchive
    let disposition: String
    let existingOperationID: OperationID?
    let uptimeNanoseconds: UInt64

    init(_ value: OperationPlanAdmissionEvidence) {
        requestID = value.requestID
        version = JournalPlanVersionArchive(value.version)
        switch value.disposition {
        case .accepted: disposition = "accepted"; existingOperationID = nil
        case .duplicateSamePlan(let id): disposition = "duplicateSamePlan"; existingOperationID = id
        case .requestConflict: disposition = "requestConflict"; existingOperationID = nil
        }
        uptimeNanoseconds = value.at.uptimeNanoseconds
    }

    func reconstruct() throws -> OperationPlanAdmissionEvidence {
        let value: OperationAdmissionDisposition
        switch disposition {
        case "accepted" where existingOperationID == nil: value = .accepted
        case "duplicateSamePlan" where existingOperationID != nil: value = .duplicateSamePlan(existingOperationID: existingOperationID!)
        case "requestConflict" where existingOperationID == nil: value = .requestConflict
        default: throw JournalInfrastructureFailure.make(.integrityFailure)
        }
        return OperationPlanAdmissionEvidence(
            requestID: requestID,
            version: try version.reconstruct(),
            disposition: value,
            at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds)
        )
    }
}

private struct JournalCommitArchive: Codable, Sendable {
    let operationID: OperationID
    let attemptID: AttemptID
    let version: JournalPlanVersionArchive
    let observedEffectIDs: [EffectID]
    let outcomeDigest: Data
    let committedAt: Date

    init(_ value: OperationCommitReceipt) {
        operationID = value.operationID; attemptID = value.attemptID; version = JournalPlanVersionArchive(value.planVersion)
        observedEffectIDs = value.observedEffectIDs.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        outcomeDigest = value.outcomeDigest.bytes; committedAt = value.committedAt
    }

    func reconstruct() throws -> OperationCommitReceipt {
        guard Set(observedEffectIDs).count == observedEffectIDs.count,
              observedEffectIDs == observedEffectIDs.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, operationID: operationID)
        }
        return OperationCommitReceipt(
            operationID: operationID,
            attemptID: attemptID,
            planVersion: try version.reconstruct(),
            observedEffectIDs: Set(observedEffectIDs),
            outcomeDigest: try ByStoreDomain.SHA256Digest(bytes: outcomeDigest),
            committedAt: committedAt
        )
    }
}

private struct JournalResumeArchive: Codable, Sendable {
    let attemptID: AttemptID
    let version: JournalPlanVersionArchive
    let currentGenerations: ContextGenerations
    let uptimeNanoseconds: UInt64
    let checkpointDigest: Data
    let reconciledEffectIDs: [EffectID]

    init(_ value: OperationResumeEvidence) {
        attemptID = value.attemptID; version = JournalPlanVersionArchive(value.planVersion)
        currentGenerations = value.currentGenerations; uptimeNanoseconds = value.at.uptimeNanoseconds
        checkpointDigest = value.checkpointDigest.bytes
        reconciledEffectIDs = value.reconciledEffectIDs.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
    }

    func reconstruct() throws -> OperationResumeEvidence {
        guard Set(reconciledEffectIDs).count == reconciledEffectIDs.count,
              reconciledEffectIDs == reconciledEffectIDs.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) else {
            throw JournalInfrastructureFailure.make(.integrityFailure, attemptID: attemptID)
        }
        return OperationResumeEvidence(
            attemptID: attemptID,
            planVersion: try version.reconstruct(),
            currentGenerations: currentGenerations,
            at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds),
            checkpointDigest: try ByStoreDomain.SHA256Digest(bytes: checkpointDigest),
            reconciledEffectIDs: Set(reconciledEffectIDs)
        )
    }
}

private struct JournalRecoveryResumeArchive: Codable, Sendable {
    let attemptID: AttemptID
    let newAttemptID: AttemptID
    let version: JournalPlanVersionArchive
    let currentGenerations: ContextGenerations
    let uptimeNanoseconds: UInt64
    let authorization: String

    init(_ value: OperationRecoveryResumeEvidence) {
        attemptID = value.attemptID; newAttemptID = value.newAttemptID
        version = JournalPlanVersionArchive(value.planVersion); currentGenerations = value.currentGenerations
        uptimeNanoseconds = value.at.uptimeNanoseconds; authorization = value.authorization.rawValue
    }

    func reconstruct() throws -> OperationRecoveryResumeEvidence {
        guard let action = RecoveryAction(rawValue: authorization) else { throw JournalInfrastructureFailure.make(.integrityFailure) }
        return OperationRecoveryResumeEvidence(
            attemptID: attemptID,
            newAttemptID: newAttemptID,
            planVersion: try version.reconstruct(),
            currentGenerations: currentGenerations,
            at: MonotonicInstant(uptimeNanoseconds: uptimeNanoseconds),
            authorization: action
        )
    }
}

struct JournalRecoveryPlanArchive: Codable, Sendable {
    let id: UUID
    let owner: String
    let operationID: OperationID
    let attemptID: AttemptID
    let scope: Scope
    let planVersion: JournalPlanVersionArchive
    let committedRevision: EventSequence
    let generations: ContextGenerations
    let expiresAtUptimeNanoseconds: UInt64
    let action: String
    let checkpointDigest: Data?
    let effectIDs: [EffectID]
    let effectCertainty: EffectCertainty?
    let observations: [Observation]
    let receipts: [EffectReceipt]

    init(_ value: RecoveryPlan) {
        id = value.id; owner = value.owner.rawValue; operationID = value.operationID; attemptID = value.attemptID
        scope = value.scope; planVersion = JournalPlanVersionArchive(value.planVersion); committedRevision = value.committedRevision
        generations = value.generations; expiresAtUptimeNanoseconds = value.expiresAt.instant.uptimeNanoseconds
        action = value.action.rawValue; checkpointDigest = value.checkpointDigest?.bytes
        effectIDs = value.effectIDs.sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        effectCertainty = value.effectCertainty; observations = value.observations; receipts = value.receipts
    }

    func encode() throws -> Data { try JournalStorageCodec.encode(self) }
}

private struct JournalStoredEventIdentity: Codable, Sendable {
    let operationID: OperationID
    let revision: EventSequence
}

private struct JournalOperationDeadlineMetadata: Codable, Sendable {
    let wallDeadline: Date
    let originalRemainingNanoseconds: UInt64
}

extension OperationJournalStore: CellularRestorationStore {
    public func pendingCellularRestoration() async throws -> CellularRestorationRecord? {
        try await store.cellularTransaction(nil, schema: schema, deadline: nil)
    }

    public func commitCellularRestoration(_ change: CellularRestorationChange, deadline: MonotonicDeadline) async throws {
        _ = try await store.cellularTransaction(change, schema: schema, deadline: deadline)
    }
}

/// P18 V1. Only an unresolved intent retains the two private shortcut names.
/// Completion replaces it with a replay fence for the original M11 operation.
struct CellularJournalRow: Codable, Sendable {
    enum Content: Codable, Sendable {
        case pending(original: String, operationRevision: EventSequence, route: ScopeGeneration,
                     configuration: ConfigurationRevision, off: String, on: String, offDelay: Double?,
                     onDelay: Double?, phase: CellularRestorationRecord.Phase)
        case finished(CellularRestorationChange.Resolution)
    }

    let version: UInt8
    let operation: OperationIdentity
    let scope: Scope
    let generations: ContextGenerations
    let revision: UInt64
    let content: Content

    init(plan: CellularRestorationPlan, revision: UInt64, phase: CellularRestorationRecord.Phase,
         resolution: CellularRestorationChange.Resolution?) {
        version = 1
        operation = plan.work.identity
        scope = plan.work.scope
        generations = plan.work.generations
        self.revision = revision
        content = resolution.map(Content.finished) ?? .pending(original: plan.originalState.rawValue,
            operationRevision: plan.operationRevision, route: plan.routeGeneration, configuration: plan.configurationRevision,
            off: plan.off.value, on: plan.on.value, offDelay: plan.offDelay, onDelay: plan.onDelay, phase: phase)
    }

    static func key(_ installation: InstallationID, completed operation: OperationID? = nil) -> String {
        JournalStorageCodec.fingerprint("cellular-v1-\(installation.rawValue.uuidString)",
                                        operation?.rawValue.uuidString ?? "pending")
    }

    func validate(key: String, scope: Scope, generations: ContextGenerations, operation: OperationIdentity,
                  revision: UInt64) throws {
        let expected: String
        switch content {
        case .pending: expected = Self.key(scope.installationID)
        case .finished: expected = Self.key(scope.installationID, completed: operation.operationID)
        }
        guard version == 1, revision > 0, self.revision == revision, expected == key,
              self.scope == scope, self.generations == generations, self.operation == operation,
              operation.requestID != nil, scope.deviceID != nil, generations.device != nil else {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
    }

    func record(schema: StoreSchema) throws -> CellularRestorationRecord {
        guard case let .pending(original, sequence, route, configuration, off, on, offDelay, onDelay, phase) = content,
              original == CellularConnectivityState.enabled.rawValue else {
            throw JournalInfrastructureFailure.make(.integrityFailure)
        }
        // Re-run the same M02 descriptors on reopening. Do not bind a new preference
        // or revive a monotonic deadline from the previous process.
        let global = try SettingScope(identity: Scope(installationID: scope.installationID))
        func setting(_ id: String, _ value: SettingValue) throws -> ConfigurationSetting {
            .init(identity: .init(id: try SettingID(id), scope: global), value: value, businessOwner: .background)
        }
        var values = try [
            setting(M14Settings.turnOffDataShortcutNameSettingID, .init(string: off)),
            setting(M14Settings.turnOnDataShortcutNameSettingID, .init(string: on)),
            setting(M14Settings.cellularRefreshEnabledSettingID, .init(boolean: true))
        ]
        if let offDelay { values.append(try setting(M14Settings.turnOffDataBaseDelaySettingID, .init(decimal: offDelay))) }
        if let onDelay { values.append(try setting(M14Settings.turnOnDataBaseDelaySettingID, .init(decimal: onDelay))) }
        let snapshot = try ConfigSnapshot(id: .init(scope: global.identity, schemaVersion: SettingSchema.v1Version,
            revision: configuration), scope: global, settings: values)
        let plan = try CellularRestorationPlan(work: .init(identity: operation, kind: .profileRefresh, scope: scope,
            generations: generations), originalState: .enabled, operationRevision: sequence, routeGeneration: route,
            configuration: M14BackgroundConfiguration(snapshot: snapshot, expectedScope: global))
        return try .init(plan: plan, phase: phase, storeRevision: .init(schemaID: schema.id,
            schemaVersion: schema.version, scope: scope, generations: generations, value: revision))
    }
}
