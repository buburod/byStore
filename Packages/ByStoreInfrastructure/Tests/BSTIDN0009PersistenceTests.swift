import CryptoKit
import Foundation
import Security
import XCTest
@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTIDN0009PersistenceTests: XCTestCase {
    func testGenericIdentitySaveCannotAttachCertificateMaterialReference() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let arbitraryReference = SecretRef(
            id: fixture.uuid(901),
            owner: .identities,
            purpose: .identityCertificateMaterial,
            scope: fixture.scope,
            generations: fixture.generations,
            protectionClass: .identityCertificateMaterial
        )
        let binding = try fixture.binding(
            identityNumber: 1,
            leafDER: Data([0x30, 0x01]),
            certificateReference: arbitraryReference
        )
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)

        do {
            _ = try await repository.save(
                binding,
                batchID: fixture.uuid(902),
                operation: fixture.operation(903),
                expectedStoreRevision: initialRevision,
                expectedIdentityRevision: nil,
                deadline: fixture.deadline
            )
            XCTFail("Generic identity metadata writes must not install a certificate-material association.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let record = try await store.read(
            owner: .identities,
            key: .identity(binding.identity.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(currentRevision, initialRevision)
        XCTAssertNil(record)
        try await store.close()
    }

    func testGenericM17CommitCannotBypassM06CertificateMaterialValidation() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let arbitraryReference = SecretRef(
            id: fixture.uuid(911),
            owner: .identities,
            purpose: .identityCertificateMaterial,
            scope: fixture.scope,
            generations: fixture.generations,
            protectionClass: .identityCertificateMaterial
        )
        let binding = try fixture.binding(
            identityNumber: 2,
            leafDER: Data([0x30, 0x02]),
            certificateReference: arbitraryReference
        )
        let operation = fixture.operation(912)
        let plan = try OwnerMutationPlan(
            id: fixture.uuid(913),
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            mutations: [.upsert(.identityKeyBinding(binding))]
        )

        do {
            _ = try await store.commit(.ownerChanges(plan), expectedRevision: initialRevision)
            XCTFail("Generic M17 commit must not bypass M06 certificate-material validation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let persisted = try await store.read(
            owner: .identities,
            key: .identity(binding.identity.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(currentRevision, initialRevision)
        XCTAssertNil(persisted)
        try await store.close()
    }

    func testM06SaveRejectsCertificateMaterialForAnotherLeafWithoutChangingState() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = IDN0009VaultKeychain()
        let leaf = Data([0x30, 0x01, 0x41])
        let otherLeaf = Data([0x30, 0x01, 0x42])
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID(for: otherLeaf),
            leafDER: otherLeaf,
            issuerDER: Data([0x30, 0x02, 0x43])
        )
        let inputID = fixture.uuid(920)
        let operation = fixture.operation(921)
        let vault = try ScopedVault(
            keychain: keychain,
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let reference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(), id: inputID, operation: operation, vault: vault
        )
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema, certificateVault: vault)
        let binding = try fixture.binding(identityNumber: 1, leafDER: leaf, certificateReference: reference)

        do {
            _ = try await repository.save(
                binding,
                batchID: fixture.uuid(922),
                operation: fixture.operation(923),
                expectedStoreRevision: initialRevision,
                expectedIdentityRevision: nil,
                deadline: fixture.deadline
            )
            XCTFail("M06 must reject a vault bundle whose leaf digest differs from the identity certificate.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let record = try await store.read(
            owner: .identities,
            key: .identity(binding.identity.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(currentRevision, initialRevision)
        XCTAssertNil(record)
        try await store.close()
    }

    func testM06FailedCertificateMaterialReplacementPreservesLastGoodBinding() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = IDN0009VaultKeychain()
        let leaf = Data([0x30, 0x82, 0x00, 0x01, 0x71])
        let issuer = Data([0x30, 0x82, 0x00, 0x02, 0x72])
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID(for: leaf),
            leafDER: leaf,
            issuerDER: issuer
        )
        let vaultOperation = fixture.operation(950)
        let inputID = fixture.uuid(951)
        let vault = try ScopedVault(
            keychain: keychain,
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let originalReference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(), id: inputID, operation: vaultOperation, vault: vault
        )
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let repository = IdentitiesRepository(store: store, schema: fixture.schema, certificateVault: vault)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let originalBinding = try fixture.binding(
            identityNumber: 4,
            leafDER: leaf,
            certificateReference: originalReference
        )
        let saved = try await repository.save(
            originalBinding,
            batchID: fixture.uuid(952),
            operation: fixture.operation(953),
            expectedStoreRevision: initialRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        guard let savedRevision = saved.resultingRevision else {
            XCTFail("The last-good M06 certificate binding should be committed.")
            return
        }

        let replacementReference = SecretRef(
            id: fixture.uuid(954),
            owner: .identities,
            purpose: .identityCertificateMaterial,
            scope: fixture.scope,
            generations: fixture.generations,
            protectionClass: .identityCertificateMaterial
        )
        let original = originalBinding.identity
        let nextIdentity = try IdentityReport(
            identityID: original.identityID,
            signingKey: original.signingKey,
            keyOwner: original.keyOwner,
            scope: original.scope,
            generations: original.generations,
            revision: IdentityRevision(rawValue: original.revision.rawValue + 1),
            lifecycleStatus: original.lifecycleStatus,
            keyAvailability: original.keyAvailability,
            keyCorrespondence: original.keyCorrespondence,
            certificate: original.certificate,
            profileMembership: original.profileMembership,
            observedAt: Date(timeIntervalSince1970: 1_800_000_456)
        )
        let replacement = try IdentityKeyBindingRecord(
            identity: nextIdentity,
            keyReference: originalBinding.keyReference,
            certificateMaterialReference: replacementReference
        )
        do {
            _ = try await repository.save(
                replacement,
                batchID: fixture.uuid(955),
                operation: fixture.operation(956),
                expectedStoreRevision: savedRevision,
                expectedIdentityRevision: original.revision,
                deadline: fixture.deadline
            )
            XCTFail("M06 must reject replacing an already authoritative certificate-material binding.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let persisted = try await store.read(
            owner: .identities,
            key: .identity(original.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        guard case .identityKeyBinding(let retained)? = persisted else {
            XCTFail("A rejected replacement must leave the last-good identity binding intact.")
            try await store.close()
            return
        }
        XCTAssertEqual(currentRevision, savedRevision)
        XCTAssertEqual(retained, originalBinding)
        try await store.close()
    }

    func testLegacyV1IdentityBindingPayloadRestoresWithoutCertificateMaterialReference() throws {
        let fixture = try IDN0009PersistenceFixture()
        let binding = try fixture.binding(identityNumber: 1, leafDER: Data([0x30, 0x01]))
        let currentPayload = try PrivatePersistenceKey.encode(PrivateIdentityKeyBindingPayload(binding))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: currentPayload) as? [String: Any])
        object["payloadVersion"] = 1
        object.removeValue(forKey: "certificateMaterialReference")
        object.removeValue(forKey: "exportPolicy")
        let legacyV1Payload = try JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )

        let restored = try PrivatePersistenceKey.decode(
            PrivateIdentityKeyBindingPayload.self,
            from: legacyV1Payload
        )
        let value = try restored.reconstruct()

        XCTAssertEqual(value.identity, binding.identity)
        XCTAssertEqual(value.keyReference, binding.keyReference)
        XCTAssertNil(value.certificateMaterialReference)
        XCTAssertEqual(value.exportability, .unestablished)
    }

    func testLegacyV2IdentityBindingPayloadDoesNotEstablishExportability() throws {
        let fixture = try IDN0009PersistenceFixture()
        let binding = try fixture.binding(identityNumber: 1, leafDER: Data([0x30, 0x01]))
        let payload = try PrivatePersistenceKey.encode(PrivateIdentityKeyBindingPayload(binding))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        object["payloadVersion"] = 2
        object.removeValue(forKey: "exportPolicy")
        let legacy = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        let restored = try PrivatePersistenceKey.decode(PrivateIdentityKeyBindingPayload.self, from: legacy).reconstruct()
        XCTAssertEqual(restored.identity, binding.identity)
        XCTAssertEqual(restored.keyReference, binding.keyReference)
        XCTAssertEqual(restored.certificateMaterialReference, binding.certificateMaterialReference)
        XCTAssertEqual(restored.exportability, .unestablished)
    }

    func testM06CertificateMaterialBindingPersistsAndReadsExactScopeAfterReopen() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = IDN0009VaultKeychain()
        let leaf = Data([0x30, 0x82, 0x00, 0x01, 0x41])
        let issuer = Data([0x30, 0x82, 0x00, 0x02, 0x42])
        let certificateID = try fixture.certificateID(for: leaf)
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: certificateID,
            leafDER: leaf,
            issuerDER: issuer
        )
        let vaultOperation = fixture.operation(1)
        let inputID = fixture.uuid(20)
        let vault = try ScopedVault(
            keychain: keychain,
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let storedReference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(),
            id: inputID,
            operation: vaultOperation,
            vault: vault
        )

        let firstStore = fixture.makeStore()
        guard case .ready = try await firstStore.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let firstRepository = IdentitiesRepository(
            store: firstStore,
            schema: fixture.schema,
            certificateVault: vault
        )
        let initialRevision = try await firstStore.revision(
            for: fixture.scope,
            generations: fixture.generations
        )
        let binding = try fixture.binding(
            identityNumber: 1,
            leafDER: leaf,
            certificateReference: storedReference
        )
        let committed = try await firstRepository.save(
            binding,
            batchID: fixture.uuid(30),
            operation: fixture.operation(2),
            expectedStoreRevision: initialRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        XCTAssertEqual(committed.disposition, .committed)
        try await firstStore.close()

        let reopenedStore = fixture.makeStore()
        guard case .ready = try await reopenedStore.open(fixture.schema) else {
            XCTFail("The M06 binding should reopen from the existing M17 store.")
            return
        }
        let reopenedVault = try ScopedVault(keychain: keychain, clock: fixture.clock)
        let reopenedRepository = IdentitiesRepository(
            store: reopenedStore,
            schema: fixture.schema,
            certificateVault: reopenedVault
        )
        let page = try await reopenedRepository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(page.entries.count, 1)
        let reference = try XCTUnwrap(page.entries.first)
        let request = IdentityCertificateMaterialRequest(
            identity: reference,
            operation: fixture.operation(3),
            deadline: fixture.deadline
        )
        let read = try await reopenedRepository.readCertificateMaterial(request)
        XCTAssertEqual(read.identity, reference)
        XCTAssertEqual(read.certificateID, certificateID)
        XCTAssertEqual(read.leafDER, leaf)
        XCTAssertEqual(read.issuerDER, issuer)
        XCTAssertEqual(keychain.secretReadCount, 2, "The first M06 write validates the staged bundle; the reopened M06 read borrows it again.")
        XCTAssertFalse(String(describing: read).contains("3082000141"))

        let wrongTeamScope = try Scope(
            installationID: fixture.installationID,
            accountID: fixture.accountID,
            teamID: AppleTeamID("OTHERTEAM")
        )
        let wrongScopeReference = try IdentityReference(
            identityID: reference.identityID,
            scope: wrongTeamScope,
            generations: fixture.generations,
            inventoryRevision: reference.inventoryRevision,
            identityRevision: reference.identityRevision
        )
        do {
            _ = try await reopenedRepository.readCertificateMaterial(
                IdentityCertificateMaterialRequest(
                    identity: wrongScopeReference,
                    operation: fixture.operation(4),
                    deadline: fixture.deadline
                )
            )
            XCTFail("M06 must reject a certificate reference under a different team scope.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        XCTAssertEqual(keychain.secretReadCount, 2, "Rejected scope requests must stop before vault access.")
        try await reopenedStore.close()
    }

    func testM06RemovalCannotDropCertificateMaterialRetentionBinding() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = IDN0009VaultKeychain()
        let leaf = Data([0x30, 0x82, 0x00, 0x01, 0x61])
        let issuer = Data([0x30, 0x82, 0x00, 0x02, 0x62])
        let certificateID = try fixture.certificateID(for: leaf)
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: certificateID,
            leafDER: leaf,
            issuerDER: issuer
        )
        let vaultOperation = fixture.operation(931)
        let inputID = fixture.uuid(932)
        let vault = try ScopedVault(
            keychain: keychain,
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let storedReference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(), id: inputID, operation: vaultOperation, vault: vault
        )
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let repository = IdentitiesRepository(store: store, schema: fixture.schema, certificateVault: vault)
        let initialStoreRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let binding = try fixture.binding(
            identityNumber: 3,
            leafDER: leaf,
            certificateReference: storedReference
        )
        let saved = try await repository.save(
            binding,
            batchID: fixture.uuid(933),
            operation: fixture.operation(934),
            expectedStoreRevision: initialStoreRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        guard let savedRevision = saved.resultingRevision else {
            XCTFail("The exact M06 binding should have a committed revision.")
            return
        }
        let observedAt = Date(timeIntervalSince1970: 1_800_000_123)
        let retired = try await repository.tombstone(
            identityID: binding.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations,
            expectedStoreRevision: savedRevision,
            expectedRecordRevision: 1,
            batchID: fixture.uuid(935),
            operation: fixture.operation(936),
            deadline: fixture.deadline,
            observedAt: observedAt
        )
        guard let retiredRevision = retired.resultingRevision,
              let retiredValue = try await repository.read(
                identityID: binding.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations
              ) else {
            XCTFail("The retired identity and its certificate binding should remain readable.")
            return
        }
        XCTAssertEqual(retiredValue.report.lifecycleStatus, .deleted)

        let genericRemoval = try OwnerMutationPlan(
            id: fixture.uuid(939),
            owner: .identities,
            operation: fixture.operation(940),
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            mutations: [
                .remove(.identity(binding.identity.identityID), expectedRecordRevision: retiredValue.recordRevision)
            ]
        )
        do {
            _ = try await store.commit(.ownerChanges(genericRemoval), expectedRevision: retiredRevision)
            XCTFail("Generic M17 writes must not remove an M06 certificate association.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        do {
            _ = try await repository.remove(
                identityID: binding.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: retiredRevision,
                expectedRecordRevision: retiredValue.recordRevision,
                expectedIdentityRevision: retiredValue.report.revision,
                batchID: fixture.uuid(937),
                operation: fixture.operation(938),
                deadline: fixture.deadline
            )
            XCTFail("M06 removal must preserve certificate material needed for historical signatures.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let persisted = try await store.read(
            owner: .identities,
            key: .identity(binding.identity.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        guard case .identityKeyBinding(let retainedBinding)? = persisted else {
            XCTFail("The retained certificate association must remain durable after a rejected removal.")
            try await store.close()
            return
        }
        XCTAssertEqual(currentRevision, retiredRevision)
        XCTAssertEqual(retainedBinding.certificateMaterialReference, storedReference)
        try await store.close()

        let reopenedStore = fixture.makeStore()
        guard case .ready = try await reopenedStore.open(fixture.schema) else {
            XCTFail("The retained M06 certificate association must survive reopening.")
            return
        }
        let restored = try await reopenedStore.read(
            owner: .identities,
            key: .identity(binding.identity.identityID),
            scope: fixture.scope,
            generations: fixture.generations
        )
        guard case .identityKeyBinding(let restoredBinding)? = restored else {
            XCTFail("The reopened owner row must retain its exact certificate association.")
            try await reopenedStore.close()
            return
        }
        XCTAssertEqual(restoredBinding.certificateMaterialReference, storedReference)
        try await reopenedStore.close()
    }

    func testM17RemovalCannotDeleteCertificateMaterialReferencedByPersistedM06Binding() async throws {
        let fixture = try IDN0009PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let keychain = IDN0009VaultKeychain()
        let leaf = Data([0x30, 0x82, 0x00, 0x01, 0x71])
        let issuer = Data([0x30, 0x82, 0x00, 0x02, 0x72])
        let certificateID = try fixture.certificateID(for: leaf)
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: certificateID,
            leafDER: leaf,
            issuerDER: issuer
        )
        let inputID = fixture.uuid(951)
        let vault = try ScopedVault(
            keychain: keychain,
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let reference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(), id: inputID, operation: fixture.operation(952), vault: vault
        )
        let store = fixture.makeStore()
        guard case .ready = try await store.open(fixture.schema) else {
            XCTFail("The isolated M17 fixture should open.")
            return
        }
        let repository = IdentitiesRepository(store: store, schema: fixture.schema, certificateVault: vault)
        let binding = try fixture.binding(identityNumber: 8, leafDER: leaf, certificateReference: reference)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let saved = try await repository.save(
            binding,
            batchID: fixture.uuid(953),
            operation: fixture.operation(954),
            expectedStoreRevision: initialRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let committedRevision = try XCTUnwrap(saved.resultingRevision)

        let removeOperation = fixture.operation(955)
        let removeAuthorization = try VaultScope(
            owner: .identities,
            operation: removeOperation,
            scope: fixture.scope,
            generations: fixture.generations,
            allowedActions: [.remove],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: fixture.deadline
        )
        do {
            _ = try await vault.vault(
                .remove(reference, operation: removeOperation),
                authorization: removeAuthorization
            )
            XCTFail("M17 must retain certificate material referenced by committed M06 state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(currentRevision, committedRevision)
        let page = try await repository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        let identity = try XCTUnwrap(page.entries.first)
        let read = try await repository.readCertificateMaterial(
            IdentityCertificateMaterialRequest(
                identity: identity,
                operation: fixture.operation(956),
                deadline: fixture.deadline
            )
        )
        XCTAssertEqual(read.certificateID, certificateID)
        XCTAssertEqual(read.leafDER, leaf)
        XCTAssertEqual(read.issuerDER, issuer)
        try await store.close()
    }

    func testCancelledM06ReadOwnerCanReleaseItsBorrowedMaterialLease() async throws {
        let fixture = try IDN0009PersistenceFixture()
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID(for: Data([0x30, 0x01])),
            leafDER: Data([0x30, 0x01]),
            issuerDER: Data([0x30, 0x02])
        )
        let inputID = fixture.uuid(80)
        let operation = fixture.operation(81)
        let vault = try ScopedVault(
            keychain: IDN0009VaultKeychain(),
            clock: fixture.clock,
            inputAccess: IDN0009InputAccess(id: inputID, bytes: bundle.encodedForVault())
        )
        let reference = try await fixture.storeCertificateBundle(
            bundle.encodedForVault(), id: inputID, operation: operation, vault: vault
        )
        let authorization = try VaultScope(
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            allowedActions: [.borrow, .release],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: fixture.deadline
        )
        let borrowReceipt = try await vault.vault(
            .borrow(reference, operation: operation, leaseDeadline: fixture.deadline),
            authorization: authorization
        )
        guard case .borrowed(let lease) = borrowReceipt.outcome else {
            XCTFail("The owner fixture should issue one bounded material lease.")
            return
        }

        let repository = IdentitiesRepository(
            store: fixture.makeStore(), schema: fixture.schema, certificateVault: vault
        )
        let cancelledCleanup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await repository.releaseCertificateMaterialLease(lease)
        }
        let receipt = try await cancelledCleanup.value
        guard case .released(let releasedReference) = receipt.outcome else {
            XCTFail("Cancellation cleanup must release only the exact M06 material lease.")
            return
        }
        XCTAssertEqual(releasedReference, reference)
    }
}

private struct IDN0009PersistenceFixture {
    let rootURL: URL
    let installationID: InstallationID
    let accountID: AccountID
    let teamID: AppleTeamID
    let scope: Scope
    let generations: ContextGenerations
    let schema: StoreSchema
    let clock = IDN0009Clock()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))

    init() throws {
        let configuredRoot = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: configuredRoot, withIntermediateDirectories: true)
        rootURL = configuredRoot.appendingPathComponent("BSTIDN0009-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: idn0009UUID(1))
        accountID = AccountID(rawValue: idn0009UUID(2))
        teamID = AppleTeamID("IDN0009TEAM")
        scope = try Scope(installationID: installationID, accountID: accountID, teamID: teamID)
        generations = ContextGenerations(
            account: AccountGeneration(rawValue: 3),
            team: TeamGeneration(rawValue: 5)
        )
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: idn0009UUID(3)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
    }

    func uuid(_ suffix: Int) -> UUID { idn0009UUID(suffix) }

    func operation(_ suffix: Int) -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: uuid(suffix)),
            attemptID: AttemptID(rawValue: uuid(suffix + 100)),
            requestID: RequestID(rawValue: uuid(suffix + 200))
        )
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
    }

    func certificateID(for leaf: Data) throws -> CertificateID {
        try CertificateID(digest: SHA256Digest(bytes: Data(SHA256.hash(data: leaf))))
    }

    func binding(
        identityNumber: Int,
        leafDER: Data,
        certificateReference: SecretRef? = nil
    ) throws -> IdentityKeyBindingRecord {
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: leafDER)))
        let certificateID = CertificateID(digest: digest)
        let fingerprint = PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x57, count: 32)))
        let accountTeam = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let signingKey = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: uuid(400 + identityNumber)),
            publicKeyFingerprint: fingerprint,
            accountTeam: accountTeam
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: fingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=IDN-0009 fixture"),
            issuer: nil,
            teamClaim: accountTeam,
            remoteCertificateID: AppleResourceID("IDN0009-CERT-\(identityNumber)"),
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        let report = try IdentityReport(
            identityID: IdentityID(rawValue: uuid(500 + identityNumber)),
            signingKey: signingKey,
            keyOwner: .team(accountTeam),
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: 1),
            lifecycleStatus: .active,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let keyReference = SecretRef(
            id: uuid(600 + identityNumber),
            owner: .identities,
            purpose: .signingKey,
            scope: scope,
            generations: generations,
            protectionClass: .signingKey
        )
        return try IdentityKeyBindingRecord(
            identity: report,
            keyReference: keyReference,
            certificateMaterialReference: certificateReference
        )
    }

    func storeCertificateBundle(
        _ bytes: Data,
        id: UUID,
        operation: OperationIdentity,
        vault: ScopedVault
    ) async throws -> SecretRef {
        let authorization = try VaultScope(
            owner: .identities,
            operation: operation,
            scope: scope,
            generations: generations,
            allowedActions: [.store],
            allowedPurposes: [.identityCertificateMaterial],
            deadline: deadline
        )
        let input = SecretInput(
            id: id,
            issuer: .identities,
            intendedConsumer: .identities,
            purpose: .identityCertificateMaterial,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        )
        let receipt = try await vault.vault(
            .store(input, protectionClass: .identityCertificateMaterial),
            authorization: authorization
        )
        guard case .stored(let reference) = receipt.outcome else {
            throw IDN0009PersistenceFailure.inputUnavailable
        }
        return reference
    }
}

