import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTPST0001Tests: XCTestCase {
    func testTransferPromotionPublishesOwnerApprovedDestinationStateAtomicallyAndReopens() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let schema = try fixture.makeSchema(version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = fixture.makeStore()
        _ = try await store.open(schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let promotion = try fixture.transferPromotion(expectedStoreRevision: initial)
        let admission = try await admitTransfer(promotion, fixture: fixture, store: store)
        let receipt = try await store.commitConfigurationGenerationOwner(
            .transfer(promotion), expectedRevision: initial, dispatch: admission.dispatch
        )
        XCTAssertEqual(receipt.disposition, .committed)
        XCTAssertEqual(receipt.resultingRevision?.value, 1)

        let checkpoint = try await store.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(checkpoint.state.pending?.ownerCommit)
        try await admission.authority.recordCommitted(admission.intent, witness: witness)

        let accountID = try XCTUnwrap(fixture.scope.accountID)
        let accountRecord = try await store.read(
            owner: .accounts,
            key: .account(accountID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let providerRecord = try await store.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(promotion.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let identityRecord = try await store.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(promotion.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(accountRecord, .account(promotion.account.account))
        XCTAssertEqual(providerRecord, .provider((try XCTUnwrap(promotion.provider)).destinationState))
        XCTAssertEqual(
            identityRecord,
            .identityKeyBinding(try IdentityKeyBindingRecord(
                identity: (try XCTUnwrap(promotion.identity)).destinationReport,
                keyReference: (try XCTUnwrap(promotion.identity)).stagedKey
            ))
        )
        try await store.close()

        let reopened = fixture.makeStore()
        _ = try await reopened.open(schema)
        let reopenedToken = try await reopened.registerConfigurationGenerationAuthority(admission.authority)
        let recovered = try await reopened.reconcileConfigurationGenerationTransition(
            admission.intent, registrationToken: reopenedToken
        )
        XCTAssertEqual(recovered.ownerCommit, witness)
        let reopenedAccount = try await reopened.read(
            owner: .accounts, key: .account(accountID), scope: fixture.scope, generations: fixture.generations
        )
        let reopenedProvider = try await reopened.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(promotion.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let reopenedIdentity = try await reopened.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(promotion.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let reopenedRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(reopenedAccount, .account(promotion.account.account))
        XCTAssertEqual(reopenedProvider, .provider((try XCTUnwrap(promotion.provider)).destinationState))
        XCTAssertEqual(
            reopenedIdentity,
            .identityKeyBinding(try IdentityKeyBindingRecord(
                identity: (try XCTUnwrap(promotion.identity)).destinationReport,
                keyReference: (try XCTUnwrap(promotion.identity)).stagedKey
            ))
        )
        XCTAssertEqual(reopenedRevision.value, 1)
    }

    func testV11TransferUsesOnlyTheExactAdmittedOwnerAttempt() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let store = fixture.makeStore()
        let schema = try StoreSchema(
            id: fixture.schema.id, version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1
        )
        guard case .ready = try await store.open(schema) else { return XCTFail("V3 writer did not open.") }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let transfer = try fixture.transferPromotion(expectedStoreRevision: revision)
        let batch = OwnerMutationBatch.transfer(transfer)

        let registration = ConfigurationGenerationRegistration(
            owner: .accounts, authorityID: PST0001StoreFixture.uuid(191), instanceID: PST0001StoreFixture.uuid(192)
        )
        let intent = try ConfigurationGenerationIntent(
            schemaID: schema.id.rawValue, writerVersion: schema.version, registration: registration,
            operation: transfer.operation,
            previous: ConfigurationGenerationOwnerState(
                scope: Scope(installationID: fixture.installationID), generations: ContextGenerations(), ownerRevision: 0
            ),
            proposed: ConfigurationGenerationOwnerState(
                scope: fixture.scope, generations: fixture.generations, ownerRevision: transfer.account.account.reference.revision.rawValue
            ),
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
        let authority = UnstartedTransferFixtureAuthority(registration: registration)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let prepared = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: fixture.deadline)
        do {
            _ = try await store.commit(batch, expectedRevision: revision)
            XCTFail("The generic transfer entry point cannot cross the generation fence.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let dispatch = try await store.dispatchConfigurationGenerationTransition(prepared)
        await store.armFaultForTesting(.failAfterFirstMutation)
        do {
            _ = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: revision, dispatch: dispatch)
            XCTFail("The injected failure must roll back the owner records and witness.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let failed = try await store.configurationGenerationCheckpoint()
        XCTAssertNil(failed.state.pending?.ownerCommit)
        let key = StoreRecordKey.account(transfer.account.account.reference.accountID)
        let absent = try await store.read(owner: .accounts, key: key, scope: fixture.scope, generations: fixture.generations)
        XCTAssertNil(absent)
        let receipt = try await store.commitConfigurationGenerationOwner(batch, expectedRevision: revision, dispatch: dispatch)
        XCTAssertEqual(receipt.certainty, .confirmed)
        let written = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(written.state.pending?.ownerCommit?.batchID, transfer.transferID)
        XCTAssertEqual(written.state.pending?.ownerCommit?.storeRevision, written.storeRevision.value)
        let persisted = try await store.read(owner: .accounts, key: key, scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(persisted, .account(transfer.account.account))
        try await store.close()
    }

    func testTransferFailureAfterFirstRowRollsBackAllRowsAndStoreRevision() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let schema = try fixture.makeSchema(version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = fixture.makeStore(fault: .failAfterFirstMutation)
        _ = try await store.open(schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let promotion = try fixture.transferPromotion(expectedStoreRevision: initial)
        let admission = try await admitTransfer(promotion, fixture: fixture, store: store)

        do {
            _ = try await store.commitConfigurationGenerationOwner(
                .transfer(promotion), expectedRevision: initial, dispatch: admission.dispatch
            )
            XCTFail("A transaction fault after its first transfer row must fail before commit.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let afterFailure = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let accountID = try XCTUnwrap(fixture.scope.accountID)
        let accountAfterFailure = try await store.read(
            owner: .accounts, key: .account(accountID), scope: fixture.scope, generations: fixture.generations
        )
        let providerAfterFailure = try await store.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(promotion.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let identityAfterFailure = try await store.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(promotion.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(afterFailure.value, 0)
        XCTAssertNil(accountAfterFailure)
        XCTAssertNil(providerAfterFailure)
        XCTAssertNil(identityAfterFailure)
    }

    func testTransferRejectedWhenApprovedAccountRevisionIsMissing() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let schema = try fixture.makeSchema(version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = fixture.makeStore()
        _ = try await store.open(schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let stalePromotion = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            expectedAccountRevision: AccountRecordRevision(rawValue: 7)
        )
        let admission = try await admitTransfer(stalePromotion, fixture: fixture, store: store)

        do {
            _ = try await store.commitConfigurationGenerationOwner(
                .transfer(stalePromotion), expectedRevision: initial, dispatch: admission.dispatch
            )
            XCTFail("The M03 approval expects no prior account row, so the transfer must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let accountID = try XCTUnwrap(fixture.scope.accountID)
        let persistedAccount = try await store.read(
            owner: .accounts, key: .account(accountID), scope: fixture.scope, generations: fixture.generations
        )
        let provider = try await store.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(stalePromotion.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let identity = try await store.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(stalePromotion.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let finalRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertNil(persistedAccount)
        XCTAssertNil(provider)
        XCTAssertNil(identity)
        XCTAssertEqual(finalRevision.value, 0)
    }

    func testConcurrentUnadmittedTransfersCannotBypassTheAccountGenerationFence() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let schema = try fixture.makeSchema(version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = fixture.makeStore()
        _ = try await store.open(schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let first = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: PST0001StoreFixture.uuid(170),
            providerStateID: ProviderStateID(rawValue: PST0001StoreFixture.uuid(172)),
            identityID: IdentityID(rawValue: PST0001StoreFixture.uuid(173)),
            accountDisplayName: "First transfer"
        )
        let second = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: PST0001StoreFixture.uuid(171),
            providerStateID: ProviderStateID(rawValue: PST0001StoreFixture.uuid(174)),
            identityID: IdentityID(rawValue: PST0001StoreFixture.uuid(175)),
            accountDisplayName: "Second transfer"
        )

        async let firstResult = commitCode(store, batch: .transfer(first), revision: initial)
        async let secondResult = commitCode(store, batch: .transfer(second), revision: initial)
        let results = await [firstResult, secondResult]
        XCTAssertEqual(results, [.userRejected, .userRejected])

        let accountID = try XCTUnwrap(fixture.scope.accountID)
        let account = try await store.read(
            owner: .accounts, key: .account(accountID), scope: fixture.scope, generations: fixture.generations
        )
        let firstProvider = try await store.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(first.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let secondProvider = try await store.read(
            owner: .anisette,
            key: .provider((try XCTUnwrap(second.provider)).destinationState.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let firstIdentity = try await store.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(first.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let secondIdentity = try await store.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(second.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertNil(account)
        XCTAssertNil(firstProvider)
        XCTAssertNil(secondProvider)
        XCTAssertNil(firstIdentity)
        XCTAssertNil(secondIdentity)
        let finalRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(finalRevision.value, 0)
    }

    func testTransferUnknownAfterSaveRequiresExactLedgerReconciliation() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 1)))
        let schema = try fixture.makeSchema(version: PrivateStore.certificateRevocationWriterSchemaVersion, minimumReadableVersion: 1)
        let store = fixture.makeStore()
        _ = try await store.open(schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let promotion = try fixture.transferPromotion(expectedStoreRevision: initial)
        let admission = try await admitTransfer(promotion, fixture: fixture, store: store)
        await store.armFaultForTesting(.unknownAfterSave)

        let unknown = try await store.commitConfigurationGenerationOwner(
            .transfer(promotion), expectedRevision: initial, dispatch: admission.dispatch
        )
        guard case .unknown = unknown.disposition else {
            return XCTFail("The simulated post-save uncertainty must remain unknown until reconciliation.")
        }

        let changedApprovals = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: promotion.account.account.displayName,
            approvalNonce: 1
        )
        do {
            _ = try await store.commitConfigurationGenerationOwner(
                .transfer(changedApprovals), expectedRevision: initial, dispatch: admission.dispatch
            )
            XCTFail("Different owner approvals must not reconcile as the saved transfer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let revisionAfterRejectedEvidence = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionAfterRejectedEvidence.value, 1)

        let reconciled = try await store.commitConfigurationGenerationOwner(
            .transfer(promotion), expectedRevision: initial, dispatch: admission.dispatch
        )
        XCTAssertEqual(reconciled.disposition, .committed)
        XCTAssertEqual(reconciled.resultingRevision?.value, 1)

        let incompatiblePayload = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: "Changed on retry"
        )
        let incompatibleReceipt = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: promotion.account.account.displayName,
            promotedFileID: PST0001StoreFixture.uuid(162)
        )
        let incompatibleVaultReceipt = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: promotion.account.account.displayName,
            includeExtraVaultReceipt: true
        )
        let incompatibleAttempt = OperationIdentity(
            operationID: promotion.operation.operationID,
            attemptID: AttemptID(rawValue: PST0001StoreFixture.uuid(201)),
            requestID: promotion.operation.requestID
        )
        let incompatibleOperation = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: promotion.account.account.displayName,
            operation: incompatibleAttempt
        )
        let incompatibleGeneration = try fixture.transferPromotion(
            expectedStoreRevision: initial,
            transferID: promotion.transferID,
            providerStateID: (try XCTUnwrap(promotion.provider)).destinationState.stateID,
            identityID: (try XCTUnwrap(promotion.identity)).destinationReport.identityID,
            accountDisplayName: promotion.account.account.displayName,
            accountApprovalSessionGeneration: 2
        )
        let incompatibleReplays: [(TransferPromotion, FailureCode)] = [
            (incompatiblePayload, .staleGeneration),
            (incompatibleReceipt, .staleGeneration),
            (incompatibleVaultReceipt, .staleGeneration),
            (incompatibleOperation, .userRejected),
            (incompatibleGeneration, .staleGeneration)
        ]
        for (incompatible, expectedCode) in incompatibleReplays {
            do {
                _ = try await store.commitConfigurationGenerationOwner(
                    .transfer(incompatible), expectedRevision: initial, dispatch: admission.dispatch
                )
                XCTFail("A replay with incompatible payload, receipt, operation or approval generation must not reconcile.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, expectedCode)
            }
        }

        let checkpoint = try await store.configurationGenerationCheckpoint()
        let witness = try XCTUnwrap(checkpoint.state.pending?.ownerCommit)
        try await admission.authority.recordCommitted(admission.intent, witness: witness)
        try await store.close()

        let reopened = fixture.makeStore()
        _ = try await reopened.open(schema)
        let reopenedToken = try await reopened.registerConfigurationGenerationAuthority(admission.authority)
        let receipt = try await reopened.reconcileConfigurationGenerationTransition(
            admission.intent, registrationToken: reopenedToken
        )
        XCTAssertEqual(receipt.ownerCommit, witness)

        let accountID = try XCTUnwrap(fixture.scope.accountID)
        let storedAccount = try await reopened.read(
            owner: .accounts, key: .account(accountID), scope: fixture.scope, generations: fixture.generations
        )
        let storedIdentity = try await reopened.read(
            owner: .identities,
            key: .identity((try XCTUnwrap(promotion.identity)).destinationReport.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let storedRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(storedAccount, .account(promotion.account.account))
        XCTAssertEqual(
            storedIdentity,
            .identityKeyBinding(try IdentityKeyBindingRecord(
                identity: (try XCTUnwrap(promotion.identity)).destinationReport,
                keyReference: (try XCTUnwrap(promotion.identity)).stagedKey
            ))
        )
        XCTAssertEqual(storedRevision.value, 1)
    }

    func testArtifactRecordRoundTripsAcrossStoreInstances() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        let opened = try await store.open(fixture.schema)
        XCTAssertNotNil(opened.revision)

        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let artifact = try fixture.artifact()
        let batch = try fixture.batch(record: .artifact(artifact))
        let receipt = try await store.commit(batch, expectedRevision: initialRevision)
        XCTAssertEqual(receipt.disposition, .committed)

        let storedRecord = try await store.read(
            owner: .artifacts,
            key: artifactKey(artifact),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(storedRecord, .artifact(artifact))

        let reopened = fixture.makeStore()
        let reopenedReadiness = try await reopened.open(fixture.schema)
        XCTAssertNotNil(reopenedReadiness.revision)
        let roundTripped = try await reopened.read(
            owner: .artifacts,
            key: artifactKey(artifact),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(roundTripped, .artifact(artifact))

        let revision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revision.value, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.storeURL.path))
        let rootMode = try fileMode(at: fixture.rootURL)
        let storeMode = try fileMode(at: fixture.storeURL)
        XCTAssertEqual(rootMode, 0o700)
        XCTAssertEqual(storeMode, 0o600)
    }

    func testReadRejectsWrongOwnerScopeAndGeneration() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let batch = try fixture.batch(record: .artifact(artifact))
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(batch, expectedRevision: revision)

        do {
            _ = try await store.read(
                owner: .accounts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("A different owner must not read the record")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let otherScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: PST0001StoreFixture.uuid(22))
        )
        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: otherScope,
                generations: fixture.generations
            )
            XCTFail("A different scope must not read the record")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let otherGenerations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: otherGenerations
            )
            XCTFail("A different frozen generation must not read the record")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testReadFailsClosedWhenPersistedOwnerCodeDisagreesWithOwnerBoundKey() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact(byte: 0x5B)
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.corruptRecordOwnerCodeForTesting(.artifact(artifact.id), to: .accounts)

        do {
            _ = try await store.read(
                owner: .artifacts, key: .artifact(artifact.id), scope: fixture.scope, generations: fixture.generations
            )
            XCTFail("A corrupted redundant owner discriminator must not appear as an absent record")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(currentRevision.value, 1)
    }

    func testCompetingCompareAndSwapCommitsCannotBothSucceed() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let first = try fixture.batch(record: .artifact(fixture.artifact(byte: 31)), id: PST0001StoreFixture.uuid(125))
        let second = try fixture.batch(record: .artifact(fixture.artifact(byte: 32)), id: PST0001StoreFixture.uuid(126))

        async let firstResult = commitCode(store, batch: first, revision: revision)
        async let secondResult = commitCode(store, batch: second, revision: revision)
        let results = await [firstResult, secondResult]

        XCTAssertEqual(results.filter { $0 == nil }.count, 1)
        XCTAssertEqual(results.filter { $0 == .staleGeneration }.count, 1)
        let finalRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(finalRevision.value, 1)
    }

    func testCrossInstanceCompareAndSwapRetainsOnlyWinningBatchAfterReopen() async throws {
        let fixture = try makeFixture()
        let firstStore = fixture.makeStore()
        let secondStore = fixture.makeStore()
        let firstReadiness = try await firstStore.open(fixture.schema)
        let secondReadiness = try await secondStore.open(fixture.schema)
        XCTAssertNotNil(firstReadiness.revision)
        XCTAssertNotNil(secondReadiness.revision)
        let firstRevision = try await firstStore.revision(for: fixture.scope, generations: fixture.generations)
        let secondRevision = try await secondStore.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(firstRevision, secondRevision)

        let firstArtifact = try fixture.artifact(byte: 41)
        let secondArtifact = try fixture.artifact(byte: 42)
        let firstBatch = try fixture.batch(record: .artifact(firstArtifact), id: PST0001StoreFixture.uuid(127))
        let secondBatch = try fixture.batch(record: .artifact(secondArtifact), id: PST0001StoreFixture.uuid(128))
        async let firstResult = commitCode(firstStore, batch: firstBatch, revision: firstRevision)
        async let secondResult = commitCode(secondStore, batch: secondBatch, revision: secondRevision)
        let results = await [firstResult, secondResult]
        XCTAssertEqual(results.filter { $0 == nil }.count, 1)
        XCTAssertEqual(results.filter { $0 == .staleGeneration }.count, 1)

        let liveFirstRead = try await firstStore.read(
            owner: .artifacts, key: .artifact(firstArtifact.id), scope: fixture.scope, generations: fixture.generations
        )
        let liveSecondRead = try await secondStore.read(
            owner: .artifacts, key: .artifact(secondArtifact.id), scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual([liveFirstRead, liveSecondRead].compactMap { $0 }.count, 1)

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let firstRead = try await reopened.read(
            owner: .artifacts,
            key: .artifact(firstArtifact.id),
            scope: fixture.scope,
            generations: fixture.generations
        )
        let secondRead = try await reopened.read(
            owner: .artifacts,
            key: .artifact(secondArtifact.id),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual([firstRead, secondRead].compactMap { $0 }.count, 1)
        let reopenedRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(reopenedRevision.value, 1)
    }

    func testAtomicBatchFailureBeforeSaveLeavesNoPartialRecordOrRevision() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore(fault: .failAfterFirstMutation)
        _ = try await store.open(fixture.schema)
        let first = try fixture.artifact(byte: 51)
        let second = try fixture.artifact(byte: 52)
        let batch = try fixture.batch(records: [.artifact(first), .artifact(second)])
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)

        do {
            _ = try await store.commit(batch, expectedRevision: initial)
            XCTFail("A fault after the first staged mutation must reject the complete batch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        let firstRead = try await store.read(owner: .artifacts, key: .artifact(first.id), scope: fixture.scope, generations: fixture.generations)
        let secondRead = try await store.read(owner: .artifacts, key: .artifact(second.id), scope: fixture.scope, generations: fixture.generations)
        let finalRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertNil(firstRead)
        XCTAssertNil(secondRead)
        XCTAssertEqual(finalRevision.value, 0)
    }

    func testOpenRequestsKeepIndividualSchemasAndCancelledWaiterDoesNotCancelInitialization() async throws {
        let compatibleFixture = try makeFixture()
        let compatibleBarrier = PrivateStoreOpenBarrier()
        let compatibleStore = compatibleFixture.makeStore(openBarrier: compatibleBarrier)
        let compatibleFirst = Task { try await compatibleStore.open(compatibleFixture.schema) }
        await compatibleBarrier.waitUntilEntered()
        let compatibleSecond = Task { try await compatibleStore.open(compatibleFixture.schema) }
        await compatibleStore.waitForOpenWaiters(1)
        await compatibleBarrier.release()
        let compatibleFirstResult = try await compatibleFirst.value
        let compatibleSecondResult = try await compatibleSecond.value
        XCTAssertEqual(compatibleFirstResult, compatibleSecondResult)
        guard case .ready = compatibleFirstResult else { return XCTFail("Compatible callers share successful initialization") }

        let fixture = try makeFixture()
        let barrier = PrivateStoreOpenBarrier()
        let store = fixture.makeStore(openBarrier: barrier)
        let first = Task { try await store.open(fixture.schema) }
        await barrier.waitUntilEntered()
        let second = Task { try await store.open(try fixture.makeSchema(version: 2, minimumReadableVersion: 1)) }
        await store.waitForOpenWaiters(1)
        await barrier.release()

        guard case .ready = try await first.value else { return XCTFail("The initializing schema must open") }
        let secondResult = try await second.value
        XCTAssertEqual(secondResult, .migrationRequired(actualVersion: 1))
        let incompatibleLater = try await store.open(try fixture.makeSchema(version: 2, minimumReadableVersion: 1))
        XCTAssertEqual(incompatibleLater, .migrationRequired(actualVersion: 1))

        let cancelFixture = try makeFixture()
        let cancelBarrier = PrivateStoreOpenBarrier()
        let cancelStore = cancelFixture.makeStore(openBarrier: cancelBarrier)
        let initializer = Task { try await cancelStore.open(cancelFixture.schema) }
        await cancelBarrier.waitUntilEntered()
        let waiter = Task { try await cancelStore.open(cancelFixture.schema) }
        await cancelStore.waitForOpenWaiters(1)
        waiter.cancel()
        do {
            _ = try await waiter.value
            XCTFail("Cancelled waiters must be removed without cancelling the shared initializer")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await cancelBarrier.release()
        guard case .ready = try await initializer.value else { return XCTFail("Shared initialization must finish") }
    }

    func testTransientAndProtectionFailuresRetryWithoutResettingStore() async throws {
        let transientFixture = try makeFixture()
        let transientStore = transientFixture.makeStore(fault: .temporarilyUnavailableOnOpen)
        guard case .unavailable = try await transientStore.open(transientFixture.schema) else {
            return XCTFail("The injected first open must be unavailable")
        }
        guard case .ready = try await transientStore.open(transientFixture.schema) else {
            return XCTFail("A transient failure must not be cached permanently")
        }

        let sharedFailureFixture = try makeFixture()
        let sharedFailureBarrier = PrivateStoreOpenBarrier()
        let sharedFailureStore = sharedFailureFixture.makeStore(
            fault: .temporarilyUnavailableOnOpen,
            openBarrier: sharedFailureBarrier
        )
        let failedInitializer = Task { try await sharedFailureStore.open(sharedFailureFixture.schema) }
        await sharedFailureBarrier.waitUntilEntered()
        let failedWaiter = Task { try await sharedFailureStore.open(sharedFailureFixture.schema) }
        await sharedFailureStore.waitForOpenWaiters(1)
        await sharedFailureBarrier.release()
        guard case .unavailable = try await failedInitializer.value,
              case .unavailable = try await failedWaiter.value else {
            return XCTFail("Concurrent callers share the exact failed initialization outcome")
        }
        guard case .ready = try await sharedFailureStore.open(sharedFailureFixture.schema) else {
            return XCTFail("A later call must retry failed shared initialization")
        }

        let protectionFixture = try makeFixture()
        let initiallyBlocked = protectionFixture.makeStore(fault: .failProtectionBeforeOpen)
        guard case .unavailable = try await initiallyBlocked.open(protectionFixture.schema) else {
            return XCTFail("Protection failure before initialization must not expose a writable store")
        }
        guard case .ready = try await initiallyBlocked.open(protectionFixture.schema) else {
            return XCTFail("Protection failure should allow a later safe retry")
        }

        let duringOpenFixture = try makeFixture()
        let duringOpenStore = duringOpenFixture.makeStore(fault: .failProtectionDuringOpen)
        guard case .unavailable = try await duringOpenStore.open(duringOpenFixture.schema) else {
            return XCTFail("Protection failure during open must not expose a writer")
        }
        guard case .ready = try await duringOpenStore.open(duringOpenFixture.schema) else {
            return XCTFail("A failed open may retry without resetting the store")
        }
        let artifact = try protectionFixture.artifact()
        let revision = try await initiallyBlocked.revision(for: protectionFixture.scope, generations: protectionFixture.generations)
        let receipt = try await initiallyBlocked.commit(
            protectionFixture.batch(record: .artifact(artifact)),
            expectedRevision: revision
        )
        XCTAssertEqual(receipt.disposition, .committed)

        let reopenFailure = protectionFixture.makeStore(fault: .failProtectionOnReopen)
        guard case .unavailable = try await reopenFailure.open(protectionFixture.schema) else {
            return XCTFail("Protection failure on reopen must not expose the existing store")
        }
        guard case .ready = try await reopenFailure.open(protectionFixture.schema) else {
            return XCTFail("A reopen protection failure must be retryable without recreating the store")
        }
        let reopenedArtifact = try await reopenFailure.read(
            owner: .artifacts,
            key: .artifact(artifact.id),
            scope: protectionFixture.scope,
            generations: protectionFixture.generations
        )
        XCTAssertEqual(reopenedArtifact, .artifact(artifact))
    }

    func testProtectionFailuresBeforeAndAfterCommitPreserveCorrectCertainty() async throws {
        let beforeFixture = try makeFixture()
        let beforeStore = beforeFixture.makeStore(fault: .failProtectionBeforeCommit)
        _ = try await beforeStore.open(beforeFixture.schema)
        let beforeArtifact = try beforeFixture.artifact(byte: 61)
        let beforeRevision = try await beforeStore.revision(for: beforeFixture.scope, generations: beforeFixture.generations)
        do {
            _ = try await beforeStore.commit(
                beforeFixture.batch(record: .artifact(beforeArtifact)),
                expectedRevision: beforeRevision
            )
            XCTFail("Required protection failure must prevent a commit")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }
        let absent = try await beforeStore.read(
            owner: .artifacts,
            key: .artifact(beforeArtifact.id),
            scope: beforeFixture.scope,
            generations: beforeFixture.generations
        )
        XCTAssertNil(absent)

        let afterFixture = try makeFixture()
        let afterStore = afterFixture.makeStore(fault: .failProtectionAfterCommit)
        _ = try await afterStore.open(afterFixture.schema)
        let afterArtifact = try afterFixture.artifact(byte: 62)
        let afterRevision = try await afterStore.revision(for: afterFixture.scope, generations: afterFixture.generations)
        let uncertain = try await afterStore.commit(
            afterFixture.batch(record: .artifact(afterArtifact)),
            expectedRevision: afterRevision
        )
        XCTAssertEqual(uncertain.certainty, .unknown)
        XCTAssertNil(uncertain.resultingRevision)

        let reconciliationStore = afterFixture.makeStore()
        guard case .ready = try await reconciliationStore.open(afterFixture.schema) else {
            return XCTFail("Reopening must reapply protection and expose committed state for reconciliation")
        }
        let reconciled = try await reconciliationStore.read(
            owner: .artifacts,
            key: .artifact(afterArtifact.id),
            scope: afterFixture.scope,
            generations: afterFixture.generations
        )
        XCTAssertEqual(reconciled, .artifact(afterArtifact))
    }

    func testMetadataRevisionRejectsMalformedValuesAndSupportsZeroAndMaximum() async throws {
        for invalid in ["", "letters", "-1", "18446744073709551616"] {
            let fixture = try makeFixture()
            let store = fixture.makeStore()
            _ = try await store.open(fixture.schema)
            let artifact = try fixture.artifact()
            let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
            _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: initial)
            try await store.setStoreMetadataRevisionForTesting(invalid)

            do {
                _ = try await store.revision(for: fixture.scope, generations: fixture.generations)
                XCTFail("Malformed metadata revision \(invalid.debugDescription) must fail closed")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            let reopened = fixture.makeStore()
            guard case .corrupt = try await reopened.open(fixture.schema) else {
                return XCTFail("Corrupt revision metadata must not become writable")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.storeURL.path))
        }

        let zeroFixture = try makeFixture()
        let zeroStore = zeroFixture.makeStore()
        guard case .ready(let initialRevision) = try await zeroStore.open(zeroFixture.schema) else {
            return XCTFail("Canonical zero revision is a valid initial value")
        }
        XCTAssertEqual(initialRevision.value, 0)

        let maximumFixture = try makeFixture()
        let maximumStore = maximumFixture.makeStore()
        _ = try await maximumStore.open(maximumFixture.schema)
        try await maximumStore.setStoreMetadataRevisionForTesting(String(UInt64.max))
        let maximumReopen = maximumFixture.makeStore()
        guard case .ready(let maximumRevision) = try await maximumReopen.open(maximumFixture.schema) else {
            return XCTFail("UInt64.max is a valid revision representation")
        }
        XCTAssertEqual(maximumRevision.value, UInt64.max)
    }

    func testMetadataRevisionOverflowDoesNotCommitOwnerBatch() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        try await store.setStoreMetadataRevisionForTesting(String(UInt64.max))
        let scopedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(scopedRevision.value, 0)
        let artifact = try fixture.artifact(byte: 0x5A)

        do {
            _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: scopedRevision)
            XCTFail("The global metadata revision must not wrap and must roll back the owner batch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invariantViolation)
        }

        let absent = try await store.read(
            owner: .artifacts, key: .artifact(artifact.id), scope: fixture.scope, generations: fixture.generations
        )
        let after = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertNil(absent)
        XCTAssertEqual(after.value, 0)
    }

    func testMissingMetadataAfterCommitFailsClosedWithoutDeletingDatabase() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.removeStoreMetadataRowForTesting()

        let reopened = fixture.makeStore()
        guard case .corrupt = try await reopened.open(fixture.schema) else {
            return XCTFail("A missing required metadata row must not initialize an existing database")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.storeURL.path))
    }

    func testLockedAndIncompatibleStoresNeverBecomeBlankReadyStores() async throws {
        let fixture = try makeFixture()
        let locked = fixture.makeStore(fault: .lockedOnOpen)
        let firstReadiness = try await locked.open(fixture.schema)
        guard case .locked(let firstFailure) = firstReadiness else {
            return XCTFail("An initially locked store must remain explicitly locked")
        }
        XCTAssertEqual(firstFailure, lockedFailure())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.storeURL.path))
        guard case .ready = try await locked.open(fixture.schema) else {
            return XCTFail("A locked store must be safely reopenable after protection becomes available")
        }

        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)

        let newerSchema = try fixture.makeSchema(version: 2, minimumReadableVersion: 1)
        let incompatible = fixture.makeStore()
        let migrationState = try await incompatible.open(newerSchema)
        XCTAssertEqual(migrationState, .migrationRequired(actualVersion: 1))
        let preserved = try await store.read(
            owner: .artifacts,
            key: artifactKey(artifact),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(preserved, .artifact(artifact))
    }

    func testCorruptDatabaseAndPayloadFailClosedWithoutChangingRevision() async throws {
        let corruptFixture = try makeFixture()
        try FileManager.default.createDirectory(
            at: corruptFixture.rootURL,
            withIntermediateDirectories: true
        )
        let corruptBytes = Data("not a sqlite database".utf8)
        try corruptBytes.write(to: corruptFixture.storeURL)
        let corruptStore = corruptFixture.makeStore()
        guard case .corrupt = try await corruptStore.open(corruptFixture.schema) else {
            return XCTFail("A corrupt existing store must not be initialized as empty")
        }
        XCTAssertEqual(try Data(contentsOf: corruptFixture.storeURL), corruptBytes)

        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.corruptRecordPayload(for: artifactKey(artifact), with: Data([0xFF, 0x00]))

        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("Malformed payload must not be exposed as a Domain record")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let afterDecodeFailure = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(afterDecodeFailure.value, 1)
    }

    func testCorruptExistingRecordCannotBeOverwrittenByAValidUpsert() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let original = try fixture.artifact(byte: 0x39)
        let firstRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(original)), expectedRevision: firstRevision)
        try await store.corruptRecordPayload(for: .artifact(original.id), with: Data([0xFF]))

        let replacement = try ArtifactRef(
            id: original.id,
            byteCount: original.byteCount + 1,
            manifestID: original.manifestID,
            storageReferenceID: original.storageReferenceID
        )
        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await store.commit(
                fixture.batch(record: .artifact(replacement), id: PST0001StoreFixture.uuid(129)),
                expectedRevision: currentRevision
            )
            XCTFail("A write must not erase a corrupt committed record before reconciliation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let afterRejection = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(afterRejection.value, 1)
        do {
            _ = try await store.read(
                owner: .artifacts,
                key: .artifact(original.id),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("The original corrupt bytes must remain unavailable rather than be silently replaced")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
    }

    func testUnsupportedCodecVersionIsRejectedWithoutAdvancingOwnerRevision() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.setRecordCodecVersion(for: artifactKey(artifact), to: 99)

        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("Unknown payload codec versions must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let current = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(current.value, 1)
    }

    func testCodecRejectsUnknownPayloadFieldsInsteadOfDroppingThem() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.addUnknownRecordPayloadField(for: artifactKey(artifact), name: "futureField")

        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("Unknown fields in a v1 payload must not be silently discarded")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let unchangedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(unchangedRevision.value, 1)
    }

    func testOwnerBoundReadRejectsMalformedPersistedOperationIdentity() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .artifact(artifact)), expectedRevision: revision)
        try await store.corruptRecordOperationData(for: artifactKey(artifact), with: Data([0xFF]))

        do {
            _ = try await store.read(
                owner: .artifacts,
                key: artifactKey(artifact),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("Malformed persisted operation identity must not expose a DTO")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let unchangedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(unchangedRevision.value, 1)
    }

    func testDiskFullCancellationAndUnknownCommitHaveExplicitOutcomes() async throws {
        let diskFixture = try makeFixture()
        let diskStore = diskFixture.makeStore(fault: .diskFullBeforeSave)
        _ = try await diskStore.open(diskFixture.schema)
        let artifact = try diskFixture.artifact()
        let initial = try await diskStore.revision(for: diskFixture.scope, generations: diskFixture.generations)
        do {
            _ = try await diskStore.commit(diskFixture.batch(record: .artifact(artifact)), expectedRevision: initial)
            XCTFail("Injected disk-full failure must not report a commit")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let missingAfterDiskFailure = try await diskStore.read(
            owner: .artifacts,
            key: artifactKey(artifact),
            scope: diskFixture.scope,
            generations: diskFixture.generations
        )
        XCTAssertNil(missingAfterDiskFailure)
        let revisionAfterDiskFailure = try await diskStore.revision(
            for: diskFixture.scope,
            generations: diskFixture.generations
        )
        XCTAssertEqual(revisionAfterDiskFailure.value, 0)

        let cancelledFixture = try makeFixture(now: 500, deadline: 1_000)
        let cancelledStore = cancelledFixture.makeStore()
        _ = try await cancelledStore.open(cancelledFixture.schema)
        let cancelledBatch = try cancelledFixture.batch(record: .artifact(cancelledFixture.artifact()))
        let cancelledRevision = try await cancelledStore.revision(
            for: cancelledFixture.scope,
            generations: cancelledFixture.generations
        )
        let cancellation = await Task<FailureCode?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await commitCode(
                cancelledStore,
                batch: cancelledBatch,
                revision: cancelledRevision
            )
        }.value
        XCTAssertEqual(cancellation, .cancelled)

        let unknownFixture = try makeFixture()
        let unknownStore = unknownFixture.makeStore(fault: .unknownAfterSave)
        _ = try await unknownStore.open(unknownFixture.schema)
        let unknownArtifact = try unknownFixture.artifact()
        let unknownRevision = try await unknownStore.revision(
            for: unknownFixture.scope,
            generations: unknownFixture.generations
        )
        let receipt = try await unknownStore.commit(
            unknownFixture.batch(record: .artifact(unknownArtifact)),
            expectedRevision: unknownRevision
        )
        XCTAssertEqual(receipt.certainty, .unknown)
        XCTAssertNil(receipt.resultingRevision)
        let reconciled = try await unknownStore.read(
            owner: .artifacts,
            key: artifactKey(unknownArtifact),
            scope: unknownFixture.scope,
            generations: unknownFixture.generations
        )
        XCTAssertEqual(reconciled, .artifact(unknownArtifact))
    }

    func testExpiredBatchAndConfigurationRecordPreserveLastGoodValue() async throws {
        let expiredFixture = try makeFixture(now: 1_000, deadline: 1_000)
        let expiredStore = expiredFixture.makeStore()
        _ = try await expiredStore.open(expiredFixture.schema)
        let initial = try await expiredStore.revision(for: expiredFixture.scope, generations: expiredFixture.generations)
        do {
            _ = try await expiredStore.commit(
                expiredFixture.batch(record: .artifact(try expiredFixture.artifact())),
                expectedRevision: initial
            )
            XCTFail("An inclusively expired batch must not mutate the store")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let expiredRevision = try await expiredStore.revision(
            for: expiredFixture.scope,
            generations: expiredFixture.generations
        )
        XCTAssertEqual(expiredRevision.value, 0)

        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact()
        let artifactBatch = try fixture.batch(record: .artifact(artifact))
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(artifactBatch, expectedRevision: revision)

        let config = try fixture.configurationRecord()
        let configRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let configReceipt = try await store.commit(
            fixture.batch(record: .configuration(config), id: PST0001StoreFixture.uuid(130)),
            expectedRevision: configRevision
        )
        XCTAssertEqual(configReceipt.disposition, .committed)
        let configRead = try await store.read(
            owner: .configuration,
            key: .configuration(config.id),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(configRead, .configuration(config))
        let stillPresent = try await store.read(
            owner: .artifacts,
            key: artifactKey(artifact),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(stillPresent, .artifact(artifact))
        let afterRejectedRecord = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(afterRejectedRecord.value, 2)
    }

    func testConfigurationCodecRejectsUnknownFieldsAndPreservesCommittedSnapshot() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let snapshot = try fixture.configurationRecord()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .configuration(snapshot)), expectedRevision: revision)
        try await store.addUnknownRecordPayloadField(for: .configuration(snapshot.id), name: "unreviewedField")

        do {
            _ = try await store.read(
                owner: .configuration,
                key: .configuration(snapshot.id),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("The private settings projection must reject unknown fields")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let preservedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(preservedRevision.value, 1)
    }

    func testProviderRecordRoundTripsOnlyOpaqueReferencesAndTypedState() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let provider = try fixture.providerRecord()
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .provider(provider)), expectedRevision: revision)
        let read = try await store.read(
            owner: .anisette,
            key: .provider(provider.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(read, .provider(provider))

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let afterReopen = try await reopened.read(
            owner: .anisette,
            key: .provider(provider.stateID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(afterReopen, .provider(provider))
    }

    func testAccountAndTeamOwnerRecordsRoundTripTheirCompletePublicValues() async throws {
        let accountGeneration = AccountGeneration(rawValue: 7)
        let accountFixture = try makeFixture(generations: ContextGenerations(account: accountGeneration))
        let accountStore = accountFixture.makeStore()
        _ = try await accountStore.open(accountFixture.schema)
        let account = try accountFixture.accountRecord()
        let accountRevision = try await accountStore.revision(for: accountFixture.scope, generations: accountFixture.generations)
        _ = try await accountStore.commit(accountFixture.batch(record: .account(account)), expectedRevision: accountRevision)
        let accountRead = try await accountStore.readHistorical(
            owner: .accounts,
            key: .account(account.reference.accountID),
            scope: accountFixture.scope,
            generations: accountFixture.generations
        )
        XCTAssertEqual(accountRead?.historicalRecord, .account(account))
        XCTAssertThrowsError(try XCTUnwrap(accountRead).valueForCurrentWork()) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }

        let sessionFixture = try makeFixture(generations: ContextGenerations(
            account: accountGeneration,
            session: SessionGeneration(rawValue: 8)
        ))
        let sessionStore = sessionFixture.makeStore()
        _ = try await sessionStore.open(sessionFixture.schema)
        let session = try sessionFixture.sessionRecord()
        let sessionRevision = try await sessionStore.revision(for: sessionFixture.scope, generations: sessionFixture.generations)
        _ = try await sessionStore.commit(sessionFixture.batch(record: .session(session)), expectedRevision: sessionRevision)
        let sessionRead = try await sessionStore.read(
            owner: .accounts,
            key: .session(session.reference.sessionID),
            scope: sessionFixture.scope,
            generations: sessionFixture.generations
        )
        XCTAssertEqual(sessionRead, .session(session))

        let team = try accountFixture.teamMembership()
        let teamRevision = try await accountStore.revision(for: accountFixture.scope, generations: accountFixture.generations)
        _ = try await accountStore.commit(
            accountFixture.batch(record: .teamMembership(team), id: PST0001StoreFixture.uuid(131)),
            expectedRevision: teamRevision
        )
        let teamRead = try await accountStore.readHistorical(
            owner: .accounts,
            key: .teamMembership(team.reference.membershipID),
            scope: accountFixture.scope,
            generations: accountFixture.generations
        )
        XCTAssertEqual(teamRead?.historicalRecord, .teamMembership(team))
        XCTAssertThrowsError(try XCTUnwrap(teamRead).valueForCurrentWork()) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }

        let reopened = accountFixture.makeStore()
        _ = try await reopened.open(accountFixture.schema)
        let reopenedAccount = try await reopened.readHistorical(
            owner: .accounts,
            key: .account(account.reference.accountID),
            scope: accountFixture.scope,
            generations: accountFixture.generations
        )
        let reopenedTeam = try await reopened.readHistorical(
            owner: .accounts,
            key: .teamMembership(team.reference.membershipID),
            scope: accountFixture.scope,
            generations: accountFixture.generations
        )
        XCTAssertEqual(reopenedAccount?.historicalRecord, .account(account))
        XCTAssertThrowsError(try XCTUnwrap(reopenedAccount).valueForCurrentWork()) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        XCTAssertEqual(reopenedTeam?.historicalRecord, .teamMembership(team))
        XCTAssertThrowsError(try XCTUnwrap(reopenedTeam).valueForCurrentWork()) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
    }

    func testIdentityDevicePairingAndCatalogRecordsRoundTripAcrossStoreInstances() async throws {
        let identityFixture = try makeFixture(generations: ContextGenerations(account: AccountGeneration(rawValue: 12)))
        let identity = try identityFixture.identityReport()
        let identityRead = try await persistAndReopen(
            .identity(identity), owner: .identities, key: .identity(identity.identityID), fixture: identityFixture
        )
        XCTAssertEqual(identityRead, .identity(identity))

        let deviceID = DeviceID(rawValue: PST0001StoreFixture.uuid(77))
        let deviceGenerations = ContextGenerations(
            device: DeviceGeneration(rawValue: 13),
            pairing: PairingGeneration(rawValue: 14)
        )
        let deviceFixture = try makeFixture(generations: deviceGenerations, deviceID: deviceID)
        let device = try deviceFixture.deviceIdentity()
        let deviceRead = try await persistAndReopen(
            .device(device), owner: .devices, key: .device(deviceID), fixture: deviceFixture
        )
        XCTAssertEqual(deviceRead, .device(device))

        let pairing = try deviceFixture.pairingRecord()
        let pairingRead = try await persistAndReopen(
            .pairing(pairing), owner: .devices, key: .pairing(pairing.identity), fixture: deviceFixture,
            batchID: PST0001StoreFixture.uuid(132)
        )
        XCTAssertEqual(pairingRead, .pairing(pairing))

        let sourceID = SourceID(rawValue: PST0001StoreFixture.uuid(78))
        let catalogFixture = try makeFixture(sourceID: sourceID)
        let application = try catalogFixture.catalogApplication()
        let catalogRead = try await persistAndReopen(
            .catalogApplication(application), owner: .catalog, key: .catalogApplication(application.key), fixture: catalogFixture
        )
        XCTAssertEqual(catalogRead, .catalogApplication(application))

        let teamID = AppleTeamID(rawValue: "PORTALTEAM")
        let portalGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 21),
            session: SessionGeneration(rawValue: 22),
            team: TeamGeneration(rawValue: 23)
        )
        let portalFixture = try makeFixture(generations: portalGenerations, teamID: teamID)
        let snapshot = try portalFixture.portalSnapshot()
        let portalRead = try await persistAndReopen(
            .portalSnapshot(snapshot), owner: .portal,
            key: .portalSnapshot(scope: snapshot.scope.scope, kind: snapshot.kind, revision: snapshot.revision),
            fixture: portalFixture
        )
        XCTAssertEqual(portalRead, .portalSnapshot(snapshot))

        let profileFixture = try makeFixture(generations: portalGenerations, teamID: teamID)
        let profileSet = try profileFixture.profileSet()
        let profileRead = try await persistAndReopen(
            .profileSet(profileSet), owner: .provisioning,
            key: .profileSet(operation: profileSet.operation, revision: profileSet.revision),
            fixture: profileFixture
        )
        XCTAssertEqual(profileRead, .profileSet(profileSet))

        let installedDeviceID = DeviceID(rawValue: PST0001StoreFixture.uuid(86))
        let installedFixture = try makeFixture(deviceID: installedDeviceID, installedBundleID: "org.example.synthetic")
        let installed = try installedFixture.installedApplication()
        let installedRead = try await persistAndReopen(
            .installedApplication(installed), owner: .appManagement,
            key: .installedApplication(installed.installedApplicationID), fixture: installedFixture
        )
        XCTAssertEqual(installedRead, .installedApplication(installed))
    }

    func testNotificationAndWidgetProjectionsRoundTripTheirBoundedPublicFields() async throws {
        let deviceID = DeviceID(rawValue: PST0001StoreFixture.uuid(91))
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 31),
            device: DeviceGeneration(rawValue: 32),
            pairing: PairingGeneration(rawValue: 33)
        )
        let fixture = try makeFixture(
            generations: generations,
            deviceID: deviceID,
            installedBundleID: "org.example.widget"
        )
        let notificationContext = try NotificationContext(
            scope: fixture.scope,
            generations: generations,
            notificationGeneration: NotificationGeneration(rawValue: 34)
        )
        let notificationRequestID = RequestID(rawValue: PST0001StoreFixture.uuid(92))
        let authorizationRequest = try AuthorizationRequest(
            requestID: notificationRequestID,
            context: notificationContext,
            deadline: fixture.deadline
        )
        let authorization = try AuthorizationObservation(
            requestID: notificationRequestID,
            context: notificationContext,
            status: .authorized,
            permissions: [.alert],
            observedAt: fixture.clock.now(),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let notificationID = NotificationID(
            installationID: fixture.installationID,
            subjectID: .device(deviceID),
            kind: NotificationKind.backgroundRefreshTip.identifier,
            eventGeneration: notificationContext.notificationGeneration
        )
        let request = try NotificationRequest(
            id: notificationID,
            idempotencyKey: RequestID(rawValue: PST0001StoreFixture.uuid(93)),
            context: notificationContext,
            subject: .device(deviceID),
            kind: .backgroundRefreshTip,
            copy: .backgroundRefreshTip,
            routingIntent: .notificationSettings,
            schedule: NotificationScheduleConstraints(
                fireAt: Date(timeIntervalSince1970: 100),
                expiresAt: Date(timeIntervalSince1970: 200)
            ),
            deadline: fixture.deadline
        )
        let notification = try NotificationProjection(
            idempotencyKey: RequestID(rawValue: PST0001StoreFixture.uuid(94)),
            context: notificationContext,
            revision: ProjectionRevision(rawValue: 35),
            authorizationRequest: authorizationRequest,
            authorization: authorization,
            requests: [request],
            deadline: fixture.deadline
        )
        let notificationRead = try await persistAndReopen(
            .notificationProjection(notification), owner: .notifications,
            key: .notification(notification.idempotencyKey), fixture: fixture
        )
        XCTAssertEqual(notificationRead, .notificationProjection(notification))

        let widgetContext = try WidgetProjectionContext(
            scope: fixture.scope,
            scopeGeneration: ScopeGeneration(rawValue: 36),
            generations: generations
        )
        let widgetIdentity = WidgetProjectionIdentity(
            revision: ProjectionRevision(rawValue: 37),
            schemaVersion: WidgetProjection.currentSchemaVersion
        )
        let applicationKey = InstalledApplicationKey(
            deviceID: deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "org.example.widget")
        )
        let application = try WidgetApplicationSnapshot(
            installedApplicationID: InstalledAppID(rawValue: PST0001StoreFixture.uuid(95)),
            key: applicationKey,
            revision: InstalledApplicationRevision(rawValue: 38),
            displayName: WidgetPresentationText("Synthetic app"),
            installedVersion: ReleaseVersion(rawValue: "1.2.3"),
            activity: .unknown,
            updateStatus: .available(ReleaseVersion(rawValue: "1.2.4"))
        )
        let operation = try WidgetOperationSummary(
            identity: fixture.operationIdentity(),
            kind: .install,
            state: .recoveryRequired,
            certainty: .unknown,
            scope: fixture.scope,
            scopeGeneration: widgetContext.scopeGeneration,
            generations: generations,
            issue: .operationOutcomeUnknown
        )
        let generatedAt = Date(timeIntervalSince1970: 100)
        let reloadIntent = try WidgetReloadIntent(
            requestID: RequestID(rawValue: PST0001StoreFixture.uuid(96)),
            context: widgetContext,
            projectionIdentity: widgetIdentity,
            reason: .projectionChanged,
            notBefore: generatedAt,
            expiresAt: Date(timeIntervalSince1970: 150)
        )
        let widget = try WidgetProjection(
            identity: widgetIdentity,
            context: widgetContext,
            generatedAt: generatedAt,
            expiresAt: Date(timeIntervalSince1970: 200),
            condition: .partial,
            applications: [application],
            operations: [operation],
            refresh: WidgetRefreshSummary(schedulingState: .unknown, lastOperation: operation),
            issues: [.operationOutcomeUnknown],
            supportedActions: [.openApplication, .openUpdates],
            reloadIntent: reloadIntent
        )
        let widgetRead = try await persistAndReopen(
            .widgetProjection(widget), owner: .widgets,
            key: .widget(widget.identity), fixture: fixture, batchID: PST0001StoreFixture.uuid(133)
        )
        XCTAssertEqual(widgetRead, .widgetProjection(widget))

        let reader = fixture.makeStore()
        _ = try await reader.open(fixture.schema)
        let projections: [(StoreOwner, StoreRecordKey)] = [
            (.notifications, .notification(notification.idempotencyKey)),
            (.widgets, .widget(widget.identity))
        ]
        let wrongScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: PST0001StoreFixture.uuid(97)),
            deviceID: deviceID,
            appID: .installed(applicationKey)
        )
        let wrongGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 99),
            device: generations.device,
            pairing: generations.pairing
        )
        for (owner, key) in projections {
            do {
                _ = try await reader.read(owner: .accounts, key: key, scope: fixture.scope, generations: generations)
                XCTFail("A projection must not be readable through a different owner")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            do {
                _ = try await reader.read(owner: owner, key: key, scope: wrongScope, generations: generations)
                XCTFail("A projection must not cross account scope")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            do {
                _ = try await reader.read(owner: owner, key: key, scope: fixture.scope, generations: wrongGenerations)
                XCTFail("A projection must not cross a frozen generation")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
        }

        let notificationKey = StoreRecordKey.notification(notification.idempotencyKey)
        try await reader.addUnknownRecordPayloadField(for: notificationKey, name: "unrecognizedNestedField")
        do {
            _ = try await reader.read(
                owner: .notifications,
                key: notificationKey,
                scope: fixture.scope,
                generations: generations
            )
            XCTFail("Unknown nested notification fields must not be ignored")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        for key in [StoreRecordKey.widget(widget.identity)] {
            try await reader.corruptRecordPayload(for: key, with: Data([0xFF, 0x00]))
            do {
                let owner: StoreOwner = key.owner
                _ = try await reader.read(owner: owner, key: key, scope: fixture.scope, generations: generations)
                XCTFail("Corrupt projection payloads must fail closed")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
        }
    }

    func testWidgetSuccessSummaryPersistsItsOriginalCommitEvidence() async throws {
        let fixture = try makeFixture()
        let context = try WidgetProjectionContext(
            scope: fixture.scope,
            scopeGeneration: ScopeGeneration(rawValue: 1),
            generations: fixture.generations
        )
        let identity = WidgetProjectionIdentity(
            revision: ProjectionRevision(rawValue: 1),
            schemaVersion: WidgetProjection.currentSchemaVersion
        )
        let operationIdentity = fixture.operationIdentity()
        let digest = try SHA256Digest(bytes: Data(repeating: 0x4A, count: 32))
        let receipt = OperationCommitReceipt(
            operationID: operationIdentity.operationID,
            attemptID: operationIdentity.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: digest),
            observedEffectIDs: [EffectID(rawValue: PST0001StoreFixture.uuid(98))],
            outcomeDigest: digest,
            committedAt: Date(timeIntervalSince1970: 100)
        )
        let successfulSummary = try WidgetOperationSummary(
            identity: operationIdentity,
            kind: .install,
            state: .succeeded,
            certainty: .confirmed,
            scope: fixture.scope,
            scopeGeneration: context.scopeGeneration,
            generations: fixture.generations,
            commitReceipt: receipt
        )
        let projection = try WidgetProjection(
            identity: identity,
            context: context,
            generatedAt: Date(timeIntervalSince1970: 100),
            expiresAt: Date(timeIntervalSince1970: 200),
            condition: .current,
            applications: [],
            operations: [successfulSummary],
            refresh: WidgetRefreshSummary(schedulingState: .notScheduled),
            supportedActions: []
        )
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .widgetProjection(projection)), expectedRevision: revision)
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let restored = try await reopened.read(
            owner: .widgets,
            key: .widget(identity),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(restored, .widgetProjection(projection))
    }

    private func persistAndReopen(
        _ record: OwnerStoreRecord,
        owner: StoreOwner,
        key: StoreRecordKey,
        fixture: PST0001StoreFixture,
        batchID: UUID = PST0001StoreFixture.uuid(7)
    ) async throws -> OwnerStoreRecord? {
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: record, id: batchID), expectedRevision: initial)
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        return try await reopened.read(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
    }

    func testDescriptionsDoNotExposeArtifactStorageReferenceAndValuesAreSendable() throws {
        let fixture = try makeFixture()
        let artifact = try fixture.artifact()
        XCTAssertFalse(String(describing: artifact).contains(artifact.storageReferenceID.uuidString))
        XCTAssertFalse(String(reflecting: artifact).contains(artifact.storageReferenceID.uuidString))
        requireSendable(PrivateStoreFault.self)
        requireSendable(PrivateStore.self)
    }

    func testPreviouslyUnsupportedOwnerRecordsRoundTripExactlyAcrossReopen() async throws {
        let signingFixture = try makeFixture()
        let signed = try signingFixture.signingArtifact()
        let signedRead = try await persistAndReopen(
            .signingArtifact(signed), owner: .artifacts, key: .signingArtifact(signed.id), fixture: signingFixture
        )
        XCTAssertEqual(signedRead, .signingArtifact(signed))

        let backupDeviceID = DeviceID(rawValue: PST0001StoreFixture.uuid(111))
        let backupFixture = try makeFixture(deviceID: backupDeviceID)
        let backup = try backupFixture.backupManifest()
        let backupRead = try await persistAndReopen(
            .backup(backup), owner: .backups, key: .backup(backup.id), fixture: backupFixture
        )
        XCTAssertEqual(backupRead, .backup(backup))

        let operationFixture = try makeFixture()
        let snapshot = try operationFixture.operationSnapshot()
        let snapshotRead = try await persistAndReopen(
            .operation(snapshot), owner: .operations, key: .operation(snapshot.operationID), fixture: operationFixture
        )
        XCTAssertEqual(snapshotRead, .operation(snapshot))

        let failedOperationFixture = try makeFixture()
        let failedSnapshot = try failedOperationFixture.operationSnapshot(includingFailure: true)
        let failedSnapshotRead = try await persistAndReopen(
            .operation(failedSnapshot),
            owner: .operations,
            key: .operation(failedSnapshot.operationID),
            fixture: failedOperationFixture
        )
        XCTAssertEqual(failedSnapshotRead, .operation(failedSnapshot))
    }

    func testNewOwnerRecordKindsRejectWrongOwnerAndCorruptPersistedOwner() async throws {
        let signingFixture = try makeFixture()
        let signing = try signingFixture.signingArtifact()
        let backupFixture = try makeFixture(deviceID: DeviceID(rawValue: PST0001StoreFixture.uuid(141)))
        let backup = try backupFixture.backupManifest()
        let operationFixture = try makeFixture()
        let operation = try operationFixture.operationSnapshot()
        let widgetFixture = try makeFixture()
        let widget = try widgetFixture.widgetProjection()
        let cases: [(PST0001StoreFixture, OwnerStoreRecord)] = [
            (signingFixture, .signingArtifact(signing)),
            (backupFixture, .backup(backup)),
            (operationFixture, .operation(operation)),
            (widgetFixture, .widgetProjection(widget))
        ]

        for (fixture, record) in cases {
            let store = fixture.makeStore()
            _ = try await store.open(fixture.schema)
            let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
            _ = try await store.commit(fixture.batch(record: record), expectedRevision: revision)

            do {
                _ = try await store.read(
                    owner: .accounts,
                    key: record.key,
                    scope: fixture.scope,
                    generations: fixture.generations
                )
                XCTFail("A newly supported owner record must not be readable through another owner")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }

            try await store.corruptRecordOwnerCodeForTesting(record.key, to: .accounts)
            do {
                _ = try await store.read(
                    owner: record.owner,
                    key: record.key,
                    scope: fixture.scope,
                    generations: fixture.generations
                )
                XCTFail("A corrupted persisted owner discriminator must fail closed")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            let unchanged = try await store.revision(for: fixture.scope, generations: fixture.generations)
            XCTAssertEqual(unchanged.value, 1)
        }
    }

    func testNewOwnerRecordKindsRejectMalformedPersistedPayloads() async throws {
        let signingFixture = try makeFixture()
        let signing = try signingFixture.signingArtifact()
        let backupFixture = try makeFixture(deviceID: DeviceID(rawValue: PST0001StoreFixture.uuid(142)))
        let backup = try backupFixture.backupManifest()
        let operationFixture = try makeFixture()
        let operation = try operationFixture.operationSnapshot()
        let widgetFixture = try makeFixture()
        let widget = try widgetFixture.widgetProjection()
        let cases: [(PST0001StoreFixture, OwnerStoreRecord)] = [
            (signingFixture, .signingArtifact(signing)),
            (backupFixture, .backup(backup)),
            (operationFixture, .operation(operation)),
            (widgetFixture, .widgetProjection(widget))
        ]

        for (fixture, record) in cases {
            let store = fixture.makeStore()
            _ = try await store.open(fixture.schema)
            let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
            _ = try await store.commit(fixture.batch(record: record), expectedRevision: revision)
            try await store.corruptRecordPayload(for: record.key, with: Data([0xFF, 0x00]))
            do {
                _ = try await store.read(
                    owner: record.owner,
                    key: record.key,
                    scope: fixture.scope,
                    generations: fixture.generations
                )
                XCTFail("A malformed newly supported payload must fail closed")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            let unchanged = try await store.revision(for: fixture.scope, generations: fixture.generations)
            XCTAssertEqual(unchanged.value, 1)
        }
    }

    func testPersistedMonotonicRecordsAreHistoricalButNotCurrentAfterRestart() async throws {
        let fixture = try makeFixture(
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 1),
                device: DeviceGeneration(rawValue: 1)
            ),
            deviceID: DeviceID(rawValue: PST0001StoreFixture.uuid(121))
        )
        let projection = try fixture.notificationProjection()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .notificationProjection(projection)), expectedRevision: revision)

        let sameProcessReader = fixture.makeStore()
        _ = try await sameProcessReader.open(fixture.schema)
        let current = try await sameProcessReader.readHistorical(
            owner: .notifications,
            key: .notification(projection.idempotencyKey),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(current?.freshness, .currentProcess)
        XCTAssertEqual(try current?.valueForCurrentWork(), .notificationProjection(projection))

        await sameProcessReader.simulateProcessRestartForTesting()
        let historical = try await sameProcessReader.readHistorical(
            owner: .notifications,
            key: .notification(projection.idempotencyKey),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(historical?.freshness, .requiresRevalidation)
        XCTAssertEqual(historical?.historicalRecord, .notificationProjection(projection))
        XCTAssertThrowsError(try historical?.valueForCurrentWork())
        do {
            _ = try await sameProcessReader.read(
                owner: .notifications,
                key: .notification(projection.idempotencyKey),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("Raw process-relative monotonic values must not authorize work after process restart")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        XCTAssertThrowsError(try projection.validate(
            currentContext: projection.context,
            currentRevision: projection.revision,
            currentNotificationGeneration: projection.context.notificationGeneration,
            at: MonotonicInstant(uptimeNanoseconds: projection.deadline.instant.uptimeNanoseconds),
            wallClock: Date(timeIntervalSince1970: 150)
        ))
    }

    func testSessionRecordRequiresOwnerRevalidationAfterRestart() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 2)
        ))
        let session = try fixture.sessionRecord()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await store.commit(fixture.batch(record: .session(session)), expectedRevision: initial)

        let reopenedInProcess = fixture.makeStore()
        _ = try await reopenedInProcess.open(fixture.schema)
        let current = try await reopenedInProcess.readHistorical(
            owner: .accounts,
            key: .session(session.reference.sessionID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(current?.freshness, .currentProcess)
        XCTAssertEqual(try current?.valueForCurrentWork(), .session(session))

        await reopenedInProcess.simulateProcessRestartForTesting()
        let historical = try await reopenedInProcess.readHistorical(
            owner: .accounts,
            key: .session(session.reference.sessionID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(historical?.freshness, .requiresRevalidation)
        XCTAssertEqual(historical?.historicalRecord, .session(session))
        XCTAssertThrowsError(try historical?.valueForCurrentWork())
        do {
            _ = try await reopenedInProcess.read(
                owner: .accounts,
                key: .session(session.reference.sessionID),
                scope: fixture.scope,
                generations: fixture.generations
            )
            XCTFail("A reconstructed account session must not authorize current work after restart.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testTemporalRecordFreshnessTracksExactCommittedLifecycle() async throws {
        let fixture = try makeFixture(generations: ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            session: SessionGeneration(rawValue: 1)
        ))
        let initialRecord = try fixture.sessionRecord()
        let key = StoreRecordKey.session(initialRecord.reference.sessionID)
        let owner: StoreOwner = .accounts
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let initialBatch = try fixture.batch(record: .session(initialRecord), id: PST0001StoreFixture.uuid(203))
        _ = try await store.commit(initialBatch, expectedRevision: initialRevision)

        let afterCreate = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let replacement = try fixture.sessionRecord(acquiredAt: Date(timeIntervalSinceReferenceDate: 222_333.75))
        let staleReplacement = try fixture.sessionRecord(acquiredAt: Date(timeIntervalSinceReferenceDate: 222_333.875))
        let replacementBatch = try fixture.batch(record: .session(replacement), id: PST0001StoreFixture.uuid(204))
        let staleReplacementBatch = try fixture.batch(record: .session(staleReplacement), id: PST0001StoreFixture.uuid(205))
        _ = try await store.commit(replacementBatch, expectedRevision: afterCreate)

        do {
            _ = try await store.commit(staleReplacementBatch, expectedRevision: afterCreate)
            XCTFail("A stale record replacement must not alter the current incarnation or its freshness.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterReplace = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let replaced = try await store.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(afterReplace.value, 2)
        XCTAssertEqual(replaced?.freshness, .currentProcess)
        XCTAssertEqual(replaced?.historicalRecord, .session(replacement))

        let failedStore = fixture.makeStore(fault: .failAfterFirstMutation)
        _ = try await failedStore.open(fixture.schema)
        let rolledBackRecord = try fixture.sessionRecord(acquiredAt: Date(timeIntervalSinceReferenceDate: 222_334.0))
        let rolledBackBatch = try fixture.batch(record: .session(rolledBackRecord), id: PST0001StoreFixture.uuid(206))
        do {
            _ = try await failedStore.commit(
                rolledBackBatch,
                expectedRevision: afterReplace
            )
            XCTFail("The injected failed replacement must roll back.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let afterRollback = try await store.read(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        let afterRollbackFreshness = try await store.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )?.freshness
        XCTAssertEqual(afterRollback, .session(replacement))
        XCTAssertEqual(afterRollbackFreshness, .currentProcess)

        let deletePlan = try OwnerMutationPlan(
            id: PST0001StoreFixture.uuid(202),
            owner: owner,
            operation: fixture.operationIdentity(),
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            mutations: [.remove(key, expectedRecordRevision: 2)]
        )
        let deleteReceipt = try await store.commit(
            .ownerChanges(deletePlan),
            expectedRevision: afterReplace
        )
        XCTAssertEqual(deleteReceipt.resultingRevision?.value, 3)
        let afterDeleteHistorical = try await store.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        let afterDeleteCurrent = try await store.read(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertNil(afterDeleteHistorical)
        XCTAssertNil(afterDeleteCurrent)

        let afterDelete = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let recreateBatch = try fixture.batch(record: .session(initialRecord), id: PST0001StoreFixture.uuid(207))
        _ = try await store.commit(recreateBatch, expectedRevision: afterDelete)
        let recreated = try await store.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(recreated?.freshness, .currentProcess)
        XCTAssertEqual(recreated?.historicalRecord, .session(initialRecord))

        let sameProcessReopen = fixture.makeStore()
        _ = try await sameProcessReopen.open(fixture.schema)
        let reopenedFreshness = try await sameProcessReopen.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )?.freshness
        XCTAssertEqual(reopenedFreshness, .currentProcess)

        let afterRecreate = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let uncertainRecord = try fixture.sessionRecord(acquiredAt: Date(timeIntervalSinceReferenceDate: 222_334.25))
        let uncertainBatch = try fixture.batch(record: .session(uncertainRecord), id: PST0001StoreFixture.uuid(208))
        let uncertainStore = fixture.makeStore(fault: .unknownAfterSave)
        _ = try await uncertainStore.open(fixture.schema)
        let uncertainReceipt = try await uncertainStore.commit(uncertainBatch, expectedRevision: afterRecreate)
        guard case .unknown = uncertainReceipt.disposition else {
            return XCTFail("An uncertain replacement must remain unknown until the exact ledger retry.")
        }
        let uncertainHistorical = try await sameProcessReopen.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(uncertainHistorical?.historicalRecord, .session(uncertainRecord))
        XCTAssertEqual(uncertainHistorical?.freshness, .requiresRevalidation)
        do {
            _ = try await sameProcessReopen.read(owner: owner, key: key, scope: fixture.scope, generations: fixture.generations)
            XCTFail("An uncertain replacement must not inherit the previous incarnation's freshness marker.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let reconciled = try await sameProcessReopen.commit(uncertainBatch, expectedRevision: afterRecreate)
        XCTAssertEqual(reconciled.disposition, .committed)
        let reconciledFreshness = try await sameProcessReopen.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )?.freshness
        XCTAssertEqual(reconciledFreshness, .currentProcess)

        await sameProcessReopen.simulateProcessRestartForTesting()
        let afterRestart = try await sameProcessReopen.readHistorical(
            owner: owner, key: key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(afterRestart?.historicalRecord, .session(uncertainRecord))
        XCTAssertEqual(afterRestart?.freshness, .requiresRevalidation)
        do {
            _ = try await sameProcessReopen.read(owner: owner, key: key, scope: fixture.scope, generations: fixture.generations)
            XCTFail("A historical temporal record must fail closed after process restart.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testUnknownCommitReconcilesExactBatchAndRejectsSupersededRetry() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore(fault: .unknownAfterSave)
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact(byte: 0x61)
        let batch = try fixture.batch(record: .artifact(artifact))
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let unknown = try await store.commit(batch, expectedRevision: initial)
        XCTAssertEqual(unknown.certainty, .unknown)
        XCTAssertNil(unknown.resultingRevision)

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reconciled = try await reopened.commit(batch, expectedRevision: initial)
        XCTAssertEqual(reconciled.disposition, .committed)
        XCTAssertEqual(reconciled.resultingRevision?.value, 1)
        let afterReconcile = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(afterReconcile.value, 1)

        let competingBatch = try fixture.batch(
            record: .artifact(fixture.artifact(byte: 0x62)),
            id: PST0001StoreFixture.uuid(134)
        )
        _ = try await reopened.commit(competingBatch, expectedRevision: afterReconcile)
        let advanced = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(advanced.value, 2)
        do {
            _ = try await reopened.commit(batch, expectedRevision: initial)
            XCTFail("An exact historical commit may not be reported current after a later writer supersedes it")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let preservedArtifact = try await reopened.read(
            owner: .artifacts, key: .artifact(artifact.id), scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(preservedArtifact, .artifact(artifact))
        let finalRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(finalRevision.value, 2)
    }

    func testUnknownBeforeSaveLeavesNoMutationAndAllowsExactRetry() async throws {
        let fixture = try makeFixture()
        let store = fixture.makeStore(fault: .unknownBeforeSave)
        _ = try await store.open(fixture.schema)
        let artifact = try fixture.artifact(byte: 0x63)
        let batch = try fixture.batch(record: .artifact(artifact))
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let unknown = try await store.commit(batch, expectedRevision: initial)
        XCTAssertEqual(unknown.certainty, .unknown)
        let beforeRetry = try await store.read(
            owner: .artifacts, key: .artifact(artifact.id), scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertNil(beforeRetry)
        let revisionBeforeRetry = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionBeforeRetry.value, 0)

        let committed = try await store.commit(batch, expectedRevision: initial)
        XCTAssertEqual(committed.disposition, .committed)
        let revisionAfterRetry = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionAfterRetry.value, 1)
    }

    private func artifactKey(_ artifact: ArtifactRef) -> StoreRecordKey {
        .artifact(artifact.id)
    }

    private func admitTransfer(
        _ promotion: TransferPromotion,
        fixture: PST0001StoreFixture,
        store: PrivateStore
    ) async throws -> TransferAdmissionFixture {
        let schema = try fixture.makeSchema(
            version: PrivateStore.certificateRevocationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let registration = ConfigurationGenerationRegistration(
            owner: .accounts,
            authorityID: PST0001StoreFixture.uuid(191),
            instanceID: PST0001StoreFixture.uuid(192)
        )
        let intent = try ConfigurationGenerationIntent(
            schemaID: schema.id.rawValue,
            writerVersion: schema.version,
            registration: registration,
            operation: promotion.operation,
            previous: ConfigurationGenerationOwnerState(
                scope: Scope(installationID: fixture.installationID),
                generations: ContextGenerations(),
                ownerRevision: 0
            ),
            proposed: ConfigurationGenerationOwnerState(
                scope: promotion.destinationScope,
                generations: promotion.destinationGenerations,
                ownerRevision: promotion.account.account.reference.revision.rawValue
            ),
            expectedStoreRevision: checkpoint.storeRevision.value,
            expectedAdmissionRevision: checkpoint.state.admissionRevision
        )
        let authority = TransferFixtureAuthority(registration: registration)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let preparation = try await store.beginConfigurationGenerationTransition(
            intent,
            registrationToken: token,
            deadline: fixture.deadline
        )
        let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
        return TransferAdmissionFixture(intent: intent, authority: authority, dispatch: dispatch)
    }

    private func makeFixture(
        now: UInt64 = 100,
        deadline: UInt64 = 10_000,
        generations: ContextGenerations = ContextGenerations(),
        deviceID: DeviceID? = nil,
        sourceID: SourceID? = nil,
        teamID: AppleTeamID? = nil,
        installedBundleID: String? = nil
    ) throws -> PST0001StoreFixture {
        let fixture = try PST0001StoreFixture(
            now: now, deadline: deadline, generations: generations, deviceID: deviceID, sourceID: sourceID,
            teamID: teamID, installedBundleID: installedBundleID
        )
        let rootURL = fixture.rootURL
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }
        return fixture
    }

    private func fileMode(at url: URL) throws -> Int {
        guard let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber else {
            throw CocoaError(.fileReadUnknown)
        }
        return mode.intValue & 0o777
    }

    private func lockedFailure() -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .unavailable,
                phase: .committing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            )
        )
    }

}

struct PST0001StoreFixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let scope: Scope
    let generations: ContextGenerations
    let schema: StoreSchema
    let clock: FixedStoreClock
    let deadline: MonotonicDeadline

    var storeURL: URL { rootURL.appendingPathComponent("ByStore.sqlite") }

    init(
        now: UInt64 = 100,
        deadline: UInt64 = 10_000,
        generations: ContextGenerations = ContextGenerations(),
        deviceID: DeviceID? = nil,
        sourceID: SourceID? = nil,
        teamID: AppleTeamID? = nil,
        installedBundleID: String? = nil
    ) throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0001-\(UUID().uuidString)", isDirectory: true)
        self.generations = generations
        installationID = InstallationID(rawValue: Self.uuid(1))
        let installedKey = deviceID.flatMap { device in
            installedBundleID.map { InstalledApplicationKey(deviceID: device, effectiveBundleID: EffectiveBundleID(rawValue: $0)) }
        }
        scope = try Scope(
            installationID: installationID,
            accountID: AccountID(rawValue: Self.uuid(2)),
            teamID: teamID,
            deviceID: deviceID,
            appID: installedKey.map(ApplicationScopeID.installed),
            sourceID: sourceID
        )
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(3)),
            version: 1,
            minimumReadableVersion: 1
        )
        clock = FixedStoreClock(instant: MonotonicInstant(uptimeNanoseconds: now))
        self.deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadline))
    }

    func makeSchema(version: UInt32, minimumReadableVersion: UInt32) throws -> StoreSchema {
        try StoreSchema(
            id: schema.id,
            version: version,
            minimumReadableVersion: minimumReadableVersion
        )
    }

    func makeStore(
        fault: PrivateStoreFault = .none,
        openBarrier: PrivateStoreOpenBarrier? = nil
    ) -> PrivateStore {
        PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            fault: fault,
            openBarrier: openBarrier
        )
    }

    func artifact(byte: UInt8 = 0xA5) throws -> ArtifactRef {
        let digest = try SHA256Digest(bytes: Data(repeating: byte, count: 32))
        return try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: digest),
                kind: ArtifactKindID(rawValue: "synthetic")
            ),
            byteCount: 16,
            storageReferenceID: Self.uuid(byte)
        )
    }

    func signingArtifact() throws -> SigningArtifact {
        let source = try artifact(byte: 0x71)
        let manifestID = ManifestID(digest: try SHA256Digest(bytes: Data(repeating: 0x72, count: 32)))
        let signedDigest = try SHA256Digest(bytes: Data(repeating: 0x73, count: 32))
        let signedArtifact = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: signedDigest),
                kind: ArtifactKindID(rawValue: "signed-ipa")
            ),
            byteCount: 256,
            manifestID: manifestID,
            storageReferenceID: Self.uuid(114)
        )
        return try SigningArtifact(restoring:
            SigningArtifactID(
                recordID: SigningArtifactRecordID(rawValue: Self.uuid(115)),
                contentDigest: SigningArtifactContentDigest(digest: signedDigest)
            ),
            artifact: signedArtifact,
            operation: operationIdentity(),
            parentArtifactID: source.id,
            inputManifestID: manifestID,
            certificateID: CertificateID(digest: try SHA256Digest(bytes: Data(repeating: 0x74, count: 32))),
            profileBindings: [SigningProfileBinding(
                targetPath: try BundleRelativePath(rawValue: "Payload/Synthetic.app"),
                profileID: ProfileID(digest: try SHA256Digest(bytes: Data(repeating: 0x75, count: 32)))
            )],
            signingPlanDigest: ArtifactPlanDigest(
                digest: try SHA256Digest(bytes: Data(repeating: 0x76, count: 32))
            ),
            verificationReport: nil
        )
    }

    func backupManifest() throws -> BackupManifest {
        guard let deviceID = scope.deviceID else { throw StoreFixtureError.missingDevice }
        let effectiveBundleID = EffectiveBundleID(rawValue: "org.example.synthetic")
        let installedKey = InstalledApplicationKey(deviceID: deviceID, effectiveBundleID: effectiveBundleID)
        let manifestDigest = try SHA256Digest(bytes: Data(repeating: 0x77, count: 32))
        let manifestArtifact = try ArtifactRef(
            id: ArtifactID(
                digest: ArtifactContentDigest(digest: manifestDigest),
                kind: ArtifactKindID(rawValue: "backup-manifest")
            ),
            byteCount: 128,
            storageReferenceID: Self.uuid(116)
        )
        let backupID = BackupID(
            recordID: BackupRecordID(rawValue: Self.uuid(117)),
            manifestDigest: BackupManifestDigest(digest: manifestDigest)
        )
        let helperArtifact = try artifact(byte: 0x78)
        return try BackupManifest(
            restoring: backupID,
            operation: operationIdentity(),
            scope: scope,
            generations: generations,
            installedApplicationID: InstalledAppID(rawValue: Self.uuid(118)),
            installedKey: installedKey,
            installedRevision: InstalledApplicationRevision(rawValue: 1),
            originalBundleID: OriginalBundleID(rawValue: "org.example.original"),
            effectiveBundleID: effectiveBundleID,
            capturedVersion: "1.0.0",
            capturedBuild: nil,
            sourceReleaseID: nil,
            deviceID: deviceID,
            accountID: scope.accountID,
            teamID: scope.teamID,
            helper: try BackupHelperIdentity(
                effectiveBundleID: EffectiveBundleID(rawValue: "org.example.backuphelper"),
                version: "1.0.0",
                artifact: helperArtifact
            ),
            helperNonce: Self.uuid(119),
            transferRootID: Self.uuid(120),
            capturedAt: Date(timeIntervalSince1970: 100),
            operatingSystemVersion: "18.0",
            profileMappingRevision: 1,
            groupMappingRevision: 1,
            originalPayload: try artifact(byte: 0x79),
            originalSigner: nil,
            appGroups: [],
            expectedRoots: [.documents, .library],
            capturedRoots: [.documents, .library],
            exclusions: [],
            skippedEntries: [],
            entries: [],
            totalBytes: 0,
            completeness: .complete,
            manifestReceipt: manifestArtifact,
            integrityEvidence: RedactedEvidence(
                level: .cryptographicallyVerified,
                expectedDigest: manifestDigest,
                actualDigest: manifestDigest
            )
        )
    }

    func operationSnapshot(includingFailure: Bool = false) throws -> OperationSnapshot {
        let identity = operationIdentity()
        let context = try FrozenContext(
            operationID: identity.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 500)),
            interactionPolicy: .foreground
        )
        let plan = try OperationPlan(
            kind: .install,
            context: context,
            requestID: identity.requestID ?? RequestID(rawValue: Self.uuid(6)),
            version: OperationPlanVersion(
                revision: 1,
                digest: try SHA256Digest(bytes: Data(repeating: 0x7A, count: 32))
            ),
            deadline: deadline
        )
        let unknownEffect: OperationEffect? = includingFailure ? nil : try OperationEffect(
            restoring: OperationEffectIntent(
                operationID: identity.operationID,
                effectID: EffectID(rawValue: Self.uuid(135)),
                attemptID: identity.attemptID,
                planVersion: plan.version,
                kind: .backupTransfer,
                scope: scope,
                generations: generations,
                subjectIDs: [.operation(identity.operationID)],
                deadline: deadline,
                requiresObservation: true
            ),
            status: .unknown,
            certainty: .unknown,
            receipt: nil,
            observation: nil
        )
        let failure = includingFailure ? Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .persistenceFailure,
                phase: .committing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: identity.operationID,
            attemptID: identity.attemptID,
            scope: scope
        ) : nil
        return try OperationSnapshot(
            restoring: plan,
            attemptID: identity.attemptID,
            revision: EventSequence(rawValue: 3),
            state: includingFailure ? .failed : .recoveryRequired,
            phase: includingFailure ? .committing : .observing,
            progress: try OperationProgress(
                completedUnits: 1,
                totalUnits: nil,
                sequence: EventSequence(rawValue: 3)
            ),
            effects: unknownEffect.map { [$0] } ?? [],
            cancellationRequested: !includingFailure,
            failure: failure,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: includingFailure ? nil : .effectOutcomeUnknown,
            executionMode: .normal,
            retryOf: nil
        )
    }

    func notificationProjection() throws -> NotificationProjection {
        guard let deviceID = scope.deviceID else { throw StoreFixtureError.missingDevice }
        let context = try NotificationContext(
            scope: scope,
            generations: generations,
            notificationGeneration: NotificationGeneration(rawValue: 1)
        )
        let authorizationID = RequestID(rawValue: Self.uuid(122))
        let authorizationRequest = try AuthorizationRequest(
            requestID: authorizationID,
            context: context,
            deadline: deadline
        )
        let authorization = try AuthorizationObservation(
            requestID: authorizationID,
            context: context,
            status: .authorized,
            permissions: [.alert],
            observedAt: clock.now(),
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let notificationID = NotificationID(
            installationID: installationID,
            subjectID: .device(deviceID),
            kind: NotificationKind.backgroundRefreshTip.identifier,
            eventGeneration: context.notificationGeneration
        )
        let request = try NotificationRequest(
            id: notificationID,
            idempotencyKey: RequestID(rawValue: Self.uuid(123)),
            context: context,
            subject: .device(deviceID),
            kind: .backgroundRefreshTip,
            copy: .backgroundRefreshTip,
            routingIntent: .notificationSettings,
            schedule: NotificationScheduleConstraints(
                fireAt: Date(timeIntervalSince1970: 100),
                expiresAt: Date(timeIntervalSince1970: 200)
            ),
            deadline: deadline
        )
        return try NotificationProjection(
            idempotencyKey: RequestID(rawValue: Self.uuid(124)),
            context: context,
            revision: ProjectionRevision(rawValue: 1),
            authorizationRequest: authorizationRequest,
            authorization: authorization,
            requests: [request],
            deadline: deadline
        )
    }

    func widgetProjection() throws -> WidgetProjection {
        let context = try WidgetProjectionContext(
            scope: scope,
            scopeGeneration: ScopeGeneration(rawValue: 1),
            generations: generations
        )
        return try WidgetProjection(
            identity: WidgetProjectionIdentity(
                revision: ProjectionRevision(rawValue: 1),
                schemaVersion: WidgetProjection.currentSchemaVersion
            ),
            context: context,
            generatedAt: Date(timeIntervalSince1970: 100),
            expiresAt: Date(timeIntervalSince1970: 200),
            condition: .current,
            applications: [],
            operations: [],
            refresh: WidgetRefreshSummary(schedulingState: .notScheduled),
            supportedActions: []
        )
    }

    func batch(record: OwnerStoreRecord, id: UUID = Self.uuid(7)) throws -> OwnerMutationBatch {
        try batch(records: [record], id: id)
    }

    func batch(records: [OwnerStoreRecord], id: UUID = Self.uuid(7)) throws -> OwnerMutationBatch {
        guard let first = records.first else { throw StoreFixtureError.emptyBatch }
        let operation = operationIdentity()
        let plan = try OwnerMutationPlan(
            id: id,
            owner: first.owner,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: records.map(OwnerStoreMutation.upsert)
        )
        return .ownerChanges(plan)
    }

    func transferPromotion(
        expectedStoreRevision: StoreRevision,
        transferID: UUID = Self.uuid(144),
        providerStateID: ProviderStateID = ProviderStateID(rawValue: Self.uuid(151)),
        identityID: IdentityID = IdentityID(rawValue: Self.uuid(81)),
        accountDisplayName: String? = "Synthetic transferred account",
        expectedAccountRevision: AccountRecordRevision? = nil,
        operation suppliedOperation: OperationIdentity? = nil,
        approvalNonce: UInt8 = 0,
        accountApprovalSessionGeneration: UInt64? = nil,
        promotedFileID: UUID = Self.uuid(161),
        includeExtraVaultReceipt: Bool = false,
        pendingImport: PendingAccountImportReference? = nil,
        verified: Bool = true,
        memberships: [TeamMembershipSnapshot] = [],
        stagedMaterial: SecretRef? = nil,
        stagedADI: SecretRef? = nil,
        stagedSigningKey: SecretRef? = nil,
        email: AccountEmailLocator? = nil,
        providerGenerations: ContextGenerations? = nil
    ) throws -> TransferPromotion {
        let accountID = try XCTUnwrap(scope.accountID)
        let operation = suppliedOperation ?? operationIdentity()
        let accountApprovalGenerations = ContextGenerations(
            account: generations.account,
            session: accountApprovalSessionGeneration.map(SessionGeneration.init(rawValue:)),
            team: generations.team,
            device: generations.device,
            pairing: generations.pairing
        )
        let accountScope = try AccountTeamScope(scope: scope, generations: accountApprovalGenerations)
        let accountRecordRevision: AccountRecordRevision
        if let expectedAccountRevision {
            let (next, overflow) = expectedAccountRevision.rawValue.addingReportingOverflow(1)
            guard !overflow else { throw StoreFixtureError.revisionOverflow }
            accountRecordRevision = AccountRecordRevision(rawValue: next)
        } else {
            accountRecordRevision = AccountRecordRevision(rawValue: 1)
        }
        let stagedAccountMaterial = stagedMaterial ?? SecretRef(
            id: Self.uuid(145),
            owner: .accountTransfer,
            purpose: .accountTransfer,
            scope: scope,
            generations: pendingImport?.generations ?? accountApprovalGenerations,
            protectionClass: .transferMaterial
        )
        let accountCandidate = AccountTransferCandidate(
            id: AccountTransferCandidateID(rawValue: Self.uuid(146 &+ approvalNonce)),
            operation: operation,
            scope: accountScope,
            revision: TransferCandidateRevision(rawValue: 1),
            emailLocator: try email ?? AccountEmailLocator(rawValue: "transferred@example.invalid"),
            claimedIdentity: nil,
            stagedMaterial: stagedAccountMaterial,
            deadline: deadline
        )
        let account = try AccountRecord(
            reference: AccountReference(
                accountID: accountID,
                revision: accountRecordRevision,
                generation: try XCTUnwrap(generations.account)
            ),
            installationID: installationID,
            emailLocator: accountCandidate.emailLocator,
            displayName: accountDisplayName,
            verifiedIdentity: verified ? try Self.verifiedIdentity() : nil,
            status: verified ? .verified : .unverified,
            selectedMembership: nil,
            credentialReference: nil
        )
        let accountApproval = try OwnerApprovedAccountBatch(
            id: Self.uuid(147 &+ approvalNonce),
            candidateID: accountCandidate.id,
            candidateRevision: accountCandidate.revision,
            operation: operation,
            scope: accountScope,
            account: account,
            memberships: memberships,
            expectedAccountRevision: expectedAccountRevision,
            stagedMaterial: stagedAccountMaterial,
            deadline: deadline,
            pendingImport: pendingImport
        )

        let identityGenerations = pendingImport == nil ? accountApprovalGenerations : generations
        let sourceProviderScope = ProviderScope(
            installationID: installationID,
            owner: .loginAttempt(operation.attemptID),
            revision: ProviderRevision(
                providerID: ProviderID(rawValue: "synthetic-provider"),
                configurationRevision: ProviderConfigurationRevision(rawValue: pendingImport == nil ? 1 : 2),
                generation: ProviderGeneration(rawValue: pendingImport == nil ? 1 : 2)
            )
        )
        let sourceStorageScope = try Scope(installationID: installationID)
        let sourceADI = SecretRef(
            id: Self.uuid(148),
            owner: .anisette,
            purpose: .providerState,
            scope: sourceStorageScope,
            generations: ContextGenerations(),
            protectionClass: .providerState
        )
        let sourceProvider = try ProviderStateSnapshot(
            stateID: ProviderStateID(rawValue: Self.uuid(149)),
            scope: sourceProviderScope,
            revision: ProviderStateRevision(rawValue: 1),
            provisioningStatus: .ready,
            adiIdentifierReference: nil,
            adiBlobReference: sourceADI,
            libraryManifestDigest: nil,
            protectedGenerations: ContextGenerations()
        )
        let destinationProviderScope = ProviderScope(
            installationID: installationID,
            owner: .account(accountID),
            revision: ProviderRevision(
                providerID: ProviderID(rawValue: "synthetic-provider"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 2),
                generation: ProviderGeneration(rawValue: 2)
            )
        )
        let destinationStorageScope = try destinationProviderScope.protectedStorageScope()
        let destinationADI = stagedADI ?? SecretRef(
            id: Self.uuid(150),
            owner: .anisette,
            purpose: .providerState,
            scope: destinationStorageScope,
            generations: providerGenerations ?? generations,
            protectionClass: .providerState
        )
        let destinationProvider = try ProviderStateSnapshot(
            stateID: providerStateID,
            scope: destinationProviderScope,
            revision: ProviderStateRevision(rawValue: 1),
            provisioningStatus: .ready,
            adiIdentifierReference: nil,
            adiBlobReference: destinationADI,
            libraryManifestDigest: nil,
            protectedGenerations: providerGenerations ?? generations
        )
        let providerCandidate = try AnisetteTransferCandidate(
            id: Self.uuid(152 &+ approvalNonce),
            revision: ProviderTransferCandidateRevision(rawValue: 1),
            operation: operation,
            source: sourceProvider,
            destinationScope: destinationProviderScope,
            expectedDestinationRevision: nil,
            deadline: deadline
        )
        let providerApproval = try OwnerApprovedProviderBatch(
            id: Self.uuid(153 &+ approvalNonce),
            approvalID: DecisionID(rawValue: Self.uuid(154 &+ approvalNonce)),
            candidate: providerCandidate,
            destinationState: destinationProvider,
            stagedAt: clock.now()
        )

        let identity = try identityReport(revision: 1, identityID: identityID)
        let stagedIdentityKey = stagedSigningKey ?? SecretRef(
            id: Self.uuid(155),
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: identityGenerations,
            protectionClass: .signingKey
        )
        let identityCandidate = try IdentityCandidate(
            id: Self.uuid(156 &+ approvalNonce),
            revision: IdentityCandidateRevision(rawValue: 1),
            operation: operation,
            scope: scope,
            generations: identityGenerations,
            signingKey: identity.signingKey,
            stagedKey: stagedIdentityKey,
            importEvidence: IdentityImportEvidence(
                inputDigest: try SHA256Digest(bytes: Data(repeating: 0xA9, count: 32)),
                risks: []
            ),
            validity: identity.certificate.validity,
            origin: .imported,
            deadline: deadline
        )
        let identityAuthorization = ImportAuthorization(
            authorizationID: Self.uuid(157 &+ approvalNonce),
            decisionID: DecisionID(rawValue: Self.uuid(158 &+ approvalNonce)),
            operation: operation,
            candidateID: identityCandidate.id,
            candidateRevision: identityCandidate.revision,
            scope: scope,
            generations: identityGenerations,
            keyOwner: identity.keyOwner,
            explicitApproval: true,
            expectedIdentityRevision: nil,
            deadline: deadline
        )
        let identityApproval = try OwnerApprovedIdentityBatch(
            id: Self.uuid(159 &+ approvalNonce),
            candidate: identityCandidate,
            authorization: identityAuthorization,
            at: clock.now(),
            destinationReport: identity
        )

        let protectedInput = try ProtectedTransferInput(input: SecretInput(
            id: transferID,
            issuer: .appPresentation,
            intendedConsumer: .accountTransfer,
            purpose: .accountTransfer,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        ))
        let protectedReferences = [stagedAccountMaterial, destinationADI, stagedIdentityKey]
        var vaultReceipts = try protectedReferences.map { reference in
            let input = SecretInput(
                id: reference.id,
                issuer: .appPresentation,
                intendedConsumer: reference.owner,
                purpose: reference.purpose,
                operation: operation,
                scope: reference.scope,
                generations: reference.generations,
                deadline: deadline
            )
            let command = VaultCommand.store(input, protectionClass: reference.protectionClass)
            return try VaultReceipt(command: command, owner: reference.owner, outcome: .stored(reference))
        }
        if includeExtraVaultReceipt {
            let unrelatedReference = SecretRef(
                id: Self.uuid(163),
                owner: .accountTransfer,
                purpose: .accountTransfer,
                scope: scope,
                generations: generations,
                protectionClass: .transferMaterial
            )
            let input = SecretInput(
                id: unrelatedReference.id,
                issuer: .appPresentation,
                intendedConsumer: unrelatedReference.owner,
                purpose: unrelatedReference.purpose,
                operation: operation,
                scope: unrelatedReference.scope,
                generations: unrelatedReference.generations,
                deadline: deadline
            )
            let command = VaultCommand.store(input, protectionClass: unrelatedReference.protectionClass)
            vaultReceipts.append(try VaultReceipt(
                command: command,
                owner: unrelatedReference.owner,
                outcome: .stored(unrelatedReference)
            ))
        }

        let fileRootID = Self.uuid(160)
        let fileAuthorization = try FileScope(
            rootID: fileRootID,
            owner: .accountTransfer,
            operation: operation,
            scope: scope,
            generations: generations,
            allowedActions: [.rename],
            deadline: deadline
        )
        let fileDigest = try SHA256Digest(bytes: Data(repeating: 0xA8, count: 32))
        let stagedFile = try ProtectedFileReference(
            id: promotedFileID,
            rootID: fileRootID,
            owner: .accountTransfer,
            operation: operation,
            scope: scope,
            generations: generations,
            digest: fileDigest,
            byteCount: 16,
            revision: 1
        )
        let promotedFile = try ProtectedFileReference(
            id: stagedFile.id,
            rootID: stagedFile.rootID,
            owner: stagedFile.owner,
            operation: stagedFile.operation,
            scope: stagedFile.scope,
            generations: stagedFile.generations,
            digest: stagedFile.digest,
            byteCount: stagedFile.byteCount,
            revision: 2
        )
        let fileCommand = ProtectedFileCommand.promote(stagedFile, expectedRevision: 1)
        let fileReceipt = try FileReceipt(
            command: fileCommand,
            authorization: fileAuthorization,
            outcome: .promoted(promotedFile),
            at: clock.now()
        )

        return try TransferPromotion(
            operation: operation,
            destinationScope: scope,
            destinationGenerations: generations,
            expectedStoreRevision: expectedStoreRevision,
            source: pendingImport.map { .pending($0, deadline: deadline) } ?? .input(protectedInput),
            account: accountApproval,
            provider: providerApproval,
            identity: identityApproval,
            requiredVaultReceipts: vaultReceipts,
            requiredFileReferences: [promotedFile],
            requiredFileReceipts: [fileReceipt]
        )
    }

    func operationIdentity() -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(4)),
            attemptID: AttemptID(rawValue: Self.uuid(5)),
            requestID: RequestID(rawValue: Self.uuid(6))
        )
    }

    func configurationRecord() throws -> ConfigSnapshot {
        let settingScope = try SettingScope(identity: scope)
        let id = ConfigSnapshotID(
            scope: scope,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 1)
        )
        let settings = [
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-001"), scope: settingScope),
                value: SettingValue(boolean: true),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-002"), scope: settingScope),
                value: SettingValue(integer: Int64.min + 19),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-003"), scope: settingScope),
                value: try SettingValue(decimal: -0.125),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-004"), scope: settingScope),
                value: try SettingValue(string: "synthetic value"),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-005"), scope: settingScope),
                value: try SettingValue(date: Date(timeIntervalSinceReferenceDate: 123_456_789.125)),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-006"), scope: settingScope),
                value: try SettingValue(stringList: ["alpha", "beta"]),
                businessOwner: .configuration
            ),
            ConfigurationSetting(
                identity: SettingIdentity(id: try SettingID("SET-007"), scope: settingScope),
                value: SettingValue(stringMap: try SettingStringMap(entries: [
                    try SettingMapEntry(key: "first", value: "one"),
                    try SettingMapEntry(key: "second", value: "two")
                ])),
                businessOwner: .configuration
            )
        ]
        let compatibility = try [ConfigurationCompatibilityEntry(
            legacyKey: "legacy.setting",
            value: SettingValue(boolean: false)
        )]
        return try ConfigSnapshot(
            id: id,
            scope: settingScope,
            settings: settings,
            compatibilityEntries: compatibility
        )
    }

    func providerRecord() throws -> ProviderStateSnapshot {
        let providerScope = ProviderScope(
            installationID: installationID,
            owner: .account(try XCTUnwrap(scope.accountID)),
            revision: ProviderRevision(
                providerID: ProviderID(rawValue: "synthetic-provider"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 2),
                generation: ProviderGeneration(rawValue: 3)
            )
        )
        return try ProviderStateSnapshot(
            stateID: ProviderStateID(rawValue: Self.uuid(8)),
            scope: providerScope,
            revision: ProviderStateRevision(rawValue: 4),
            provisioningStatus: .unprovisioned,
            adiIdentifierReference: nil,
            adiBlobReference: nil,
            libraryManifestDigest: nil,
            protectedGenerations: generations
        )
    }

    func accountRecord() throws -> AccountRecord {
        let accountID = try XCTUnwrap(scope.accountID)
        let generation = try XCTUnwrap(generations.account)
        return try AccountRecord(
            reference: AccountReference(
                accountID: accountID,
                revision: AccountRecordRevision(rawValue: 11),
                generation: generation
            ),
            installationID: installationID,
            emailLocator: AccountEmailLocator(rawValue: "synthetic@example.invalid"),
            displayName: "Synthetic Account",
            verifiedIdentity: nil,
            status: .unverified,
            selectedMembership: nil,
            credentialReference: nil
        )
    }

    func teamMembership() throws -> TeamMembershipSnapshot {
        let accountID = try XCTUnwrap(scope.accountID)
        let teamID = AppleTeamID(rawValue: "TEAM-SYNTHETIC")
        let permission = try TeamPermissionEvidence(
            code: TeamPermissionCode(rawValue: "DEVICE-MANAGE"),
            granted: true,
            evidenceLevel: .independentlyObserved,
            observedAt: Date(timeIntervalSinceReferenceDate: 111_222.375)
        )
        let quota = try TeamQuotaEvidence(
            code: TeamQuotaCode(rawValue: "APP-LIMIT"),
            observedValue: 3,
            limit: 10,
            evidenceLevel: .serviceAcknowledged,
            observedAt: Date(timeIntervalSinceReferenceDate: 111_223.625)
        )
        return try TeamMembershipSnapshot(
            reference: TeamMembershipReference(
                membershipID: TeamMembershipID(rawValue: Self.uuid(9)),
                accountTeam: AccountTeamKey(accountID: accountID, appleTeamID: teamID),
                revision: TeamMembershipRevision(rawValue: 13)
            ),
            displayName: "Synthetic Team",
            kind: .organization,
            program: .paid,
            permissionEvidence: [permission],
            quotaEvidence: [quota],
            fetchedAt: Date(timeIntervalSinceReferenceDate: 111_224.875)
        )
    }

    func sessionRecord(
        acquiredAt: Date = Date(timeIntervalSinceReferenceDate: 222_333.5)
    ) throws -> AuthenticationSessionRecord {
        let accountID = try XCTUnwrap(scope.accountID)
        let accountGeneration = try XCTUnwrap(generations.account)
        let sessionGeneration = try XCTUnwrap(generations.session)
        let reference = SessionReference(
            sessionID: SessionID(rawValue: Self.uuid(10)),
            accountID: accountID,
            accountGeneration: accountGeneration,
            sessionGeneration: sessionGeneration,
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "synthetic-provider"),
                revision: ProviderConfigurationRevision(rawValue: 5)
            )
        )
        let identity = VerifiedAppleAccountIdentity(
            claim: try AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: "synthetic-realm"),
                dsid: AppleDSID(rawValue: "synthetic-dsid")
            )
        )
        let credential = SecretRef(
            id: Self.uuid(11),
            owner: .accounts,
            purpose: .accountCredential,
            scope: scope,
            generations: generations,
            protectionClass: .accountCredential
        )
        return try AuthenticationSessionRecord(
            reference: reference,
            verifiedIdentity: identity,
            credentialReference: credential,
            installationID: installationID,
            acquiredAt: acquiredAt,
            lastAcceptedAt: Date(timeIntervalSinceReferenceDate: 222_334.75),
            expiryEvidence: .known(Date(timeIntervalSinceReferenceDate: 333_444.125))
        )
    }

    func identityReport(
        revision: UInt64 = 3,
        identityID: IdentityID = IdentityID(rawValue: Self.uuid(81))
    ) throws -> IdentityReport {
        let digest = try SHA256Digest(bytes: Data(repeating: 0x42, count: 32))
        let accountID = try XCTUnwrap(scope.accountID)
        let accountTeam = scope.teamID.map { AccountTeamKey(accountID: accountID, appleTeamID: $0) }
        let certificateID = CertificateID(digest: digest)
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: Self.uuid(80)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest),
            accountTeam: accountTeam
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: key.publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=Synthetic"),
            issuer: nil,
            teamClaim: accountTeam,
            remoteCertificateID: nil,
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        return try IdentityReport(
            identityID: identityID,
            signingKey: key,
            keyOwner: accountTeam.map(KeyOwnerScope.team) ?? .account(accountID),
            scope: scope,
            generations: generations,
            revision: try IdentityRevision(rawValue: revision),
            lifecycleStatus: .active,
            keyAvailability: .available,
            keyCorrespondence: .verified,
            certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func deviceIdentity() throws -> DeviceIdentitySnapshot {
        guard let deviceID = scope.deviceID else { throw StoreFixtureError.missingDevice }
        let digest = try SHA256Digest(bytes: Data(repeating: 0x43, count: 32))
        let peer = PairingPeerBinding(
            deviceID: deviceID,
            protocolKind: .remotePairing,
            liveIdentifier: try DevicePeerIdentifier("synthetic-peer"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest)
        )
        return try DeviceIdentitySnapshot(
            peer: peer,
            model: "Synthetic Device",
            productType: "iPhone99,1",
            operatingSystemBuild: "23A100",
            evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest, actualDigest: digest)
        )
    }

    func pairingRecord() throws -> PairingRecordRef {
        guard scope.deviceID != nil else { throw StoreFixtureError.missingDevice }
        let peer = try deviceIdentity().peer
        let digest = try SHA256Digest(bytes: Data(repeating: 0x44, count: 32))
        let credential = SecretRef(
            id: Self.uuid(82), owner: .pairing, purpose: .pairingCredential,
            scope: scope, generations: generations, protectionClass: .pairingCredential
        )
        return try PairingRecordRef(
            identity: PairingRecordIdentity(
                recordID: PairingRecordID(rawValue: Self.uuid(83)),
                contentDigest: PairingRecordContentDigest(digest: digest)
            ),
            peer: peer,
            revision: 2,
            formatVersion: 1,
            credential: credential,
            scope: scope,
            generations: generations,
            status: .authenticated
        )
    }

    func catalogApplication() throws -> SourceApplication {
        guard let sourceID = scope.sourceID else { throw StoreFixtureError.missingSource }
        let sourceDigest = try SHA256Digest(bytes: Data(repeating: 0x45, count: 32))
        return try SourceApplication(
            id: SourceAppID(rawValue: Self.uuid(84)),
            key: SourceApplicationKey(sourceID: sourceID, originalBundleID: OriginalBundleID(rawValue: "org.example.synthetic")),
            revision: CatalogRevision(
                sourceID: sourceID, revision: 7, sourceGeneration: SourceGeneration(rawValue: 8), corpusDigest: sourceDigest
            ),
            name: CatalogText("Synthetic app"),
            developer: CatalogText("Synthetic publisher"),
            subtitle: CatalogText("Fixture"),
            localizedDescription: CatalogText("Synthetic catalog record"),
            websiteURL: URL(string: "https://example.invalid/app"),
            permissions: [CatalogPermission(identifier: CatalogText("camera"), explanation: CatalogText("Camera access"))],
            screenshots: [CatalogArtwork(url: URL(string: "https://example.invalid/image.png")!, accessibilityLabel: CatalogText("Screenshot"))],
            news: [CatalogNewsItem(
                identifier: CatalogText("news-1"), title: CatalogText("Update"), body: CatalogText("Synthetic update"),
                publishedAt: Date(timeIntervalSince1970: 1_800_000_100), link: URL(string: "https://example.invalid/news")
            )],
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("17.0"), maximum: CatalogOSVersion("18.0")),
            pledge: CatalogPledgeMetadata(isRequired: true, link: URL(string: "https://example.invalid/pledge")),
            marketplace: CatalogMarketplaceMetadata(isMarketplace: true, link: URL(string: "https://example.invalid/marketplace"))
        )
    }

    func portalSnapshot() throws -> PortalSnapshot {
        guard let accountID = scope.accountID, let teamID = scope.teamID else { throw StoreFixtureError.missingTeam }
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let resourceKey = try PortalResourceKey(accountTeam: accountTeam, kind: .device, resourceID: "portal-device")
        let device = try PortalDeviceDescriptor(
            key: resourceKey,
            identifier: PortalDeviceIdentifier(rawValue: "portal-device"),
            displayName: PortalDisplayName(rawValue: "Synthetic device"),
            status: .enabled,
            version: .server(PortalResourceRevision(rawValue: "resource-rev-1"))
        )
        return try PortalSnapshot(
            scope: AccountTeamScope(scope: scope, generations: generations),
            kind: .device,
            revision: PortalSnapshotRevision(rawValue: 9),
            page: PortalPageRequest(offset: 0, limit: 20),
            resources: [.device(device)],
            nextPage: nil,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_200)
        )
    }

    func profileSet() throws -> ProfileSet {
        guard let accountID = scope.accountID, let teamID = scope.teamID else { throw StoreFixtureError.missingTeam }
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let digest = try SHA256Digest(bytes: Data(repeating: 0x46, count: 32))
        let profile = try ProvisioningProfile(
            profileID: ProfileID(digest: digest),
            profileUUID: Self.uuid(85),
            accountTeam: accountTeam,
            bundlePattern: .exact(EffectiveBundleID(rawValue: "org.example.synthetic")),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
            certificateIDs: [CertificateID(digest: digest)],
            deviceIdentifiers: [],
            appGroups: [],
            capabilities: [],
            entitlements: ProvisioningEntitlements(entries: [
                try ProvisioningEntitlement(key: "synthetic-value", value: .string("fixture")),
                try ProvisioningEntitlement(key: "synthetic-enabled", value: .boolean(false)),
                try ProvisioningEntitlement(key: "synthetic-count", value: .integer(Int64.min)),
                try ProvisioningEntitlement(key: "synthetic-list", value: .strings(["one", "two"]))
            ]),
            signatureTrust: .unverified
        )
        let accountTeamScope = try AccountTeamScope(scope: scope, generations: generations)
        let operation = operationIdentity()
        let receipt = try ProvisioningReceipt(
            operation: operation,
            scope: accountTeamScope,
            outcome: .noEffect,
            certainty: .unavailable,
            recovery: .none
        )
        return try ProfileSet(
            scope: accountTeamScope,
            operation: operation,
            planRevision: ProfilePlanDigest(digest: digest),
            revision: 1,
            assignments: [BundleProfileAssignment(
                targetPath: try BundleRelativePath(rawValue: "Payload/Synthetic.app"), profile: profile
            )],
            receipt: receipt
        )
    }

    func installedApplication() throws -> InstalledApplicationRecord {
        guard scope.deviceID != nil, case .installed(let key)? = scope.appID else {
            throw StoreFixtureError.missingDevice
        }
        let mainPath = try BundleRelativePath(rawValue: "Payload/Synthetic.app")
        let extensionPath = try BundleRelativePath(rawValue: "Payload/Synthetic.app/PlugIns/Widget.appex")
        let extensionRecord = try InstalledExtensionRecord(
            path: extensionPath,
            parentPath: mainPath,
            originalBundleID: OriginalBundleID(rawValue: "org.example.synthetic.widget"),
            effectiveBundleID: EffectiveBundleID(rawValue: "org.example.synthetic.widget")
        )
        return try InstalledApplicationRecord(
            installedApplicationID: InstalledAppID(rawValue: Self.uuid(87)),
            key: key,
            revision: InstalledApplicationRevision(rawValue: 2),
            scope: scope,
            mainBundlePath: mainPath,
            originalMainBundleID: OriginalBundleID(rawValue: "org.example.synthetic"),
            extensions: [extensionRecord],
            profileBindings: [],
            version: "1.2.3",
            build: "42",
            installedAt: Date(timeIntervalSince1970: 1_800_000_300),
            lastRefreshAt: Date(timeIntervalSince1970: 1_800_000_400),
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
            activity: .active,
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
    }

    static func verifiedIdentity(dsid: String = "1420098765") throws -> VerifiedAppleAccountIdentity {
        VerifiedAppleAccountIdentity(claim: try AppleAccountIdentityClaim(
            realmID: AppleRealmID(rawValue: "fixture-realm"), dsid: AppleDSID(rawValue: dsid)
        ))
    }

    static func uuid(_ lastByte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, lastByte))
    }
}

