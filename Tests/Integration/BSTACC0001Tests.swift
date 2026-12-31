@_spi(AccountTransfer) import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTACC0001Tests: XCTestCase {
    func testPendingImportReopensAndPublishesOnlyAfterFreshAuthentication() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.coordinator(store)
        let pending = try await fixture.stage(repository)
        XCTAssertEqual(pending.phase, .pending)
        try await fixture.assertNoPublishedRecords(store)
        let suppressed = try await store.accountImportWasPublished(digest: pending.digest, scope: pending.scope, schema: fixture.schema)
        XCTAssertFalse(suppressed)
        try await store.close()

        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let accounts = fixture.repository(reopened)
        let resumed = fixture.coordinator(reopened, accounts: accounts)
        let discovered = try await resumed.importStatus(pending.reference)
        XCTAssertEqual(discovered, pending)
        try await fixture.assertNoPublishedRecords(reopened)
        let freeTeam = try fixture.freeMembership()
        let owners = fixture.owners(authenticate: { request in try fixture.proof(request, memberships: [freeTeam]) })
        let receipt = try await fixture.resume(resumed, pending.reference, owners: owners)
        XCTAssertEqual(receipt.ownerCommit?.batchID, pending.transferID)
        let membership = try await reopened.read(owner: .accounts, key: .teamMembership(freeTeam.reference.membershipID),
            scope: fixture.source.scope, generations: fixture.source.generations)
        XCTAssertEqual(membership, .teamMembership(freeTeam))
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.source.scope, requireLoaded: true) { admission in
            try admission.validateSigningKeyAccess(fixture.initialIdentity.stagedKey)
        }
        let published = try await resumed.importStatus(pending.reference)
        XCTAssertEqual(published?.phase, .published)
        XCTAssertEqual(published?.publication, receipt.ownerCommit)
        try await fixture.assertPublishedRecords(reopened, pending: pending.reference)
        let consumed = try await reopened.accountImportWasPublished(digest: pending.digest, scope: pending.scope, schema: fixture.schema)
        XCTAssertTrue(consumed)
        let readback = try await accounts.reconcile(pending.operation)
        XCTAssertEqual(readback, receipt)
        await assertFailure(.staleGeneration) { try await fixture.resume(resumed, pending.reference) }
        try await reopened.close()
    }

    func testIncludesCredentialInputWithoutTreatingItAsVerification() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.coordinator(store)
        let pending = try await fixture.stage(repository)
        let credential = SecretInput(
            id: PST0001StoreFixture.uuid(182), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountCredential,
            operation: pending.operation, scope: pending.scope, generations: pending.generations, deadline: fixture.source.deadline
        )
        let rejectedOwners = fixture.owners(authenticate: { request in
            XCTAssertEqual(request.credential, credential)
            throw AccountRepositoryFailure.make(.userRejected, operation: request.candidate.operation)
        })
        await assertFailure(.userRejected) {
            try await fixture.resume(repository, pending.reference, credential: credential, owners: rejectedOwners)
        }
        try await fixture.assertNoPublishedRecords(store)
        let result = try await fixture.resume(repository, pending.reference, credential: credential)
        XCTAssertEqual(result.ownerCommit?.batchID, pending.transferID)
        try await store.close()
    }

    func testWrongIdentityAndLookalikeProviderDoNotPublish() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.coordinator(store)
        let pending = try await fixture.stage(repository)
        let wrongIdentity = fixture.owners(authenticate: { request in
            try fixture.proof(request, identity: PST0001StoreFixture.verifiedIdentity(dsid: "1120098765"))
        })
        await assertFailure(.userRejected) { try await fixture.resume(repository, pending.reference, owners: wrongIdentity) }
        let wrongProvider = fixture.owners(authenticate: { request in
            try fixture.proof(request, provider: ProviderRevision(providerID: request.provider.providerID,
                configurationRevision: request.provider.configurationRevision,
                generation: ProviderGeneration(rawValue: request.provider.generation.rawValue + 1)))
        })
        await assertFailure(.staleGeneration) { try await fixture.resume(repository, pending.reference, owners: wrongProvider) }
        let foreignMembership = try fixture.freeMembership(accountID: AccountID(rawValue: PST0001StoreFixture.uuid(187)))
        let wrongTeam = fixture.owners(authenticate: { request in
            try fixture.proof(request, memberships: [foreignMembership])
        })
        await assertFailure(.staleGeneration) { try await fixture.resume(repository, pending.reference, owners: wrongTeam) }
        try await fixture.assertNoPublishedRecords(store)
        let readback = try await repository.importStatus(pending.reference)
        XCTAssertEqual(readback?.phase, .pending)
        try await store.close()
    }

    func testRejectedAndCancelledTransferPreservesTheExistingVerifiedAccount() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let account = fixture.initial.account.account
        let scope = try AccountTeamScope(scope: fixture.source.scope, generations: fixture.source.generations)
        let owner = fixture.repository(store)
        let empty = try await store.revision(for: scope.scope, generations: scope.generations)
        _ = try await owner.commit(fixture.plan([.upsert(.account(account))], scope: scope, ordinal: 1),
            expectedRevision: empty, proposed: fixture.ownerState(scope, revision: 1))

        let coordinator = fixture.coordinator(store, accounts: owner)
        let pending = try await fixture.stage(coordinator)
        let denied = fixture.owners(authenticate: { input in
            throw AccountRepositoryFailure.make(.userRejected, operation: input.candidate.operation, scope: input.candidate.scope)
        })
        await assertFailure(.userRejected) { try await fixture.resume(coordinator, pending.reference, owners: denied) }
        let during = try await owner.account(account.reference, scope: scope)
        XCTAssertEqual(during, account)
        try await coordinator.cancelImport(pending.reference, deadline: fixture.source.deadline)
        try await store.close()

        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let active = try await fixture.repository(reopened).account(account.reference, scope: scope)
        XCTAssertEqual(active, account)
        let revision = try await reopened.revision(for: scope.scope, generations: scope.generations)
        XCTAssertEqual(revision.value, 1)
        try await reopened.close()
    }

    func testCancellationAndDuplicateStagingPreserveThePendingOwnerRecord() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.coordinator(store)
        let pending = try await fixture.stage(repository)
        await assertFailure(.userRejected) { try await fixture.stage(repository) }
        let cancelled = fixture.owners(authenticate: { request in
            withUnsafeCurrentTask { $0?.cancel() }
            return try fixture.proof(request)
        })
        await assertFailure(.cancelled) {
            try await Task { try await fixture.resume(repository, pending.reference, owners: cancelled) }.value
        }
        try await fixture.assertNoPublishedRecords(store)
        try await repository.cancelImport(pending.reference, deadline: fixture.source.deadline)
        let readback = try await repository.importStatus(pending.reference)
        XCTAssertEqual(readback?.phase, .cancelled)
        let suppressed = try await store.accountImportWasPublished(digest: pending.digest, scope: pending.scope, schema: fixture.schema)
        XCTAssertFalse(suppressed)
        await assertFailure(.staleGeneration) { try await fixture.resume(repository, pending.reference) }
        try await store.close()
    }

    func testUnknownPublicationReconcilesOriginalWitnessWithoutRepublishing() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.coordinator(store)
        let pending = try await fixture.stage(repository)
        let owners = fixture.owners(prepareCommit: { await store.armAccountImportPublicationFaultForTesting(.unknownAfterSave) })
        await assertFailure(.unknownOutcome) { try await fixture.resume(repository, pending.reference, owners: owners) }
        try await store.close()

        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let accounts = fixture.repository(reopened)
        let resumed = fixture.coordinator(reopened, accounts: accounts)
        let publication = try await resumed.importStatus(pending.reference)
        XCTAssertEqual(publication?.phase, .published)
        let original = try await accounts.reconcile(pending.operation)
        XCTAssertEqual(original.ownerCommit, publication?.publication)
        let reread = try await accounts.reconcile(pending.operation)
        XCTAssertEqual(reread, original)
        try await fixture.assertPublishedRecords(reopened, pending: pending.reference)
        try await reopened.close()
    }

    func testPreparingImportSurvivesInterruptionAndRequiresExactVaultReadback() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let input = try fixture.input()
        let repository = fixture.coordinator(store)
        await assertFailure(.unknownOutcome) {
            try await fixture.stage(repository, owners: fixture.owners(stage: { _ in
                throw AccountRepositoryFailure.make(.unknownOutcome)
            }))
        }
        try await store.close()

        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let next = fixture.coordinator(reopened)
        let notConfirmed = try await next.reconcileStaging(input, deadline: fixture.source.deadline) { _ in nil }
        XCTAssertEqual(notConfirmed?.phase, .preparing)
        let preparing = try XCTUnwrap(notConfirmed)
        let wrong = try XCTUnwrap(fixture.initial.requiredVaultReceipts.first { $0.owner == .identities })
        await assertFailure(.userRejected) {
            try await next.reconcileStaging(input, deadline: fixture.source.deadline) { _ in wrong }
        }
        let approved = try XCTUnwrap(fixture.initial.requiredVaultReceipts.first { $0.owner == .accountTransfer })
        let confirmed = try await next.reconcileStaging(input, deadline: fixture.source.deadline) { record in
            XCTAssertEqual(record, preparing)
            return approved
        }
        XCTAssertEqual(confirmed?.phase, .pending)
        try await fixture.assertNoPublishedRecords(reopened)
        try await reopened.close()
    }

    func testExpiredAttemptAndConcurrentCancellationCannotPublishLateAuthentication() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let coordinator = fixture.coordinator(store)
        let pending = try await fixture.stage(coordinator)
        await assertFailure(.deadlineExceeded) {
            try await coordinator.resume(pending.reference, credential: nil,
                deadline: MonotonicDeadline(instant: fixture.source.clock.now()),
                owners: fixture.owners(authenticate: { _ in
                    XCTFail("Expired attempts cannot dispatch authentication")
                    throw AccountRepositoryFailure.make(.invariantViolation)
                }), authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        let gate = AccountImportTestGate()
        let started = Task {
            try await fixture.resume(coordinator, pending.reference, owners: fixture.owners(authenticate: { request in
                await gate.pause()
                return try fixture.proof(request)
            }))
        }
        await gate.wait()
        await assertFailure(.userRejected) { try await fixture.resume(coordinator, pending.reference) }
        try await fixture.coordinator(store).cancelImport(pending.reference, deadline: fixture.source.deadline)
        await gate.resume()
        await assertFailure(.staleGeneration) { try await started.value }
        try await fixture.assertNoPublishedRecords(store)
        try await store.close()
    }

    func testRollbackKeepsTheOriginalCandidateAndNeverReleasesItsKeyEarly() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let coordinator = fixture.coordinator(store)
        let pending = try await fixture.stage(coordinator)
        let owners = fixture.owners(prepareCommit: { await store.armAccountImportPublicationFaultForTesting(.failAfterFirstMutation) })
        await assertFailure(.persistenceFailure) {
            try await fixture.resume(coordinator, pending.reference, owners: owners)
        }
        try await fixture.assertNoPublishedRecords(store)
        try await store.close()

        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let accounts = fixture.repository(reopened)
        let resumed = fixture.coordinator(reopened, accounts: accounts)
        try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.source.scope, requireLoaded: true) { admission in
            XCTAssertThrowsError(try admission.validateSigningKeyAccess(fixture.initialIdentity.stagedKey))
        }
        let original = try await accounts.reconcile(pending.operation)
        XCTAssertNil(original.ownerCommit)
        let retained = try await resumed.importStatus(pending.reference)
        XCTAssertEqual(retained?.phase, .pending)
        let suppressed = try await reopened.accountImportWasPublished(digest: pending.digest, scope: pending.scope, schema: fixture.schema)
        XCTAssertFalse(suppressed)
        let retainedReference = try XCTUnwrap(retained?.reference)
        let confirmed = try await fixture.resume(resumed, retainedReference)
        XCTAssertEqual(confirmed.ownerCommit?.batchID, pending.transferID)
        XCTAssertEqual(confirmed.intent.mutationOperation, original.intent.mutationOperation)
        XCTAssertNotEqual(confirmed.intent.operation.attemptID, original.intent.operation.attemptID)
        try await fixture.assertPublishedRecords(reopened, pending: retainedReference)
        try await reopened.close()
    }

    func testIncludedPasswordUsesOnlyAnAttemptBoundCredentialAndRejectsMismatchedClaim() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let coordinator = fixture.coordinator(store)
        let wrong = try PST0001StoreFixture.verifiedIdentity(dsid: "1120098765")
        let pending = try await fixture.stage(coordinator, owners: fixture.owners(claim: wrong.claim))
        let staged = SecretInput(
            id: PST0001StoreFixture.uuid(182), issuer: .accountTransfer, intendedConsumer: .accounts, purpose: .accountCredential,
            operation: pending.operation, scope: pending.scope, generations: pending.generations, deadline: fixture.source.deadline
        )
        let owners = fixture.owners(authenticate: { request in
            XCTAssertEqual(request.credential, staged)
            XCTAssertFalse(String(reflecting: request).contains(staged.id.uuidString))
            return try fixture.proof(request)
        }, stagedCredential: staged)
        await assertFailure(.conflictingIdentity) { try await fixture.resume(coordinator, pending.reference, owners: owners) }
        XCTAssertFalse(String(reflecting: pending).contains(wrong.claim.dsid.rawValue))
        try await fixture.assertNoPublishedRecords(store)
        try await store.close()
    }

    func testAccountCRUDRequiresExactRevisionsAndNeverOverwritesDuplicateIdentity() async throws {
        let fixture = try Fixture()
        let value = fixture.initial.account.account
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = fixture.repository(store)
        let scope = try AccountTeamScope(scope: fixture.source.scope, generations: fixture.source.generations)
        let starting = try await store.revision(for: scope.scope, generations: scope.generations)
        let created = try await repository.commit(fixture.plan([.upsert(.account(value))], scope: scope, ordinal: 1),
            expectedRevision: starting, proposed: fixture.ownerState(scope, revision: 1))
        XCTAssertEqual(created.ownerCommit?.scopedRevision, 1)
        let loaded = try await repository.account(value.reference, scope: scope)
        XCTAssertEqual(loaded, value)

        let otherID = AccountID(rawValue: PST0001StoreFixture.uuid(184))
        let otherScope = try AccountTeamScope(
            scope: Scope(installationID: scope.installationID, accountID: otherID), generations: scope.generations)
        let duplicate = try fixture.account(value, id: otherID, revision: 1, status: .verified)
        let otherRevision = try await store.revision(for: otherScope.scope, generations: otherScope.generations)
        await assertFailure(.duplicateIdentity) {
            try await repository.commit(fixture.plan([.upsert(.account(duplicate))], scope: otherScope, ordinal: 2),
                expectedRevision: otherRevision, proposed: fixture.ownerState(otherScope, revision: 2))
        }
        let duplicateAbort = try await repository.reconcile(fixture.operation(2))
        XCTAssertNil(duplicateAbort.ownerCommit)
        let original = try await repository.account(value.reference, scope: scope)
        XCTAssertEqual(original, value)
        let absent = try await repository.account(duplicate.reference, scope: otherScope)
        XCTAssertNil(absent)

        let updated = try fixture.account(value, revision: 2, status: .signedOut)
        let current = try await store.revision(for: scope.scope, generations: scope.generations)
        _ = try await repository.commit(fixture.plan([.upsert(.account(updated))], scope: scope, ordinal: 3),
            expectedRevision: current, proposed: fixture.ownerState(scope, revision: 2))
        await assertFailure(.staleGeneration) { try await repository.account(value.reference, scope: scope) }
        let next = try await store.revision(for: scope.scope, generations: scope.generations)
        _ = try await repository.commit(fixture.plan([.remove(.account(value.reference.accountID), expectedRecordRevision: 2)],
            scope: scope, ordinal: 4), expectedRevision: next, proposed: fixture.ownerState(scope, revision: 3))
        let removed = try await repository.account(updated.reference, scope: scope)
        XCTAssertNil(removed)
        try await store.close()
    }

    func testCurrentPurposeLeasesFenceAccountMutationAndCannotBeRestored() async throws {
        let fixture = try Fixture()
        let store = fixture.source.makeStore()
        _ = try await store.open(fixture.schema)
        let account = fixture.initial.account.account
        let repository = fixture.repository(store)
        let generations = ContextGenerations(account: account.reference.generation, session: SessionGeneration(rawValue: 1))
        let scope = try AccountTeamScope(scope: fixture.source.scope, generations: generations)
        let session = try fixture.session(account, scope: scope, expires: .unknown)
        let starting = try await store.revision(for: scope.scope, generations: scope.generations)
        _ = try await repository.commitAuthenticatedSession(
            fixture.plan([.upsert(.account(account)), .upsert(.session(session))], scope: scope, ordinal: 1),
            expectedRevision: starting, proposed: fixture.ownerState(scope, revision: 1), scope: scope
        ) { session }
        let signing = try await repository.lease(scope, purpose: .signingIdentity)
        let portal = try await repository.lease(scope, purpose: .portalMutation)
        let read = try await repository.lease(scope, purpose: .portalRead)
        XCTAssertEqual(Set([signing.leaseID, portal.leaseID, read.leaseID]).count, 3)
        try await repository.validatePortalSession(read)
        try await repository.validatePortalSession(portal)
        await assertFailure(.userRejected) { try await repository.validatePortalSession(signing) }
        let forged = try SessionLease(leaseID: UUID(), reference: read.reference, scope: read.scope, purpose: read.purpose,
            credentialReference: read.credentialReference, deadline: read.deadline, issuedAt: fixture.source.clock.now())
        await assertFailure(.staleGeneration) { try await repository.validatePortalSession(forged) }
        let gate = AccountImportTestGate()
        let handoff = Task {
            try await repository.withCurrentPortalAuthority(signing: signing, portal: portal) {
                await gate.pause()
                return true
            }
        }
        await gate.wait()
        let state = fixture.ownerState(scope, revision: 2)
        let record = try fixture.account(account, revision: 2, status: .signedOut)
        let plan = try fixture.plan([.upsert(.account(record))], scope: scope, ordinal: 2)
        let current = try await store.revision(for: scope.scope, generations: scope.generations)
        await assertFailure(.unavailable) {
            try await repository.commit(plan, expectedRevision: current, proposed: state)
        }
        await gate.resume()
        let delivered = try await handoff.value
        XCTAssertTrue(delivered)
        _ = try await repository.commit(plan, expectedRevision: current, proposed: state)
        await assertFailure(.staleGeneration) {
            try await repository.withCurrentPortalAuthority(signing: signing, portal: portal) {
                XCTFail("An invalidated session cannot admit handoff")
            }
        }
        try await store.close()
        let reopened = fixture.source.makeStore()
        _ = try await reopened.open(fixture.schema)
        let restored = fixture.repository(reopened)
        await assertFailure(.staleGeneration) { try await restored.validatePortalSession(read) }
        let description = try await restored.restore(session.reference, scope: scope)
        XCTAssertEqual(description, .storedUnverified(session.reference))
        await assertFailure(.unavailable) { try await restored.lease(scope, purpose: .portalMutation) }

        let recovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.source.clock)
        let request = ResourceRecoveryRequest(installationID: scope.installationID, deadline: fixture.source.deadline)
        let view = try await recovery.beginRecovery(request)
        let partition = try RecoveryPartition(family: .accountCredentials, scope: scope.scope, storage: .vault)
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let page = try await restored.inventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(page.entries.map(\.source), [.retained(.session(session.reference.sessionID))])
        guard case .complete(let attestation) = page.end else { return XCTFail("Expected exact retained session inventory") }
        XCTAssertEqual(attestation.inventoryRevision, view.revision.value)
        XCTAssertEqual(attestation.scannedCount, 1)
        XCTAssertFalse(String(reflecting: page.entries).contains(session.credentialReference.id.uuidString))
        await recovery.endRecovery(view)
        try await reopened.close()
    }

    private func assertFailure<Value: Sendable>(
        _ expected: FailureCode, _ work: @Sendable () async throws -> Value,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, expected, "\(error)", file: file, line: line)
        }
    }

    struct Fixture: Sendable {
        let source: PST0001StoreFixture
        let schema: StoreSchema
        let initial: TransferPromotion
        let initialProvider: OwnerApprovedProviderBatch
        let initialIdentity: OwnerApprovedIdentityBatch
        let identity: VerifiedAppleAccountIdentity

        init() throws {
            source = try PST0001StoreFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
            schema = try source.makeSchema(version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
            let revision = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: source.scope,
                                             generations: source.generations, value: 0)
            initial = try source.transferPromotion(expectedStoreRevision: revision)
            initialProvider = try XCTUnwrap(initial.provider)
            initialIdentity = try XCTUnwrap(initial.identity)
            identity = try PST0001StoreFixture.verifiedIdentity()
        }

        func repository(_ store: PrivateStore) -> AccountsRepository {
            AccountsRepository(store: store, schema: schema, clock: source.clock)
        }

        func coordinator(_ store: PrivateStore, accounts: AccountsRepository? = nil) -> PendingAccountTransferCoordinator {
            PendingAccountTransferCoordinator(store: store, schema: schema, clock: source.clock,
                                              accounts: accounts ?? repository(store))
        }

        func input() throws -> ProtectedTransferInput {
            guard case .input(let input) = initial.source else { throw AccountRepositoryFailure.make(.invariantViolation) }
            return input
        }

        func stage(_ repository: PendingAccountTransferCoordinator, owners supplied: AccountTransferOwners? = nil) async throws -> AccountImportRecord {
            try await repository.stage(input(), owners: supplied ?? owners(), decisions: Self.approve)
        }

        func operation(_ ordinal: UInt8) -> OperationIdentity {
            OperationIdentity(operationID: OperationID(rawValue: PST0001StoreFixture.uuid(190 + ordinal)),
                              attemptID: AttemptID(rawValue: PST0001StoreFixture.uuid(200 + ordinal)))
        }

        func plan(_ mutations: [OwnerStoreMutation], scope: AccountTeamScope, ordinal: UInt8) throws -> OwnerMutationPlan {
            try OwnerMutationPlan(id: PST0001StoreFixture.uuid(210 + ordinal), owner: .accounts, operation: operation(ordinal),
                scope: scope.scope, generations: scope.generations, deadline: source.deadline, mutations: mutations)
        }

        func ownerState(_ scope: AccountTeamScope, revision: UInt64) -> ConfigurationGenerationOwnerState {
            ConfigurationGenerationOwnerState(scope: scope.scope, generations: scope.generations, ownerRevision: revision)
        }

        func account(_ original: AccountRecord, id: AccountID? = nil, revision: UInt64,
                     status: AccountLifecycleStatus) throws -> AccountRecord {
            try AccountRecord(reference: AccountReference(accountID: id ?? original.reference.accountID,
                revision: AccountRecordRevision(rawValue: revision), generation: original.reference.generation),
                installationID: original.installationID, emailLocator: original.emailLocator, displayName: original.displayName,
                verifiedIdentity: original.verifiedIdentity, status: status, selectedMembership: nil, credentialReference: nil)
        }

        func session(_ account: AccountRecord, scope: AccountTeamScope,
                     expires: SessionExpiryEvidence) throws -> AuthenticationSessionRecord {
            let reference = try SessionReference(sessionID: SessionID(rawValue: PST0001StoreFixture.uuid(220)), accountID: scope.accountID,
                accountGeneration: account.reference.generation, sessionGeneration: XCTUnwrap(scope.generations.session),
                providerPolicy: ProviderPolicyReference(providerID: initialProvider.destinationScope.revision.providerID,
                                                        revision: initialProvider.destinationScope.revision.configurationRevision))
            return try AuthenticationSessionRecord(reference: reference, verifiedIdentity: identity,
                credentialReference: SecretRef(id: PST0001StoreFixture.uuid(221), owner: .accounts, purpose: .accountCredential,
                    scope: scope.scope, generations: scope.generations, protectionClass: .accountCredential),
                installationID: scope.installationID, acquiredAt: Date(timeIntervalSince1970: 1_799_999_000),
                lastAcceptedAt: nil, expiryEvidence: expires)
        }

        func resume(_ repository: PendingAccountTransferCoordinator, _ pending: PendingAccountImportReference,
                    credential: SecretInput? = nil, owners suppliedOwners: AccountTransferOwners? = nil) async throws
        -> ConfigurationGenerationReceipt {
            try await repository.resume(pending, credential: credential, deadline: source.deadline,
                owners: suppliedOwners ?? owners(), authenticationDecisions: Approver(), decisions: Self.approve)
        }

        func owners(
            authenticate: (@Sendable (PendingAccountAuthenticationRequest) async throws -> PendingAccountAuthentication)? = nil,
            prepareCommit: (@Sendable () async -> Void)? = nil,
            stage: (@Sendable (ProtectedTransferInput) async throws -> VaultReceipt)? = nil,
            claim: AppleAccountIdentityClaim? = nil,
            stagedCredential: SecretInput? = nil
        ) -> AccountTransferOwners {
            AccountTransferOwners(
                inspect: { input, _ in
                    let candidate = AccountTransferCandidate(id: initial.account.candidateID, operation: input.operation,
                        scope: initial.account.scope, revision: initial.account.candidateRevision,
                        emailLocator: initial.account.account.emailLocator, claimedIdentity: claim,
                        stagedMaterial: initial.account.stagedMaterial, deadline: input.deadline)
                    return AccountImportPreparation(candidate: candidate, digest: try SHA256Digest(bytes: Data(repeating: 0xCD, count: 32)),
                        provider: initialProvider.destinationScope.revision, retainedUntil: Date().addingTimeInterval(600))
                }, stage: { _, input in
                    if let stage { return try await stage(input) }
                    return try XCTUnwrap(initial.requiredVaultReceipts.first { $0.owner == .accountTransfer })
                }, prepareCredential: { _, input in input ?? stagedCredential },
                signingKeyReference: { _, _ in initialIdentity.stagedKey },
                authenticate: { request, _ in
                    if let authenticate { return try await authenticate(request) }
                    return try proof(request)
                }, approve: { proof, record, expected, _, _ in
                    let result = try source.transferPromotion(expectedStoreRevision: expected,
                        accountApprovalSessionGeneration: proof.scope.generations.session?.rawValue,
                        pendingImport: record.reference, memberships: proof.memberships)
                    try await PrivateStoreProcessGate.shared.withResourceAdmission(
                        scope: result.destinationScope, requireLoaded: true
                    ) { admission in
                        XCTAssertThrowsError(try admission.validateSigningKeyAccess(XCTUnwrap(result.identity).stagedKey))
                    }
                    if let prepareCommit { await prepareCommit() }
                    return result
                }
            )
        }

        func freeMembership(accountID: AccountID? = nil) throws -> TeamMembershipSnapshot {
            let id = try accountID ?? XCTUnwrap(source.scope.accountID)
            return try TeamMembershipSnapshot(reference: TeamMembershipReference(
                membershipID: TeamMembershipID(rawValue: PST0001StoreFixture.uuid(234)),
                accountTeam: AccountTeamKey(accountID: id, appleTeamID: AppleTeamID(rawValue: "FREE-SYNTHETIC")),
                revision: TeamMembershipRevision(rawValue: 1)),
                displayName: "Synthetic free team", kind: .individual, program: .free, permissionEvidence: [], quotaEvidence: [],
                fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
        }

        func proof(_ request: PendingAccountAuthenticationRequest, identity: VerifiedAppleAccountIdentity? = nil,
                   provider: ProviderRevision? = nil, memberships: [TeamMembershipSnapshot] = []) throws -> PendingAccountAuthentication {
            let scope = try AccountTeamScope(scope: source.scope, generations: ContextGenerations(
                account: source.generations.account, session: SessionGeneration(rawValue: 9)))
            return PendingAccountAuthentication(requestID: request.id, candidate: request.candidate, scope: scope,
                identity: identity ?? self.identity, provider: provider ?? request.provider, memberships: memberships,
                deadline: request.deadline)
        }

        func assertNoPublishedRecords(_ store: PrivateStore, file: StaticString = #filePath, line: UInt = #line) async throws {
            let account = try await read(store, initial.account.account.reference.accountID)
            let provider = try await store.read(owner: .anisette, key: .provider(initialProvider.destinationState.stateID),
                scope: source.scope, generations: source.generations)
            let key = try await store.read(owner: .identities, key: .identity(initialIdentity.destinationReport.identityID),
                scope: source.scope, generations: source.generations)
            XCTAssertNil(account, file: file, line: line)
            XCTAssertNil(provider, file: file, line: line)
            XCTAssertNil(key, file: file, line: line)
        }

        func assertPublishedRecords(_ store: PrivateStore, pending: PendingAccountImportReference) async throws {
            let account = try await read(store, initial.account.account.reference.accountID)
            guard case .account(let value)? = account else { return XCTFail("Verified account is missing") }
            XCTAssertEqual(value.verifiedIdentity, identity)
            let provider = try await store.read(owner: .anisette, key: .provider(initialProvider.destinationState.stateID),
                scope: source.scope, generations: source.generations)
            let key = try await store.read(owner: .identities, key: .identity(initialIdentity.destinationReport.identityID),
                scope: source.scope, generations: source.generations)
            XCTAssertEqual(provider, .provider(initialProvider.destinationState))
            guard case .identityKeyBinding(let identity)? = key else { return XCTFail("Approved identity is missing") }
            XCTAssertEqual(identity.identity, initialIdentity.destinationReport)
            let revision = try await store.revision(for: pending.scope, generations: source.generations)
            XCTAssertEqual(revision.value, 1)
        }

        private func read(_ store: PrivateStore, _ account: AccountID) async throws -> OwnerStoreRecord? {
            try await store.read(owner: .accounts, key: .account(account), scope: source.scope, generations: source.generations)
        }

        static func approve(_ prompt: AccountImportDecision) -> DecisionAnswer {
            Approver.answer(prompt.request)
        }
    }

    private struct Approver: DecisionPort {
        func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
            Self.answer(request)
        }

        static func answer(_ request: DecisionRequest) -> DecisionAnswer {
            DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                           generations: request.generations, choice: .approve)
        }
    }
}

private actor AccountImportTestGate {
    private var entered = false
    private var entrance: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        entrance?.resume()
        entrance = nil
        await withCheckedContinuation { release = $0 }
    }

    func wait() async {
        if entered { return }
        await withCheckedContinuation { entrance = $0 }
    }

    func resume() {
        release?.resume()
        release = nil
    }
}
