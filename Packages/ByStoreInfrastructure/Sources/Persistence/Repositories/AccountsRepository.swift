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

/// Result of the exact attempt performed by M03's injected authenticator. The
/// selected membership, when present, is from that attempt's validated teams.
struct AccountSwitchVerification: Sendable {
    let request: AccountSwitchRequest
    let scope: AccountTeamScope
    let session: AuthenticationSessionRecord
    let selectedMembership: TeamMembershipSnapshot?
}

/// M03's owner boundary. The store is the existing M17 writer and no durable
/// observation is accepted as a live credential or a session lease.
actor AccountsRepository: ResourceOwnerRecoveryPort, AccountLogoutSelectionPort {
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
        let selection: ConfigurationGenerationReceipt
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
        if schema.version >= PrivateStore.accountSelectionWriterSchemaVersion {
            let checkpoint = try await store.configurationGenerationCheckpoint()
            guard checkpoint.state.pending == nil else {
                throw AccountRepositoryFailure.make(.unavailable, scope: scope.scope)
            }
            let selected = checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts }?.intent.proposed
            guard selected?.scope == scope.scope, selected?.generations == scope.generations else {
                return .invalidated(reference)
            }
            let status = try await restoreHistoricalSession(reference, scope: scope)
            let current = try await store.configurationGenerationCheckpoint()
            guard current.state.pending == nil, current.state.accountsReceipt == checkpoint.state.accountsReceipt,
                  !ownerWriteInProgress, unresolvedWrite == nil else {
                throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
            }
            return status
        }
        return try await restoreHistoricalSession(reference, scope: scope)
    }

    private func restoreHistoricalSession(_ reference: SessionReference, scope: AccountTeamScope) async throws -> SessionStatus {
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
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let prepared = try await prepareAuthentication(plan, expected: expectedRevision, proposed: proposed, scope: scope,
            checkpoint: checkpoint, request: nil, authenticate: authenticate)
        return try await publish(.ownerChanges(plan), expected: expectedRevision, proposed: proposed,
            checkpoint: checkpoint, deadline: plan.deadline, accountImport: nil,
            selection: prepared.selection, authenticated: prepared.session)
    }

    /// The caller's exact selection and both account references are checked before
    /// proof acquisition. The writer compares that checkpoint again after the drain.
    func switchAccount(
        _ request: AccountSwitchRequest, plan: OwnerMutationPlan, expectedRevision: StoreRevision,
        proposed: ConfigurationGenerationOwnerState, scope: AccountTeamScope, jobs: any AccountSwitchDrainPort,
        authenticate: @Sendable (AccountSwitchRequest) async throws -> AccountSwitchVerification
    ) async throws -> ConfigurationGenerationReceipt {
        try request.validate(at: clock.now())
        guard request.operation == plan.operation, request.deadline == plan.deadline,
              request.destination.accountID == scope.accountID,
              request.sourceScope.installationID == scope.installationID else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: request.operation, scope: scope.scope)
        }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let prepared = try await prepareAuthentication(plan, expected: expectedRevision, proposed: proposed, scope: scope,
            checkpoint: checkpoint, request: request) {
                let proof = try await authenticate(request)
                guard proof.request == request, proof.scope == scope,
                      proof.selectedMembership?.reference.accountTeam.appleTeamID == scope.teamID,
                      proof.selectedMembership.map({ plan.mutations.contains(.upsert(.teamMembership($0))) }) ?? true else {
                    throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
                }
                return proof.session
            }
        guard let selection = prepared.selection else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: request.operation, scope: scope.scope)
        }
        return try await jobs.withDrainedAccountJobs(request) {
            try await self.publish(.ownerChanges(plan), expected: expectedRevision, proposed: proposed,
                checkpoint: checkpoint, deadline: request.deadline, accountImport: nil,
                selection: selection, authenticated: prepared.session)
        }
    }

    private func prepareAuthentication(
        _ plan: OwnerMutationPlan, expected: StoreRevision, proposed: ConfigurationGenerationOwnerState, scope: AccountTeamScope,
        checkpoint: ConfigurationGenerationCheckpoint, request: AccountSwitchRequest?,
        authenticate: @Sendable () async throws -> AuthenticationSessionRecord
    ) async throws -> (session: AuthenticationSessionRecord, selection: AccountSelectionAdmission?) {
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        guard plan.owner == .accounts, plan.scope == proposed.scope, plan.generations == proposed.generations,
              scope.scope == proposed.scope, scope.generations == proposed.generations,
              plan.mutations.allSatisfy(Self.allowsMutation),
              !ownerWriteInProgress, unresolvedWrite == nil, checkpoint.state.pending == nil else {
            throw AccountRepositoryFailure.make(.unavailable, operation: plan.operation, scope: scope.scope)
        }
        let prior = checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts }?.intent.proposed
        var source: AccountSelectionRow?
        var subject: AccountSelectionRow?
        let fromUnselected = schema.version >= PrivateStore.ownerContinuityWriterSchemaVersion && prior?.scope.accountID == nil
        if let prior, let sourceID = prior.scope.accountID, sourceID != scope.accountID {
            guard schema.version >= PrivateStore.accountSelectionWriterSchemaVersion,
                  let row = try await store.accountSelectionRow(sourceID, at: checkpoint),
                  row.binding.scope == prior.scope, row.binding.generations == prior.generations else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
            }
            source = row.binding
            let destination = try await store.accountSelectionRow(scope.accountID, at: checkpoint)
            subject = destination?.binding
            guard let request, request.selectionRevision == prior.ownerRevision,
                  request.sourceScope.scope == prior.scope, request.sourceScope.generations == prior.generations,
                  row.binding.matches(request.source) else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
            }
            let targetMatches: Bool
            switch request.destination {
            case .existing(let target): targetMatches = destination?.binding.matches(target) == true
            case .new: targetMatches = destination == nil
            }
            guard targetMatches else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
            }
        } else if request != nil {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
        } else if fromUnselected {
            subject = try await store.accountSelectionRow(scope.accountID, at: checkpoint)?.binding
        }
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        let record: AuthenticationSessionRecord
        do {
            record = try await authenticate()
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw AccountRepositoryFailure.make(.cancelled, operation: plan.operation, scope: scope.scope)
        } catch {
            throw AccountRepositoryFailure.make(.unavailable, operation: plan.operation, scope: scope.scope)
        }
        try check(plan.deadline, operation: plan.operation, scope: scope.scope)
        guard record.reference.accountID == scope.accountID,
              record.reference.accountGeneration == scope.generations.account,
              record.reference.sessionGeneration == scope.generations.session,
              plan.mutations.contains(.upsert(.session(record))), Self.hasUnexpiredEvidence(record) else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: plan.operation, scope: scope.scope)
        }
        if source != nil || fromUnselected {
            return (record, AccountSelectionAdmission(kind: .select, source: source, subject: subject,
                authenticationFingerprint: try PrivateStore.accountAuthenticationFingerprint(record),
                commitFingerprint: try PrivateStore.accountSelectionCommitFingerprint(.ownerChanges(plan), expected: expected, schema: schema)))
        }
        return (record, nil)
    }

    /// An inactive authority can be retired explicitly without rewriting current selection,
    /// treating the account as removed, or releasing any of its protected references.
    func retireInactiveAccount(
        _ expected: AccountReference, selectionRevision: UInt64, operation: OperationIdentity,
        deadline: MonotonicDeadline
    ) async throws -> ConfigurationGenerationReceipt {
        try check(deadline, operation: operation)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard let selection = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts })?.intent.proposed,
              selection.ownerRevision == selectionRevision, let selectedID = selection.scope.accountID,
              selectedID != expected.accountID,
              let source = try await store.accountSelectionRow(selectedID, at: checkpoint),
              let target = try await store.accountSelectionRow(expected.accountID, at: checkpoint),
              target.binding.matches(expected) else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: operation)
        }
        let binding = target.binding
        let expectedRevision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version,
            scope: binding.scope, generations: binding.generations, value: binding.scopedRevision)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: operation,
            scope: binding.scope, generations: binding.generations, deadline: deadline,
            mutations: [.upsert(.account(try target.record.advancingAccountReference()))])
        let admission = AccountSelectionAdmission(kind: .retireInactive, source: source.binding, subject: binding,
            authenticationFingerprint: nil,
            commitFingerprint: try PrivateStore.accountSelectionCommitFingerprint(.ownerChanges(plan), expected: expectedRevision, schema: schema))
        return try await publish(.ownerChanges(plan), expected: expectedRevision, proposed: selection,
            checkpoint: checkpoint, deadline: deadline, accountImport: nil, selection: admission)
    }

    /// Freeze the current M03 selection before a user can confirm its retirement.
    /// This does not authenticate, borrow credentials or create any durable intent.
    func prepareLogout(
        _ account: AccountReference, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws -> AccountLogoutContext {
        try check(deadline, operation: operation)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard schema.version >= PrivateStore.ownerContinuityWriterSchemaVersion,
              !ownerWriteInProgress, unresolvedWrite == nil, checkpoint.state.pending == nil,
              let selected = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts })?.intent.proposed,
              selected.scope.accountID == account.accountID, selected.generations.account == account.generation,
              let row = try await store.accountSelectionRow(account.accountID, at: checkpoint),
              row.binding.matches(account), row.binding.scope == selected.scope,
              row.binding.generations == selected.generations, row.record.status != .signedOut else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: operation)
        }
        try check(deadline, operation: operation, scope: selected.scope)
        return try AccountLogoutContext(account: account,
            scope: AccountTeamScope(scope: selected.scope, generations: selected.generations),
            selectionRevision: selected.ownerRevision, operation: operation, deadline: deadline)
    }

    /// The local part of logout. A scoped logout holds the dependent owner fence through the save.
    /// The local transaction does not report cleanup success.
    func commitUnselection(
        _ request: AccountLogoutRequest, decisions: any DecisionPort, jobs: (any AccountLogoutDrainPort)? = nil
    ) async throws -> ConfigurationGenerationReceipt {
        let expected = request.context
        try expected.validate(at: clock.now())
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard schema.version >= PrivateStore.ownerContinuityWriterSchemaVersion,
              !ownerWriteInProgress, unresolvedWrite == nil, handoffCount == 0, checkpoint.state.pending == nil,
              let selected = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts })?.intent.proposed,
              selected.scope == expected.scope.scope, selected.generations == expected.scope.generations,
              selected.ownerRevision == expected.selectionRevision,
              let source = try await store.accountSelectionRow(expected.account.accountID, at: checkpoint),
              source.binding.matches(expected.account), source.binding.scope == selected.scope,
              source.binding.generations == selected.generations, source.record.status != .signedOut else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: expected.operation, scope: expected.scope.scope)
        }

        let prompt = try AccountLogoutConsentPrompt(logout: request, id: DecisionID(rawValue: UUID()))
        try expected.validate(at: clock.now())
        let answer = try await decisions.request(prompt, interaction: .foreground)
        try expected.validate(at: clock.now())
        let context = DecisionValidationContext(operationID: expected.operation.operationID,
            attemptID: expected.operation.attemptID, generations: selected.generations)
        guard (try? prompt.request.validate(answer, in: context, at: clock.now())) == .approve else {
            throw AccountRepositoryFailure.make(.userRejected, operation: expected.operation, scope: selected.scope)
        }

        let (revision, overflow) = selected.ownerRevision.addingReportingOverflow(1)
        guard !overflow, let generation = selected.generations.account else {
            throw AccountRepositoryFailure.make(.invariantViolation, operation: expected.operation, scope: selected.scope)
        }
        let nextGeneration = try generation.successor()
        let generations = ContextGenerations(account: nextGeneration, session: try selected.generations.session?.successor(),
                                             team: selected.generations.team)
        let proposed = try ConfigurationGenerationOwnerState(scope: Scope(installationID: selected.scope.installationID),
            generations: ContextGenerations(), ownerRevision: revision)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: expected.operation,
            scope: selected.scope, generations: generations, deadline: expected.deadline,
            mutations: [.upsert(.account(try source.record.signedOut(in: nextGeneration)))])
        let scopedRevision = try await store.revision(for: selected.scope, generations: generations)
        let retirement = jobs == nil ? nil : try await logoutCredentials(source.record, context: expected, checkpoint: checkpoint)
        let admission = AccountSelectionAdmission(kind: .unselect, source: source.binding, subject: nil,
            authenticationFingerprint: nil,
            commitFingerprint: try PrivateStore.accountSelectionCommitFingerprint(.ownerChanges(plan), expected: scopedRevision, schema: schema),
            logout: AccountUnselectionApproval(decisionID: answer.requestID.rawValue, retention: request.retention,
                retainedCredentials: retirement?.references, credentialCoverageComplete: retirement?.complete))
        if let jobs {
            return try await jobs.withDrainedAccountJobs(expected) {
                try await self.publish(.ownerChanges(plan), expected: scopedRevision, proposed: proposed,
                    checkpoint: checkpoint, deadline: expected.deadline, accountImport: nil, selection: admission)
            }
        }
        return try await publish(.ownerChanges(plan), expected: scopedRevision, proposed: proposed,
            checkpoint: checkpoint, deadline: expected.deadline, accountImport: nil, selection: admission)
    }

    func commitLogoutSelection(
        _ request: AccountLogoutRequest, decisions: any DecisionPort, jobs: any AccountLogoutDrainPort
    ) async throws -> AccountUnselectionReceipt {
        let receipt = try await commitUnselection(request, decisions: decisions, jobs: jobs)
        return try Self.logoutReadback(receipt, request: request)
    }

    private func logoutCredentials(
        _ record: AccountRecord, context: AccountLogoutContext, checkpoint: ConfigurationGenerationCheckpoint
    ) async throws -> (references: [SecretRef], complete: Bool) {
        let scope = try Scope(installationID: record.installationID, accountID: record.reference.accountID)
        let partition = try RecoveryPartition(family: .accountCredentials, scope: scope, storage: .vault)
        let view = try ResourceRecoveryView(id: context.operation.attemptID.rawValue, revision: checkpoint.storeRevision,
                                            deadline: context.deadline)
        let inventory = try await store.accountCredentialInventory(partition, view: view, schema: schema)
        let session = context.scope.generations.session
        let tokens = Set(inventory.entries.compactMap { entry -> SecretRef? in
            guard case .vault(let reference, _) = entry.resource.reference,
                  reference.generations.account == context.account.generation,
                  let session, reference.generations.session == session else { return nil }
            return reference
        })
        // An ambiguous or legacy inventory does not prevent unselection or release credentials.
        // An exact live token may still be retained even if the historical inventory is incomplete.
        var references = record.credentialReference.map { [$0] } ?? []
        if tokens.count == 1, let token = tokens.first {
            references.append(token)
        } else if let live = liveSessions[context.account.accountID], live.scope == context.scope,
                  live.selection == checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts }) {
            references.append(live.record.credentialReference)
        }
        return (references, !inventory.incomplete && (session == nil || tokens.count == 1))
    }

    func reconcileLogoutSelection(_ request: AccountLogoutRequest) async throws -> AccountLogoutLocalState {
        let context = request.context
        let checkpoint = try await store.configurationGenerationCheckpoint()
        if let pending = checkpoint.state.pending?.intent, pending.mutationOperation == context.operation {
            try Self.validateLogoutIntent(pending, request: request)
            guard !ownerWriteInProgress, handoffCount == 0 else { return .unresolved }
            let receipt = try await reconcile(context.operation)
            if receipt.ownerCommit == nil { return .notStarted }
            return .committed(try Self.logoutReadback(receipt, request: request))
        }
        guard let receipt = try await store.accountGenerationReceipt(context.operation) else {
            return checkpoint.state.pending == nil ? .notStarted : .unresolved
        }
        try Self.validateLogoutIntent(receipt.intent, request: request)
        if receipt.ownerCommit == nil { return .notStarted }
        return .committed(try Self.logoutReadback(receipt, request: request))
    }

    private static func validateLogoutIntent(_ intent: ConfigurationGenerationIntent, request: AccountLogoutRequest) throws {
        let context = request.context
        guard intent.mutationOperation == context.operation, intent.accountSelection?.kind == .unselect,
              intent.previous.scope == context.scope.scope, intent.previous.generations == context.scope.generations,
              intent.previous.ownerRevision == context.selectionRevision,
              intent.accountSelection?.source?.matches(context.account) == true,
              intent.accountSelection?.logout?.retention == request.retention else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: context.operation, scope: context.scope.scope)
        }
    }

    private static func logoutReadback(_ receipt: ConfigurationGenerationReceipt, request: AccountLogoutRequest) throws -> AccountUnselectionReceipt {
        try validateLogoutIntent(receipt.intent, request: request)
        let context = request.context
        guard let witness = receipt.ownerCommit, let accountGeneration = witness.generations.account,
              let approval = receipt.intent.accountSelection?.logout, let retained = approval.retainedCredentials,
              let complete = approval.credentialCoverageComplete else {
            throw AccountRepositoryFailure.make(.unavailable, operation: context.operation, scope: context.scope.scope)
        }
        return try AccountUnselectionReceipt(request: request, selectionRevision: receipt.intent.proposed.ownerRevision,
            accountGeneration: accountGeneration, sessionGeneration: witness.generations.session,
            retainedCredentials: retained, credentialCoverageComplete: complete, storeRevision: witness.storeRevision)
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        guard !ownerWriteInProgress, unresolvedWrite == nil,
              let previous = liveSessions[scope.accountID], previous.scope == scope else {
            throw AccountRepositoryFailure.make(.unavailable, scope: scope.scope)
        }
        try await requireSelected(previous.selection, scope: scope)
        guard !ownerWriteInProgress, unresolvedWrite == nil,
              var session = liveSessions[scope.accountID], session.selection == previous.selection else {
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

    /// Validate the caller's exact live Portal lease without acquiring a new one.
    func validatePortalSession(_ session: SessionLease) async throws {
        guard session.purpose == .portalRead || session.purpose == .portalMutation else {
            throw AccountRepositoryFailure.make(.userRejected, scope: session.scope.scope)
        }
        try await validateCurrentSession(session)
    }

    func validateCurrentSession(_ session: SessionLease) async throws {
        let selection = try requireLease(session, purpose: session.purpose, scope: session.scope)
        try await requireSelected(selection, scope: session.scope)
        _ = try requireLease(session, purpose: session.purpose, scope: session.scope)
    }

    /// Read the verified account and exact selected membership under the original M03 lease.
    func signingAccount(_ session: SessionLease) async throws -> AccountSnapshot {
        let scope = session.scope
        let selection = try requireLease(session, purpose: .signingIdentity, scope: scope)
        try await requireSelected(selection, scope: scope)
        guard let live = liveSessions[scope.accountID],
              let row = try await store.readHistorical(owner: .accounts, key: .account(scope.accountID),
                  scope: scope.scope, generations: scope.generations),
              case .account(let account) = row.historicalRecord, !row.quarantined,
              account.status == .verified, account.verifiedIdentity == live.record.verifiedIdentity,
              account.reference.generation == scope.generations.account,
              let selected = account.selectedMembership, selected.accountTeam.appleTeamID == scope.teamID,
              let team = try await store.readHistorical(owner: .accounts, key: .teamMembership(selected.membershipID),
                  scope: scope.scope, generations: scope.generations),
              case .teamMembership(let membership) = team.historicalRecord, !team.quarantined,
              membership.reference == selected else {
            throw AccountRepositoryFailure.make(.unavailable, scope: scope.scope)
        }
        try await validateCurrentSession(session)
        return try account.snapshot(memberships: [membership])
    }

    /// M05/M06 acquire this owner fence before the M17 writer and keep it through
    /// synchronous handoff only. Transport callbacks run outside both fences.
    func withCurrentPortalAuthority<Result: Sendable>(
        signing: SessionLease, portal: SessionLease,
        _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        let selection = try requireLease(signing, purpose: .signingIdentity, scope: signing.scope)
        _ = try requireLease(portal, purpose: .portalMutation, scope: signing.scope)
        guard signing.leaseID != portal.leaseID else { throw AccountRepositoryFailure.make(.userRejected, scope: signing.scope.scope) }
        handoffCount += 1
        defer { handoffCount -= 1 }
        try await requireSelected(selection, scope: signing.scope)
        _ = try requireLease(signing, purpose: .signingIdentity, scope: signing.scope)
        _ = try requireLease(portal, purpose: .portalMutation, scope: signing.scope)
        return try await body()
    }

    func withCurrentPortalAuthority<Result: Sendable>(
        _ session: SessionLease, _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        let selection = try requireLease(session, purpose: .portalMutation, scope: session.scope)
        handoffCount += 1
        defer { handoffCount -= 1 }
        try await requireSelected(selection, scope: session.scope)
        _ = try requireLease(session, purpose: .portalMutation, scope: session.scope)
        return try await body()
    }

    func withCurrentSigningAuthority<Result: Sendable>(
        _ session: SessionLease, _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        let selection = try requireLease(session, purpose: .signingIdentity, scope: session.scope)
        handoffCount += 1
        defer { handoffCount -= 1 }
        try await requireSelected(selection, scope: session.scope)
        _ = try requireLease(session, purpose: .signingIdentity, scope: session.scope)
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
        let committed = checkpoint.committedReceipts.first { $0.intent.mutationOperation == operation }
        let prior: ConfigurationGenerationReceipt?
        if let committed { prior = committed }
        else { prior = try await store.accountGenerationReceipt(operation) }
        guard let intent = pending?.mutationOperation == operation ? pending : prior?.intent,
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
        checkpoint: ConfigurationGenerationCheckpoint, deadline: MonotonicDeadline, accountImport: AccountImportAdmission?,
        selection: AccountSelectionAdmission? = nil, authenticated: AuthenticationSessionRecord? = nil
    ) async throws -> ConfigurationGenerationReceipt {
        try check(deadline, operation: batch.operation, scope: batch.scope)
        guard !ownerWriteInProgress, unresolvedWrite == nil, handoffCount == 0, checkpoint.state.pending == nil else {
            throw AccountRepositoryFailure.make(.unavailable, operation: batch.operation, scope: batch.scope)
        }
        if let authenticated, !Self.hasUnexpiredEvidence(authenticated) {
            throw AccountRepositoryFailure.make(.deadlineExceeded, operation: batch.operation, scope: batch.scope)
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
            pendingImportOperation: accountImport == nil ? nil : batch.operation, accountSelection: selection
        )
        if selection != nil {
            let current = try await store.configurationGenerationCheckpoint()
            guard current.storeRevision == checkpoint.storeRevision,
                  current.state.admissionRevision == checkpoint.state.admissionRevision, current.state.pending == nil else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: batch.operation, scope: batch.scope)
            }
        }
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
        let commit: CommitReceipt
        do {
            let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
            commit = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: expected,
                                                                         dispatch: dispatch, accountImport: accountImport)
        } catch {
            if selection != nil, let failure = error as? Failure, failure.code != .unknownOutcome,
               let observed = try? await finishPublication(intent, token: token), observed.ownerCommit == nil {
                unresolvedWrite = nil
            }
            throw error
        }
        guard commit.certainty == .confirmed else {
            try? await store.markConfigurationGenerationUnknown(intent, registrationToken: token)
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: batch.operation, scope: batch.scope)
        }
        retireSessions(for: intent)
        let receipt = try await finishPublication(intent, token: token)
        unresolvedWrite = nil
        if let authenticated, receipt.ownerCommit != nil, !deadline.isExpired(at: clock.now()),
           Self.hasUnexpiredEvidence(authenticated) {
            let scope = try AccountTeamScope(scope: proposed.scope, generations: proposed.generations)
            liveSessions[scope.accountID] = LiveSession(scope: scope, record: authenticated, deadline: deadline, selection: receipt)
        }
        return receipt
    }

    private func finishPublication(_ intent: ConfigurationGenerationIntent, token: UUID) async throws -> ConfigurationGenerationReceipt {
        // After a confirmed save, cancellation of the observer cannot undo owner state.
        // This detached task only reads back or settles the existing attempt.
        try await Task.detached { [store] in
            try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        }.value
    }

    private func retireSessions(for intent: ConfigurationGenerationIntent) {
        if intent.accountSelection?.kind == .retireInactive {
            if let id = intent.accountSelection?.subject?.scope.accountID { liveSessions.removeValue(forKey: id) }
            return
        }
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

    private func requireSelected(
        _ selection: ConfigurationGenerationReceipt, scope: AccountTeamScope
    ) async throws {
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard checkpoint.state.pending == nil,
              checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts }) == selection else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
    }

    private func requireLease(
        _ lease: SessionLease, purpose: ApplePurpose, scope: AccountTeamScope
    ) throws -> ConfigurationGenerationReceipt {
        try check(lease.deadline, scope: scope.scope)
        try lease.validate(scope: scope, purpose: purpose, at: clock.now())
        guard !ownerWriteInProgress, unresolvedWrite == nil,
              let session = liveSessions[scope.accountID], Self.hasUnexpiredEvidence(session.record),
              session.leases[purpose] == lease else {
            throw AccountRepositoryFailure.make(.staleGeneration, scope: scope.scope)
        }
        return session.selection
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

extension AccountRecord {
    /// An authority retirement advances the account incarnation while retaining all
    /// material, identity and historical membership ownership.
    func advancingAccountReference() throws -> AccountRecord {
        return try AccountRecord(
            reference: successorReference(generation: reference.generation),
            installationID: installationID, emailLocator: emailLocator, displayName: displayName,
            verifiedIdentity: verifiedIdentity, status: status, selectedMembership: selectedMembership,
            credentialReference: credentialReference)
    }

    func signedOut(in generation: AccountGeneration) throws -> AccountRecord {
        try AccountRecord(reference: successorReference(generation: generation), installationID: installationID,
            emailLocator: emailLocator, displayName: displayName, verifiedIdentity: verifiedIdentity,
            status: .signedOut, selectedMembership: nil, credentialReference: nil)
    }

    private func successorReference(generation: AccountGeneration) throws -> AccountReference {
        let (revision, overflow) = reference.revision.rawValue.addingReportingOverflow(1)
        guard !overflow else { throw AccountRepositoryFailure.make(.invariantViolation) }
        return AccountReference(accountID: reference.accountID, revision: AccountRecordRevision(rawValue: revision), generation: generation)
    }
}

extension AccountsRepository: PortalMutationAuthorityFence {}

extension AccountsRepository: PortalCertificateAuthorityFence {
    func withCurrent<Result: Sendable>(
        _ authorization: PortalCertificateAuthorization, _ body: @Sendable () async throws -> Result
    ) async throws -> Result {
        guard authorization.ownerConsent?.matches(authorization) == true else {
            throw AccountRepositoryFailure.make(.userRejected, scope: authorization.signingSession.scope.scope)
        }
        return try await withCurrentPortalAuthority(signing: authorization.signingSession, portal: authorization.portalSession, body)
    }
}
