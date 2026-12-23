import ByStoreDomain
import Foundation

private struct AccountGenerationAuthority: ConfigurationGenerationOwnerAuthority {
    let store: PrivateStore
    let registration: ConfigurationGenerationRegistration

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        guard intent.registration.authorityID == registration.authorityID,
              intent.registration.owner == .accounts else { return .unavailable }
        return try await store.accountGenerationReadback(intent)
    }
}

/// M03's owner boundary. The store is the existing M17 writer and no durable
/// observation is accepted as a live credential or a session lease.
actor AccountsRepository: ResourceOwnerRecoveryPort {
    nonisolated let owner: ProtectedValueOwner = .accounts
    private let store: PrivateStore
    private let schema: StoreSchema
    private let clock: any MonotonicClock
    private let registration: ConfigurationGenerationRegistration
    private var registrationToken: UUID?
    private var ownerWriteInProgress = false
    private var unresolvedWrite: OperationIdentity?
    private var liveSessions: [AccountID: LiveSession] = [:]
    private var handoffCount = 0
    private var inventoryCursors: [UUID: RecoveryInventoryCursor] = [:]
    private var inventoryAttestations: [RecoveryInventoryQuery: RecoveryInventoryAttestation] = [:]

    private struct LiveSession: Sendable {
        let scope: AccountTeamScope
        let record: AuthenticationSessionRecord
        let deadline: MonotonicDeadline
        var leases: [ApplePurpose: SessionLease] = [:]
    }

    init(store: PrivateStore, schema: StoreSchema, clock: any MonotonicClock, instance: UUID = UUID()) {
        self.store = store
        self.schema = schema
        self.clock = clock
        registration = ConfigurationGenerationRegistration(owner: .accounts, authorityID: schema.id.rawValue, instanceID: instance)
    }

    var applicationRegistration: ApplicationGenerationOwnerRegistration {
        ApplicationGenerationOwnerRegistration(authority: AccountGenerationAuthority(store: store, registration: registration))
    }

    func account(_ reference: AccountReference, scope: AccountTeamScope) async throws -> AccountRecord? {
        guard scope.accountID == reference.accountID, scope.generations.account == reference.generation else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
        let row = try await store.readHistorical(
            owner: .accounts, key: .account(reference.accountID), scope: scope.scope, generations: scope.generations
        )
        guard let row else { return nil }
        guard case .account(let value) = row.historicalRecord,
              value.reference == reference else { throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope) }
        guard value.verifiedIdentity != nil, value.status != .unverified else { return nil }
        return value
    }

    func restore(_ reference: SessionReference, scope: AccountTeamScope) async throws -> SessionStatus {
        guard scope.accountID == reference.accountID, scope.generations.session == reference.sessionGeneration,
              scope.generations.account == reference.accountGeneration else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
        let row = try await store.readHistorical(
            owner: .accounts, key: .session(reference.sessionID), scope: scope.scope, generations: scope.generations
        )
        guard let row else { return .invalidated(reference) }
        guard case .session(let record) = row.historicalRecord, record.reference == reference else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
        if case .known(let expiry) = record.expiryEvidence, expiry <= Date() { return .expired(reference) }
        return .storedUnverified(reference)
    }

    /// The authoritative authenticator must produce the session during this call.
    /// No API installs a stored descriptor or an old CAS receipt as live authority.
    func commitAuthenticatedSession(
        _ plan: OwnerMutationPlan, expectedRevision: StoreRevision, proposed: ConfigurationGenerationOwnerState,
        scope: AccountTeamScope, authenticate: @Sendable () async throws -> AuthenticationSessionRecord
    ) async throws -> ConfigurationGenerationReceipt {
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        let record = try await authenticate()
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        guard scope.scope == proposed.scope, scope.generations == proposed.generations,
              record.reference.accountID == scope.accountID,
              record.reference.accountGeneration == scope.generations.account,
              record.reference.sessionGeneration == scope.generations.session,
              plan.mutations.contains(.upsert(.session(record))),
              Self.hasUnexpiredEvidence(record) else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
        }
        let receipt = try await commit(plan, expectedRevision: expectedRevision, proposed: proposed)
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        guard !ownerWriteInProgress, unresolvedWrite == nil, handoffCount == 0,
              checkpoint.state.pending == nil,
              checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts }) == receipt,
              receipt.ownerCommit != nil else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
        }
        liveSessions[scope.accountID] = LiveSession(scope: scope, record: record, deadline: plan.deadline)
        return receipt
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) throws -> SessionLease {
        guard !ownerWriteInProgress, unresolvedWrite == nil, var session = liveSessions[scope.accountID], session.scope == scope else {
            throw AccountRepositoryFailure.make(.unavailable, scope: scope.scope)
        }
        try check(session.deadline, scope: scope.scope)
        guard Self.hasUnexpiredEvidence(session.record) else {
            throw AccountRepositoryFailure.make(.deadlineExceeded, scope: scope.scope)
        }
        if let lease = session.leases[purpose] { return lease }
        let lease = try SessionLease(
            leaseID: UUID(), reference: session.record.reference, scope: scope, purpose: purpose,
            credentialReference: session.record.credentialReference, deadline: session.deadline, issuedAt: clock.now()
        )
        session.leases[purpose] = lease
        liveSessions[scope.accountID] = session
        return lease
    }

    /// M05/M06 acquire this owner fence before the M17 writer and keep it through
    /// synchronous handoff only. Transport callbacks run outside both fences.
    func withCurrentPortalAuthority<Result: Sendable>(
        signing: SessionLease, portal: SessionLease,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        try requireLease(signing, purpose: .signingIdentity, scope: signing.scope)
        try requireLease(portal, purpose: .portalMutation, scope: signing.scope)
        guard signing.leaseID != portal.leaseID else { throw AccountRepositoryFailure.make(.userRejected, scope: signing.scope.scope) }
        handoffCount += 1
        defer { handoffCount -= 1 }
        return try await body()
    }

    func withCurrentSigningAuthority<Result: Sendable>(
        _ session: SessionLease, _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        try requireLease(session, purpose: .signingIdentity, scope: session.scope)
        handoffCount += 1
        defer { handoffCount -= 1 }
        return try await body()
    }

    func commit(_ plan: OwnerMutationPlan, expectedRevision: StoreRevision,
                proposed: ConfigurationGenerationOwnerState) async throws -> ConfigurationGenerationReceipt {
        guard plan.owner == .accounts, plan.scope == proposed.scope, plan.generations == proposed.generations,
              plan.mutations.allSatisfy(Self.allowsMutation) else {
            throw AccountRepositoryFailure.make(.userRejected, operation: plan.operation, scope: plan.scope)
        }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        return try await publish(.ownerChanges(plan), expected: expectedRevision, proposed: proposed,
                                 checkpoint: checkpoint, deadline: plan.deadline, accountImport: nil)
    }

    /// The M12 coordinator brings exact M04/M06 approvals and the verified result
    /// of the M03 adapter to this owner CAS. It cannot publish the writer batch itself.
    func promoteImportedAccount(
        _ transfer: TransferPromotion, admission: AccountImportAdmission,
        expected: StoreRevision, checkpoint: ConfigurationGenerationCheckpoint
    ) async throws -> ConfigurationGenerationReceipt {
        let priorRevision = checkpoint.committedReceipts.first {
            $0.intent.registration.owner == .accounts
        }?.intent.proposed.ownerRevision ?? 0
        let (ownerRevision, overflow) = priorRevision.addingReportingOverflow(1)
        guard !overflow else { throw AccountRepositoryFailure.make(.invariantViolation, scope: transfer.destinationScope) }
        let proposed = ConfigurationGenerationOwnerState(scope: transfer.destinationScope,
            generations: transfer.destinationGenerations, ownerRevision: ownerRevision)
        return try await publish(.transfer(transfer), expected: expected, proposed: proposed,
                                 checkpoint: checkpoint, deadline: admission.deadline, accountImport: admission)
    }

    func authenticatePending(
        _ request: PendingAccountAuthenticationRequest,
        decisions: any DecisionPort,
        using authenticate: @Sendable (PendingAccountAuthenticationRequest, any DecisionPort) async throws -> PendingAccountAuthentication
    ) async throws -> PendingAccountAuthentication {
        try check(request.deadline, operation: request.candidate.operation, scope: request.candidate.scope)
        let proof = try await authenticate(request, decisions)
        try check(proof.deadline, operation: request.candidate.operation, scope: request.candidate.scope)
        guard proof.requestID == request.id, proof.candidate == request.candidate,
              proof.provider == request.provider, proof.deadline.instant <= request.deadline.instant,
              request.candidate.matchesDestination(proof.scope),
              proof.memberships.allSatisfy({ $0.reference.accountTeam.accountID == proof.scope.accountID }) else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: request.candidate.operation, scope: request.candidate.scope)
        }
        return proof
    }

    func reconcile(_ operation: OperationIdentity) async throws -> ConfigurationGenerationReceipt {
        guard !ownerWriteInProgress, handoffCount == 0 else {
            throw AccountRepositoryFailure.make(.unavailable, operation: operation)
        }
        ownerWriteInProgress = true
        defer { ownerWriteInProgress = false }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let pending = checkpoint.state.pending?.intent
        let committed = checkpoint.committedReceipts.first { $0.intent.mutationOperation == operation }?.intent
        guard let intent = pending?.mutationOperation == operation ? pending : committed,
              intent.registration.owner == .accounts else {
            throw AccountRepositoryFailure.make(.unavailable, operation: operation)
        }
        let receipt = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: try await register())
        if unresolvedWrite == operation {
            if receipt.ownerCommit != nil { retireSessions(for: intent) }
            unresolvedWrite = nil
        }
        return receipt
    }

    private func publish(
        _ batch: OwnerMutationBatch, expected: StoreRevision, proposed: ConfigurationGenerationOwnerState,
        checkpoint: ConfigurationGenerationCheckpoint, deadline: MonotonicDeadline, accountImport: AccountImportAdmission?
    ) async throws -> ConfigurationGenerationReceipt {
        guard !ownerWriteInProgress, unresolvedWrite == nil, handoffCount == 0, checkpoint.state.pending == nil else {
            throw AccountRepositoryFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        ownerWriteInProgress = true
        defer { ownerWriteInProgress = false }
        let previous = try checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts }?.intent.proposed
            ?? ConfigurationGenerationOwnerState(scope: Scope(installationID: batch.scope.installationID),
                                                generations: ContextGenerations(), ownerRevision: 0)
        // The artifact and its protection remain tied to the original operation.
        // A proven-unstarted publication can be retried with fresh consent without
        // replacing its prior reconciliation receipt.
        let admissionOperation = accountImport.map {
            OperationIdentity(operationID: batch.operation.operationID,
                              attemptID: AttemptID(rawValue: $0.destinationDecision.rawValue))
        }
        let intent = ConfigurationGenerationIntent(
            schemaID: schema.id.rawValue, writerVersion: schema.version, registration: registration,
            operation: admissionOperation ?? batch.operation, previous: previous, proposed: proposed,
            expectedStoreRevision: checkpoint.storeRevision.value,
            expectedAdmissionRevision: checkpoint.state.admissionRevision, localAccountCAS: true,
            pendingImportOperation: accountImport == nil ? nil : batch.operation
        )
        let token = try await register()
        try check(deadline, operation: batch.operation, scope: batch.scope)
        // Keep the old session until a confirmed owner write changes it. An uncertain
        // response fences it from new work until that exact writer attempt is reconciled.
        let preparation: ConfigurationGenerationPreparation
        do {
            preparation = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: deadline)
        } catch {
            // Cancellation may be observed after the writer saves the intent.
            if let failure = error as? Failure, [.unknownOutcome, .cancelled].contains(failure.code) {
                let readback = try? await store.configurationGenerationCheckpoint()
                if readback == nil || readback?.state.pending?.intent == intent {
                    unresolvedWrite = batch.operation
                }
            }
            throw error
        }
        unresolvedWrite = batch.operation
        let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
        let commit = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: expected,
                                                                        dispatch: dispatch, accountImport: accountImport)
        guard commit.certainty == .confirmed else {
            try? await store.markConfigurationGenerationUnknown(intent, registrationToken: token)
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: batch.operation, scope: batch.scope)
        }
        retireSessions(for: intent)
        let receipt = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        unresolvedWrite = nil
        return receipt
    }

    private func retireSessions(for intent: ConfigurationGenerationIntent) {
        if let id = intent.previous.scope.accountID { liveSessions.removeValue(forKey: id) }
        if let id = intent.proposed.scope.accountID { liveSessions.removeValue(forKey: id) }
    }

    private func register() async throws -> UUID {
        if let registrationToken { return registrationToken }
        let token = try await store.registerConfigurationGenerationAuthority(
            AccountGenerationAuthority(store: store, registration: registration)
        )
        registrationToken = token
        return token
    }

    private func requireLease(_ lease: SessionLease, purpose: ApplePurpose, scope: AccountTeamScope) throws {
        try check(lease.deadline, scope: scope.scope)
        try lease.validate(scope: scope, purpose: purpose, at: clock.now())
        guard !ownerWriteInProgress, unresolvedWrite == nil,
              let session = liveSessions[scope.accountID], Self.hasUnexpiredEvidence(session.record),
              session.leases[purpose] == lease else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
    }

    private func check(_ deadline: MonotonicDeadline, operation: OperationIdentity? = nil, scope: Scope? = nil) throws {
        if Task.isCancelled { throw AccountRepositoryFailure.make(.cancelled, operation: operation, scope: scope) }
        if deadline.isExpired(at: clock.now()) {
            throw AccountRepositoryFailure.make(.deadlineExceeded, operation: operation, scope: scope)
        }
    }

    private static func hasUnexpiredEvidence(_ record: AuthenticationSessionRecord) -> Bool {
        guard case .known(let expiry) = record.expiryEvidence else { return true }
        return expiry > Date()
    }

    private static func allowsMutation(_ mutation: OwnerStoreMutation) -> Bool {
        switch mutation {
        case .upsert(.account(let record)): record.status != .unverified && record.verifiedIdentity != nil
        case .upsert(.session), .upsert(.teamMembership): true
        case .remove: mutation.owner == .accounts
        default: false
        }
    }
}

