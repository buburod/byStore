import ByStoreDomain
import Foundation

struct AccountImportPreparation: Sendable, CustomDebugStringConvertible {
    let candidate: AccountTransferCandidate
    let digest: SHA256Digest
    let provider: ProviderRevision
    let retainedUntil: Date

    var debugDescription: String { "AccountImportPreparation(<redacted>)" }
}

struct PendingAccountAuthenticationRequest: Sendable, CustomDebugStringConvertible {
    let id: UUID
    let candidate: PendingAccountImportReference
    let provider: ProviderRevision
    let deadline: MonotonicDeadline
    let credential: SecretInput?

    var debugDescription: String { "PendingAccountAuthenticationRequest(<redacted>)" }
}

/// Returned by the M03 authentication adapter only after the current attempt verifies
/// the Apple identity. The value carries no token and can never be used as a lease.
struct PendingAccountAuthentication: Sendable, CustomDebugStringConvertible {
    let requestID: UUID
    let candidate: PendingAccountImportReference
    let scope: AccountTeamScope
    let identity: VerifiedAppleAccountIdentity
    let provider: ProviderRevision
    let memberships: [TeamMembershipSnapshot]
    let deadline: MonotonicDeadline

    var debugDescription: String { "PendingAccountAuthentication(<redacted>)" }
}

/// M12 performs inspection and protection before handing off to the authoritative
/// M03 authenticator. The M04/M06 adapters approve the exact independently validated
/// owner records. Current production composition must supply all three authorities.
struct AccountTransferOwners: Sendable {
    let inspect: @Sendable (ProtectedTransferInput) async throws -> AccountImportPreparation
    let stage: @Sendable (AccountImportPreparation, ProtectedTransferInput) async throws -> VaultReceipt
    let prepareCredential: @Sendable (AccountImportRecord, SecretInput?) async throws -> SecretInput?
    /// Allocate the exact destination reference. Write the key only in approve, once M17 holds the reference.
    let signingKeyReference: @Sendable (PendingAccountAuthentication, AccountImportRecord) async throws -> SecretRef
    let authenticate: @Sendable (PendingAccountAuthenticationRequest, any DecisionPort) async throws -> PendingAccountAuthentication
    let approve: @Sendable (PendingAccountAuthentication, AccountImportRecord, StoreRevision, DecisionID) async throws -> TransferPromotion
}

struct AccountImportDecision: Sendable, CustomDebugStringConvertible {
    enum Subject: Sendable, CustomDebugStringConvertible {
        case artifact(SHA256Digest, retainedUntil: Date)
        case destination(VerifiedAppleAccountIdentity, AccountTeamScope)

        var debugDescription: String { "AccountImportDecision.Subject(<redacted>)" }
    }

    let request: DecisionRequest
    let subject: Subject

    var debugDescription: String { "AccountImportDecision(<redacted>)" }
}

