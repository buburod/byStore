@_spi(AccountTransfer) import ByStoreDomain
import Foundation

/// Adapts the existing M12 pending journal and M03 publication path to the workflow.
struct AccountTransferOwnerAdapter: AccountTransferLifecyclePort {
    let pending: PendingAccountTransferCoordinator
    let source: any ProtectedAccountTransferSourceAccess
    let owners: AccountTransferOwners
    let clock: any MonotonicClock
    let protection: AccountTransferProtection
    let readback: @Sendable (AccountImportRecord) async throws -> VaultReceipt?

    func stage(
        _ input: ProtectedTransferInput, format: AccountTransferFormat,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        let inspection = try AccountTransferInspection.inspect(input, format: format, source: source, clock: clock)
        return try await pending.stage(input, owners: owners, inspection: inspection,
                                       protection: protection, decisions: decisions).status
    }

    func publish(
        _ reference: PendingAccountImportReference, credential: SecretInput?, deadline: MonotonicDeadline,
        authenticationDecisions: any DecisionPort,
        decisions: @escaping @Sendable (AccountImportDecision) async throws -> DecisionAnswer
    ) async throws -> AccountTransferStatus {
        let receipt = try await pending.resume(reference, credential: credential, deadline: deadline,
            owners: owners, protection: protection, authenticationDecisions: authenticationDecisions, decisions: decisions)
        guard let recorded = try await pending.importStatus(reference), recorded.phase == .published,
              let witness = receipt.ownerCommit, recorded.publication == witness else {
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: reference.operation, scope: reference.scope)
        }
        return recorded.status
    }

    func reconcileStage(_ input: ProtectedTransferInput, deadline: MonotonicDeadline) async throws -> AccountTransferStatus? {
        try await pending.reconcileStaging(input, deadline: deadline, protection: protection, readback: readback)?.status
    }

    func reconcilePublication(
        _ reference: PendingAccountImportReference, deadline: MonotonicDeadline
    ) async throws -> AccountTransferStatus? {
        try await pending.reconcilePublication(reference, deadline: deadline)?.status
    }

    func cancel(_ reference: PendingAccountImportReference, deadline: MonotonicDeadline) async throws -> AccountTransferStatus {
        try await pending.cancelImport(reference, deadline: deadline)
        guard let result = try await pending.importStatus(reference), result.phase == .cancelled else {
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: reference.operation, scope: reference.scope)
        }
        return result.status
    }
}

/// File and Vault authority used by the existing M17 pending journal.
struct AccountTransferProtection: Sendable {
    let rootID: UUID
    let files: ProtectedFileStore
    let vault: ScopedVault

    func prepare(_ inspection: AccountTransferInspection) throws -> ProtectedFileReference {
        let input = inspection.input
        return try ProtectedFileReference(id: UUID(), rootID: rootID, owner: .accountTransfer,
            operation: input.operation, scope: input.scope, generations: input.generations, digest: inspection.digest,
            byteCount: inspection.byteCount, revision: 2)
    }

    func retain(_ input: ProtectedTransferInput, as expected: ProtectedFileReference,
                deadline: MonotonicDeadline) async throws -> FileReceipt {
        let authorization = try FileScope(rootID: expected.rootID, owner: .accountTransfer, operation: input.operation,
            scope: input.scope, generations: input.generations, allowedActions: [.write, .rename], deadline: deadline)
        let staged = try ProtectedFileStage(id: expected.id, source: .transfer(input), operation: input.operation,
            scope: input.scope, generations: input.generations, digest: expected.digest, byteCount: expected.byteCount,
            deadline: deadline)
        let receipt = try await files.files(.stage(staged), authorization: authorization)
        guard case .staged(let file) = receipt.outcome else {
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: input.operation, scope: input.scope)
        }
        let promoted = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
        guard promoted.outcome == .promoted(expected) else {
            throw AccountRepositoryFailure.make(.unknownOutcome, operation: input.operation, scope: input.scope)
        }
        return promoted
    }

    func verify(_ record: AccountImportRecord, deadline: MonotonicDeadline,
                admission: PrivateStoreResourceAdmission, promotion: TransferPromotion? = nil) async throws {
        guard let file = record.protectedArtifact, file.rootID == rootID else {
            throw AccountRepositoryFailure.make(.unavailable, operation: record.operation, scope: record.scope)
        }
        try await files.verifyFileCommitments([file], owner: .accountTransfer, deadline: deadline,
            operation: record.operation, admission: admission)
        let partition = try RecoveryPartition(family: .accountTransferState, scope: record.scope, storage: .vault)
        let namespace = VaultNamespaceBinding.accountTransfer(record.candidateID)
        let material = try RecoveryResource(partition: partition, reference: .vault(record.material,
            namespaceDigest: ScopedVault.recoveryNamespaceDigest(for: namespace)))
        try await vault.verifyBackupCommitment(material, namespace: namespace, deadline: deadline,
            operation: record.operation, admission: admission)
        if let promotion {
            let commitments = try Self.destinationCommitments(promotion)
            guard try Set(record.destinationResources()) == Set(commitments.map(\.resource)) else {
                throw AccountRepositoryFailure.make(.userRejected, operation: record.operation, scope: record.scope)
            }
            for commitment in commitments {
                switch commitment.resource.reference {
                case .vault:
                    try await vault.verifyTransferCommitment(commitment.resource, namespace: commitment.namespace,
                        deadline: deadline, operation: record.operation, admission: admission)
                case .file(let file):
                    try await files.verifyFileCommitments([file], owner: file.owner, deadline: deadline,
                        operation: record.operation, admission: admission)
                }
            }
        }
    }

    static func destinationCommitments(_ promotion: TransferPromotion) throws
    -> [(resource: RecoveryResource, namespace: VaultNamespaceBinding?)] {
        var commitments: [(RecoveryResource, VaultNamespaceBinding?)] = []
        func appendVault(_ reference: SecretRef?, family: RecoveryResourceFamily, namespace: VaultNamespaceBinding?) throws {
            guard let reference else { return }
            let partition = try RecoveryPartition(family: family, scope: reference.scope, storage: .vault)
            let digest = try namespace.map(ScopedVault.recoveryNamespaceDigest)
                ?? ScopedVault.recoveryNamespaceDigestForUnnamespacedReference()
            commitments.append((try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest)), namespace))
        }
        try appendVault(promotion.account.account.credentialReference, family: .accountCredentials, namespace: nil)
        if let provider = promotion.provider {
            let namespace = VaultNamespaceBinding.provider(provider.destinationScope.stateKey)
            try appendVault(provider.destinationState.adiIdentifierReference, family: .anisetteState, namespace: namespace)
            try appendVault(provider.destinationState.adiBlobReference, family: .anisetteState, namespace: namespace)
        }
        if let identity = promotion.identity {
            try appendVault(identity.stagedKey, family: .signingKeys,
                            namespace: .signingKeyFingerprint(identity.signingKey.publicKeyFingerprint))
            try appendVault(identity.stagedCertificateMaterial, family: .identityFiles, namespace: nil)
        }
        for file in promotion.requiredFileReferences {
            guard file.owner == .anisette || file.owner == .identities else {
                throw AccountRepositoryFailure.make(.userRejected, operation: promotion.operation, scope: file.scope)
            }
            let partition = try RecoveryPartition(family: file.owner == .anisette ? .anisetteState : .identityFiles,
                                                 scope: file.scope, storage: .files(rootID: file.rootID))
            commitments.append((try RecoveryResource(partition: partition, reference: .file(file)), nil))
        }
        return commitments
    }
}