extension AccountsRepository {
    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, partition.family == .accountCredentials,
              partition.storage == .vault else {
            return try RecoveryInventoryPage(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let now = clock.now()
        let view = request.query.view
        try view.validate(at: now)
        inventoryCursors = inventoryCursors.filter { !$0.value.query.view.deadline.isExpired(at: now) }
        inventoryAttestations = inventoryAttestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        let snapshot = try await store.accountCredentialInventory(partition, view: view, schema: schema)
        if let after = request.after {
            guard inventoryCursors[after.id] == after, after.inventoryRevision == view.revision.value else {
                throw AccountRepositoryFailure.make(.staleGeneration, scope: partition.scope)
            }
        }
        let sorted = try snapshot.entries.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let scanned = request.after?.scannedCount ?? 0
        guard scanned <= UInt64(sorted.count) else { throw AccountRepositoryFailure.make(.staleGeneration, scope: partition.scope) }
        let start = Int(scanned)
        let stop = min(sorted.count, start + RecoveryInventoryPage<RecoveryOwnerReference>.capacity)
        let entries = Array(sorted[start..<stop])
        let end: RecoveryInventoryPageEnd
        if snapshot.incomplete {
            end = .incomplete(.partial)
        } else if stop < sorted.count {
            if let cursor = inventoryCursors.values.first(where: { $0.query == request.query && $0.scannedCount == UInt64(stop) }) {
                end = .next(cursor)
            } else {
                guard inventoryCursors.count < PrivateStore.maximumConfigurationRows else {
                    return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(.partial))
                }
                let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: UInt64(stop),
                                                         inventoryRevision: view.revision.value)
                inventoryCursors[cursor.id] = cursor
                end = .next(cursor)
            }
        } else {
            let attestation: RecoveryInventoryAttestation
            if let previous = inventoryAttestations[request.query] {
                attestation = previous
            } else {
                guard inventoryAttestations.count < PrivateStore.maximumConfigurationRows else {
                    return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(.partial))
                }
                attestation = RecoveryInventoryAttestation(id: UUID(), query: request.query,
                    inventoryRevision: view.revision.value, scannedCount: UInt64(stop))
                inventoryAttestations[request.query] = attestation
            }
            end = .complete(attestation)
        }
        return try RecoveryInventoryPage(request: request, entries: entries, end: end)
    }

    /// Reading credential or session evidence never establishes retirement.
    /// A later exact logout/activation lifecycle can issue its own retirement approval.
    func approveCleanup(
        _ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        try check(deadline, scope: proposal.identity.resource.key.partition.scope)
        return .declined
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw AccountRepositoryFailure.make(.unavailable, scope: expected.identity.resource.key.partition.scope)
    }
}
