@_spi(PrivateStore) @_spi(BoundedInput) import ByStoreDomain
import Foundation

/// M08's durable ownership over files promoted by M17. Reads of history never restore an
/// acquisition, signing, export or configuration authorization.
public actor ArtifactsRepository: ConfigurationArtifactReader, ConfigurationRetentionAuthority, ResourceOwnerRecoveryPort,
                                  OriginalPayloadOwnerPort {
    public nonisolated var owner: ProtectedValueOwner { .artifacts }
    private let store: PrivateStore
    private let schema: StoreSchema
    private let files: ProtectedFileStore
    private let rootID: UUID
    private let clock: any MonotonicClock
    private let requiresApplicationAdmission: Bool
    private let registration = UUID()
    private let instance = UUID()
    private var leases: [UUID: ConfigurationArtifactLease] = [:]
    private var validatedLeases: Set<UUID> = []
    private var originalLeases: [UUID: OriginalPayloadLease] = [:]
    private var retiringFiles: Set<ProtectedFileReference> = []
    private var cursors: [UUID: RecoveryInventoryCursor] = [:]
    private var attestations: [RecoveryInventoryQuery: RecoveryInventoryAttestation] = [:]

    public init(store: PrivateStore, schema: StoreSchema, files: ProtectedFileStore, rootID: UUID,
                clock: any MonotonicClock = ProtectedFileSystemClock(), requiresApplicationAdmission: Bool = false) {
        self.store = store
        self.schema = schema
        self.files = files
        self.rootID = rootID
        self.clock = clock
        self.requiresApplicationAdmission = requiresApplicationAdmission
    }

    @_spi(PrivateStore)
    public struct HistoricalArtifact: Sendable, CustomDebugStringConvertible {
        public let record: OwnerStoreRecord
        public let recordRevision: UInt64
        public var debugDescription: String { "ArtifactsRepository.HistoricalArtifact(<redacted>)" }
    }

    /// The caller is the original M08 owner. Download checkpoints and signing metadata use the
    /// same writer; neither opens a connection nor creates an engine or signing lease.
    @_spi(PrivateStore)
    public func publish(
        _ record: ArtifactOwnershipRecord, operation: OperationIdentity, expected: StoreRevision,
        batchID: UUID, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try check(deadline, scope: record.file.scope)
        guard !record.retired else { throw failure(.invalidInput, scope: record.file.scope) }
        if case .retention = record.subject { throw failure(.userRejected, scope: record.file.scope) }
        let observed = try await store.recoveryStoreRevision(schema: schema)
        var released: [ProtectedFileReference] = []
        if case .download = record.subject,
           let prior = try await read(record.key, scope: record.file.scope, generations: record.file.generations),
           case .artifactOwnership(let existing) = prior.historicalRecord {
            released = [existing.file]
        }
        var mutations: [OwnerStoreMutation] = [.upsert(.artifactOwnership(record))]
        if let key = record.legacyKey {
            let legacy: PrivateOwnerRecordRead?
            do {
                legacy = try await read(key, scope: record.file.scope, generations: record.file.generations)
            } catch let error as Failure where error.code == .staleGeneration {
                // Older content keys were shared across scopes. The exact existing legacy
                // row remains separate when its original scope does not match this record.
                legacy = nil
            }
            if let legacy {
                guard record.matchesLegacy(legacy.historicalRecord) else {
                    throw failure(.conflictingIdentity, scope: record.file.scope)
                }
                mutations.append(.remove(key, expectedRecordRevision: legacy.recordRevision))
            }
        }
        let plan = try OwnerMutationPlan(id: batchID, owner: .artifacts, operation: operation,
            scope: record.file.scope, generations: record.file.generations, deadline: deadline, mutations: mutations)
        return try await commit(plan, expected: expected, observed: observed, references: record.files, released: released)
    }

    @_spi(PrivateStore)
    public func historical(
        _ key: StoreRecordKey, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> HistoricalArtifact? {
        try check(deadline, scope: scope)
        let result = try await read(key, scope: scope, generations: generations)
        try check(deadline, scope: scope)
        return result.map { HistoricalArtifact(record: $0.historicalRecord, recordRevision: $0.recordRevision) }
    }

    /// Retiring or purging a logical record cannot remove bytes. M17 recovery separately
    /// requires the registered owner and exact current hold evidence for physical cleanup.
    @_spi(PrivateStore)
    public func retire(
        _ key: StoreRecordKey, operation: OperationIdentity, expected: StoreRevision,
        expectedRecordRevision: UInt64, batchID: UUID, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try await removeOrRetire(key, operation: operation, expected: expected,
            expectedRecordRevision: expectedRecordRevision, batchID: batchID, deadline: deadline, remove: false)
    }

    @_spi(PrivateStore)
    public func purgeRetired(
        _ key: StoreRecordKey, operation: OperationIdentity, expected: StoreRevision,
        expectedRecordRevision: UInt64, batchID: UUID, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try await removeOrRetire(key, operation: operation, expected: expected,
            expectedRecordRevision: expectedRecordRevision, batchID: batchID, deadline: deadline, remove: true)
    }

    private func removeOrRetire(
        _ key: StoreRecordKey, operation: OperationIdentity, expected: StoreRevision,
        expectedRecordRevision: UInt64, batchID: UUID, deadline: MonotonicDeadline, remove: Bool
    ) async throws -> CommitReceipt {
        try check(deadline, scope: expected.scope)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        guard let prior = try await read(key, scope: expected.scope, generations: expected.generations),
              prior.recordRevision == expectedRecordRevision,
              case .artifactOwnership(let record) = prior.historicalRecord, record.retired == remove else {
            throw failure(.staleGeneration, scope: expected.scope)
        }
        if case .retention = record.subject { throw failure(.userRejected, scope: expected.scope) }
        let mutation: OwnerStoreMutation
        if remove {
            mutation = .remove(key, expectedRecordRevision: expectedRecordRevision)
        } else {
            mutation = .upsert(.artifactOwnership(try ArtifactOwnershipRecord(
                subject: record.subject, file: record.file, retired: true)))
        }
        let plan = try OwnerMutationPlan(id: batchID, owner: .artifacts, operation: operation, scope: expected.scope,
            generations: expected.generations, deadline: deadline, mutations: [mutation])
        guard let receipt = try await withUnleasedFile(record.file, deadline: deadline, perform: {
            try await self.commit(plan, expected: expected, observed: observed,
                references: remove ? [] : record.files, released: [record.file])
        }) else { throw failure(.userRejected, scope: expected.scope) }
        return receipt
    }

    /// The M08 owner keeps the file unavailable to new borrowers for the duration of a hold
    /// withdrawal. A nil receipt indicates that an existing M08 borrower still owns a lease.
    func withUnleasedFile<Result: Sendable>(_ file: ProtectedFileReference, deadline: MonotonicDeadline,
                                           perform: @Sendable () async throws -> Result) async throws -> Result? {
        try check(deadline, scope: file.scope)
        guard file.owner == .artifacts, file.rootID == rootID else {
            throw failure(.staleGeneration, scope: file.scope)
        }
        pruneLeases()
        if leases.values.contains(where: { $0.protectedFile == file })
            || originalLeases.values.contains(where: { $0.resource.reference == .file(file) }) {
            return nil
        }
        guard retiringFiles.insert(file).inserted else { throw failure(.userRejected, scope: file.scope) }
        defer { retiringFiles.remove(file) }
        return try await perform()
    }

    /// Config import uses the original artifact operation, previously committed by M08.
    /// The requested scope and generations must exactly identify that private record.
    func configurationImportOperation(for artifact: ArtifactRef, scope: SettingScope,
                                      generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> OperationIdentity {
        try await checkImportAdmission(deadline, scope: scope.identity)
        let (record, _) = try await boundInput(artifact, scope: scope.identity, generations: generations)
        try check(deadline, scope: scope.identity)
        return record.file.operation
    }

    nonisolated func belongs(to writer: PrivateStore) -> Bool { store === writer }
    nonisolated var configurationArtifactFiles: ProtectedFileStore { files }

    public func acquire(_ request: ConfigurationArtifactReadRequest) async throws -> ConfigurationArtifactLease {
        try request.validate(at: clock.now())
        let scope = request.scope.identity
        try await checkImportAdmission(request.deadline, scope: scope)
        let (record, revision) = try await boundInput(request.artifact, scope: scope, generations: request.generations)
        let now = clock.now()
        try request.validate(at: now)
        pruneLeases()
        guard record.file.operation == request.operation,
              !retiringFiles.contains(record.file),
              leases.count < PrivateStore.maximumConfigurationRows,
              !leases.values.contains(where: { $0.operation == request.operation && $0.scope == request.scope }) else {
            throw failure(.staleGeneration, scope: scope)
        }
        let limit = try now.advanced(byNanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds)
        let lease = try ConfigurationArtifactLease(id: UUID(), artifact: request.artifact, protectedFile: record.file,
            operation: request.operation, scope: request.scope, generations: request.generations,
            artifactRevision: revision, holderRevision: revision,
            deadline: MonotonicDeadline(instant: min(limit, request.deadline.instant)), issuedAt: now)
        leases[lease.id] = lease
        return lease
    }

    public func readCandidate(_ lease: ConfigurationArtifactLease) async throws -> ConfigurationCandidate {
        try await requireLease(lease)
        let data = try await protectedData(lease.protectedFile, deadline: lease.deadline)
        try await requireLease(lease)
        let cap = Int(ConfigurationArtifactReadRequest.maximumCandidateBytes)
        guard BoundedJSONMembers.accepts(data, maximumBytes: cap, maximumArrayCount: cap, maximumMembers: cap),
              let candidate = try? JSONDecoder().decode(ConfigurationCandidate.self, from: data),
              candidate.schemaVersion == ConfigurationCandidate.currentSchemaVersion,
              candidate.scope == lease.scope,
              let context = candidate.context, context.operationID == lease.operation.operationID,
              context.generations == lease.generations else {
            throw failure(.invalidInput, scope: lease.scope.identity)
        }
        guard !context.isExpired(at: Date()) else { throw failure(.deadlineExceeded, scope: lease.scope.identity) }
        validatedLeases.insert(lease.id)
        return candidate
    }

    public func release(_ lease: ConfigurationArtifactLease) async throws {
        if let current = leases[lease.id], current != lease {
            throw failure(.staleGeneration, scope: lease.scope.identity)
        }
        leases.removeValue(forKey: lease.id)
        validatedLeases.remove(lease.id)
    }

    public func authorize(_ request: ConfigurationRetentionRequest) async throws -> ConfigurationRetentionApproval {
        guard request.action == .retain else { throw failure(.userRejected, scope: request.scope.identity) }
        try await requireLease(request.lease)
        let scope = request.scope.identity
        guard validatedLeases.contains(request.lease.id) else { throw failure(.userRejected, scope: scope) }
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let expected = try await store.revision(for: scope, generations: request.generations)
        try await requireLease(request.lease)
        let (revision, overflow) = expected.value.addingReportingOverflow(1)
        guard !overflow else { throw failure(.invariantViolation, scope: scope) }
        let approval = try ConfigurationRetentionApproval(id: UUID(), request: request,
            authorityRegistrationID: registration, authorityInstanceID: instance, authorityRevision: revision,
            expiresAt: Date().addingTimeInterval(60))
        let file = request.lease.protectedFile
        let record = try ArtifactOwnershipRecord(subject: .retention(approval), file: file)
        let plan = try OwnerMutationPlan(id: approval.id, owner: .artifacts, operation: request.operation,
            scope: scope, generations: request.generations, deadline: request.lease.deadline,
            mutations: [.upsert(.artifactOwnership(record))])
        try Self.requireCommit(await commit(plan, expected: expected, observed: observed, references: [file]))
        return approval
    }

    public func abandon(_ approval: ConfigurationRetentionApproval) async throws {
        let scope = approval.scope.identity
        let deadline = try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: clock)
        try check(deadline, scope: scope)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        guard let prior = try await read(.artifactOwner(scope: scope, generations: approval.generations, subject: .retention(approval.operation)),
                  scope: scope, generations: approval.generations),
              case .artifactOwnership(let record) = prior.historicalRecord,
              case .retention(let issued) = record.subject, issued == approval else {
            throw failure(.staleGeneration, scope: scope)
        }
        if record.retired { return }
        let priorRevision = try await store.revision(for: scope, generations: approval.generations)
        let tombstone = try ArtifactOwnershipRecord(subject: record.subject, file: record.file, retired: true)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .artifacts, operation: approval.operation,
            scope: scope, generations: approval.generations, deadline: deadline,
            mutations: [.upsert(.artifactOwnership(tombstone))])
        try Self.requireCommit(await commit(plan, expected: priorRevision, observed: observed, references: [record.file]))
    }

    /// Reopen proof only. The exact M02 receipt, original M08 approval and protected bytes
    /// must all still exist. A subsequent configuration mutation needs fresh admission.
    public func verifyRetainedOriginal(_ reference: ConfigurationRetainedReference,
                                       deadline: MonotonicDeadline) async throws {
        let scope = reference.scope
        try check(deadline, scope: scope)
        let first = try await store.recoveryStoreRevision(schema: schema)
        guard reference.state == .retained, reference.registryFileName == nil,
              try await store.configurationRetention(id: reference.id, scope: scope,
                  generations: reference.generations) == reference,
              let owner = try await read(.artifactOwner(scope: scope, generations: reference.generations, subject: .retention(reference.operation)),
                  scope: scope, generations: reference.generations),
              case .artifactOwnership(let record) = owner.historicalRecord, !record.retired,
              case .retention(let approval) = record.subject, approval.id == reference.approvalID,
              approval.artifactID == reference.artifact.id, approval.operation == reference.operation,
              approval.scope.identity == scope, approval.generations == reference.generations,
              approval.artifactRevision == reference.artifactRevision, approval.holderRevision == reference.holderRevision,
              approval.authorityInstanceID == reference.authorityInstanceID,
              approval.authorityRegistrationID == reference.authorityRegistrationID,
              approval.authorityRevision == reference.authorityRevision, approval.protectedFile == reference.protectedFile else {
            throw failure(.staleGeneration, scope: scope)
        }
        let (input, revision) = try await boundInput(reference.artifact, scope: scope, generations: reference.generations)
        guard input.file == reference.protectedFile, revision == reference.artifactRevision else {
            throw failure(.staleGeneration, scope: scope)
        }
        guard reference.protectedFile.byteCount <= ConfigurationArtifactReadRequest.maximumCandidateBytes else {
            throw failure(.invalidInput, scope: scope)
        }
        // Recovery uses the observational path. Opening a normal read lease can
        // initialize a staging session and reclaim an abandoned candidate.
        let request = try OriginalPayloadRequest(artifactID: reference.artifact.id,
            byteCount: reference.artifact.byteCount, operation: reference.operation, scope: scope,
            generations: reference.generations, deadline: deadline)
        try await files.verifyOriginal(reference.protectedFile, request: request)
        let last = try await store.recoveryStoreRevision(schema: schema)
        try check(deadline, scope: scope)
        guard first == last else { throw failure(.staleGeneration, scope: scope) }
    }

    public func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target,
              partition.family == .artifactFiles || partition.family == .configurationRetainedArtifacts,
              partition.storage == .files(rootID: rootID), schema.version >= PrivateStore.artifactWriterSchemaVersion else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let view = request.query.view
        let now = clock.now()
        try view.validate(at: now)
        cursors = cursors.filter { !$0.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let cursor = request.after, cursors[cursor.id] != cursor {
            throw failure(.staleGeneration, scope: partition.scope)
        }
        let snapshot = try await store.artifactRecoverySnapshot(partition: partition, view: view, schema: schema)
        try view.validate(at: clock.now())
        // A fresh M17 view can have revision zero. The producer's attestation starts at
        // one and still binds the exact verified view, including its initial revision.
        let inventoryRevision = max(1, view.revision.value)
        let ordered = try snapshot.references.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let offset = request.after?.scannedCount ?? 0
        guard offset <= UInt64(ordered.count) else { throw failure(.staleGeneration, scope: partition.scope) }
        let start = Int(offset)
        let end = min(start + RecoveryInventoryPage<RecoveryOwnerReference>.capacity, ordered.count)
        let page = Array(ordered[start..<end])
        if let issue = snapshot.issue {
            return try RecoveryInventoryPage(request: request, entries: page, end: .incomplete(issue))
        }
        if requiresApplicationAdmission, partition.family == .configurationRetainedArtifacts {
            for entry in page {
                guard case .file(let file) = entry.resource.reference,
                      let retained = try await store.configurationRetention(id: file.operation.attemptID.rawValue,
                          scope: file.scope, generations: file.generations), retained.protectedFile == file else {
                    return try RecoveryInventoryPage(request: request, entries: page, end: .incomplete(.unknownOwner))
                }
                try await verifyRetainedOriginal(retained, deadline: view.deadline)
            }
            guard try await store.recoveryStoreRevision(schema: schema) == view.revision else {
                throw failure(.staleGeneration, scope: partition.scope)
            }
        }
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

    /// Resolve an original acquisition hold only after M08 has durably published the
    /// exact protected file and the matching owner operation has reached a known outcome.
    /// The committed artifact reference remains a separate hold until explicitly retired.
    public func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws
        -> RecoveryHoldResolutionApproval {
        let partition = request.resource.key.partition
        let scope = partition.scope
        guard !Task.isCancelled else { throw failure(.cancelled, scope: scope) }
        guard request.owner == owner, partition.family == .artifactFiles,
              partition.storage == .files(rootID: rootID),
              case .file(let file) = request.resource.reference,
              case .operation(let operation) = request.subject,
              file.operation.operationID == operation.operationID,
              file.operation.attemptID == operation.attemptID,
              operation.requestID.map({ $0 == file.operation.requestID }) ?? true,
              file.scope == scope, file.generations == request.resource.generations else {
            throw failure(.unavailable, scope: scope)
        }

        let deadline = try MonotonicDeadline.after(
            nanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds, using: clock
        )
        let view = try ResourceRecoveryView(id: UUID(), revision: request.expectedStoreRevision, deadline: deadline)
        let evidence = try await store.artifactRecoverySnapshot(partition: partition, view: view, schema: schema)
        let exact = evidence.references.filter { entry in
            guard entry.holder == .artifacts, entry.resource == request.resource,
                  case .committed(.artifactOwner(_, _, .acquired)) = entry.source else { return false }
            return true
        }
        try check(deadline, scope: scope)
        guard evidence.issue == nil, exact.count == 1 else { throw failure(.unavailable, scope: scope) }

        let journal = OperationJournalStore(store: store, schema: schema)
        let receipt = try await journal.journal(
            .read(operation.operationID, scope: scope, generations: file.generations, after: .init(rawValue: 0)),
            owner: .artifacts
        )
        guard case .snapshot(let snapshot) = receipt.outcome,
              snapshot.attemptID == operation.attemptID,
              file.operation.requestID == snapshot.plan.requestID,
              snapshot.state.isTerminal, !snapshot.hasUnresolvedEffects,
              snapshot.effectCertainty != .unknown, snapshot.effectCertainty != .partial else {
            throw failure(.userRejected, scope: scope)
        }
        guard try await store.recoveryStoreRevision(schema: schema) == view.revision else {
            throw failure(.staleGeneration, scope: scope)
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
        throw failure(.unavailable, scope: expected.identity.resource.key.partition.scope)
    }

    private func read(_ key: StoreRecordKey, scope: Scope, generations: ContextGenerations) async throws -> PrivateOwnerRecordRead? {
        let result = try await store.readHistorical(owner: .artifacts, key: key, scope: scope, generations: generations)
        if result?.quarantined == true { throw failure(.integrityFailure, scope: scope) }
        return result
    }

    private func boundInput(_ artifact: ArtifactRef, scope: Scope,
                            generations: ContextGenerations) async throws -> (ArtifactOwnershipRecord, UInt64) {
        guard let prior = try await read(.artifactOwner(scope: scope, generations: generations, subject: .acquired(artifact.id)),
                  scope: scope, generations: generations),
              case .artifactOwnership(let record) = prior.historicalRecord, !record.retired,
              case .acquired(let stored) = record.subject, stored == artifact, record.file.rootID == rootID else {
            throw failure(.staleGeneration, scope: scope)
        }
        return (record, prior.recordRevision)
    }

    private func requireLease(_ lease: ConfigurationArtifactLease) async throws {
        let scope = lease.scope.identity
        try await checkImportAdmission(lease.deadline, scope: scope)
        let (record, revision) = try await boundInput(lease.artifact, scope: scope, generations: lease.generations)
        try check(lease.deadline, scope: scope)
        guard leases[lease.id] == lease, record.file == lease.protectedFile, revision == lease.artifactRevision,
              revision == lease.holderRevision else { throw failure(.staleGeneration, scope: scope) }
    }

    private func checkImportAdmission(_ deadline: MonotonicDeadline, scope: Scope) async throws {
        try check(deadline, scope: scope)
        if requiresApplicationAdmission,
           !(try await store.observeApplicationWriterAdmission(schema: schema)) {
            throw failure(.unavailable, scope: scope)
        }
        try check(deadline, scope: scope)
    }

    /// Partition membership is derived from exact M17 bindings in this protected root.
    /// M09 cache custody shares the physical M08 partition while retaining its own holder.
    func recoveryRegistration(at revision: StoreRevision, before deadline: MonotonicDeadline) async throws
        -> RecoveryOwnerAuthorityRegistration {
        let scope = revision.scope
        try check(deadline, scope: scope)
        let mappings = try await store.recoveryBindingSnapshot(schema: schema, expectedRevision: revision)
        let families: Set<RecoveryResourceFamily> = [.artifactFiles, .configurationRetainedArtifacts]
        let storage = RecoveryStorage.files(rootID: rootID)
        var partitions = Set<RecoveryPartition>()
        for identity in mappings.exactMappedIdentities where identity.rootID == rootID
            && families.contains(identity.family) {
            partitions.insert(try RecoveryPartition(family: identity.family, scope: identity.scope, storage: storage))
        }
        guard try await store.recoveryStoreRevision(schema: schema) == revision else {
            throw failure(.staleGeneration, scope: scope)
        }
        try check(deadline, scope: scope)
        let (registrationRevision, overflow) = revision.value.addingReportingOverflow(1)
        guard !overflow else { throw failure(.invariantViolation, scope: scope) }
        return try RecoveryOwnerAuthorityRegistration(id: UUID(), instanceID: UUID(), owner: owner,
            families: families, scopes: Set(partitions.map(\.scope)).union([scope]), partitions: partitions,
            operations: [.holdResolution], registrationRevision: registrationRevision, port: self)
    }

    private func pruneLeases() {
        let now = clock.now()
        leases = leases.filter { !$0.value.deadline.isExpired(at: now) }
        validatedLeases.formIntersection(leases.keys)
    }

    private func protectedData(_ file: ProtectedFileReference, deadline: MonotonicDeadline) async throws -> Data {
        try check(deadline, scope: file.scope)
        guard file.rootID == rootID, file.byteCount <= ConfigurationArtifactReadRequest.maximumCandidateBytes else {
            throw failure(.invalidInput, scope: file.scope)
        }
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: deadline)
        let result = try await files.files(.read(file, leaseDeadline: deadline), authorization: authorization)
        switch result.outcome {
        case .readLease(let lease):
            let buffer = ConfigurationCandidateBytes()
            try await files.withBorrowedFile(lease, authorization: authorization) { bytes in
                buffer.set(Data(bytes))
            }
            try check(deadline, scope: file.scope)
            guard let data = buffer.get(), UInt64(data.count) == file.byteCount else {
                throw failure(.integrityFailure, scope: file.scope)
            }
            return data
        case .partial(let failure), .unknown(let failure): throw failure
        default: throw failure(.integrityFailure, scope: file.scope)
        }
    }

    private func commit(
        _ plan: OwnerMutationPlan, expected: StoreRevision, observed: StoreRevision,
        references: [ProtectedFileReference], released: [ProtectedFileReference] = []
    ) async throws -> CommitReceipt {
        try check(plan.deadline, scope: plan.scope)
        guard (references + released).allSatisfy({ $0.rootID == rootID }) else {
            throw failure(.staleGeneration, scope: plan.scope)
        }
        let receipt = try await store.commitArtifactOwnerMutation(plan, expected: expected, observed: observed,
            fileStore: files, files: references, released: released)
        if case .unknown = receipt.disposition {
            let committed = await Task.detached { [store, schema] in
                try? await store.reconcileArtifactOwnerMutation(plan, expected: expected, schema: schema)
            }.value
            return committed ?? receipt
        }
        return receipt
    }

    private static func requireCommit(_ receipt: CommitReceipt) throws {
        switch receipt.disposition {
        case .committed: break
        case .unknown(let error): throw error
        }
    }

    private func check(_ deadline: MonotonicDeadline, scope: Scope) throws {
        if Task.isCancelled { throw failure(.cancelled, scope: scope) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, scope: scope) }
    }

    private func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
            code: code, phase: .acquiring, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none), scope: scope)
    }
}

