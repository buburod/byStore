import Foundation
import CryptoKit
import ByStoreDomain

struct ProviderOwnerRow: Sendable {
    let state: ProviderStateSnapshot
    let scopeRevision: StoreRevision
    let rowRevision: UInt64
    let operation: OperationIdentity
    let fingerprint: String
}

struct ProviderOwnerSnapshot: Sendable {
    let revision: StoreRevision
    let rows: [ProviderOwnerRow]
    let bindings: [RecoveryBindingPayload]
    let issue: RecoveryInventoryIssue?
}

/// Readback is metadata. A persisted `ready` flag grants no current provider lease.
enum ProviderOwnerRead: Sendable {
    case absent
    case retained(ProviderStateSnapshot)
    case conflicting([ProviderStateSnapshot])
}

struct ProviderOwnerMutation: Sendable {
    fileprivate let plan: OwnerMutationPlan
    fileprivate let expectedRevision: StoreRevision
    fileprivate let observed: StoreRevision
    fileprivate let replacement: ProviderStateSnapshot?
    fileprivate let files: [ProtectedFileReference]
}

protocol ProviderVaultMetadataReading: Sendable {
    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?, limit: Int
    ) async throws -> ScopedVaultRecoveryMetadataPage
}

extension ScopedVault: ProviderVaultMetadataReading {}

