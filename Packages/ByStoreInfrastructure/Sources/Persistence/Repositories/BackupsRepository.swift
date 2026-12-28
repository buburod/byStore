@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M12's ENT-21 repository. Owner facts and protected holds share the existing M17 writer.
/// The two protected roles use the same record authority and expose separate inventory lanes.
@_spi(PrivateStore)
public actor BackupsRepository: ResourceOwnerRecoveryPort {
    public enum Record: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case legacy(BackupManifest)
        case verified(BackupOwnerRecord)

        public var description: String { "BackupsRepository.Record(<redacted>)" }
        public var debugDescription: String { description }
    }

    public nonisolated let owner: ProtectedValueOwner
    private let store: PrivateStore
    private let schema: StoreSchema
    private let installationID: InstallationID
    private let generations: any ConfigurationGenerationFence
    private let files: ProtectedFileStore
    private let vault: ScopedVault?
    private let clock: any MonotonicClock
    private var cursors: [UUID: RecoveryInventoryCursor] = [:]
    private var attestations: [RecoveryInventoryQuery: RecoveryInventoryAttestation] = [:]

    public init(store: PrivateStore, schema: StoreSchema, installationID: InstallationID,
                generations: any ConfigurationGenerationFence, files: ProtectedFileStore, vault: ScopedVault? = nil,
                owner: ProtectedValueOwner = .backup, clock: any MonotonicClock = ProtectedFileSystemClock()) throws {
        guard schema.version >= PrivateStore.backupsWriterSchemaVersion, owner == .backup || owner == .accountTransfer else {
            throw Self.failure(.unavailable)
        }
        self.store = store
        self.schema = schema
        self.installationID = installationID
        self.generations = generations
        self.files = files
        self.vault = vault
        self.owner = owner
        self.clock = clock
    }

    public func revision(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> StoreRevision {
        try await check(scope, generations, deadline: deadline)
        let revision = try await store.revision(for: scope, generations: generations)
        try await check(scope, generations, deadline: deadline)
        return revision
    }

    public func record(_ key: StoreRecordKey, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline)
        async throws -> Record? {
        try requireRole(key, scope: scope)
        try await check(scope, generations, deadline: deadline)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let read = try await readRecord(key, scope: scope, generations: generations)
        try await check(scope, generations, deadline: deadline)
        guard try await store.recoveryStoreRevision(schema: schema) == observed else { throw Self.failure(.staleGeneration, scope: scope) }
        try check(deadline, scope: scope)
        return read
    }

    /// Publishes one owner-verified record. The receipt certifies the local durable write only.
    public func publish(
        _ record: BackupOwnerRecord, expected: StoreRevision, batchID: UUID, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        guard record.state != .tombstone else { throw Self.failure(.userRejected, scope: record.scope) }
        return try await commit(record, expected: expected, batchID: batchID, deadline: deadline, deletion: nil)
    }

    /// Reads the exact last batch from M17 after an uncertain acknowledgement.
    public func reconcile(
        _ record: BackupOwnerRecord, expected: StoreRevision, batchID: UUID, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt? {
        try requireRole(record.key, scope: record.scope)
        try await check(record.scope, record.generations, deadline: deadline)
        let plan = try mutation(record, batchID: batchID, deadline: deadline)
        let receipt = try await store.reconcileBackupOwnerMutation(plan, expected: expected, schema: schema)
        try await check(record.scope, record.generations, deadline: deadline)
        return receipt
    }

    /// Check the current M11 target against retained backup metadata and the live owner scope.
    /// The historical capture generations never establish a current session or device lease.
    public func verifyRestore(_ request: RestoreRequest) async throws -> BackupOwnerRecord {
        let scope = request.scope
        try requireRole(.backup(request.backup.id), scope: scope)
        try await check(scope, request.generations, deadline: request.deadline)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        guard case .verified(let retained)? = try await readRecord(.backup(request.backup.id), scope: scope,
            generations: request.backup.generations), retained.state == .committed,
              case .backup(let manifest) = retained.subject, manifest == request.backup else {
            throw Self.failure(.unavailable, scope: scope, operation: request.operation)
        }
        try manifest.validate(for: request)
        guard case .installedApplication(let target)? = try await store.read(owner: .appManagement,
            key: .installedApplication(request.target.installedApplicationID), scope: scope, generations: request.generations),
              target.activity != .tombstone, request.target == (try InstalledApplicationExpectation(
                installedApplicationID: target.installedApplicationID, key: target.key, revision: target.revision,
                originalMainBundleID: target.originalMainBundleID, signer: target.signer,
                extensionBundleIDs: target.extensions.map(\.effectiveBundleID))) else {
            throw Self.failure(.staleGeneration, scope: scope, operation: request.operation)
        }
        try await check(scope, request.generations, deadline: request.deadline)
        guard try await store.recoveryStoreRevision(schema: schema) == observed else {
            throw Self.failure(.staleGeneration, scope: scope, operation: request.operation)
        }
        try check(request.deadline, scope: scope)
        return retained
    }

    /// Records explicit deletion as an exact tombstone. Physical removal is a separate
    /// reservation-checked recovery operation owned by the resource's protection authority.
    public func delete(_ id: BackupID, authorization: DeleteAuthorization) async throws -> CommitReceipt {
        let scope = authorization.scope
        let expected = try await revision(scope: scope, generations: authorization.generations, deadline: authorization.deadline)
        guard case .verified(let prior)? = try await record(.backup(id), scope: scope,
            generations: authorization.generations, deadline: authorization.deadline), prior.state != .tombstone else {
            throw Self.failure(.unavailable, scope: scope, operation: authorization.operation)
        }
        let (revision, overflow) = prior.revision.addingReportingOverflow(1)
        guard !overflow else { throw Self.failure(.invariantViolation, scope: scope, operation: authorization.operation) }
        let next = try BackupOwnerRecord(subject: prior.subject, scope: scope, generations: authorization.generations,
            origin: prior.origin, lastMutation: authorization.operation, revision: revision,
            state: .tombstone, resources: prior.resources)
        return try await commit(next, expected: expected, batchID: authorization.id,
                                deadline: authorization.deadline, deletion: authorization)
    }

    private func commit(
        _ record: BackupOwnerRecord, expected: StoreRevision, batchID: UUID, deadline: MonotonicDeadline,
        deletion: DeleteAuthorization?
    ) async throws -> CommitReceipt {
        try requireRole(record.key, scope: record.scope)
        try await check(record.scope, record.generations, deadline: deadline)
        let plan = try mutation(record, batchID: batchID, deadline: deadline)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        try await check(record.scope, record.generations, deadline: deadline)
        return try await store.commitBackupOwnerMutation(plan, record: record, expected: expected,
            observed: observed, files: files, vault: vault, deletion: deletion)
    }

    private func mutation(_ record: BackupOwnerRecord, batchID: UUID, deadline: MonotonicDeadline) throws -> OwnerMutationPlan {
        try OwnerMutationPlan(id: batchID, owner: .backups, operation: record.lastMutation, scope: record.scope,
            generations: record.generations, deadline: deadline, mutations: [.upsert(.backupOwner(record))])
    }

    private func readRecord(_ key: StoreRecordKey, scope: Scope, generations: ContextGenerations) async throws -> Record? {
        guard let value = try await store.readHistorical(owner: .backups, key: key, scope: scope, generations: generations) else {
            return nil
        }
        guard !value.quarantined else { throw Self.failure(.unavailable, scope: scope) }
        switch value.historicalRecord {
        case .backup(let manifest): return .legacy(manifest)
        case .backupOwner(let record): return .verified(record)
        default: throw Self.failure(.integrityFailure, scope: scope)
        }
    }

    public func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, supports(partition) else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let view = request.query.view
        let now = clock.now()
        try view.validate(at: now)
        cursors = cursors.filter { !$0.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let after = request.after, cursors[after.id] != after {
            throw Self.failure(.staleGeneration, scope: partition.scope)
        }
        let evidence = try await store.backupOwnerRecoverySnapshot(partition: partition, view: view, schema: schema)
        try view.validate(at: clock.now())
        let ordered = try evidence.references.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let start = request.after?.scannedCount ?? 0
        guard start <= UInt64(ordered.count) else { throw Self.failure(.staleGeneration, scope: partition.scope) }
        let end = min(Int(start) + RecoveryInventoryPage<RecoveryOwnerReference>.capacity, ordered.count)
        let page = Array(ordered[Int(start)..<end])
        if let issue = evidence.issue {
            return try RecoveryInventoryPage(request: request, entries: page, end: .incomplete(issue))
        }
        let inventoryRevision = max(1, view.revision.value)
        if end < ordered.count {
            if let cursor = cursors.values.first(where: { $0.query == request.query && $0.scannedCount == UInt64(end) }) {
                return try RecoveryInventoryPage(request: request, entries: page, end: .next(cursor))
            }
            guard cursors.count < PrivateStore.maximumConfigurationRows else {
                return try RecoveryInventoryPage(request: request, entries: page, end: .incomplete(.partial))
            }
            let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: UInt64(end),
                                                     inventoryRevision: inventoryRevision)
            cursors[cursor.id] = cursor
            return try RecoveryInventoryPage(request: request, entries: page, end: .next(cursor))
        }
        if let attestation = attestations[request.query] {
            return try RecoveryInventoryPage(request: request, entries: page, end: .complete(attestation))
        }
        guard attestations.count < PrivateStore.maximumConfigurationRows else {
            return try RecoveryInventoryPage(request: request, entries: page, end: .incomplete(.partial))
        }
        let attestation = RecoveryInventoryAttestation(id: UUID(), query: request.query,
            inventoryRevision: inventoryRevision, scannedCount: UInt64(end))
        attestations[request.query] = attestation
        return try RecoveryInventoryPage(request: request, entries: page, end: .complete(attestation))
    }

    public func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        let partition = request.resource.key.partition
        let scope = partition.scope
        guard request.owner == owner, supports(partition) else { throw Self.failure(.userRejected, scope: scope) }
        let deadline = try MonotonicDeadline.after(nanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds, using: clock)
        let view = try ResourceRecoveryView(id: UUID(), revision: request.expectedStoreRevision, deadline: deadline)
        let evidence = try await store.backupOwnerRecoverySnapshot(partition: partition, view: view, schema: schema)
        let matches = evidence.references.filter { $0.holder == .backups && $0.resource == request.resource }
        guard evidence.issue == nil, matches.count == 1, let reference = matches.first else {
            throw Self.failure(.unavailable, scope: scope)
        }
        let key: StoreRecordKey
        switch reference.source {
        case .committed(let current), .retained(let current): key = current
        default: throw Self.failure(.userRejected, scope: scope)
        }
        let holder = reference.committedRevision
        guard case .verified(let record)? = try await readRecord(key, scope: holder.scope, generations: holder.generations),
              record.state == .committed else { throw Self.failure(.userRejected, scope: scope) }
        let operation: OperationIdentity
        let eventRevision: EventSequence?
        switch request.subject {
        case .operation(let identity): operation = identity; eventRevision = nil
        case .event(let identity, let revision, _): operation = identity; eventRevision = revision
        }
        // Journal holds are indexed by operation and attempt. Optional request and
        // parent information in the owner row must still agree with the live journal.
        let origin = record.origin
        guard operation.operationID == origin.operationID, operation.attemptID == origin.attemptID,
              operation.requestID.map({ $0 == origin.requestID }) ?? true,
              operation.parentOperationID.map({ $0 == origin.parentOperationID }) ?? true else {
            throw Self.failure(.staleGeneration, scope: scope, operation: operation)
        }
        let journal = OperationJournalStore(store: store, schema: schema)
        let read = try await journal.journal(.read(operation.operationID, scope: record.scope, generations: record.generations,
                                                  after: .init(rawValue: 0)), owner: .backups)
        guard case .snapshot(let snapshot) = read.outcome, snapshot.attemptID == operation.attemptID,
              origin.requestID.map({ $0 == snapshot.plan.requestID }) ?? true,
              origin.parentOperationID == snapshot.plan.parentOperationID,
              snapshot.state == .succeeded, !snapshot.hasUnresolvedEffects,
              snapshot.effectCertainty != .partial, snapshot.effectCertainty != .unknown,
              eventRevision.map({ $0 == snapshot.revision }) ?? true else {
            throw Self.failure(.userRejected, scope: scope, operation: operation)
        }
        guard try await store.recoveryStoreRevision(schema: schema) == view.revision else {
            throw Self.failure(.staleGeneration, scope: scope, operation: operation)
        }
        try check(deadline, scope: scope)
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: owner)
    }

    public func approveCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt,
                               deadline: MonotonicDeadline) async throws -> ResourceCleanupOwnerApprovalResult {
        try check(deadline, scope: proposal.identity.resource.key.partition.scope)
        return .declined
    }

    public func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw Self.failure(.unavailable, scope: expected.identity.resource.key.partition.scope)
    }

    private func supports(_ partition: RecoveryPartition) -> Bool {
        partition.scope.installationID == installationID && partition.owner == owner
            && [.backupState, .accountTransferState].contains(partition.family)
    }

    private func requireRole(_ key: StoreRecordKey, scope: Scope) throws {
        switch (owner, key) {
        case (.accountTransfer, .backupMaterial(.accountTransfer)), (.backup, .backup),
             (.backup, .backupMaterial(.staging)), (.backup, .backupMaterial(.escrow)):
            break
        default: throw Self.failure(.userRejected, scope: scope)
        }
    }

    private func check(_ scope: Scope, _ expected: ContextGenerations, deadline: MonotonicDeadline) async throws {
        try check(deadline, scope: scope)
        guard scope.installationID == installationID else { throw Self.failure(.staleGeneration, scope: scope) }
        guard try await generations.currentGenerations(for: scope) == expected else {
            throw Self.failure(.staleGeneration, scope: scope)
        }
        try check(deadline, scope: scope)
    }

    private func check(_ deadline: MonotonicDeadline, scope: Scope) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, scope: scope) }
    }

    private static func failure(_ code: FailureCode, scope: Scope? = nil, operation: OperationIdentity? = nil) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .persistence,
            code: code, phase: .committing, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
    }
}