extension ArtifactsRepository {
    /// The scoped writer revision used by the original acquisition adapter.
    @_spi(PrivateStore)
    public func acquisitionRevision(for input: AcquisitionSpec) async throws -> StoreRevision {
        try check(input.deadline, scope: input.scope)
        let revision = try await store.revision(for: input.scope, generations: input.generations)
        try check(input.deadline, scope: input.scope)
        return revision
    }

    /// Commits a new cache entry or returns the already owned original for the exact bytes.
    /// On reuse the separate candidate remains with its acquisition operation.
    @_spi(PrivateStore)
    public func rememberOriginal(_ artifact: ArtifactRef, file: ProtectedFileReference,
                                 request: OriginalPayloadRequest, expected: StoreRevision,
                                 batchID: UUID) async throws -> ArtifactRef {
        try request.validate(at: clock.now())
        guard artifact.id == request.artifactID, artifact.byteCount == request.byteCount,
              file.scope == request.scope, file.generations == request.generations,
              file.operation == request.operation, file.rootID == rootID else {
            throw failure(.staleGeneration, scope: request.scope)
        }
        let candidate = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        let current = try await store.revision(for: request.scope, generations: request.generations)
        guard current == expected else { throw failure(.staleGeneration, scope: request.scope) }
        if let existing = try await retainOriginal(request) {
            releaseOriginal(existing)
            return existing.lease.artifact
        }
        let receipt = try await publish(candidate, operation: request.operation, expected: expected,
                                        batchID: batchID, deadline: request.deadline)
        try Self.requireCommit(receipt)
        return artifact
    }