private enum StoreFixtureError: Error { case emptyBatch, missingDevice, missingSource, missingTeam, revisionOverflow }

struct FixedStoreClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}

private func requireSendable<T: Sendable>(_: T.Type) {}

private func commitCode(
    _ store: PrivateStore,
    batch: OwnerMutationBatch,
    revision: StoreRevision
) async -> FailureCode? {
    do {
        _ = try await store.commit(batch, expectedRevision: revision)
        return nil
    } catch let failure as Failure {
        return failure.code
    } catch {
        return .invariantViolation
    }
}


private struct UnstartedTransferFixtureAuthority: ConfigurationGenerationOwnerAuthority {
    let registration: ConfigurationGenerationRegistration

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        try .notStarted(
            intentDigest: intent.digest(), state: intent.previous, observationDigest: String(repeating: "c", count: 64)
        )
    }
}

private struct TransferAdmissionFixture {
    let intent: ConfigurationGenerationIntent
    let authority: TransferFixtureAuthority
    let dispatch: ConfigurationGenerationDispatch
}

private actor TransferFixtureAuthority: ConfigurationGenerationOwnerAuthority {
    nonisolated let registration: ConfigurationGenerationRegistration
    private var committedReadback: ConfigurationGenerationReadback?

    init(registration: ConfigurationGenerationRegistration) {
        self.registration = registration
    }

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        if let committedReadback { return committedReadback }
        return try .notStarted(
            intentDigest: intent.digest(),
            state: intent.previous,
            observationDigest: String(repeating: "c", count: 64)
        )
    }

    func recordCommitted(
        _ intent: ConfigurationGenerationIntent,
        witness: ConfigurationGenerationCommitWitness
    ) throws {
        committedReadback = try .committed(
            intentDigest: intent.digest(),
            state: intent.proposed,
            witness: witness,
            observationDigest: String(repeating: "c", count: 64)
        )
    }
}
