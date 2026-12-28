@_spi(AccountTransfer) import ByStoreDomain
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
    var emailLocator: AccountEmailLocator? = nil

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
    enum MaterialPhase: Sendable {
        case legacy, stage, readback
    }

    let inspect: @Sendable (ProtectedTransferInput, AccountTransferInspection?) async throws -> AccountImportPreparation
    let stage: @Sendable (AccountImportPreparation, ProtectedTransferInput) async throws -> VaultReceipt
    let prepareCredential: @Sendable (AccountImportRecord, SecretInput?) async throws -> SecretInput?
    /// Allocate the exact destination reference. Write the key only in approve, once M17 holds the reference.
    let signingKeyReference: @Sendable (PendingAccountAuthentication, AccountImportRecord) async throws -> SecretRef
    /// Return the complete planned set of destination writes without performing any of them.
    var planMaterial: (@Sendable (PendingAccountAuthentication, AccountImportRecord, SecretRef?) async throws -> [RecoveryResource])? = nil
    let authenticate: @Sendable (PendingAccountAuthenticationRequest, any DecisionPort) async throws -> PendingAccountAuthentication
    /// Readback must observe existing receipts and obtain fresh owner approvals without replaying storage writes.
    let approve: @Sendable (PendingAccountAuthentication, AccountImportRecord, StoreRevision, DecisionID, MaterialPhase) async throws -> TransferPromotion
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
        inspection: AccountTransferInspection? = nil, protection: AccountTransferProtection? = nil,
        decisions: @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountImportRecord {
        try check(input.deadline, operation: input.operation, scope: input.scope)
        guard readingOrPublishingImports.insert(input.id).inserted else {
            throw AccountRepositoryFailure.make(.userRejected, operation: input.operation, scope: input.scope)
        }
        defer { readingOrPublishingImports.remove(input.id) }
        let prepared = try await owners.inspect(input, inspection)
        let candidate = prepared.candidate
        try candidate.validate(at: clock.now())
        try input.validate(operation: candidate.operation, scope: candidate.scope.scope,
                           generations: candidate.scope.generations, at: clock.now())
        if let inspection {
            guard inspection.input == input, inspection.digest == prepared.digest, inspection.email == candidate.emailLocator else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: input.operation, scope: input.scope)
            }
        }
        let file: ProtectedFileReference?
        if let inspection {
            guard let protection else { throw AccountRepositoryFailure.make(.unavailable, operation: input.operation, scope: input.scope) }
            file = try protection.prepare(inspection)
        } else {
            file = nil
        }
        let decision = try await requestApproval(
            .artifact(prepared.digest, retainedUntil: prepared.retainedUntil), operation: candidate.operation, generations: candidate.scope.generations,
            deadline: minDeadline(input.deadline, candidate.deadline), decisions: decisions
        )
        let record = AccountImportRecord(
            transferID: input.id, candidateID: candidate.id, candidateRevision: candidate.revision,
            operation: candidate.operation, scope: input.scope, generations: input.generations,
            digest: prepared.digest, decisionID: decision, provider: prepared.provider, material: candidate.stagedMaterial,
            retainedUntil: prepared.retainedUntil, revision: 0, phase: .preparing,
            claimedIdentity: candidate.claimedIdentity.map(AccountImportRecord.IdentityClaim.init), publication: nil,
            contents: inspection?.contents, format: inspection?.format, protectedArtifact: file, emailLocator: inspection?.email.rawValue
        )
        let deadline = minDeadline(input.deadline, candidate.deadline)
        let reserved = try await store.changeAccountImport(.reserve(record), schema: schema, deadline: deadline)
        try check(deadline, operation: input.operation, scope: input.scope)
        let fileReceipt: FileReceipt?
        if let file, let protection {
            fileReceipt = try await protection.retain(input, as: file, deadline: deadline)
        } else {
            fileReceipt = nil
        }
        try check(deadline, operation: input.operation, scope: input.scope)
        let vaultReceipt = try await owners.stage(prepared, input)
        return try await store.changeAccountImport(.confirm(reserved.reference, vaultReceipt, fileReceipt: fileReceipt),
            schema: schema, deadline: deadline, protection: protection)
    }

    func resume(
        _ reference: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        owners: AccountTransferOwners, protection: AccountTransferProtection? = nil, authenticationDecisions: any DecisionPort,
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
        if (credential != nil && candidateCredential != credential)
            || (credential == nil && record.contents?.includesCredential == false && candidateCredential != nil) {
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
            deadline: deadline, credential: candidateCredential, emailLocator: try record.emailLocator.map(AccountEmailLocator.init(rawValue:))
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
        let protected: AccountImportRecord
        let materialPhase: AccountTransferOwners.MaterialPhase
        if let prior = record.destination {
            guard record.format != nil, prior.scope == proof.scope.scope, prior.generations == destinationGenerations else {
                throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
            }
            protected = record
            materialPhase = .readback
        } else if record.format != nil {
            guard let planMaterial = owners.planMaterial, protection != nil else {
                throw AccountRepositoryFailure.make(.unavailable, operation: reference.operation, scope: reference.scope)
            }
            let key = try await plannedSigningKey(record, proof: proof, generations: destinationGenerations, owners: owners)
            let resources = try await planMaterial(proof, record, key)
            guard resources.count <= AccountImportRecord.maximumDestinationResources else {
                throw AccountRepositoryFailure.make(.invalidInput, operation: reference.operation, scope: reference.scope)
            }
            let destination = AccountImportRecord.Destination(scope: proof.scope, resources: resources)
            protected = try await store.changeAccountImport(.bindDestination(reference, destination, signingKey: key),
                schema: schema, deadline: proof.deadline, expectedStoreRevision: checkpoint.storeRevision)
            materialPhase = .stage
        } else if let key = try await plannedSigningKey(record, proof: proof, generations: destinationGenerations, owners: owners) {
            protected = try await store.changeAccountImport(.bindSigningKey(reference, key), schema: schema,
                deadline: proof.deadline, expectedStoreRevision: checkpoint.storeRevision)
            materialPhase = .legacy
        } else {
            protected = record
            materialPhase = .legacy
        }
        let publicationCheckpoint = try await store.configurationGenerationCheckpoint()
        let expectedInstallationRevision = max(protected.revision, checkpoint.storeRevision.value)
        guard publicationCheckpoint.storeRevision.value == expectedInstallationRevision else {
            throw AccountRepositoryFailure.make(.staleGeneration, operation: reference.operation, scope: reference.scope)
        }
        let expected = try await store.revision(for: proof.scope.scope, generations: destinationGenerations)
        let transfer = try await owners.approve(proof, protected, expected, decision, materialPhase)
        try check(proof.deadline, operation: reference.operation, scope: reference.scope)
        guard transfer.source.pendingReference == protected.reference,
              transfer.identity?.stagedKey == protected.stagedSigningKey,
              (transfer.provider != nil) == record.ownerContents.includesProviderState,
              transfer.account.account.verifiedIdentity == proof.identity, transfer.account.scope == proof.scope,
              transfer.account.memberships == proof.memberships.sorted(by: Self.membershipOrder),
              transfer.account.stagedMaterial == record.material,
              transfer.provider.map({ $0.destinationScope.revision == record.provider }) ?? true,
              transfer.destinationGenerations == destinationGenerations else {
            throw AccountRepositoryFailure.make(.userRejected, operation: reference.operation, scope: reference.scope)
        }
        let admission = AccountImportAdmission(
            candidate: protected.reference, authenticatedIdentity: proof.identity, authenticatedScope: proof.scope,
            provider: proof.provider, deadline: proof.deadline, observedStoreRevision: publicationCheckpoint.storeRevision,
            destinationDecision: decision, protection: protection
        )
        return try await accounts.promoteImportedAccount(transfer, admission: admission, expected: expected,
                                                         checkpoint: publicationCheckpoint)
    }

    private func plannedSigningKey(
        _ record: AccountImportRecord, proof: PendingAccountAuthentication, generations: ContextGenerations,
        owners: AccountTransferOwners
    ) async throws -> SecretRef? {
        guard record.ownerContents.includesSigningIdentity else { return nil }
        let key = try await owners.signingKeyReference(proof, record)
        try key.validate(owner: .identities, purpose: .signingKey, scope: proof.scope.scope,
                         generations: generations, protectionClass: .signingKey)
        return key
    }

    /// Read the original operation when a staging call ended before returning its receipt.
    /// The backing vault owner must independently observe the exact protected write before
    /// preparation can become resumable. This path does not replay staging.
    func reconcileStaging(
        _ input: ProtectedTransferInput, deadline: MonotonicDeadline, protection: AccountTransferProtection? = nil,
        readback: @Sendable (AccountImportRecord) async throws -> VaultReceipt?
    ) async throws -> AccountImportRecord? {
        try check(deadline, operation: input.operation, scope: input.scope)
        guard let record = try await store.accountImportRecord(input: input, schema: schema) else { return nil }
        guard record.phase == .preparing else { return record }
        guard let receipt = try await readback(record) else { return record }
        try check(deadline, operation: input.operation, scope: input.scope)
        return try await store.changeAccountImport(.confirm(record.reference, receipt), schema: schema, deadline: deadline,
                                                    protection: protection)
    }

    func cancelImport(_ reference: PendingAccountImportReference, deadline: MonotonicDeadline) async throws {
        _ = try await store.changeAccountImport(.cancel(reference), schema: schema, deadline: deadline)
    }

    func importStatus(_ reference: PendingAccountImportReference) async throws -> AccountImportRecord? {
        try await store.accountImportRecord(reference: reference, schema: schema)
    }

    func reconcilePublication(
        _ reference: PendingAccountImportReference, deadline: MonotonicDeadline
    ) async throws -> AccountImportRecord? {
        try check(deadline, operation: reference.operation, scope: reference.scope)
        guard readingOrPublishingImports.insert(reference.transferID).inserted else {
            throw AccountRepositoryFailure.make(.userRejected, operation: reference.operation, scope: reference.scope)
        }
        defer { readingOrPublishingImports.remove(reference.transferID) }
        guard let before = try await importStatus(reference) else { return nil }
        switch before.phase {
        case .preparing, .cancelled:
            return before
        case .pending, .published:
            let checkpoint = try await store.configurationGenerationCheckpoint()
            let active = checkpoint.state.pending?.intent.mutationOperation == reference.operation
            guard active || before.phase == .published else { return before }
            try check(deadline, operation: reference.operation, scope: reference.scope)
            let confirmed = try await accounts.reconcile(reference.operation)
            guard let durable = try await importStatus(reference), durable.publication == confirmed.ownerCommit else {
                throw AccountRepositoryFailure.make(.unknownOutcome, operation: reference.operation, scope: reference.scope)
            }
            return durable
        }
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