    public func retainOriginal(_ request: OriginalPayloadRequest) async throws -> OriginalPayloadLease? {
        try request.validate(at: clock.now())
        guard let prior = try await read(originalKey(request), scope: request.scope,
                                         generations: request.generations) else {
            try request.validate(at: clock.now())
            return nil
        }
        guard case .artifactOwnership(let record) = prior.historicalRecord,
              case .acquired(let artifact) = record.subject, record.file.rootID == rootID else {
            throw failure(.integrityFailure, scope: request.scope)
        }
        let now = clock.now()
        try request.validate(at: now)
        guard !record.retired else { return nil }
        guard artifact.id == request.artifactID, artifact.byteCount == request.byteCount else {
            throw failure(.conflictingIdentity, scope: request.scope)
        }
        pruneLeases()
        guard !retiringFiles.contains(record.file), originalLeases.count < ProtectedFileStore.maximumReadLeases else {
            throw failure(.unavailable, scope: request.scope)
        }
        let lease = try ArtifactLease(id: UUID(), artifact: artifact, operation: request.operation, scope: request.scope,
                                      generations: request.generations, deadline: request.deadline, issuedAt: now)
        let original = try OriginalPayloadLease(lease: lease, file: record.file)
        originalLeases[lease.id] = original
        do {
            try await files.verifyOriginal(record.file, request: request)
            let (confirmed, revision) = try await boundInput(artifact, scope: request.scope, generations: request.generations)
            try original.validate(for: request, at: clock.now())
            guard confirmed == record, revision == prior.recordRevision, originalLeases[lease.id] == original else {
                throw failure(.staleGeneration, scope: request.scope)
            }
            return original
        } catch {
            releaseOriginal(original)
            throw error
        }
    }

