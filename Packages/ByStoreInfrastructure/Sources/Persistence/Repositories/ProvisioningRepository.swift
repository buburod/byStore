@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M07's persistent profile and draft-authorization boundary. M17 owns all file and writer
/// mechanics. Signing, Portal effects, live sessions and device installation stay outside it.
public actor ProvisioningRepository: ResourceOwnerRecoveryPort {
    public struct HistoricalProfile: Hashable, Sendable, CustomDebugStringConvertible {
        public let profile: ProvisioningProfile
        public let file: ProtectedFileReference
        public let retired: Bool
        public let recordRevision: UInt64
        public var debugDescription: String { "ProvisioningRepository.HistoricalProfile(<redacted>)" }
    }

    public struct HistoricalDraft: Hashable, Sendable, CustomDebugStringConvertible {
        public let profiles: ProfileSet
        public let hasExactFileBindings: Bool
        public let recordRevision: UInt64
        public var debugDescription: String { "ProvisioningRepository.HistoricalDraft(<redacted>)" }
    }

    public nonisolated var owner: ProtectedValueOwner { .provisioning }
    private let store: PrivateStore
    private let schema: StoreSchema
    private let files: ProtectedFileStore
    private let rootID: UUID
    private let clock: any MonotonicClock
    private let wallNow: @Sendable () -> Date
    private var cursors: [UUID: RecoveryInventoryCursor] = [:]
    private var attestations: [RecoveryInventoryQuery: RecoveryInventoryAttestation] = [:]

    public init(store: PrivateStore, schema: StoreSchema, files: ProtectedFileStore, rootID: UUID,
                clock: any MonotonicClock = ProtectedFileSystemClock(),
                wallNow: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.schema = schema
        self.files = files
        self.rootID = rootID
        self.clock = clock
        self.wallNow = wallNow
    }

    public func retain(
        _ candidate: ProfileCandidate, file: ProtectedFileReference, batchID: UUID,
        expected: StoreRevision, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        let scope = candidate.scope
        try check(deadline, scope: scope.scope, operation: candidate.operation)
        try candidate.validateForAssignment(to: candidate.target, scope: scope, at: wallNow())
        guard file.rootID == rootID, file.operation == candidate.operation else {
            throw failure(.staleGeneration, scope: scope.scope, operation: candidate.operation)
        }
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let now = wallNow()
        try candidate.validateForAssignment(to: candidate.target, scope: scope, at: now)
        guard candidate.profile.createdAt <= now else {
            throw failure(.userRejected, scope: scope.scope, operation: candidate.operation)
        }
        let record = try ProvisioningProfileRecord(profile: candidate.profile, file: file)
        let batch = try OwnerMutationPlan(id: batchID, owner: .provisioning, operation: candidate.operation,
            scope: scope.scope, generations: scope.generations, deadline: deadline, mutations: [.upsert(.provisioningProfile(record))])
        return try await commit(batch, expected: expected, observed: observed, references: [file],
            retiring: false, validUntil: candidate.profile.expiresAt)
    }

    /// Validate every draft target and publish all exact CMS bindings in the same writer batch.
    /// Reuse an existing file only with its original identity and protected incarnation.
    public func save(
        _ profiles: ProfileSet, against plan: BundleAuthorizationPlan, protectedFiles: [ProtectedFileReference],
        batchID: UUID, expected: StoreRevision
    ) async throws -> CommitReceipt {
        let context = plan.scope
        try check(plan.deadline, scope: context.scope, operation: plan.operation)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        try check(plan.deadline, scope: context.scope, operation: plan.operation)
        let evaluated = try ProfileValidation.evaluate(profiles, against: plan, at: wallNow())
        guard evaluated.isAuthorized, protectedFiles.allSatisfy({ $0.rootID == rootID }) else {
            throw failure(.userRejected, scope: context.scope, operation: plan.operation)
        }
        let targets = plan.targets.map { ProvisioningAuthorizationRecord.Target(path: $0.path, effectiveID: $0.effectiveBundleID) }
        let draft = try ProvisioningAuthorizationRecord(profiles: profiles, targets: targets, files: protectedFiles)
        let assignments = Dictionary(grouping: profiles.assignments.map(\.profile), by: \.profileID)
        var records: [OwnerStoreMutation] = []
        for file in draft.files {
            guard let matches = assignments[ProfileID(digest: file.digest)], let profile = matches.first,
                  matches.allSatisfy({ $0 == profile }) else {
                throw failure(.conflictingIdentity, scope: context.scope, operation: plan.operation)
            }
            records.append(.upsert(.provisioningProfile(try ProvisioningProfileRecord(profile: profile, file: file))))
        }
        records.append(.upsert(.provisioningAuthorization(draft)))
        let batch = try OwnerMutationPlan(id: batchID, owner: .provisioning, operation: plan.operation,
            scope: context.scope, generations: context.generations, deadline: plan.deadline, mutations: records)
        let expiry = draft.profiles.assignments.map { $0.profile.expiresAt }.min()
        let validity = plan.identityReport.certificate.validity.notAfter
        return try await commit(batch, expected: expected, observed: observed, references: draft.files,
            retiring: false, validUntil: min(validity, expiry ?? validity))
    }

    public func historicalProfile(_ profile: ProfileID, scope: AccountTeamScope, deadline: MonotonicDeadline) async throws -> HistoricalProfile? {
        try check(deadline, scope: scope.scope)
        let key = StoreRecordKey.provisioningProfile(scope: scope.scope, generations: scope.generations, profile: profile)
        let result = try await store.readHistorical(owner: .provisioning, key: key, scope: scope.scope, generations: scope.generations)
        try check(deadline, scope: scope.scope)
        guard let result else { return nil }
        guard case .provisioningProfile(let record) = result.historicalRecord, !result.quarantined else {
            throw failure(.integrityFailure, scope: scope.scope)
        }
        return HistoricalProfile(profile: record.profile, file: record.file, retired: record.retired, recordRevision: result.recordRevision)
    }

    public func historicalDraft(_ operation: OperationIdentity, revision: UInt64, scope: AccountTeamScope,
                                deadline: MonotonicDeadline) async throws -> HistoricalDraft? {
        try check(deadline, scope: scope.scope, operation: operation)
        let key = StoreRecordKey.profileSet(operation: operation, revision: revision)
        let result = try await store.readHistorical(owner: .provisioning, key: key, scope: scope.scope, generations: scope.generations)
        try check(deadline, scope: scope.scope, operation: operation)
        guard let result else { return nil }
        guard !result.quarantined else { throw failure(.unavailable, scope: scope.scope, operation: operation) }
        switch result.historicalRecord {
        case .provisioningAuthorization(let row):
            return HistoricalDraft(profiles: row.profiles, hasExactFileBindings: true, recordRevision: result.recordRevision)
        case .profileSet(let legacy):
            return HistoricalDraft(profiles: legacy, hasExactFileBindings: false, recordRevision: result.recordRevision)
        default:
            throw failure(.integrityFailure, scope: scope.scope, operation: operation)
        }
    }

    /// Delete an unassigned profile from active use while retaining its private tombstone.
    public func retireProfile(
        _ profile: ProfileID, scope: AccountTeamScope, operation: OperationIdentity, batchID: UUID,
        expectedRecordRevision: UInt64, expected: StoreRevision, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try check(deadline, scope: scope.scope, operation: operation)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        guard let prior = try await historicalProfile(profile, scope: scope, deadline: deadline),
              prior.recordRevision == expectedRecordRevision, !prior.retired else {
            throw failure(.staleGeneration, scope: scope.scope, operation: operation)
        }
        let record = try ProvisioningProfileRecord(profile: prior.profile, file: prior.file, retired: true)
        let batch = try OwnerMutationPlan(id: batchID, owner: .provisioning, operation: operation,
            scope: scope.scope, generations: scope.generations, deadline: deadline, mutations: [.upsert(.provisioningProfile(record))])
        return try await commit(batch, expected: expected, observed: observed, references: [prior.file], retiring: true)
    }

    /// Release a draft's owner reference. A journal or event hold must first be reconciled by
    /// its own authority. This never removes the corresponding protected profile file.
    public func releaseDraft(
        _ draft: OperationIdentity, revision: UInt64, scope: AccountTeamScope, operation: OperationIdentity,
        batchID: UUID, expectedRecordRevision: UInt64, expected: StoreRevision, deadline: MonotonicDeadline
    ) async throws -> CommitReceipt {
        try check(deadline, scope: scope.scope, operation: operation)
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let key = StoreRecordKey.profileSet(operation: draft, revision: revision)
        guard let prior = try await store.readHistorical(owner: .provisioning, key: key,
                  scope: scope.scope, generations: scope.generations), !prior.quarantined,
              prior.recordRevision == expectedRecordRevision,
              case .provisioningAuthorization(let record) = prior.historicalRecord else {
            throw failure(.staleGeneration, scope: scope.scope, operation: operation)
        }
        let batch = try OwnerMutationPlan(id: batchID, owner: .provisioning, operation: operation,
            scope: scope.scope, generations: scope.generations, deadline: deadline,
            mutations: [.remove(key, expectedRecordRevision: expectedRecordRevision)])
        return try await commit(batch, expected: expected, observed: observed, references: record.files, retiring: true)
    }

    public func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, partition.family == .provisioningFiles,
              partition.storage == .files(rootID: rootID), schema.version >= PrivateStore.provisioningWriterSchemaVersion else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let now = clock.now()
        try request.query.view.validate(at: now)
        cursors = cursors.filter { !$0.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let after = request.after, cursors[after.id] != after {
            throw failure(.staleGeneration, scope: partition.scope)
        }
        let view = request.query.view
        let snapshot = try await store.provisioningRecoverySnapshot(partition: partition, view: view, schema: schema)
        try view.validate(at: clock.now())
        // The exact initial M17 view has revision zero; owner attestations start at one.
        let inventoryRevision = max(1, view.revision.value)
        let ordered = try snapshot.references.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let scanned = request.after?.scannedCount ?? 0
        guard scanned <= UInt64(ordered.count) else { throw failure(.staleGeneration, scope: partition.scope) }
        let start = Int(scanned)
        let end = min(start + RecoveryInventoryPage<RecoveryOwnerReference>.capacity, ordered.count)
        let entries = Array(ordered[start..<end])
        if let issue = snapshot.issue {
            return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(issue))
        }
        if end < ordered.count {
            if let existing = cursors.values.first(where: { $0.query == request.query && $0.scannedCount == UInt64(end) }) {
                return try RecoveryInventoryPage(request: request, entries: entries, end: .next(existing))
            }
            guard cursors.count < PrivateStore.maximumConfigurationRows else {
                return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(.partial))
            }
            let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: UInt64(end),
                                                     inventoryRevision: inventoryRevision)
            cursors[cursor.id] = cursor
            return try RecoveryInventoryPage(request: request, entries: entries, end: .next(cursor))
        }
        let attestation: RecoveryInventoryAttestation
        if let existing = attestations[request.query] {
            attestation = existing
        } else {
            guard attestations.count < PrivateStore.maximumConfigurationRows else {
                return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(.partial))
            }
            attestation = RecoveryInventoryAttestation(id: UUID(), query: request.query, inventoryRevision: inventoryRevision,
                                                       scannedCount: UInt64(end))
            attestations[request.query] = attestation
        }
        return try RecoveryInventoryPage(request: request, entries: entries, end: .complete(attestation))
    }

    public func approveCleanup(
        _ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        try check(deadline, scope: proposal.identity.resource.key.partition.scope, operation: proposal.identity.operation)
        // An inventory or a retained tombstone supplies no destructive cleanup authority.
        return .declined
    }

    public func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw failure(.unavailable, scope: expected.identity.resource.key.partition.scope, operation: expected.identity.operation)
    }

    private func commit(
        _ batch: OwnerMutationPlan, expected: StoreRevision, observed: StoreRevision,
        references: [ProtectedFileReference], retiring: Bool, validUntil: Date? = nil
    ) async throws -> CommitReceipt {
        try batch.validate(expectedRevision: expected, at: clock.now())
        guard references.allSatisfy({ $0.rootID == rootID }) else {
            throw failure(.staleGeneration, scope: batch.scope, operation: batch.operation)
        }
        let receipt = try await store.commitProvisioningOwnerMutation(batch, expected: expected, observed: observed,
            files: references, fileStore: files, retiring: retiring, validUntil: validUntil, wallNow: wallNow)
        if case .unknown = receipt.disposition {
            // Read the exact ledger for a possibly completed save. Never submit that batch again.
            let confirmed = await Task.detached { [store, schema] in
                try? await store.reconcileProvisioningOwnerMutation(batch, expected: expected, schema: schema)
            }.value
            return confirmed ?? receipt
        }
        return receipt
    }

    private func check(_ deadline: MonotonicDeadline, scope: Scope, operation: OperationIdentity? = nil) throws {
        if Task.isCancelled { throw failure(.cancelled, scope: scope, operation: operation) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: scope, operation: operation) }
    }

    private func failure(_ code: FailureCode, scope: Scope, operation: OperationIdentity? = nil) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
            code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
    }
}
