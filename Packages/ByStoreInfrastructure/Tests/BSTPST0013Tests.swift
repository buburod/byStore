import CoreData
import Foundation
import Security
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPST0013Tests: XCTestCase {
    func testRegisteredVaultMetadataIsReadOnlyAndMatchesTheExactBinding() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let reference = try await fixture.storeCredential(using: vault)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let addsBefore = keychain.addCalls
        let deletesBefore = keychain.deleteCalls
        let readsBefore = keychain.secretReadCalls
        let page = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition,
            registeredBindings: [binding],
            afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )

        XCTAssertNil(page.issue)
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries.first?.resource.key.id, reference.id)
        XCTAssertEqual(page.entries.first?.resource.key.partition, fixture.partition)
        XCTAssertEqual(page.entries.first?.generation, .current)
        XCTAssertEqual(page.entries.first?.lease, .unleased)
        XCTAssertEqual(keychain.metadataQueryCalls, 1)
        XCTAssertEqual(keychain.addCalls, addsBefore)
        XCTAssertEqual(keychain.deleteCalls, deletesBefore)
        XCTAssertEqual(keychain.secretReadCalls, readsBefore)
        XCTAssertEqual(keychain.lastQueryAccount, nil)

        let metadata = try XCTUnwrap(keychain.metadataItems.first?.metadata)
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains("fixture-secret"))
        XCTAssertEqual(keychain.metadataItems.first?.description, "ScopedVaultKeychainInventoryItem(<redacted>)")
    }

    func testEmptyRegisteredVaultInventoryIsTerminalAndStorageOnly() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))

        let page = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
        guard case .complete(let attestation) = page.end else {
            return XCTFail("A successfully examined empty exact service should be complete: \(page.end)")
        }
        XCTAssertTrue(page.entries.isEmpty)
        XCTAssertEqual(attestation.query, query)
        XCTAssertEqual(attestation.scannedCount, 0)
        XCTAssertEqual(keychain.secretReadCalls, 0)
        XCTAssertEqual(keychain.addCalls, 0)
        XCTAssertEqual(keychain.deleteCalls, 0)

        await recovery.endRecovery(view)
        try await store.close()
    }

    func testPrivateRecoveryBindingControlsCurrentGenerationClassification() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let reference = try await fixture.storeCredential(using: vault)
        let record = try fixture.accountRecord(reference)
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let plan = try OwnerMutationPlan(
            id: fixture.operation.operationID.rawValue, owner: .accounts, operation: fixture.operation,
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.account(record))]
        )
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: ownerRevision)

        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))
        let page = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))

        guard case .complete = page.end else { return XCTFail("Exact bound namespace should complete: \(page.end)") }
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries.first?.generation, .current)
        XCTAssertEqual(page.entries.first?.resource.key.id, reference.id)
        XCTAssertEqual(page.entries.first?.resource.key.partition, fixture.partition)
        XCTAssertEqual(keychain.secretReadCalls, 0)
        await recovery.endRecovery(view)
        try await store.close()
    }

    func testMetadataPagesAreOrderedBoundedAndDoNotSkipOrDuplicateRecords() async throws {
        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        var bindings: [RecoveryPhysicalResourceIdentity] = []
        for _ in 0..<130 {
            let reference = try await fixture.storeCredential(using: vault)
            bindings.append(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference)))
        }

        let first = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: bindings, afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )
        XCTAssertEqual(first.entries.count, 128)
        XCTAssertNil(first.issue)
        let cursor = try XCTUnwrap(first.nextAccount)

        let second = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: bindings, afterAccount: cursor,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )
        XCTAssertEqual(second.entries.count, 2)
        XCTAssertNil(second.nextAccount)
        XCTAssertNil(second.issue)
        XCTAssertEqual(first.revision, second.revision)
        let ids = first.entries.map(\.resource.key.id) + second.entries.map(\.resource.key.id)
        XCTAssertEqual(ids.count, 130)
        XCTAssertEqual(Set(ids).count, 130)
        let repeatedFirst = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: bindings, afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )
        XCTAssertEqual(first.entries.map { $0.resource.key.id }, repeatedFirst.entries.map { $0.resource.key.id })
        XCTAssertEqual(keychain.secretReadCalls, 0)
    }

    func testVaultScanBudgetIsPerPageAndContinuesPastItsCumulativeTotal() async throws {
        let below = try await runVaultStorageScan(metadataRecordCount: 1, scanBudget: 2)
        XCTAssertTrue(below.completed)
        XCTAssertNil(below.issue)
        XCTAssertEqual(below.pageSizes, [1])
        XCTAssertEqual(below.resourceIDs, [below.targetID])

        let exact = try await runVaultStorageScan(metadataRecordCount: 2, scanBudget: 2)
        XCTAssertTrue(exact.completed, "An exhausted namespace exactly at the bounded scan count is complete.")
        XCTAssertNil(exact.issue)
        XCTAssertEqual(exact.pageSizes, [1])
        XCTAssertEqual(exact.resourceIDs, [exact.targetID])

        let above = try await runVaultStorageScan(metadataRecordCount: 3, scanBudget: 2)
        XCTAssertTrue(above.completed, "A valid inventory must continue on a fresh page after the prior page budget is spent.")
        XCTAssertNil(above.issue)
        XCTAssertEqual(above.pageSizes, [1, 0])
        XCTAssertEqual(above.resourceIDs, [above.targetID], "Foreign-partition metadata must be skipped without disclosure.")
        XCTAssertEqual(above.queryAfterAccounts, [nil, above.firstPageBoundary])
        XCTAssertEqual(above.queryLimits, [2, 2])
        XCTAssertTrue(above.queryLimits.allSatisfy { $0 <= 2 }, "Every Keychain page must respect the injected per-request budget.")
        XCTAssertEqual(above.secretReadsDuringInventory, 0)
        XCTAssertEqual(above.additionsDuringInventory, 0)
        XCTAssertEqual(above.deletionsDuringInventory, 0)
    }

    func testCorruptMetadataAtAdjacentPageBoundaryRemainsIncomplete() async throws {
        let result = try await runVaultStorageScan(
            metadataRecordCount: 2, scanBudget: 1, corruptLastItem: true
        )
        XCTAssertFalse(result.completed)
        XCTAssertEqual(result.issue, .corrupt)
        XCTAssertEqual(result.pageSizes, [1, 0])
        XCTAssertEqual(result.queryAfterAccounts, [nil, result.firstPageBoundary])
        XCTAssertEqual(result.resourceIDs, [result.targetID])
        XCTAssertEqual(result.secretReadsDuringInventory, 0)
        XCTAssertEqual(result.additionsDuringInventory, 0)
        XCTAssertEqual(result.deletionsDuringInventory, 0)
    }

    func testUnknownCorruptAliasAndGenerationMismatchRemainIncomplete() async throws {
        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let reference = try await fixture.storeCredential(using: vault)
        let exact = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let unknown = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(unknown.issue, .unknownOwner)
        XCTAssertEqual(unknown.entries.first?.generation, .unavailable)

        let wrongNamespace = try RecoveryPhysicalResourceIdentity(
            family: .accountCredentials, storage: .vault,
            namespaceDigest: String(repeating: "f", count: 64), scope: fixture.scope,
            generations: reference.generations, resourceID: reference.id
        )
        let alias = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [wrongNamespace], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(alias.issue, .conflicting)
        XCTAssertEqual(alias.entries.first?.generation, .unavailable)

        let staleGeneration = try RecoveryPhysicalResourceIdentity(
            family: .accountCredentials, storage: .vault, namespaceDigest: nil,
            scope: fixture.scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 2)),
            resourceID: reference.id
        )
        let stale = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [staleGeneration], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(stale.issue, .stale)
        XCTAssertEqual(stale.entries.first?.generation, .stale)
        XCTAssertNotEqual(exact.generations, staleGeneration.generations)

        let wrongScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(fixture.uuid(993))
        )
        let wrongScopeBinding = try RecoveryPhysicalResourceIdentity(
            family: .accountCredentials, storage: .vault, scope: wrongScope,
            generations: reference.generations, resourceID: reference.id
        )
        let scopeMismatch = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [wrongScopeBinding], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(scopeMismatch.issue, .conflicting)

        let wrongOwnerScope = try Scope(
            installationID: fixture.installationID,
            accountID: fixture.accountID,
            teamID: AppleTeamID("TEAM994")
        )
        let wrongOwnerBinding = try RecoveryPhysicalResourceIdentity(
            family: .signingKeys, storage: .vault, scope: wrongOwnerScope,
            generations: ContextGenerations(
                account: reference.generations.account,
                team: TeamGeneration(rawValue: 1)
            ),
            resourceID: reference.id
        )
        let ownerMismatch = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [wrongOwnerBinding], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(ownerMismatch.issue, .conflicting)

        keychain.injectCorruptMetadata(account: "0-corrupt")
        let corrupt = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [exact], afterAccount: nil, limit: 128
        )
        XCTAssertEqual(corrupt.issue, .corrupt)
    }

    func testAccessFailuresAreDistinctFromAnEmptyNamespace() async throws {
        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)

        for (status, expected) in [
            (errSecInteractionNotAllowed, RecoveryInventoryIssue.locked),
            (errSecAuthFailed, .accessDenied),
            (errSecNotAvailable, .unavailable),
            (errSecDataTooLarge, .partial)
        ] {
            keychain.setInventoryStatus(status)
            let page = try await vault.recoveryMetadataInventoryPage(
                partition: fixture.partition, registeredBindings: [], afterAccount: nil, limit: 128
            )
            XCTAssertEqual(page.issue, expected)
            XCTAssertTrue(page.entries.isEmpty)
        }
    }

    func testStaleCursorIsRejectedAndChangedSourceRevisionCannotCompleteInventory() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))
        let first = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
        guard case .complete(let attestation) = first.end else { return XCTFail("Empty inventory should complete") }

        let forged = try RecoveryInventoryCursor(
            id: UUID(), query: query, scannedCount: 1, inventoryRevision: attestation.inventoryRevision
        )
        do {
            _ = try await recovery.storageInventory(RecoveryInventoryRequest(query: query, after: forged))
            XCTFail("Unknown cursor must be rejected")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await recovery.endRecovery(view)
        try await store.close()

        let secondFixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: secondFixture.rootURL) }
        let changingKeychain = P13Keychain()
        let changingVault = try secondFixture.makeVault(keychain: changingKeychain)
        for _ in 0..<130 { _ = try await secondFixture.storeCredential(using: changingVault) }
        changingKeychain.changeRevisionOnQuery(2)
        let secondStore = secondFixture.makeStore()
        guard case .ready = try await secondStore.open(secondFixture.schema) else { return XCTFail("Private store did not open") }
        let secondRecovery = try ResourceRecoveryStore(
            store: secondStore, schema: secondFixture.schema, clock: secondFixture.clock, vault: changingVault
        )
        let secondView = try await secondRecovery.beginRecovery(secondFixture.recoveryRequest)
        let foreignScope = try Scope(
            installationID: secondFixture.installationID,
            accountID: AccountID(secondFixture.uuid(991))
        )
        let foreignPartition = try RecoveryPartition(family: .accountCredentials, scope: foreignScope, storage: .vault)
        let secondQuery = try RecoveryInventoryQuery(view: secondView, target: .storage(foreignPartition))
        let changedRevision = try await secondRecovery.storageInventory(RecoveryInventoryRequest(query: secondQuery))
        XCTAssertEqual(changedRevision.end, .incomplete(.stale))
        await secondRecovery.endRecovery(secondView)
        try await secondStore.close()
    }

    func testProtectionAndLeaseEpochChangesInvalidateContinuation() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        var references: [SecretRef] = []
        for _ in 0..<130 { references.append(try await fixture.storeCredential(using: vault)) }
        let allReferences = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let firstMetadataPage = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: allReferences, afterAccount: nil, limit: 128
        )
        let pageCursor = try XCTUnwrap(firstMetadataPage.nextAccount)
        let beforeLease = firstMetadataPage.leaseEpoch
        let borrowed = try await vault.vault(
            .borrow(references[0], operation: fixture.operation, leaseDeadline: fixture.deadline),
            authorization: fixture.vaultAuthorization
        )
        guard case .borrowed = borrowed.outcome else { return XCTFail("Borrow lease setup failed") }
        let afterLeasePage = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: allReferences, afterAccount: pageCursor, limit: 128
        )
        XCTAssertNotEqual(beforeLease, afterLeasePage.leaseEpoch)
        XCTAssertEqual(keychain.secretReadCalls, 0)

        keychain.advanceProtectionOnQuery(keychain.metadataQueryCalls + 2)
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let foreignScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(fixture.uuid(992))
        )
        let foreignPartition = try RecoveryPartition(family: .accountCredentials, scope: foreignScope, storage: .vault)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(foreignPartition))
        let first = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(first.end, .incomplete(.stale))
        XCTAssertEqual(keychain.secretReadCalls, 0)
        await recovery.endRecovery(view)
        try await store.close()
    }

    func testVaultMetadataMutationInvalidatesCachedEmptyObservation() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))
        let first = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
        guard case .complete = first.end else { return XCTFail("Initial namespace should be empty") }

        _ = try await fixture.storeCredential(using: vault)
        let repeated = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(repeated.end, .incomplete(.stale))
        XCTAssertEqual(keychain.secretReadCalls, 0)
        XCTAssertEqual(keychain.addCalls, 1)
        XCTAssertEqual(keychain.deleteCalls, 0)
        await recovery.endRecovery(view)
        try await store.close()
    }

    func testCancellationStopsBeforeAnyKeychainQuery() async throws {
        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let result = await Task<FailureCode?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await vault.recoveryMetadataInventoryPage(
                    partition: fixture.partition, registeredBindings: [], afterAccount: nil, limit: 128
                )
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return .backendFailure
            }
        }.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(keychain.metadataQueryCalls, 0)
    }

    func testCancellationDuringMetadataDiscoveryStopsBeforeReturningAResult() async throws {
        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        keychain.cancelDuringNextInventory()

        let result = await Task<FailureCode?, Never> {
            do {
                _ = try await vault.recoveryMetadataInventoryPage(
                    partition: fixture.partition, registeredBindings: [], afterAccount: nil, limit: 128
                )
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return .backendFailure
            }
        }.value

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(keychain.metadataQueryCalls, 1)
        XCTAssertEqual(keychain.secretReadCalls, 0)
        XCTAssertEqual(keychain.addCalls, 0)
        XCTAssertEqual(keychain.deleteCalls, 0)
    }

    func testSystemQueryIsAttributesOnlyAndConservativelyReportsUnsupportedContinuation() throws {
        let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.byStore.vault")
        let query = ScopedVaultKeychainInventoryQuery.attributesOnly(policy: policy)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertEqual(query[kSecReturnAttributes as String] as? Bool, true)
        XCTAssertNil(query[kSecReturnData as String])
        XCTAssertNil(query[kSecValueData as String])
        XCTAssertNil(query[kSecAttrAccount as String])
    }

    func testResourceRecoveryDoesNotDiscloseAnotherPartition() async throws {
        let fixture = try P13Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        _ = try await fixture.storeCredential(using: vault)
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else { return XCTFail("Private store did not open") }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock, vault: vault)
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let otherAccountScope = try Scope(installationID: fixture.installationID, accountID: AccountID(fixture.uuid(990)))
        let otherPartition = try RecoveryPartition(family: .accountCredentials, scope: otherAccountScope, storage: .vault)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(otherPartition))
        let page = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))

        guard case .complete = page.end else { return XCTFail("Known foreign partition records are outside this scope") }
        XCTAssertTrue(page.entries.isEmpty)
        await recovery.endRecovery(view)
        try await store.close()
    }

    func testForeignInstallationMetadataIsUnknownInsteadOfAnEmptyNamespace() async throws {
        let local = try P13Fixture()
        let foreign = try P13Fixture(
            installationUUID: UUID(uuidString: "10000000-0000-0000-0000-000000000014")!
        )
        defer {
            try? FileManager.default.removeItem(at: local.rootURL)
            try? FileManager.default.removeItem(at: foreign.rootURL)
        }

        let foreignKeychain = P13Keychain()
        let foreignVault = try foreign.makeVault(keychain: foreignKeychain)
        _ = try await foreign.storeCredential(using: foreignVault)
        let localKeychain = P13Keychain()
        localKeychain.injectMetadataItem(try XCTUnwrap(foreignKeychain.metadataItems.first))
        let localVault = try local.makeVault(keychain: localKeychain)

        let page = try await localVault.recoveryMetadataInventoryPage(
            partition: local.partition,
            registeredBindings: [],
            afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )

        XCTAssertEqual(page.issue, .unknownOwner)
        XCTAssertTrue(page.entries.isEmpty)
        XCTAssertEqual(localKeychain.secretReadCalls, 0)
    }

    func testSyntheticPublicValuesRemainSendableAndSecretFree() async throws {
        requireP13Sendable(ScopedVaultKeychainInventoryItem.self)
        requireP13Sendable(ScopedVaultRecoveryMetadataPage.self)
        requireP13Sendable(ScopedVaultRecoveryEpochs.self)

        let fixture = try P13Fixture()
        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let reference = try await fixture.storeCredential(using: vault)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let page = try await vault.recoveryMetadataInventoryPage(
            partition: fixture.partition, registeredBindings: [binding], afterAccount: nil, limit: 128
        )
        XCTAssertFalse(String(describing: page.entries).contains("fixture-secret"))
        XCTAssertFalse(String(describing: reference).contains("fixture-secret"))
        XCTAssertEqual(keychain.secretReadCalls, 0)
    }

    private func runVaultStorageScan(
        metadataRecordCount: Int,
        scanBudget: UInt64,
        corruptLastItem: Bool = false
    ) async throws -> P13StorageScanResult {
        guard metadataRecordCount > 0, scanBudget > 0,
              !corruptLastItem || metadataRecordCount == 2 else {
            throw P13TestFailure.invalidScanFixture
        }
        let fixture = try P13Fixture()
        let foreignFixture = try P13Fixture(
            installationUUID: fixture.installationID.rawValue,
            accountUUID: UUID(uuidString: "20000000-0000-0000-0000-000000000014")!
        )
        defer {
            try? FileManager.default.removeItem(at: fixture.rootURL)
            try? FileManager.default.removeItem(at: foreignFixture.rootURL)
        }

        let keychain = P13Keychain()
        let vault = try fixture.makeVault(keychain: keychain)
        let target = try await fixture.storeCredential(using: vault, inputID: fixture.uuid(13_001))
        let targetAccount = try XCTUnwrap(keychain.metadataItems.first?.attributes.account)
        if corruptLastItem {
            keychain.injectCorruptMetadata(account: targetAccount + "0")
        } else if metadataRecordCount > 1 {
            let foreignKeychain = P13Keychain()
            let foreignVault = try foreignFixture.makeVault(keychain: foreignKeychain)
            var candidates: [ScopedVaultKeychainInventoryItem] = []
            for value in 1...256 where candidates.count < metadataRecordCount - 1 {
                let existingAccounts = Set(foreignKeychain.metadataItems.map(\.attributes.account))
                _ = try await foreignFixture.storeCredential(using: foreignVault, inputID: foreignFixture.uuid(value))
                if let item = foreignKeychain.metadataItems.first(where: {
                    !existingAccounts.contains($0.attributes.account) && $0.attributes.account > targetAccount
                }) {
                    candidates.append(item)
                }
            }
            guard candidates.count == metadataRecordCount - 1 else {
                throw P13TestFailure.insufficientForeignMetadata
            }
            for item in candidates.prefix(metadataRecordCount - 1) {
                keychain.injectMetadataItem(item)
            }
        }

        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            throw P13TestFailure.privateStoreNotReady
        }
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let operationPlan = try OwnerMutationPlan(
            id: fixture.operation.operationID.rawValue, owner: .accounts, operation: fixture.operation,
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.account(try fixture.accountRecord(target)))]
        )
        _ = try await store.commit(.ownerChanges(operationPlan), expectedRevision: ownerRevision)

        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock,
            discoveryRowsPerPage: 1, vault: vault, vaultRowsScannedPerRequest: scanBudget
        )
        let view = try await recovery.beginRecovery(fixture.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))
        var request = try RecoveryInventoryRequest(query: query)
        let additionsBefore = keychain.addCalls
        let deletionsBefore = keychain.deleteCalls
        let secretReadsBefore = keychain.secretReadCalls
        var pages: [Int] = []
        var resourceIDs: [UUID] = []
        var complete = false
        var issue: RecoveryInventoryIssue?

        for _ in 0..<8 {
            let page = try await recovery.storageInventory(request)
            pages.append(page.entries.count)
            resourceIDs.append(contentsOf: page.entries.map { $0.resource.key.id })
            switch page.end {
            case .complete:
                complete = true
                break
            case .incomplete(let value):
                issue = value
                break
            case .next(let cursor):
                request = try RecoveryInventoryRequest(query: query, after: cursor)
                continue
            }
            break
        }

        let orderedAccounts = keychain.metadataItems.map(\.attributes.account).sorted()
        let firstPageBoundary = orderedAccounts.prefix(Int(scanBudget)).last
        let result = P13StorageScanResult(
            completed: complete, issue: issue, pageSizes: pages, resourceIDs: resourceIDs,
            queryAfterAccounts: keychain.queryAfterAccounts, firstPageBoundary: firstPageBoundary,
            queryLimits: keychain.queryLimits,
            targetID: target.id, secretReadsDuringInventory: keychain.secretReadCalls - secretReadsBefore,
            additionsDuringInventory: keychain.addCalls - additionsBefore,
            deletionsDuringInventory: keychain.deleteCalls - deletionsBefore
        )
        await recovery.endRecovery(view)
        try await store.close()
        return result
    }
}