/// M12's pending account-transfer path. Inspection, protection and presentation
/// remain injected. M03 verifies the fresh attempt and admits the owner CAS.
actor PendingAccountTransferCoordinator {
    private let store: PrivateStore
    private let schema: StoreSchema
    private let clock: any MonotonicClock
    private let accounts: AccountsRepository
    private var readingOrPublishingImports = Set<UUID>()

    init(store: PrivateStore, schema: StoreSchema, clock: any MonotonicClock, accounts: AccountsRepository) {
        self.store = store
        self.schema = schema
        self.clock = clock
        self.accounts = accounts
    }

    func stage(
        _ input: ProtectedTransferInput, owners: AccountTransferOwners,
        decisions: @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountImportRecord {
        try check(input.deadline, operation: input.operation, scope: input.scope)
        guard readingOrPublishingImports.insert(input.id).inserted else {
            throw AccountRepositoryFailure.make(.userRejected, operation: input.operation, scope: input.scope)
        }
        defer { readingOrPublishingImports.remove(input.id) }
        let prepared = try await owners.inspect(input)
        let candidate = prepared.candidate
        try candidate.validate(at: clock.now())
        try input.validate(operation: candidate.operation, scope: candidate.scope.scope,
                           generations: candidate.scope.generations, at: clock.now())
        let decision = try await requestApproval(
            .artifact(prepared.digest, retainedUntil: prepared.retainedUntil), operation: candidate.operation, generations: candidate.scope.generations,
            deadline: minDeadline(input.deadline, candidate.deadline), decisions: decisions
        )
        let record = AccountImportRecord(
            transferID: input.id, candidateID: candidate.id, candidateRevision: candidate.revision,
            operation: candidate.operation, scope: input.scope, generations: input.generations,
            digest: prepared.digest, decisionID: decision, provider: prepared.provider, material: candidate.stagedMaterial,
            retainedUntil: prepared.retainedUntil, revision: 0, phase: .preparing,
            claimedIdentity: candidate.claimedIdentity.map(AccountImportRecord.IdentityClaim.init), publication: nil
        )
        let deadline = minDeadline(input.deadline, candidate.deadline)
        let reserved = try await store.changeAccountImport(.reserve(record), schema: schema, deadline: deadline)
        try check(deadline, operation: input.operation, scope: input.scope)
        let vaultReceipt = try await owners.stage(prepared, input)
        return try await store.changeAccountImport(.confirm(reserved.reference, vaultReceipt), schema: schema, deadline: deadline)
    }

    func resume(
        _ reference: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        owners: AccountTransferOwners, authenticationDecisions: any DecisionPort,
        decisions: @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> ConfigurationGenerationReceipt {
        try check(deadline, operation: reference.operation, scope: reference.scope)
        guard readingOrPublishingImports.insert(reference.transferID).inserted else {
            throw AccountRepositoryFailure.make(.userRejected, operation: reference.operation, scope: reference.scope)
        }
        defer { readingOrPublishingImports.remove(reference.transferID) }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        guard let record = try await store.accountImportRecord(reference: reference, schema: schema),
              record.reference == reference, record.phase == .pending, record.retainedUntil > Date(),
              checkpoint.state.pending == nil else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
        }
        let candidateCredential = try await owners.prepareCredential(record, credential)
        if let credential, candidateCredential != credential {
            throw AccountRepositoryFailure.make(.userRejected, operation: reference.operation, scope: reference.scope)
        }
        if let candidateCredential {
            try candidateCredential.validate(
                issuer: credential == nil ? .accountTransfer : .appPresentation,
                consumer: .accounts, purpose: .accountCredential, operation: reference.operation,
                scope: reference.scope, generations: reference.generations, at: clock.now()
            )
        }
        let request = PendingAccountAuthenticationRequest(
            id: UUID(), candidate: reference, provider: record.provider,
            deadline: deadline, credential: candidateCredential
        )
        try check(deadline, operation: reference.operation, scope: reference.scope)
        let proof = try await accounts.authenticatePending(request, decisions: authenticationDecisions, using: owners.authenticate)
        if let claim = record.claimedIdentity, claim != AccountImportRecord.IdentityClaim(proof.identity.claim) {
            throw AccountRepositoryFailure.make(.conflictingIdentity, operation: reference.operation, scope: reference.scope)
        }
        let decision = try await requestApproval(
            .destination(proof.identity, proof.scope), operation: record.operation, generations: proof.scope.generations,
            deadline: proof.deadline, decisions: decisions
        )
        let destinationGenerations = ContextGenerations(account: proof.scope.generations.account,
                                                        team: proof.scope.generations.team)
        let key = try await owners.signingKeyReference(proof, record)
        try key.validate(owner: .identities, purpose: .signingKey, scope: proof.scope.scope,
                         generations: destinationGenerations, protectionClass: .signingKey)
        let protected = try await store.changeAccountImport(.bindSigningKey(reference, key), schema: schema,
            deadline: proof.deadline, expectedStoreRevision: checkpoint.storeRevision)
        let publicationCheckpoint = try await store.configurationGenerationCheckpoint()
        let expectedInstallationRevision = max(protected.revision, checkpoint.storeRevision.value)
        guard publicationCheckpoint.storeRevision.value == expectedInstallationRevision else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
        }
        let expected = try await store.revision(for: proof.scope.scope, generations: destinationGenerations)
        let transfer = try await owners.approve(proof, protected, expected, decision)
        try check(proof.deadline, operation: reference.operation, scope: reference.scope)
        guard transfer.source.pendingReference == protected.reference,
              transfer.identity.stagedKey == key,
              transfer.account.account.verifiedIdentity == proof.identity, transfer.account.scope == proof.scope,
              transfer.account.memberships == proof.memberships.sorted(by: Self.membershipOrder),
              transfer.account.stagedMaterial == record.material,
              transfer.provider.destinationScope.revision == record.provider,
              transfer.destinationGenerations == destinationGenerations else {
            throw AccountRepositoryFailure.make(.userRejected, operation: reference.operation, scope: reference.scope)
        }
        let admission = AccountImportAdmission(
            candidate: protected.reference, authenticatedIdentity: proof.identity, authenticatedScope: proof.scope,
            provider: proof.provider, deadline: proof.deadline, observedStoreRevision: publicationCheckpoint.storeRevision,
            destinationDecision: decision
        )
        return try await accounts.promoteImportedAccount(transfer, admission: admission, expected: expected,
                                                         checkpoint: publicationCheckpoint)
    }

    /// Read the original operation when a staging call ended before returning its receipt.
    /// The backing vault owner must independently observe the exact protected write before
    /// preparation can become resumable. This path does not replay staging.
    func reconcileStaging(
        _ input: ProtectedTransferInput, deadline: MonotonicDeadline,
        readback: @Sendable (AccountImportRecord) async throws -> VaultReceipt?
    ) async throws -> AccountImportRecord? {
        try check(deadline, operation: input.operation, scope: input.scope)
        guard let record = try await store.accountImportRecord(input: input, schema: schema) else { return nil }
        guard record.phase == .preparing else { return record }
        guard let receipt = try await readback(record) else { return record }
        try check(deadline, operation: input.operation, scope: input.scope)
        return try await store.changeAccountImport(.confirm(record.reference, receipt), schema: schema, deadline: deadline)
    }

    func cancelImport(_ reference: PendingAccountImportReference, deadline: MonotonicDeadline) async throws {
        _ = try await store.changeAccountImport(.cancel(reference), schema: schema, deadline: deadline)
    }

    func importStatus(_ reference: PendingAccountImportReference) async throws -> AccountImportRecord? {
        try await store.accountImportRecord(reference: reference, schema: schema)
    }

    private func requestApproval(
        _ subject: AccountImportDecision.Subject, operation: OperationIdentity, generations: ContextGenerations,
        deadline: MonotonicDeadline, decisions: @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> DecisionID {
        try check(deadline, operation: operation)
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: generations, deadline: deadline, choices: [.approve, .reject])
        let answer = try await decisions(AccountImportDecision(request: request, subject: subject))
        try check(deadline, operation: operation)
        let context = DecisionValidationContext(operationID: operation.operationID, attemptID: operation.attemptID, generations: generations)
        guard (try? request.validate(answer, in: context, at: clock.now())) == .approve else {
            throw AccountRepositoryFailure.make(.userRejected, operation: operation)
        }
        return request.id
    }

    private func check(_ deadline: MonotonicDeadline, operation: OperationIdentity? = nil, scope: Scope? = nil) throws {
        if Task.isCancelled { throw AccountRepositoryFailure.make(.cancelled, operation: operation, scope: scope) }
        if deadline.isExpired(at: clock.now()) {
            throw AccountRepositoryFailure.make(.deadlineExceeded, operation: operation, scope: scope)
        }
    }

    private func minDeadline(_ lhs: MonotonicDeadline, _ rhs: MonotonicDeadline) -> MonotonicDeadline {
        MonotonicDeadline(instant: min(lhs.instant, rhs.instant))
    }

    private static func membershipOrder(_ left: TeamMembershipSnapshot, _ right: TeamMembershipSnapshot) -> Bool {
        left.reference.membershipID.rawValue.uuidString < right.reference.membershipID.rawValue.uuidString
    }
}