/// M04's scoped ENT-04 repository. The existing M17 writer owns atomic publication
/// and the vault owns the protected bytes. This repository performs neither
/// authentication nor acquisition and never dispatches cleanup from a read.
actor AnisetteRepository: ResourceOwnerRecoveryPort, ADIResetStatePort {
    nonisolated let owner: ProtectedValueOwner = .anisette
    private let store: PrivateStore
    private let schema: StoreSchema
    private let clock: any MonotonicClock
    private let vault: any ProviderVaultMetadataReading
    private let files: ProtectedFileStore?
    static let maximumFileCommitments = 32
    // Same physical-census budget as ResourceRecoveryStore. This scan does not
    // broaden the amount of vault metadata an owner can read in one view.
    private static let maximumVaultRows = 4_096
    private struct Cursor {
        let value: RecoveryInventoryCursor
        let digest: CryptoKit.SHA256.Digest
    }

    private struct Attestation {
        let value: RecoveryInventoryAttestation
        let digest: CryptoKit.SHA256.Digest
    }

    private var cursors: [UUID: Cursor] = [:]
    private var attestations: [RecoveryInventoryQuery: Attestation] = [:]

    init(
        store: PrivateStore, schema: StoreSchema, clock: any MonotonicClock,
        vault: any ProviderVaultMetadataReading, files: ProtectedFileStore? = nil
    ) {
        self.store = store
        self.schema = schema
        self.clock = clock
        self.vault = vault
        self.files = files
    }

    func read(
        _ scope: ProviderScope, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderOwnerRead {
        let storage = try scope.protectedStorageScope()
        try scope.validate(operation: operation)
        try check(deadline, scope: storage, operation: operation)
        let snapshot = try await readOwnerSnapshot(scope: storage, operation: operation)
        try check(deadline, scope: storage, operation: operation)
        let rows = matching(scope, in: snapshot)
        if rows.count > 1 { return .conflicting(rows.map(\.state)) }
        guard snapshot.issue == nil else { throw Self.failure(.unavailable, scope: storage, operation: operation) }
        guard let row = rows.first else { return .absent }
        try row.state.validate(currentScope: scope)
        if schema.version >= PrivateStore.providerResetWriterSchemaVersion {
            let resets = try await store.providerResetRecords(scope: storage, schema: schema, expected: snapshot.revision)
            try check(deadline, scope: storage, operation: operation)
            guard !resets.contains(where: { $0.receipt == nil && $0.reservation.stateID == row.state.stateID }) else {
                throw Self.failure(.unavailable, scope: storage, operation: operation)
            }
        }
        return .retained(row.state)
    }

    /// Prepare a create or replacement against the exact logical provider key.
    /// New protected references must have current metadata in their original vault namespace.
    func prepare(
        _ state: ProviderStateSnapshot, replacing revision: ProviderStateRevision?,
        protectedFiles: [ProtectedFileReference]? = nil,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderOwnerMutation {
        let scope = try state.scope.protectedStorageScope()
        try state.scope.validate(operation: operation)
        try check(deadline, scope: scope, operation: operation)
        let snapshot = try await readOwnerSnapshot(scope: scope, operation: operation)
        let existing = try current(state.scope, in: snapshot, operation: operation)
        let (next, overflow) = (revision?.rawValue ?? 0).addingReportingOverflow(1)
        guard !overflow, state.revision.rawValue == next, existing?.state.revision == revision,
              existing.map({ prior in
                  prior.state.stateID == state.stateID && prior.scopeRevision.scope == scope
                      && prior.state.protectedGenerations == state.protectedGenerations
                      && prior.state.scope.revision.generation.rawValue <= state.scope.revision.generation.rawValue
              }) ?? true else {
            throw Self.failure(.staleGeneration, scope: scope, operation: operation)
        }

        let wanted = Self.references(state)
        guard Set(wanted.map(\.id)).count == wanted.count else {
            throw Self.failure(.invalidInput, scope: scope, operation: operation)
        }
        let existingFiles = existing.map { row in
            snapshot.bindings.compactMap { binding -> ProtectedFileReference? in
                guard binding.sourceRecordDigest == row.fingerprint,
                      binding.sourceRevision == row.rowRevision,
                      binding.operation == row.operation else { return nil }
                return binding.providerFile
            }
        } ?? []
        let requestedFiles = protectedFiles ?? existingFiles
        try validateCommitmentScope(requestedFiles, existing: existingFiles, state: state, operation: operation)
        // Never let a provisional or quarantined replacement relinquish current good data.
        if let prior = existing?.state, prior.provisioningStatus == .ready, state.provisioningStatus != .ready,
           !Set(Self.references(prior)).isSubset(of: wanted) || !Set(existingFiles).isSubset(of: requestedFiles) {
            throw Self.failure(.conflictingIdentity, scope: scope, operation: operation)
        }
        try await validateMaterial(state, using: snapshot, operation: operation, deadline: deadline)
        return try await prepared(.upsert(.provider(state)), generations: state.protectedGenerations,
                                  scope: scope, snapshot: snapshot, replacement: state, files: requestedFiles,
                                  operation: operation, deadline: deadline)
    }

    /// Remove empty provider metadata with the existing M17 tombstone/commit witness.
    /// A persisted physical binding or library commitment needs its separate owner reset.
    func prepareRemoval(
        _ scope: ProviderScope, revision: ProviderStateRevision,
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderOwnerMutation {
        let storage = try scope.protectedStorageScope()
        try scope.validate(operation: operation)
        try check(deadline, scope: storage, operation: operation)
        let snapshot = try await readOwnerSnapshot(scope: storage, operation: operation)
        guard let row = try current(scope, in: snapshot, operation: operation),
              row.state.scope == scope, row.state.revision == revision,
              row.scopeRevision.scope == storage else {
            throw Self.failure(.staleGeneration, scope: storage, operation: operation)
        }
        guard Self.references(row.state).isEmpty, row.state.libraryManifestDigest == nil,
              !snapshot.bindings.contains(where: { $0.sourceRecordDigest == row.fingerprint }) else {
            throw Self.failure(.conflictingIdentity, scope: storage, operation: operation)
        }
        return try await prepared(
            .remove(.provider(row.state.stateID), expectedRecordRevision: row.rowRevision),
            generations: row.state.protectedGenerations, scope: storage,
            snapshot: snapshot, replacement: nil, files: [], operation: operation, deadline: deadline
        )
    }

    func submit(_ mutation: ProviderOwnerMutation) async throws -> CommitReceipt {
        let plan = mutation.plan
        try check(plan.deadline, scope: plan.scope, operation: plan.operation)
        if let replacement = mutation.replacement, !Self.references(replacement).isEmpty {
            let snapshot = try await readOwnerSnapshot(scope: plan.scope, expected: mutation.observed, operation: plan.operation)
            try await validateMaterial(replacement, using: snapshot, operation: plan.operation, deadline: plan.deadline)
        }
        try check(plan.deadline, scope: plan.scope, operation: plan.operation)
        return try await store.commitProviderOwnerMutation(
            plan, expectedRevision: mutation.expectedRevision, observed: mutation.observed,
            files: mutation.files, fileStore: files
        )
    }

    /// Reconcile the original M17 commit identity, including after reopening the
    /// repository. A newer writer can supersede the proof but cannot imply success.
    func reconcile(_ mutation: ProviderOwnerMutation) async throws -> CommitReceipt? {
        try await readPrivateMetadata(scope: mutation.plan.scope, operation: mutation.plan.operation) { [store, schema] in
            try await store.reconcileProviderOwnerMutation(mutation.plan, expected: mutation.expectedRevision,
                                                           schema: schema, files: mutation.files)
        }
    }

    func readReset(_ request: ADIResetRequest) async throws -> ADIResetReadback {
        try request.validateIdentity()
        let scope = request.context.scope
        return try await readPrivateMetadata(scope: scope, operation: request.operation) { [store, schema] in
            let records = try await store.providerResetRecords(scope: scope, schema: schema)
            guard let record = records.first(where: { $0.reservation.request.operation.attemptID == request.operation.attemptID }) else {
                return .absent
            }
            guard record.reservation.request == request else { throw request.failure(.staleGeneration) }
            if let receipt = record.receipt { return .committed(receipt) }
            return .reserved(record.reservation)
        }
    }

    func reserveReset(_ request: ADIResetRequest, decisionID: DecisionID) async throws -> ADIResetReservation {
        try request.validateEffect(at: clock.now(), wallTime: Date())
        let scope = request.context.scope
        let observation = try await readOwnerSnapshot(scope: scope, operation: request.operation)
        guard let row = try current(request.provider, in: observation, operation: request.operation),
              row.state.protectedGenerations.account == request.context.generations.account,
              row.state.protectedGenerations.session == nil
                || row.state.protectedGenerations.session == request.context.generations.session else {
            throw request.failure(.staleGeneration)
        }
        let reservation = try ADIResetReservation(request: request, decisionID: decisionID, state: row.state)
        try request.validateEffect(at: clock.now(), wallTime: Date())
        try await store.reserveProviderReset(reservation, priorOperation: row.operation, providerFingerprint: row.fingerprint,
                                             in: schema, observed: observation.revision)
        return reservation
    }

    func publishReset(
        _ reservation: ADIResetReservation, drained: ADIResetDrain, settingsID: ConfigSnapshotID?
    ) async throws {
        let request = reservation.request
        let scope = request.context.scope
        try request.validateEffect(at: clock.now(), wallTime: Date())
        guard try await readReset(request) == .reserved(reservation) else {
            throw request.failure(.staleGeneration)
        }
        let observation = try await readOwnerSnapshot(scope: scope, operation: request.operation)
        guard let row = try current(request.provider, in: observation, operation: request.operation),
              row.state.stateID == reservation.stateID, row.state.scope == request.provider,
              row.state.revision == request.expectedStateRevision,
              row.state.protectedGenerations == reservation.protectedGenerations,
              row.state.adiIdentifierReference == reservation.referencedIdentifier,
              row.state.adiBlobReference == reservation.referencedADI,
              row.state.libraryManifestDigest == reservation.libraryManifestDigest else {
            throw request.failure(.staleGeneration)
        }

        let replacement = try reservation.nextState(drained: drained)
        let retainedFiles = observation.bindings.compactMap { binding -> ProtectedFileReference? in
            guard binding.sourceRecordDigest == row.fingerprint,
                  binding.sourceRevision == row.rowRevision, binding.operation == row.operation else { return nil }
            return binding.providerFile
        }
        let files = request.retention == .removeAllProviderState ? [] : retainedFiles
        try validateCommitmentScope(files, existing: retainedFiles, state: replacement, operation: request.operation)
        try await validateMaterial(replacement, using: observation, operation: request.operation, deadline: request.deadline)
        let mutation = try await prepared(.upsert(.provider(replacement)), generations: reservation.protectedGenerations,
            scope: scope, snapshot: observation, replacement: replacement, files: files,
            operation: request.operation, deadline: request.deadline)
        let receipt = try ADIResetReceipt(reservation: reservation, drained: drained, settingsID: settingsID,
                                          storeRevision: observation.revision.successor().value)
        try request.validateEffect(at: clock.now(), wallTime: Date())
        let delivered = try await store.commitProviderOwnerMutation(
            mutation.plan, expectedRevision: mutation.expectedRevision, observed: mutation.observed,
            files: mutation.files, fileStore: self.files, reset: receipt
        )
        if case .unknown(let failure) = delivered.disposition { throw failure }
    }

    func retireReset(_ receipt: ADIResetReceipt, deadline: MonotonicDeadline) async throws -> ADIRetirementReceipt {
        try receipt.validateIdentity()
        let request = receipt.reservation.request
        let scope = request.context.scope
        try check(deadline, scope: scope, operation: request.operation)
        let observation = try await readOwnerSnapshot(scope: scope, operation: request.operation)
        let records = try await store.providerResetRecords(scope: scope, schema: schema, expected: observation.revision)
        try check(deadline, scope: scope, operation: request.operation)
        guard let record = records.first(where: { $0.receipt == receipt }) else { throw request.failure(.staleGeneration) }
        if let applied = record.retiredRevision {
            return try ADIRetirementReceipt(reset: receipt, storeRevision: applied)
        }
        guard matchesRetirement(record, in: observation) else { throw request.failure(.userRejected) }
        return try await store.retireProviderReset(receipt, in: schema, observed: observation.revision, deadline: deadline)
    }

    private func matchesRetirement(_ record: ProviderResetStoreRecord, in observation: ProviderOwnerSnapshot) -> Bool {
        guard let receipt = record.receipt, observation.issue == nil,
              !observation.rows.contains(where: { !Set(Self.references($0.state)).isDisjoint(with: record.references) })
        else { return false }
        if record.retiredRevision != nil { return true }
        let prior = receipt.reservation
        guard let row = observation.rows.first(where: { $0.fingerprint == record.providerFingerprint }),
              row.state.stateID == prior.stateID, row.state.scope.stateKey == prior.request.provider.stateKey,
              row.state.revision.rawValue >= receipt.stateRevision.rawValue,
              row.state.scope.revision.generation.rawValue >= receipt.generation.rawValue else { return false }
        return prior.request.retention != .retainLastGoodADIUntilReplacement
            || (row.state.provisioningStatus == .ready
                && row.state.adiBlobReference != prior.referencedADI
                && row.state.revision.rawValue > receipt.stateRevision.rawValue)
    }

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, partition.family == .anisetteState else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let view = request.query.view
        let now = clock.now()
        try view.validate(at: now)
        cursors = cursors.filter { !$0.value.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let after = request.after, cursors[after.id]?.value != after {
            throw Self.failure(.staleGeneration, scope: partition.scope)
        }
        let snapshot = try await readOwnerSnapshot(scope: partition.scope, expected: view.revision)
        let observed: (resources: Set<RecoveryResource>, issue: RecoveryInventoryIssue?, epoch: String?)
        switch partition.storage {
        case .vault:
            observed = try await vaultEvidence(partition, snapshot: snapshot, deadline: view.deadline)
        case .files(let rootID):
            guard let files, snapshot.bindings.contains(where: { $0.identity.rootID == rootID }) else {
                return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
            }
            observed = try await fileEvidence(partition, rootID: rootID, snapshot: snapshot, view: view, files: files)
        }
        let revision = try await readPrivateMetadata(scope: partition.scope) { [store, schema] in
            try await store.recoveryStoreRevision(schema: schema)
        }
        guard revision == view.revision else {
            throw Self.failure(.staleGeneration, scope: partition.scope)
        }
        try view.validate(at: clock.now())
        var records: [RecoveryOwnerReference] = []
        var incomplete = snapshot.issue ?? observed.issue
        let rows = Dictionary(grouping: snapshot.rows, by: \.fingerprint)
        let observedByID = Dictionary(grouping: observed.resources, by: { $0.key.id })
        if Dictionary(grouping: snapshot.rows, by: { $0.state.scope.stateKey }).values.contains(where: { $0.count > 1 }) {
            incomplete = .conflicting
        }
        if snapshot.rows.contains(where: { $0.scopeRevision.scope != partition.scope }) {
            incomplete = incomplete ?? .unsupportedFamily
        }
        for binding in snapshot.bindings where bindingMatches(binding, partition: partition) {
            guard let matches = observedByID[binding.identity.resourceID], matches.count == 1,
                  let resource = matches.first, resource.generations == binding.identity.generations,
                  let matchingRows = rows[binding.sourceRecordDigest], matchingRows.count == 1,
                  let row = matchingRows.first else {
                incomplete = incomplete ?? .unknownOwner
                continue
            }
            guard row.scopeRevision.scope == partition.scope, binding.sourceRevision <= row.scopeRevision.value else {
                incomplete = incomplete ?? .conflicting
                continue
            }
            let current: Bool
            switch resource.reference {
            case .vault(let reference, let digest):
                guard digest == (try ScopedVault.recoveryNamespaceDigest(for: .provider(row.state.scope.stateKey))),
                      binding.namespaceMatches(digest) else {
                    incomplete = incomplete ?? .conflicting
                    continue
                }
                current = Self.references(row.state).contains(reference)
                if current, binding.sourceRevision != row.rowRevision || binding.operation != row.operation {
                    incomplete = incomplete ?? .corrupt
                    continue
                }
            case .file(let file):
                guard let committed = binding.providerFile else {
                    incomplete = incomplete ?? .unknownOwner
                    continue
                }
                guard committed == file else {
                    incomplete = incomplete ?? .conflicting
                    continue
                }
                current = binding.sourceRevision == row.rowRevision && binding.operation == row.operation
            }
            let source: RecoveryOwnerReference.Source = current ? .committed(.provider(row.state.stateID))
                : .retained(.provider(row.state.stateID))
            records.append(try RecoveryOwnerReference(resource: resource, holder: .anisette, source: source,
                committedRevision: StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
                    scope: partition.scope, generations: resource.generations, value: binding.sourceRevision)))
        }
        if partition.storage == .vault {
            let matched = Set(records.compactMap { record -> SecretRef? in
                guard case .vault(let reference, _) = record.resource.reference else { return nil }
                return reference
            })
            if snapshot.rows.contains(where: { row in
                Self.references(row.state).contains { !matched.contains($0) }
            }) {
                incomplete = incomplete ?? .unknownOwner
            }
        }
        let ordered = try Set(records).map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }
        let digest = CryptoKit.SHA256.hash(data: Data(
            (ordered.map(\.0) + [incomplete?.rawValue ?? "complete", observed.epoch ?? "unavailable"]).joined(separator: "\n").utf8
        ))
        return try page(request, ordered: ordered.map(\.1), revision: snapshot.revision.value, issue: incomplete, digest: digest)
    }

    /// Only a separate, durable M04 reset/retention outcome may release these
    /// references. An inventory acknowledgement and absence alone do not suffice.
    func approveCleanup(
        _ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        try check(deadline, scope: proposal.identity.resource.key.partition.scope)
        return .declined
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw Self.failure(.unavailable, scope: expected.identity.resource.key.partition.scope)
    }

    /// Only terminal reset evidence may resolve an original hold on an exact ADI
    /// reference. A retain decision also needs a committed replacement. M17 still
    /// owns actual hold resolution and physical cleanup.
    func authorizeHoldResolution(
        _ request: RecoveryHoldResolutionRequest
    ) async throws -> RecoveryHoldResolutionApproval {
        let partition = request.resource.key.partition
        let scope = partition.scope
        guard !Task.isCancelled else { throw Self.failure(.cancelled, scope: scope) }
        guard request.owner == .anisette, partition.family == .anisetteState,
              case .operation(let operation) = request.subject,
              case .vault(let reference, let namespaceDigest) = request.resource.reference,
              reference.owner == .anisette, reference.purpose == .providerState,
              reference.scope == scope, reference.generations == request.resource.generations,
              let logical = RecoveryPhysicalResourceIdentity.from(reference) else {
            throw Self.failure(.userRejected, scope: scope)
        }
        let physical = try RecoveryPhysicalResourceIdentity.from(request.resource)
        let observation = try await readOwnerSnapshot(scope: scope, expected: request.expectedStoreRevision,
                                                      operation: operation)
        let records = try await store.providerResetRecords(scope: scope, schema: schema, expected: observation.revision)
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope, operation: operation) }
        let matchingRecords = records.filter { record in
            record.references.contains(reference)
                && (operation == record.priorOperation || operation == record.reservation.request.operation)
        }
        guard !matchingRecords.isEmpty else { throw Self.failure(.unavailable, scope: scope, operation: operation) }
        let terminal = try matchingRecords.filter { record in
            guard matchesRetirement(record, in: observation),
                  namespaceDigest == (try ScopedVault.recoveryNamespaceDigest(
                    for: .provider(record.reservation.request.provider.stateKey))) else { return false }
            if record.retiredRevision != nil { return true }
            return observation.bindings.filter {
                ($0.identity == physical || $0.identity == logical) && $0.holder == .anisette
                    && $0.operation == operation && $0.sourceRecordDigest == record.providerFingerprint
                    && $0.namespaceMatches(namespaceDigest)
            }.count == 1
        }
        guard terminal.count == 1 else { throw Self.failure(.userRejected, scope: scope, operation: operation) }
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: .anisette)
    }

    private func prepared(
        _ mutation: OwnerStoreMutation, generations: ContextGenerations, scope: Scope, snapshot: ProviderOwnerSnapshot,
        replacement: ProviderStateSnapshot?, files: [ProtectedFileReference],
        operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> ProviderOwnerMutation {
        let (revision, observed) = try await readPrivateMetadata(scope: scope, operation: operation) { [store, schema] in
            let revision = try await store.revision(for: scope, generations: generations)
            let observed = try await store.recoveryStoreRevision(schema: schema)
            return (revision, observed)
        }
        try check(deadline, scope: scope, operation: operation)
        guard snapshot.revision == observed else { throw Self.failure(.staleGeneration, scope: scope, operation: operation) }
        let plan = try OwnerMutationPlan(id: UUID(), owner: .anisette, operation: operation, scope: scope,
            generations: generations, deadline: deadline, mutations: [mutation])
        return ProviderOwnerMutation(plan: plan, expectedRevision: revision, observed: observed, replacement: replacement,
                                     files: files)
    }

    private func validateCommitmentScope(
        _ requested: [ProtectedFileReference], existing: [ProtectedFileReference], state: ProviderStateSnapshot,
        operation: OperationIdentity
    ) throws {
        let scope = try state.scope.protectedStorageScope()
        guard requested.count <= Self.maximumFileCommitments, Set(requested.map(\.id)).count == requested.count else {
            throw Self.failure(.invalidInput, scope: scope, operation: operation)
        }
        guard requested.allSatisfy({ file in
            file.owner == .anisette && file.scope == scope && file.generations == state.protectedGenerations
                && file.revision == 2 && (file.operation == operation || existing.contains(file))
        }) else {
            throw Self.failure(.staleGeneration, scope: scope, operation: operation)
        }
    }

    private func bindingMatches(_ binding: RecoveryBindingPayload, partition: RecoveryPartition) -> Bool {
        switch partition.storage {
        case .vault: binding.identity.storage == .vault
        case .files(let rootID): binding.identity.storage == .files && binding.identity.rootID == rootID
        }
    }

    private func fileEvidence(
        _ partition: RecoveryPartition, rootID: UUID, snapshot: ProviderOwnerSnapshot,
        view: ResourceRecoveryView, files: ProtectedFileStore
    ) async throws -> (resources: Set<RecoveryResource>, issue: RecoveryInventoryIssue?, epoch: String?) {
        // This read has its own lifecycle. It cannot consume the recovery coordinator's
        // physical-storage cursor for the same owner view.
        let scan = try ResourceRecoveryView(id: UUID(), revision: view.revision, deadline: view.deadline)
        let query = try RecoveryInventoryQuery(view: scan, target: .storage(partition))
        let identities = snapshot.bindings.map(\.identity).filter { $0.rootID == rootID }
        var resources = Set<RecoveryResource>()
        var cursor: RecoveryInventoryCursor?
        do {
            for _ in 0..<(ProtectedFileStore.maximumRecoveryInventoryEntries / RecoveryInventoryPage<RecoveryStorageEntry>.capacity) {
                try check(view.deadline, scope: partition.scope)
                let page = try await files.recoveryStorageInventoryPage(
                    RecoveryInventoryRequest(query: query, after: cursor), registeredBindings: identities
                )
                for entry in page.entries where entry.state == .promoted && entry.generation == .current {
                    resources.insert(entry.resource)
                }
                switch page.end {
                case .next(let next):
                    cursor = next
                case .complete(let attestation):
                    await files.endRecoveryInventory(scan)
                    return (resources, nil, String(attestation.inventoryRevision))
                case .incomplete(let issue):
                    await files.endRecoveryInventory(scan)
                    return (resources, issue, nil)
                }
            }
        } catch {
            await files.endRecoveryInventory(scan)
            if let failure = error as? Failure { throw failure }
            throw Self.failure(.unavailable, scope: partition.scope)
        }
        await files.endRecoveryInventory(scan)
        return (resources, .partial, nil)
    }

    private func validateMaterial(
        _ state: ProviderStateSnapshot, using snapshot: ProviderOwnerSnapshot, operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws {
        let wanted = Self.references(state)
        guard !wanted.isEmpty else { return }
        let scope = try state.scope.protectedStorageScope()
        let partition = try RecoveryPartition(family: .anisetteState, scope: scope, storage: .vault)
        let evidence = try await vaultEvidence(partition, snapshot: snapshot, deadline: deadline)
        let digest = try ScopedVault.recoveryNamespaceDigest(for: .provider(state.scope.stateKey))
        for reference in wanted {
            let resource = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
            guard evidence.resources.contains(resource) else {
                throw Self.failure(.unavailable, scope: scope, operation: operation)
            }
        }
    }

    private func current(
        _ scope: ProviderScope, in snapshot: ProviderOwnerSnapshot, operation: OperationIdentity
    ) throws -> ProviderOwnerRow? {
        let rows = matching(scope, in: snapshot)
        let storage = try scope.protectedStorageScope()
        guard rows.count <= 1 else { throw Self.failure(.conflictingIdentity, scope: storage, operation: operation) }
        guard snapshot.issue == nil else { throw Self.failure(.unavailable, scope: storage, operation: operation) }
        return rows.first
    }

    private func matching(_ scope: ProviderScope, in snapshot: ProviderOwnerSnapshot) -> [ProviderOwnerRow] {
        snapshot.rows.filter { $0.state.scope.stateKey == scope.stateKey }
    }

    private func vaultEvidence(
        _ partition: RecoveryPartition, snapshot: ProviderOwnerSnapshot, deadline: MonotonicDeadline
    ) async throws -> (resources: Set<RecoveryResource>, issue: RecoveryInventoryIssue?, epoch: String?) {
        var cursor: String?
        var observed: ScopedVaultRecoveryMetadataPage?
        var resources = Set<RecoveryResource>()
        var physicalIDs = Set<UUID>()
        var issue: RecoveryInventoryIssue?
        let identities = snapshot.bindings.map(\.identity)
        let capacity = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        for _ in 0..<(Self.maximumVaultRows / capacity) {
            try check(deadline, scope: partition.scope)
            let page = try await readPrivateMetadata(scope: partition.scope) { [vault, cursor] in
                try await vault.recoveryMetadataInventoryPage(partition: partition, registeredBindings: identities,
                                                              afterAccount: cursor, limit: capacity)
            }
            try check(deadline, scope: partition.scope)
            guard page.revision > 0 else { return ([], page.issue ?? .unavailable, nil) }
            guard page.scannedCount <= UInt64(capacity), page.entries.count <= capacity,
                  page.entries.allSatisfy({ $0.resource.key.partition == partition }) else {
                return ([], .corrupt, nil)
            }
            if let prior = observed {
                guard prior.revision == page.revision, prior.metadataEpoch == page.metadataEpoch,
                      prior.protectionEpoch == page.protectionEpoch, prior.leaseEpoch == page.leaseEpoch else {
                    return ([], .stale, nil)
                }
            }
            switch page.issue {
            case .none, .unknownOwner:
                // A just-staged item may not have an M17 owner binding yet.
                // Its verified namespace is useful for admission, never cleanup.
                break
            case .some(let failure):
                return ([], failure, nil)
            }
            issue = issue ?? page.issue
            for entry in page.entries {
                guard physicalIDs.insert(entry.resource.key.id).inserted else { return ([], .conflicting, nil) }
                resources.insert(entry.resource)
            }
            guard let next = page.nextAccount else {
                let epoch = [page.revision, page.metadataEpoch, page.protectionEpoch, page.leaseEpoch].map(String.init)
                return (resources, issue, epoch.joined(separator: "/"))
            }
            if let cursor, next <= cursor { return ([], .stale, nil) }
            cursor = next
            observed = page
        }
        return ([], .partial, nil)
    }

    private func page(
        _ request: RecoveryInventoryRequest, ordered: [RecoveryOwnerReference], revision: UInt64,
        issue: RecoveryInventoryIssue?, digest: CryptoKit.SHA256.Digest
    ) throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        let start = request.after?.scannedCount ?? 0
        guard start <= UInt64(ordered.count) else { throw Self.failure(.staleGeneration, scope: request.query.view.revision.scope) }
        if let after = request.after, cursors[after.id]?.digest != digest {
            throw Self.failure(.staleGeneration, scope: request.query.view.revision.scope)
        }
        let stop = min(ordered.count, Int(start) + RecoveryInventoryPage<RecoveryOwnerReference>.capacity)
        let entries = Array(ordered[Int(start)..<stop])
        let end: RecoveryInventoryPageEnd
        if stop < ordered.count {
            if let prior = cursors.values.first(where: {
                $0.value.query == request.query && $0.value.scannedCount == UInt64(stop) && $0.digest == digest
            }) {
                end = .next(prior.value)
            } else if cursors.count < PrivateStore.maximumConfigurationRows {
                let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: UInt64(stop),
                                                         inventoryRevision: revision)
                cursors[cursor.id] = Cursor(value: cursor, digest: digest)
                end = .next(cursor)
            } else {
                end = .incomplete(.partial)
            }
        } else if let issue {
            end = .incomplete(issue)
        } else if let prior = attestations[request.query], prior.digest == digest {
            end = .complete(prior.value)
        } else if attestations.count < PrivateStore.maximumConfigurationRows {
            let attestation = RecoveryInventoryAttestation(id: UUID(), query: request.query,
                                                           inventoryRevision: revision, scannedCount: UInt64(stop))
            attestations[request.query] = Attestation(value: attestation, digest: digest)
            end = .complete(attestation)
        } else {
            end = .incomplete(.partial)
        }
        return try RecoveryInventoryPage(request: request, entries: entries, end: end)
    }

    private func readOwnerSnapshot(
        scope: Scope, expected: StoreRevision? = nil, operation: OperationIdentity? = nil
    ) async throws -> ProviderOwnerSnapshot {
        try await readPrivateMetadata(scope: scope, operation: operation) { [store, schema] in
            try await store.providerOwnerSnapshot(scope: scope, schema: schema, expected: expected)
        }
    }

    private func readPrivateMetadata<Value: Sendable>(
        scope: Scope, operation: OperationIdentity? = nil, _ body: @Sendable () async throws -> Value
    ) async throws -> Value {
        do {
            return try await body()
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw Self.failure(.cancelled, scope: scope, operation: operation)
        } catch {
            // Foundation/database diagnostics can contain paths and private identifiers.
            throw Self.failure(.unavailable, scope: scope, operation: operation)
        }
    }

    private func check(_ deadline: MonotonicDeadline, scope: Scope, operation: OperationIdentity? = nil) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope, operation: operation) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, scope: scope, operation: operation) }
    }

    private static func references(_ state: ProviderStateSnapshot) -> [SecretRef] {
        [state.adiIdentifierReference, state.adiBlobReference].compactMap { $0 }
    }

    private static func failure(_ code: FailureCode, scope: Scope, operation: OperationIdentity? = nil) -> Failure {
        let interrupted = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: FailureClassification(domain: interrupted ? .cancellation : .persistence,
            code: code, phase: .validating, retry: code == .staleGeneration ? .newAttempt : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
    }
}

private extension RecoveryBindingPayload {
    func namespaceMatches(_ expected: ByStoreDomain.SHA256Digest) -> Bool {
        identity.namespaceDigest.map { $0 == expected.hex } ?? true
    }
}