private struct P13StorageScanResult {
    let completed: Bool
    let issue: RecoveryInventoryIssue?
    let pageSizes: [Int]
    let resourceIDs: [UUID]
    let queryAfterAccounts: [String?]
    let firstPageBoundary: String?
    let queryLimits: [Int]
    let targetID: UUID
    let secretReadsDuringInventory: Int
    let additionsDuringInventory: Int
    let deletionsDuringInventory: Int
}

private struct P13Fixture: Sendable {
    let rootURL: URL
    let installationID: InstallationID
    let accountID: AccountID
    let scope: Scope
    let partition: RecoveryPartition
    let generations: ContextGenerations
    let operation: OperationIdentity
    let schema: StoreSchema
    let clock = P13Clock()
    let deadline: MonotonicDeadline
    let recoveryRequest: ResourceRecoveryRequest
    let vaultAuthorization: VaultScope

    init(installationUUID: UUID? = nil, accountUUID: UUID? = nil) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPST0013-\(UUID().uuidString)")
        installationID = InstallationID(
            rawValue: installationUUID ?? UUID(uuidString: "10000000-0000-0000-0000-000000000013")!
        )
        accountID = AccountID(accountUUID ?? UUID(uuidString: "20000000-0000-0000-0000-000000000013")!)
        scope = try Scope(installationID: installationID, accountID: accountID)
        partition = try RecoveryPartition(family: .accountCredentials, scope: scope, storage: .vault)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID(uuidString: "30000000-0000-0000-0000-000000000013")!),
            attemptID: AttemptID(rawValue: UUID(uuidString: "40000000-0000-0000-0000-000000000013")!),
            requestID: RequestID(rawValue: UUID(uuidString: "50000000-0000-0000-0000-000000000013")!)
        )
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID(uuidString: "60000000-0000-0000-0000-000000000013")!),
            version: PrivateStore.recoveryWriterSchemaVersion, minimumReadableVersion: 1
        )
        deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        recoveryRequest = ResourceRecoveryRequest(installationID: installationID, deadline: deadline)
        vaultAuthorization = try VaultScope(
            owner: .accounts, operation: operation, scope: scope, generations: generations,
            allowedActions: [.store, .borrow, .release], allowedPurposes: [.accountCredential], deadline: deadline
        )
    }

    func uuid(_ value: Int) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[12] = UInt8((value >> 24) & 0xff)
        bytes[13] = UInt8((value >> 16) & 0xff)
        bytes[14] = UInt8((value >> 8) & 0xff)
        bytes[15] = UInt8(value & 0xff)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
    }

    func makeVault(keychain: P13Keychain) throws -> ScopedVault {
        try ScopedVault(keychain: keychain, clock: clock, inputAccess: P13InputAccess())
    }

    func storeCredential(using vault: ScopedVault, inputID: UUID? = nil) async throws -> SecretRef {
        let input = SecretInput(
            id: inputID ?? UUID(), issuer: .appPresentation, intendedConsumer: .accounts,
            purpose: .accountCredential, operation: operation, scope: scope,
            generations: generations, deadline: deadline
        )
        let receipt = try await vault.vault(.store(input, protectionClass: .accountCredential), authorization: vaultAuthorization)
        guard case .stored(let reference) = receipt.outcome else { throw P13TestFailure.expectedStoredReference }
        return reference
    }

    func accountRecord(_ reference: SecretRef) throws -> AccountRecord {
        let account = AccountReference(
            accountID: accountID, revision: AccountRecordRevision(rawValue: 1),
            generation: try XCTUnwrap(generations.account)
        )
        let claim = try AppleAccountIdentityClaim(realmID: AppleRealmID(rawValue: "synthetic"), dsid: AppleDSID(rawValue: "42"))
        return try AccountRecord(
            reference: account, installationID: installationID,
            emailLocator: AccountEmailLocator(rawValue: "fixture@example.invalid"), displayName: nil,
            verifiedIdentity: VerifiedAppleAccountIdentity(claim: claim), status: .verified,
            selectedMembership: nil, credentialReference: reference
        )
    }
}

