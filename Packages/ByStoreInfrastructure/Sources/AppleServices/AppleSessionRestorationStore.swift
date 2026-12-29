import ByStoreDomain
import Foundation

/// M03's owner binding for a harmless verification of one stored session. Only the
/// configuration-generation writer publishes or retires that session's authority.
struct AppleSessionRestorationStore: Sendable {
    struct Binding: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let session: AuthenticationSessionRecord
        let account: AccountRecord
        let revision: StoreRevision
        let selection: ConfigurationGenerationOwnerState

        var description: String { "AppleSessionRestorationStore.Binding(<redacted>)" }
        var debugDescription: String { description }
    }

    let store: PrivateStore
    let accounts: AccountsRepository
    let clock: any MonotonicClock
    let wallTime: @Sendable () -> Date

    func read(_ reference: SessionReference, scope: AccountTeamScope, purpose: ApplePurpose,
              operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> (SessionStatus, Binding?) {
        try check(operation, scope: scope, deadline: deadline)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let status = try await accounts.restore(reference, scope: scope)
        try check(operation, scope: scope, deadline: deadline)
        guard case .storedUnverified = status else { return (status, nil) }

        do {
            let live = try await accounts.lease(scope, purpose: purpose)
            try check(operation, scope: scope, deadline: deadline)
            guard live.reference == reference else { throw failure(.staleGeneration, operation, scope) }
            return (.liveAccepted(live), nil)
        } catch let problem as Failure where problem.code == .unavailable || problem.code == .deadlineExceeded {
            // A missing or elapsed in-memory lease supplies no verification of the stored token.
        }
        let current = try await binding(reference, scope: scope, checkpoint: checkpoint,
                                        operation: operation, deadline: deadline)
        return (.storedUnverified(reference), current)
    }

    func accept(_ acceptedIdentity: AppleAccountIdentityClaim, for expected: Binding, scope: AccountTeamScope,
                purpose: ApplePurpose, operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> SessionLease {
        try await requireCurrent(expected, scope: scope, operation: operation, deadline: deadline)
        let original = expected.session
        guard acceptedIdentity == original.verifiedIdentity.claim else { throw failure(.userRejected, operation, scope) }
        let now = wallTime()
        guard now >= original.acquiredAt, now >= (original.lastAcceptedAt ?? original.acquiredAt) else {
            throw failure(.unavailable, operation, scope)
        }
        let accepted = try AuthenticationSessionRecord(reference: original.reference, verifiedIdentity: original.verifiedIdentity,
            credentialReference: original.credentialReference, installationID: scope.installationID,
            acquiredAt: original.acquiredAt, lastAcceptedAt: now, expiryEvidence: original.expiryEvidence)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: operation, scope: scope.scope,
            generations: scope.generations, deadline: deadline, mutations: [.upsert(.session(accepted))])
        let next = try successor(expected.selection.ownerRevision, operation, scope)
        let published = try await accounts.commitAuthenticatedSession(plan, expectedRevision: expected.revision,
            proposed: .init(scope: scope.scope, generations: scope.generations, ownerRevision: next), scope: scope) {
                try check(operation, scope: scope, deadline: deadline)
                return accepted
            }
        guard published.ownerCommit?.batchID == plan.id, published.intent.mutationOperation == operation else {
            throw failure(.unknownOutcome, operation, scope)
        }
        return try await accounts.lease(scope, purpose: purpose)
    }

    func reject(_ expected: Binding, scope: AccountTeamScope, operation: OperationIdentity,
                deadline: MonotonicDeadline) async throws {
        try await requireCurrent(expected, scope: scope, operation: operation, deadline: deadline)
        let session = expected.session.reference
        let replacement = try AccountTeamScope(installationID: scope.installationID, accountID: scope.accountID,
            accountGeneration: session.accountGeneration,
            sessionGeneration: SessionGeneration(rawValue: successor(session.sessionGeneration.rawValue, operation, scope)),
            teamID: scope.teamID, teamGeneration: scope.generations.team)
        let account = expected.account
        let reference = AccountReference(accountID: account.reference.accountID,
            revision: AccountRecordRevision(rawValue: try successor(account.reference.revision.rawValue, operation, scope)),
            generation: account.reference.generation)
        let retained = try AccountRecord(reference: reference, installationID: account.installationID,
            emailLocator: account.emailLocator, displayName: account.displayName, verifiedIdentity: account.verifiedIdentity,
            status: account.status, selectedMembership: account.selectedMembership, credentialReference: account.credentialReference)
        let revision = try await store.revision(for: replacement.scope, generations: replacement.generations)
        try await requireCurrent(expected, scope: scope, operation: operation, deadline: deadline)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts, operation: operation, scope: replacement.scope,
            generations: replacement.generations, deadline: deadline, mutations: [.upsert(.account(retained))])
        let next = try successor(expected.selection.ownerRevision, operation, scope)
        let receipt = try await accounts.commit(plan, expectedRevision: revision,
            proposed: .init(scope: replacement.scope, generations: replacement.generations, ownerRevision: next))
        guard receipt.ownerCommit?.batchID == plan.id, receipt.intent.mutationOperation == operation else {
            throw failure(.unknownOutcome, operation, scope)
        }
    }

    private func binding(_ reference: SessionReference, scope: AccountTeamScope, checkpoint: ConfigurationGenerationCheckpoint,
                         operation: OperationIdentity, deadline: MonotonicDeadline) async throws -> Binding {
        guard checkpoint.state.pending == nil,
              let selected = checkpoint.committedReceipts.first(where: { $0.intent.registration.owner == .accounts })?.intent.proposed,
              selected.scope == scope.scope, selected.generations == scope.generations,
              let row = try await store.accountSelectionRow(scope.accountID, at: checkpoint),
              let saved = try await store.readHistorical(owner: .accounts, key: .session(reference.sessionID),
                                                        scope: scope.scope, generations: scope.generations),
              case .session(let session) = saved.historicalRecord, session.reference == reference,
              session.verifiedIdentity == row.record.verifiedIdentity else { throw failure(.staleGeneration, operation, scope) }
        let revision = try await store.revision(for: scope.scope, generations: scope.generations)
        let after = try await store.configurationGenerationCheckpoint()
        try check(operation, scope: scope, deadline: deadline)
        guard after.state == checkpoint.state, after.storeRevision == checkpoint.storeRevision else {
            throw failure(.staleGeneration, operation, scope)
        }
        return Binding(session: session, account: row.record, revision: revision, selection: selected)
    }

    private func requireCurrent(_ expected: Binding, scope: AccountTeamScope, operation: OperationIdentity,
                                deadline: MonotonicDeadline) async throws {
        try check(operation, scope: scope, deadline: deadline)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard try await binding(expected.session.reference, scope: scope, checkpoint: checkpoint,
                                operation: operation, deadline: deadline) == expected else {
            throw failure(.staleGeneration, operation, scope)
        }
    }

    private func successor(_ current: UInt64, _ operation: OperationIdentity, _ scope: AccountTeamScope) throws -> UInt64 {
        let (next, overflow) = current.addingReportingOverflow(1)
        guard !overflow else { throw failure(.unavailable, operation, scope) }
        return next
    }

    private func check(_ operation: OperationIdentity, scope: AccountTeamScope, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, scope) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, operation, scope) }
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: AccountTeamScope) -> Failure {
        AccountRepositoryFailure.make(code, operation: operation, scope: scope.scope)
    }
}