    public func releaseOriginal(_ original: OriginalPayloadLease) {
        // Expiry closes admission to new work. The exact borrower releases its hold
        // after any outstanding use has drained.
        if originalLeases[original.lease.id] == original {
            originalLeases.removeValue(forKey: original.lease.id)
        }
    }

    /// Withdraws a cache entry through the existing M08 writer. M17 recovery separately
    /// governs the physical bytes and any later reclaim accounting.
    @_spi(PrivateStore)
    public func retireOriginal(_ request: OriginalPayloadRequest, expected: StoreRevision, batchID: UUID) async throws -> CommitReceipt {
        try request.validate(at: clock.now())
        guard expected.scope == request.scope, expected.generations == request.generations,
              let prior = try await read(originalKey(request), scope: request.scope, generations: request.generations),
              case .artifactOwnership(let record) = prior.historicalRecord,
              case .acquired(let artifact) = record.subject, artifact.byteCount == request.byteCount else {
            throw failure(.staleGeneration, scope: request.scope)
        }
        return try await retire(record.key, operation: request.operation, expected: expected,
                                expectedRecordRevision: prior.recordRevision, batchID: batchID, deadline: request.deadline)
    }

    private func originalKey(_ request: OriginalPayloadRequest) -> StoreRecordKey {
        .artifactOwner(scope: request.scope, generations: request.generations, subject: .acquired(request.artifactID))
    }
}

private extension ProtectedFileStore {
    func verifyOriginal(_ file: ProtectedFileReference, request: OriginalPayloadRequest) async throws {
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: request.scope, requireLoaded: true) { admission in
            try verifyFileCommitments([file], owner: .artifacts, deadline: request.deadline,
                                      operation: request.operation, admission: admission)
        }
    }
}

/// Access is confined to the synchronous protected mapping callback and the receiving actor.
private final class ConfigurationCandidateBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func set(_ bytes: Data) { lock.withLock { value = bytes } }
    func get() -> Data? { lock.withLock { value } }
}