private struct IDN0009InputAccess: VaultSecretInputAccess {
    let id: UUID
    let bytes: Data

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        guard input.id == id else { throw IDN0009PersistenceFailure.inputUnavailable }
        try bytes.withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: .identities))
        }
    }
}

private final class IDN0009VaultKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.idn0009")
    private let lock = NSLock()
    private var records: [String: IDN0009VaultItem] = [:]
    private var revision: UInt64 = 1
    private var reads = 0

    var secretReadCount: Int { lock.withLock { reads } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard records[account] == nil, let baseAddress = secret.baseAddress else {
                return .status(errSecParam)
            }
            let attributes = ScopedVaultKeychainAttributes(
                itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier,
                account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false,
                accessGroup: nil
            )
            records[account] = IDN0009VaultItem(
                metadata: metadata,
                secret: Data(bytes: baseAddress, count: secret.count),
                attributes: attributes
            )
            revision += 1
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if includeSecret { reads += 1 }
            guard let item = records[account] else { return .failure(errSecItemNotFound) }
            return .success(ScopedVaultKeychainRecord(
                metadata: item.metadata,
                secret: includeSecret ? item.secret : nil,
                attributes: item.attributes
            ))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            guard records.removeValue(forKey: account) != nil else { return errSecItemNotFound }
            revision += 1
            return errSecSuccess
        }
    }

    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        lock.withLock {
            guard (1...128).contains(limit) else { return .failure(errSecParam) }
            let all = records.values.sorted { $0.attributes.account < $1.attributes.account }
            let remaining = all.filter { item in afterAccount.map { item.attributes.account > $0 } ?? true }
            let items = Array(remaining.prefix(limit)).map {
                ScopedVaultKeychainInventoryItem(metadata: $0.metadata, attributes: $0.attributes)
            }
            let nextAccount = remaining.count > items.count ? items.last?.attributes.account : nil
            return .page(items: items, revision: revision, nextAccount: nextAccount)
        }
    }
}

private struct IDN0009VaultItem {
    let metadata: Data
    let secret: Data
    let attributes: ScopedVaultKeychainAttributes
}

private struct IDN0009Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private enum IDN0009PersistenceFailure: Error {
    case inputUnavailable
}

private func idn0009UUID(_ suffix: Int) -> UUID {
    UUID(uuid: (
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        UInt8((suffix >> 24) & 0xff), UInt8((suffix >> 16) & 0xff),
        UInt8((suffix >> 8) & 0xff), UInt8(suffix & 0xff)
    ))
}