private struct P13InputAccess: VaultSecretInputAccess {
    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        try Data("fixture-secret".utf8).withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: input.issuer))
        }
    }
}

private final class P13Keychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.byStore.pst0013")
    private let lock = NSLock()
    private var values: [String: ScopedVaultKeychainInventoryItem] = [:]
    private var revision: UInt64 = 1
    private var epoch: UInt64 = 1
    private var inventoryStatus: OSStatus?
    private var metadataQueries = 0
    private var additions = 0
    private var deletions = 0
    private var secretReads = 0
    private var lastAccount: String?
    private var queriedAccounts: [String?] = []
    private var queriedLimits: [Int] = []
    private var revisionChangeQuery: Int?
    private var protectionChangeQuery: Int?
    private var cancelInventoryQuery = false

    var protectionEpoch: UInt64 { lock.withLock { epoch } }
    var metadataQueryCalls: Int { lock.withLock { metadataQueries } }
    var addCalls: Int { lock.withLock { additions } }
    var deleteCalls: Int { lock.withLock { deletions } }
    var secretReadCalls: Int { lock.withLock { secretReads } }
    var lastQueryAccount: String? { lock.withLock { lastAccount } }
    var queryAfterAccounts: [String?] { lock.withLock { queriedAccounts } }
    var queryLimits: [Int] { lock.withLock { queriedLimits } }
    var metadataItems: [ScopedVaultKeychainInventoryItem] {
        lock.withLock { values.values.sorted { $0.attributes.account < $1.attributes.account } }
    }

    func injectMetadataItem(_ item: ScopedVaultKeychainInventoryItem) {
        lock.withLock {
            values[item.attributes.account] = item
            revision &+= 1
        }
    }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            additions += 1
            guard values[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier,
                account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false,
                accessGroup: nil
            )
            values[account] = ScopedVaultKeychainInventoryItem(metadata: metadata, attributes: attributes)
            revision &+= 1
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard let item = values[account] else { return .failure(errSecItemNotFound) }
            if includeSecret { secretReads += 1 }
            let secret = includeSecret ? Data("fixture-secret".utf8) : nil
            return .success(ScopedVaultKeychainRecord(metadata: item.metadata, secret: secret, attributes: item.attributes))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            deletions += 1
            guard values.removeValue(forKey: account) != nil else { return errSecItemNotFound }
            revision &+= 1
            return errSecSuccess
        }
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            metadataQueries += 1
            lastAccount = afterAccount
            queriedAccounts.append(afterAccount)
            queriedLimits.append(limit)
            if cancelInventoryQuery {
                cancelInventoryQuery = false
                withUnsafeCurrentTask { $0?.cancel() }
            }
            if metadataQueries == revisionChangeQuery { revision &+= 1 }
            if metadataQueries == protectionChangeQuery { epoch &+= 1 }
            if let inventoryStatus { return .failure(inventoryStatus) }
            guard (1...128).contains(limit) else { return .failure(errSecParam) }
            let sorted = values.values.sorted { $0.attributes.account < $1.attributes.account }
            let remaining = sorted.filter { item in afterAccount.map { item.attributes.account > $0 } ?? true }
            let items = Array(remaining.prefix(limit))
            let next = remaining.count > items.count ? items.last?.attributes.account : nil
            return .page(items: items, revision: revision, nextAccount: next)
        }
    }

    func setInventoryStatus(_ status: OSStatus?) { lock.withLock { inventoryStatus = status } }

    func cancelDuringNextInventory() { lock.withLock { cancelInventoryQuery = true } }

    func advanceProtectionEpoch() { lock.withLock { epoch &+= 1 } }

    func changeRevisionOnQuery(_ query: Int) { lock.withLock { revisionChangeQuery = query } }

    func advanceProtectionOnQuery(_ query: Int) { lock.withLock { protectionChangeQuery = query } }

    func injectCorruptMetadata(account: String) {
        lock.withLock {
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier,
                account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false,
                accessGroup: nil
            )
            values[account] = ScopedVaultKeychainInventoryItem(metadata: Data([0xff]), attributes: attributes)
            revision &+= 1
        }
    }
}

private struct P13Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private enum P13TestFailure: Error {
    case expectedStoredReference
    case invalidScanFixture
    case insufficientForeignMetadata
    case privateStoreNotReady
}

private func requireP13Sendable<T: Sendable>(_ type: T.Type) { _ = type }
