@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import Security
import XCTest

final class BSTBAK0001Tests: XCTestCase {
    func testProtectedDigestSerializationKeepsEveryHexadecimalNibbleCanonical() throws {
        let sequence: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10]
        let digest = try SHA256Digest(bytes: Data(sequence + sequence.reversed()))
        let expected = "0123456789abcdeffedcba98765432101032547698badcfeefcdab8967452301"
        let encoded = try JSONEncoder().encode(digest)
        XCTAssertEqual(digest.hex, expected)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "\"\(expected)\"")
        XCTAssertEqual(try JSONDecoder().decode(SHA256Digest.self, from: encoded), digest)
    }

    func testTwoCommittedManifestsAtDistinctScopedRevisionsBothHaveExactHolds() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let original = try await fixture.app.artifact(34, store: store, schema: fixture.schema)
        let first = try await fixture.capture(store, original: original)
        let second = try await fixture.capture(store, original: original)
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(first, through: owner)
        _ = try await fixture.publish(second, through: owner)
        let page = try await fixture.page(store, owner: owner, partition: fixture.filesPartition())
        XCTAssertEqual(page.entries.count, 4)
        XCTAssertEqual(Set(page.entries.map(\.committedRevision.value)), [1, 2])
        guard case .complete(let attestation) = page.end else { return XCTFail("Expected complete inventory") }
        XCTAssertEqual(attestation.scannedCount, 4)
        try await store.close()
    }

    func testDurableInventoryUsesScopedCommitRevisionAcrossRecordsAndReopen() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        var store = try await fixture.open()
        let captured = try await fixture.capture(store)
        let manifest = try fixture.manifest(in: captured)
        let staged = try await fixture.staging(for: manifest.id)
        let repository = try fixture.backups(store)
        let stagedReceipt = try await fixture.publish(staged, through: repository)
        let committedReceipt = try await fixture.publish(captured, through: repository)
        XCTAssertEqual(stagedReceipt.resultingRevision?.value, 1)
        XCTAssertEqual(committedReceipt.resultingRevision?.value, 2)
        try await store.close()

        store = try await fixture.open()
        let reopened = try fixture.backups(store)
        let read = try await reopened.record(captured.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(read, .verified(captured))
        let page = try await fixture.page(store, owner: reopened, partition: fixture.filesPartition())
        XCTAssertEqual(Set(page.entries.map(\.resource)), Set(captured.resources.filter {
            $0.key.partition.family == .backupState
        } + staged.resources))
        guard case .complete(let attestation) = page.end else {
            return XCTFail("Both scoped commits must be proved after reopen")
        }
        XCTAssertEqual(attestation.scannedCount, 3)
        XCTAssertEqual(Set(page.entries.map(\.committedRevision.value)), [1, 2])
        let original = try await fixture.app.artifacts(store, schema: fixture.schema).inventory(
            fixture.inventory(store, partition: fixture.app.partition()))
        XCTAssertEqual(original.entries.filter { $0.holder == .backups }.map(\.committedRevision.value), [2])
        try await store.close()
    }

    func testGenericM17WriterCannotPublishBackupManifestOrVerifiedHold() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let capture = try await fixture.capture(store)
        let manifest = try fixture.manifest(in: capture)
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        for value in [OwnerStoreRecord.backup(manifest), .backupOwner(capture)] {
            let plan = try OwnerMutationPlan(id: UUID(), owner: .backups, operation: capture.origin,
                scope: capture.scope, generations: capture.generations, deadline: fixture.deadline,
                mutations: [.upsert(value)])
            await fixture.app.expect(.userRejected) {
                _ = try await store.commit(.ownerChanges(plan),
                    expectedRevision: store.revision(for: capture.scope, generations: capture.generations))
            }
        }
        let after = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(after, before)
        try await store.close()
    }

    func testSameBundleAndContentRemainIsolatedAcrossDevicesAndTeams() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let original = try await fixture.app.artifact(34, store: store, schema: fixture.schema)
        let first = try await fixture.capture(store, original: original)
        let otherKey = InstalledApplicationKey(deviceID: .init(rawValue: UUID()),
                                                effectiveBundleID: fixture.app.key.effectiveBundleID)
        let otherScope = try Scope(installationID: fixture.scope.installationID, accountID: .init(UUID()),
            teamID: .init("PRIVATE-OTHER-TEAM"), deviceID: otherKey.deviceID, appID: .installed(otherKey))
        try await fixture.app.fence.replace(fixture.generations, for: otherScope)
        let other = try await fixture.capture(store, original: original, in: otherScope)
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(first, through: owner)
        _ = try await fixture.publish(other, through: owner)
        let firstRead = try await owner.record(first.key, scope: first.scope, generations: first.generations,
                                               deadline: fixture.deadline)
        let otherRead = try await owner.record(other.key, scope: otherScope, generations: other.generations,
                                               deadline: fixture.deadline)
        XCTAssertEqual(firstRead, .verified(first))
        XCTAssertEqual(otherRead, .verified(other))
        await fixture.app.expect(.staleGeneration, privateValues: ["PRIVATE-OTHER-TEAM"]) {
            _ = try await owner.record(first.key, scope: otherScope, generations: other.generations,
                                       deadline: fixture.deadline)
        }
        let conflict = try await fixture.capture(store, original: original, in: otherScope,
            id: fixture.manifest(in: first).id.recordID, manifestLabel: "different private manifest")
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        await fixture.app.expect(.conflictingIdentity) { _ = try await fixture.publish(conflict, through: owner) }
        let after = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(after, before)
        try await store.close()
    }

    func testPartialCaptureAndStaleOrFailedWritesPreserveLastGoodManifest() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.backups(store)
        let original = try await fixture.app.artifact(34, store: store, schema: fixture.schema)
        let complete = try await fixture.capture(store, original: original)
        let partial = try await fixture.capture(store, original: original, complete: false)
        let empty = try await owner.revision(scope: fixture.scope, generations: fixture.generations,
                                             deadline: fixture.deadline)
        _ = try await fixture.publish(complete, through: owner)
        await fixture.app.expect(.staleGeneration) {
            _ = try await owner.publish(partial, expected: empty, batchID: UUID(), deadline: fixture.deadline)
        }
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        await store.armFaultForTesting(.failAfterFirstMutation)
        await fixture.app.expect(.persistenceFailure) { _ = try await fixture.publish(partial, through: owner) }
        let rolledBack = try await store.recoveryStoreRevision(schema: fixture.schema)
        let absent = try await owner.record(partial.key, scope: partial.scope, generations: partial.generations,
                                            deadline: fixture.deadline)
        XCTAssertEqual(rolledBack, before)
        XCTAssertNil(absent)
        _ = try await fixture.publish(partial, through: owner)
        let lastGood = try await owner.record(complete.key, scope: complete.scope, generations: complete.generations,
                                              deadline: fixture.deadline)
        XCTAssertEqual(lastGood, .verified(complete))
        let page = try await fixture.page(store, owner: owner, partition: fixture.filesPartition())
        XCTAssertEqual(Set(page.entries.map(\.source)), [.committed(complete.key), .staged(partial.origin)])
        try await store.close()
    }

    func testLegacyManifestIsHistoricalUntilExactProtectedReattestation() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let previousVersion = PrivateStore.appManagementWriterSchemaVersion
        let previousSchema = try StoreSchema(id: fixture.schema.id, version: previousVersion, minimumReadableVersion: 1)
        var store = try await fixture.app.open(version: previousVersion)
        let original = try await fixture.app.artifact(34, store: store, schema: previousSchema)
        let capture = try await fixture.capture(store, original: original)
        let manifest = try fixture.manifest(in: capture)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .backups, operation: capture.origin,
            scope: capture.scope, generations: capture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.backup(manifest))])
        _ = try await store.commit(.ownerChanges(plan),
            expectedRevision: store.revision(for: capture.scope, generations: capture.generations))
        try await store.close()

        store = try await fixture.open()
        let owner = try fixture.backups(store)
        let legacy = try await owner.record(capture.key, scope: capture.scope, generations: capture.generations,
                                            deadline: fixture.deadline)
        XCTAssertEqual(legacy, .legacy(manifest))
        let before = try await fixture.page(store, owner: owner, partition: fixture.filesPartition())
        XCTAssertTrue(before.entries.isEmpty)
        XCTAssertEqual(before.end, .incomplete(.unknownOwner))
        let receipt = try await fixture.publish(capture, through: owner)
        XCTAssertEqual(receipt.resultingRevision?.value, 2)
        let after = try await fixture.page(store, owner: owner, partition: fixture.filesPartition())
        guard case .complete = after.end else { return XCTFail("Reattested legacy proof must close coverage") }
        XCTAssertEqual(after.entries.count, 2)
        XCTAssertTrue(after.entries.allSatisfy { $0.committedRevision.value == 2 && $0.source == .committed(capture.key) })
        try await store.close()
    }

    func testExplicitTombstoneRefusesLiveFileLeaseAndPreservesPhysicalData() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let capture = try await fixture.capture(store)
        let manifest = try fixture.manifest(in: capture)
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(capture, through: owner)
        let resource = try XCTUnwrap(capture.resources.first { $0.key.id == manifest.manifestReceipt.storageReferenceID })
        let file = try fixture.file(resource)
        let binding = try FileScope(rootID: file.rootID, owner: .backup, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: fixture.deadline)
        let read = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: binding)
        guard case .readLease(let lease) = read.outcome else { return XCTFail("Expected exact protected file lease") }
        let consent = try fixture.deletion(for: manifest)
        await fixture.app.expect(.userRejected) { _ = try await owner.delete(manifest.id, authorization: consent) }
        try await fixture.files.withBorrowedFile(lease, authorization: binding) { bytes in
            XCTAssertEqual(UInt64(bytes.count), file.byteCount)
        }
        let wrongRevision = try fixture.deletion(for: manifest, revision: 2)
        await fixture.app.expect(.invalidInput) { _ = try await owner.delete(manifest.id, authorization: wrongRevision) }
        let deleted = try await owner.delete(manifest.id, authorization: consent)
        XCTAssertEqual(deleted.resultingRevision?.value, 2)
        guard case .verified(let retained)? = try await owner.record(capture.key, scope: capture.scope,
            generations: capture.generations, deadline: fixture.deadline) else { return XCTFail("Missing tombstone") }
        XCTAssertEqual(retained.state, .tombstone)
        XCTAssertEqual(retained.resources, capture.resources)
        XCTAssertTrue(retained.heldResources.isEmpty)
        XCTAssertEqual(retained.lastMutation, consent.operation)
        await fixture.app.expect(.unavailable) { _ = try await owner.delete(manifest.id, authorization: consent) }
        let stillPresent = try await fixture.files.files(.read(file, leaseDeadline: fixture.deadline), authorization: binding)
        guard case .readLease = stillPresent.outcome else { return XCTFail("Tombstone must leave protected bytes") }
        let originals = try await fixture.app.artifacts(store, schema: fixture.schema).inventory(
            fixture.inventory(store, partition: fixture.app.partition()))
        XCTAssertTrue(originals.entries.contains { $0.holder == .artifacts })
        XCTAssertFalse(originals.entries.contains { $0.holder == .backups })
        try await store.close()
    }

    func testWrongMaterialAndDeadlineOrCancellationLeaveNoOwnerRecord() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.backups(store)
        let capture = try await fixture.capture(store)
        let manifest = try fixture.manifest(in: capture)
        let authorization = MonotonicDeadline(instant: fixture.app.clock.now())
        let base = try await owner.revision(scope: fixture.scope, generations: fixture.generations,
                                            deadline: fixture.deadline)
        await fixture.app.expect(.deadlineExceeded) {
            _ = try await owner.publish(capture, expected: base, batchID: UUID(), deadline: authorization)
        }
        let cancellation = await Task { () -> Failure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await owner.publish(capture, expected: base, batchID: UUID(), deadline: fixture.deadline)
                return nil
            } catch {
                return error as? Failure
            }
        }.value
        XCTAssertEqual(cancellation?.code, .cancelled)
        let content = try XCTUnwrap(capture.resources.first { $0.key.id == manifest.entries.first?.content?.id })
        let file = try fixture.file(content)
        let command = try FileScope(rootID: file.rootID, owner: .backup, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.delete], deadline: fixture.deadline)
        _ = try await fixture.files.files(.remove(file, expectedRevision: file.revision), authorization: command)
        await fixture.app.expect(.staleGeneration, privateValues: ["private-name.data", fixture.app.key.effectiveBundleID.rawValue]) {
            _ = try await fixture.publish(capture, through: owner)
        }
        let after = try await owner.revision(scope: capture.scope, generations: capture.generations, deadline: fixture.deadline)
        XCTAssertEqual(after, base)
        let absent = try await owner.record(capture.key, scope: capture.scope, generations: capture.generations,
                                            deadline: fixture.deadline)
        XCTAssertNil(absent)
        try await store.close()
    }

    func testUnknownBeforeAndAfterSaveReconcileExactBatchWithoutRedispatch() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        var store = try await fixture.open()
        var owner = try fixture.backups(store)
        let capture = try await fixture.capture(store)
        let before = try await owner.revision(scope: capture.scope, generations: capture.generations, deadline: fixture.deadline)
        let id = UUID()
        await store.armFaultForTesting(.unknownBeforeSave)
        let uncertainBefore = try await owner.publish(capture, expected: before, batchID: id, deadline: fixture.deadline)
        guard case .unknown = uncertainBefore.disposition else { return XCTFail("Expected pre-save uncertainty") }
        let missing = try await owner.reconcile(capture, expected: before, batchID: id, deadline: fixture.deadline)
        XCTAssertNil(missing)
        await store.armFaultForTesting(.unknownAfterSave)
        let uncertainAfter = try await owner.publish(capture, expected: before, batchID: id, deadline: fixture.deadline)
        guard case .unknown = uncertainAfter.disposition else { return XCTFail("Expected lost acknowledgement") }
        try await store.close()

        store = try await fixture.open()
        owner = try fixture.backups(store)
        let resolved = try await owner.reconcile(capture, expected: before, batchID: id, deadline: fixture.deadline)
        let unrelated = try await owner.reconcile(capture, expected: before, batchID: UUID(), deadline: fixture.deadline)
        guard case .unknown? = unrelated?.disposition else { return XCTFail("Different batch cannot gain authority") }
        let after = try await owner.revision(scope: capture.scope, generations: capture.generations, deadline: fixture.deadline)
        XCTAssertEqual(resolved?.batchID, id)
        XCTAssertEqual(resolved?.disposition, .committed)
        XCTAssertEqual(resolved?.resultingRevision, after)
        XCTAssertEqual(after.value, before.value + 1)
        try await store.close()
    }

    func testTransferStagesPromoteThatExactFileAndRetainItsRevisionAfterReopen() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        var store = try await fixture.open()
        let operation = fixture.app.persistence.newOperation()
        let key = BackupMaterialKey.accountTransfer(.init(rawValue: UUID()))
        let scoped = try Scope(installationID: fixture.scope.installationID, accountID: fixture.scope.accountID)
        let generations = ContextGenerations(account: fixture.generations.account)
        try await fixture.app.fence.replace(generations, for: scoped)
        let staged = try await fixture.persistFile("private transfer fixture", origin: operation, owner: .accountTransfer,
                                                   promote: false, scope: scoped, generations: generations)
        let first = try BackupOwnerRecord(subject: .material(key), scope: scoped, generations: generations,
            origin: operation, lastMutation: operation, revision: 1, state: .staged, resources: [staged])
        let backups = try fixture.backups(store)
        let transfer = try fixture.backups(store, owner: .accountTransfer)
        await fixture.app.expect(.userRejected) { _ = try await fixture.publish(first, through: backups) }
        _ = try await fixture.publish(first, through: transfer)
        let stagedPage = try await fixture.page(store, owner: transfer, partition: staged.key.partition)
        let stagedEntry = try XCTUnwrap(stagedPage.entries.first)
        XCTAssertEqual(stagedEntry.source, .staged(operation))
        let stagedFile = try fixture.file(staged)
        let permission = try FileScope(rootID: stagedFile.rootID, owner: .accountTransfer, operation: operation,
            scope: scoped, generations: generations, allowedActions: [.rename], deadline: fixture.deadline)
        let promotion = try await fixture.files.files(.promote(stagedFile, expectedRevision: stagedFile.revision),
                                                      authorization: permission)
        guard case .promoted(let file) = promotion.outcome else { return XCTFail("Expected exact protected promotion") }
        let final = try RecoveryResource(partition: staged.key.partition, reference: .file(file))
        let additional = try await fixture.persistFile("another private transfer fixture", origin: operation,
            owner: .accountTransfer, scope: scoped, generations: generations)
        let nextOperation = fixture.app.persistence.newOperation()
        let retained = try BackupOwnerRecord(subject: .material(key), scope: scoped, generations: generations,
            origin: operation, lastMutation: nextOperation, revision: 2, state: .committed, resources: [final, additional])
        let replacement = try BackupOwnerRecord(subject: .material(key), scope: scoped, generations: generations,
            origin: operation, lastMutation: nextOperation, revision: 2, state: .committed, resources: [additional])
        await fixture.app.expect(.userRejected) { _ = try await fixture.publish(replacement, through: transfer) }
        _ = try await fixture.publish(retained, through: transfer)
        try await store.close()

        store = try await fixture.open()
        let reopened = try fixture.backups(store, owner: .accountTransfer)
        let record = try await reopened.record(first.key, scope: scoped, generations: generations, deadline: fixture.deadline)
        XCTAssertEqual(record, .verified(retained))
        let page = try await fixture.page(store, owner: reopened, partition: final.key.partition)
        guard case .complete = page.end else { return XCTFail("Expected retained coverage") }
        XCTAssertEqual(Set(page.entries.map(\.resource)), [final, additional])
        XCTAssertTrue(page.entries.allSatisfy { $0.committedRevision.value == 2 && $0.source == .retained(first.key) })
        let wrongOwner = try await fixture.page(store, owner: fixture.backups(store), partition: final.key.partition)
        XCTAssertEqual(wrongOwner.end, .incomplete(.unsupportedFamily))
        XCTAssertTrue(wrongOwner.entries.isEmpty)
        try await store.close()
    }

    func testEscrowNamespaceProofReadsMetadataOnlyAndSurvivesReopening() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        var store = try await fixture.open()
        let operation = fixture.app.persistence.newOperation()
        let digest = try fixture.app.digest(48)
        let id = BackupID(recordID: .init(rawValue: UUID()), manifestDigest: .init(digest: digest))
        let keychain = BackupFixtureKeychain()
        let namespace = VaultNamespaceBinding.backup(id)
        let vault = try ScopedVault(keychain: keychain, clock: fixture.app.clock, inputAccess: BackupFixtureVaultInput(namespace))
        let authorization = try VaultScope(owner: .backup, operation: operation, scope: fixture.scope,
            generations: fixture.generations, allowedActions: [.store], allowedPurposes: [.backup], deadline: fixture.deadline)
        let input = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .backup, purpose: .backup,
            operation: operation, scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline)
        let vaultReceipt = try await vault.vault(.store(input, protectionClass: .backupMaterial), authorization: authorization)
        guard case .stored(let reference) = vaultReceipt.outcome else { return XCTFail("Expected scoped synthetic escrow") }
        let partition = try RecoveryPartition(family: .backupState, scope: fixture.scope, storage: .vault)
        let resource = try RecoveryResource(partition: partition, reference: .vault(reference,
            namespaceDigest: ScopedVault.recoveryNamespaceDigest(for: namespace)))
        let escrow = try BackupOwnerRecord(subject: .material(.escrow(id)), scope: fixture.scope,
            generations: fixture.generations, origin: operation, lastMutation: operation, revision: 1,
            state: .committed, resources: [resource])
        let owner = try fixture.backups(store, vault: vault)
        let foreign = BackupID(recordID: .init(rawValue: UUID()), manifestDigest: .init(digest: digest))
        let forged = try BackupOwnerRecord(subject: .material(.escrow(foreign)), scope: fixture.scope,
            generations: fixture.generations, origin: operation, lastMutation: operation, revision: 1,
            state: .committed, resources: [resource])
        await fixture.app.expect(.staleGeneration, privateValues: [reference.id.uuidString, "secret escrow sentinel"]) {
            _ = try await fixture.publish(forged, through: owner)
        }
        _ = try await fixture.publish(escrow, through: owner)
        XCTAssertEqual(keychain.secretReadCalls, 0)
        try await store.close()

        store = try await fixture.open()
        let reopened = try fixture.backups(store, vault: vault)
        let page = try await fixture.page(store, owner: reopened, partition: partition)
        guard case .complete = page.end else { return XCTFail("Expected exact escrow retention evidence") }
        XCTAssertEqual(page.entries.map(\.resource), [resource])
        XCTAssertEqual(page.entries.first?.source, .retained(escrow.key))
        XCTAssertEqual(keychain.secretReadCalls, 0)
        for value in [String(describing: escrow), String(reflecting: escrow), String(reflecting: page)] {
            XCTAssertFalse(value.contains(reference.id.uuidString))
            XCTAssertFalse(value.contains(fixture.app.key.effectiveBundleID.rawValue))
            XCTAssertFalse(value.contains("secret escrow sentinel"))
        }
        try await store.close()
    }

    func testReopenedFileStoreKeepsOnlyTheDurablyHeldAbandonedStage() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        var store = try await fixture.open()
        let operation = fixture.app.persistence.newOperation()
        var writer: ProtectedFileStore? = fixture.makeFileStore()
        let held = try await fixture.persistFile("durably retained staging fixture", origin: operation,
                                                  promote: false, using: XCTUnwrap(writer))
        let abandoned = try await fixture.persistFile("unclaimed staging fixture", origin: operation,
                                                        promote: false, using: XCTUnwrap(writer))
        let backup = BackupID(recordID: .init(rawValue: UUID()), manifestDigest: .init(digest: try fixture.app.digest(43)))
        let record = try BackupOwnerRecord(subject: .material(.staging(backup)), scope: fixture.scope,
            generations: fixture.generations, origin: operation, lastMutation: operation,
            revision: 1, state: .staged, resources: [held])
        _ = try await fixture.publish(record, through: fixture.backups(store))
        writer = nil
        try await store.close()

        store = try await fixture.open()
        let heldFile = try fixture.file(held)
        let authorization = try FileScope(rootID: heldFile.rootID, owner: .backup, operation: operation,
            scope: fixture.scope, generations: fixture.generations, allowedActions: [.read, .delete], deadline: fixture.deadline)
        let read = try await fixture.files.files(.read(heldFile, leaseDeadline: fixture.deadline), authorization: authorization)
        guard case .readLease(let lease) = read.outcome else { return XCTFail("Expected preserved staging candidate") }
        try await fixture.files.withBorrowedFile(lease, authorization: authorization) { bytes in
            XCTAssertEqual(Data(bytes), Data("durably retained staging fixture".utf8))
        }
        let unclaimed = try fixture.file(abandoned)
        await fixture.app.expect(.staleGeneration) {
            _ = try await fixture.files.files(.read(unclaimed, leaseDeadline: fixture.deadline), authorization: authorization)
        }
        await fixture.app.expect(.userRejected) {
            _ = try await fixture.files.files(.cleanupStage(heldFile, expectedRevision: 1), authorization: authorization)
        }
        try await store.close()
    }

    func testRestoreRequiresCurrentInstalledTargetAndGeneration() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let original = try await fixture.app.artifact(34, store: store, schema: fixture.schema)
        let capture = try await fixture.capture(store, original: original)
        let manifest = try fixture.manifest(in: capture)
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(capture, through: owner)
        let expected = try fixture.app.record(1, hold: original)
        let restore = try fixture.restore(manifest, target: expected)
        await fixture.app.expect(.staleGeneration) { _ = try await owner.verifyRestore(restore) }

        let apps = try AppManagementRepository(store: store, schema: fixture.schema,
            installationID: fixture.scope.installationID, generations: fixture.app.fence, clock: fixture.app.clock)
        let installed = try await fixture.app.completion(.install, owner: apps)
        _ = try await apps.commitOutcome(installed, installedState: fixture.app.observation(installed, current: expected),
                                         holds: [original], recovery: fixture.app.eventResources)
        let before = try await store.recoveryStoreRevision(schema: fixture.schema)
        let retained = try await owner.verifyRestore(restore)
        let after = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(retained, capture)
        XCTAssertEqual(after, before)

        let changed = try fixture.app.record(2, hold: original)
        let update = try await fixture.app.completion(.update, owner: apps)
        _ = try await apps.commitOutcome(update, installedState: fixture.app.observation(update, current: changed, prior: expected),
                                         holds: [original], recovery: fixture.app.eventResources)
        await fixture.app.expect(.staleGeneration) { _ = try await owner.verifyRestore(restore) }
        let current = try fixture.restore(manifest, target: changed)
        let precise = try await owner.verifyRestore(current)
        XCTAssertEqual(precise, capture)
        try await fixture.app.fence.replace(ContextGenerations(account: .init(rawValue: 2), team: fixture.generations.team,
                                      device: fixture.generations.device), for: fixture.scope)
        await fixture.app.expect(.staleGeneration) { _ = try await owner.verifyRestore(current) }
        try await store.close()
    }

    func testOwnerInventoryUsesExactCursorAndTerminalCoverage() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let operation = fixture.app.persistence.newOperation()
        let limit = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        let backup = BackupID(recordID: .init(rawValue: UUID()), manifestDigest: .init(digest: try fixture.app.digest(42)))
        var resources: [RecoveryResource] = []
        for index in 0...limit {
            resources.append(try await fixture.persistFile("bounded stage fixture \(index)", origin: operation, promote: false))
        }
        let entry = try BackupOwnerRecord(subject: .material(.staging(backup)), scope: fixture.scope,
            generations: fixture.generations, origin: operation, lastMutation: operation,
            revision: 1, state: .staged, resources: resources)
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(entry, through: owner)
        let request = try await fixture.inventory(store, partition: fixture.filesPartition())
        let first = try await owner.inventory(request)
        guard case .next(let cursor) = first.end else { return XCTFail("First page cannot close coverage") }
        XCTAssertEqual(first.entries.count, limit)
        let following = try RecoveryInventoryRequest(query: request.query, after: cursor)
        let foreign = try fixture.backups(store)
        await fixture.app.expect(.staleGeneration) { _ = try await foreign.inventory(following) }
        let last = try await owner.inventory(following)
        guard case .complete(let terminal) = last.end else { return XCTFail("Expected terminal coverage") }
        XCTAssertEqual(terminal.scannedCount, UInt64(limit + 1))
        XCTAssertEqual(Set((first.entries + last.entries).map(\.resource)), Set(resources))
        let other = try await fixture.staging(for: .init(recordID: .init(rawValue: UUID()),
                                                        manifestDigest: .init(digest: fixture.app.digest(72))))
        _ = try await fixture.publish(other, through: owner)
        await fixture.app.expect(.staleGeneration) { _ = try await owner.inventory(following) }
        try await store.close()
    }

    func testJournalHoldRequiresIndependentCompletionAndExactOwnerReadback() async throws {
        let fixture = try BackupRepositoryFixture()
        defer { fixture.app.persistence.cleanup() }
        let store = try await fixture.open()
        let capture = try await fixture.capture(store)
        let manifest = try fixture.manifest(in: capture)
        let resource = try XCTUnwrap(capture.resources.first { $0.key.id == manifest.manifestReceipt.storageReferenceID })
        let owner = try fixture.backups(store)
        _ = try await fixture.publish(capture, through: owner)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let plan = try OperationPlan(kind: .backup, context: FrozenContext(operationID: capture.origin.operationID,
            scope: capture.scope, configurationRevision: .init(rawValue: 1), generations: capture.generations,
            deadline: .init(instant: fixture.app.date), interactionPolicy: .foreground),
            requestID: XCTUnwrap(capture.origin.requestID), version: .init(revision: 1, digest: fixture.app.digest(74)),
            deadline: fixture.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: capture.origin.attemptID)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .backups,
                                      recovery: JournalRecoveryMetadata(operationResources: .replace([resource])))
        let queued = try await fixture.transition(initial, .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: fixture.app.clock.now()))), journal)
        let running = try await fixture.transition(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                currentGenerations: fixture.generations, at: fixture.app.clock.now()))), journal)
        let revision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let pending = try RecoveryHoldResolutionRequest(owner: .backup, resource: resource, subject: .operation(capture.origin),
            expectedStoreRevision: revision, resolutionAttemptID: UUID())
        await fixture.app.expect(.userRejected) { _ = try await owner.authorizeHoldResolution(pending) }
        let delete = try fixture.deletion(for: manifest)
        await fixture.app.expect(.userRejected) { _ = try await owner.delete(manifest.id, authorization: delete) }
        _ = try await fixture.page(store, owner: owner, partition: resource.key.partition)
        let unchanged = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(unchanged, revision)

        let intent = OperationEffectIntent(operationID: running.operationID, effectID: .init(UUID()),
            attemptID: running.attemptID, planVersion: plan.version, kind: .backupTransfer, scope: running.scope,
            generations: running.generations, subjectIDs: [.installedApplication(manifest.installedKey)],
            desiredDigest: manifest.id.manifestDigest.digest, deadline: fixture.deadline, requiresObservation: true)
        let intended = try await fixture.transition(running, .effectIntended(intent, at: fixture.app.clock.now()), journal)
        let submitted = try await fixture.transition(intended, .effectSubmitted(effectID: intent.effectID,
            attemptID: intended.attemptID, at: fixture.app.clock.now()), journal)
        let receipt = EffectReceipt(operationID: submitted.operationID, effectID: intent.effectID, scope: submitted.scope,
            generations: submitted.generations, subjectIDs: intent.subjectIDs, recordedAt: fixture.app.date,
            certainty: .confirmed, evidence: .init(level: .serviceAcknowledged))
        let acknowledged = try await fixture.transition(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID), journal)
        let observation = Observation(id: .init(UUID()), operationID: acknowledged.operationID, effectID: intent.effectID,
            scope: acknowledged.scope, generations: acknowledged.generations, subjectIDs: intent.subjectIDs,
            observedAt: fixture.app.date, evidence: .init(level: .independentlyObserved,
                expectedDigest: intent.desiredDigest, actualDigest: intent.desiredDigest))
        let observed = try await fixture.transition(acknowledged, .effectObserved(observation, attemptID: acknowledged.attemptID), journal)
        let commit = OperationCommitReceipt(operationID: observed.operationID, attemptID: observed.attemptID,
            planVersion: plan.version, observedEffectIDs: [intent.effectID], outcomeDigest: manifest.id.manifestDigest.digest,
            committedAt: fixture.app.date)
        let event = fixture.app.event(observed, .transition(to: .succeeded, evidence: .committed(commit, at: fixture.app.clock.now())))
        let terminal = try CommittedOperationEvent(before: observed, event: event,
            committedSnapshot: OperationReducer().reduce(observed, event))
        _ = try await journal.journal(.commitOutcome(event: terminal, installedState: nil), owner: .backups,
                                      recovery: fixture.app.eventResources)
        await fixture.app.expect(.staleGeneration) { _ = try await owner.authorizeHoldResolution(pending) }
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.app.clock,
                                                  protectedFiles: fixture.files)
        let registration = UUID()
        try await recovery.registerOwnerAuthority(.init(id: registration, instanceID: UUID(), owner: .backup,
            families: [.backupState], scopes: [fixture.scope], partitions: [resource.key.partition],
            operations: [.holdResolution], registrationRevision: 1, port: owner))
        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [registration])
        let view = try await recovery.beginRecovery(.init(installationID: fixture.scope.installationID, deadline: fixture.deadline))
        let identity = OperationIdentity(operationID: capture.origin.operationID, attemptID: capture.origin.attemptID)
        let authorized = try RecoveryHoldResolutionRequest(owner: .backup, resource: resource, subject: .operation(identity),
            expectedStoreRevision: view.revision, resolutionAttemptID: UUID())
        let wrongRequest = OperationIdentity(operationID: identity.operationID, attemptID: identity.attemptID,
                                             requestID: .init(UUID()))
        let mismatched = try RecoveryHoldResolutionRequest(owner: .backup, resource: resource, subject: .operation(wrongRequest),
            expectedStoreRevision: view.revision, resolutionAttemptID: UUID())
        await fixture.app.expect(.staleGeneration) { _ = try await owner.authorizeHoldResolution(mismatched) }
        let approval = try await owner.authorizeHoldResolution(authorized)
        let result = try await recovery.resolveHold(approval)
        XCTAssertFalse(result.alreadyResolved)
        let replay = try await recovery.resolveHold(approval)
        XCTAssertTrue(replay.alreadyResolved)
        await recovery.endRecovery(view)
        let retained = try await owner.record(capture.key, scope: capture.scope, generations: capture.generations,
                                               deadline: fixture.deadline)
        XCTAssertEqual(retained, .verified(capture))
        try await store.close()
    }
}

private struct BackupRepositoryFixture: Sendable {
    let app: InstalledRepositoryFixture
    let schema: StoreSchema
    let files: ProtectedFileStore
    let source = BackupFileFixtureSource()
    let rootID = UUID()
    let transferRootID = UUID()
    var scope: Scope { app.scope }
    var generations: ContextGenerations { app.generations }
    var deadline: MonotonicDeadline { app.deadline }

    init() throws {
        let app = try InstalledRepositoryFixture()
        self.app = app
        schema = try StoreSchema(id: app.persistence.schemaID, version: PrivateStore.backupsWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        files = ProtectedFileStore(rootURL: app.persistence.root.appendingPathComponent("files"),
            installationID: app.persistence.installation, sourceAccess: source, clock: app.clock)
    }

    func open() async throws -> PrivateStore { try await app.open(version: schema.version) }

    func makeFileStore() -> ProtectedFileStore {
        ProtectedFileStore(rootURL: app.persistence.root.appendingPathComponent("files"),
            installationID: app.persistence.installation, sourceAccess: source, clock: app.clock)
    }

    func backups(_ store: PrivateStore, owner: ProtectedValueOwner = .backup, vault: ScopedVault? = nil,
                 fence: (any ConfigurationGenerationFence)? = nil) throws -> BackupsRepository {
        try BackupsRepository(store: store, schema: schema, installationID: app.persistence.installation,
            generations: fence ?? app.fence, files: files, vault: vault, owner: owner, clock: app.clock)
    }

    func persistFile(_ label: String, origin: OperationIdentity, owner: ProtectedValueOwner = .backup,
                     promote: Bool = true, scope: Scope? = nil, generations: ContextGenerations? = nil,
                     using writer: ProtectedFileStore? = nil)
        async throws -> RecoveryResource {
        let scope = scope ?? self.scope
        let generations = generations ?? self.generations
        let id = UUID()
        let bytes = Data(label.utf8)
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let input: ProtectedFileSource
        if owner == .backup {
            input = .backup(try BackupContentReference(id: id, byteCount: UInt64(bytes.count), digest: digest))
        } else {
            input = .transfer(try ProtectedTransferInput(input: SecretInput(id: id, issuer: .appPresentation,
                intendedConsumer: .accountTransfer, purpose: .accountTransfer, operation: origin, scope: scope,
                generations: generations, deadline: deadline)))
        }
        source.set(bytes, for: id)
        let authorization = try FileScope(rootID: owner == .backup ? rootID : transferRootID, owner: owner,
            operation: origin, scope: scope, generations: generations, allowedActions: [.write, .rename], deadline: deadline)
        let stage = try ProtectedFileStage(id: id, source: input, operation: origin, scope: scope,
            generations: generations, digest: digest, byteCount: UInt64(bytes.count), deadline: deadline)
        let files = writer ?? self.files
        let staged = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let result: ProtectedFileReference
        if promote {
            let published = try await files.files(.promote(file, expectedRevision: file.revision),
                                                  authorization: authorization)
            guard case .promoted(let promoted) = published.outcome else { throw CocoaError(.fileWriteUnknown) }
            result = promoted
        } else {
            result = file
        }
        let partition = try RecoveryPartition(family: owner == .backup ? .backupState : .accountTransferState,
                                              scope: scope, storage: .files(rootID: result.rootID))
        return try RecoveryResource(partition: partition, reference: .file(result))
    }

    func capture(_ store: PrivateStore, original: InstalledArtifactHold? = nil, complete: Bool = true,
                 in target: Scope? = nil, id: BackupRecordID = .init(rawValue: UUID()),
                 manifestLabel: String = "private fixture backup manifest metadata") async throws -> BackupOwnerRecord {
        let target = target ?? scope
        guard case .installed(let installedKey) = target.appID else { throw CocoaError(.validationMissingMandatoryProperty) }
        let originalHold: InstalledArtifactHold
        if let original { originalHold = original }
        else { originalHold = try await app.artifact(34, store: store, schema: schema) }
        let originalFile = originalHold.file
        let artifact = try ArtifactRef(id: originalHold.artifactID, byteCount: originalFile.byteCount,
            manifestID: originalHold.manifestID, storageReferenceID: originalFile.id)
        let operation = app.persistence.newOperation()
        let entryResource = try await persistFile("private fixture backup content", origin: operation, scope: target)
        let manifestResource = try await persistFile(manifestLabel, origin: operation, scope: target)
        guard case .file(let contentFile) = entryResource.reference,
              case .file(let manifestFile) = manifestResource.reference else { throw CocoaError(.fileReadCorruptFile) }
        let manifestReceipt = try ArtifactRef(id: .init(digest: .init(digest: manifestFile.digest), kind: .init("backup-manifest")),
            byteCount: manifestFile.byteCount, storageReferenceID: manifestFile.id)
        let helper = try BackupHelperIdentity(effectiveBundleID: .init(rawValue: "example.private.helper"),
                                             version: "1.0", artifact: artifact)
        let content = try BackupContentReference(id: contentFile.id, byteCount: contentFile.byteCount, digest: contentFile.digest)
        let entry = try BackupManifestEntry(root: .documents, path: .init(rawValue: "private-name.data"), kind: .file,
            byteCount: contentFile.byteCount, digest: contentFile.digest, mode: 0o600, content: content)
        let manifest = try BackupManifest(restoring: .init(recordID: id, manifestDigest: .init(digest: manifestFile.digest)),
            operation: operation, scope: target, generations: generations, installedApplicationID: app.installedID,
            installedKey: installedKey, installedRevision: .init(rawValue: 1),
            originalBundleID: .init(rawValue: "example.private.original"), effectiveBundleID: installedKey.effectiveBundleID,
            capturedVersion: "1.0", capturedBuild: nil, sourceReleaseID: nil, deviceID: installedKey.deviceID,
            accountID: target.accountID, teamID: target.teamID, helper: helper, helperNonce: UUID(), transferRootID: UUID(),
            capturedAt: app.date, operatingSystemVersion: "18.0", profileMappingRevision: 1, groupMappingRevision: 1,
            originalPayload: artifact, originalSigner: nil, appGroups: [], expectedRoots: [.documents, .library],
            capturedRoots: complete ? [.documents, .library] : [.documents], exclusions: [], skippedEntries: [],
            entries: [entry], totalBytes: contentFile.byteCount, completeness: complete ? .complete : .incomplete,
            manifestReceipt: manifestReceipt, integrityEvidence: .init(level: .cryptographicallyVerified,
                expectedDigest: manifestFile.digest, actualDigest: manifestFile.digest))
        let originalReference = try RecoveryResource(partition: app.partition(), reference: .file(originalFile))
        return try BackupOwnerRecord(subject: .backup(manifest), scope: target, generations: generations,
            origin: operation, lastMutation: operation, revision: 1, state: complete ? .committed : .staged,
            resources: [entryResource, manifestResource, originalReference])
    }

    func staging(for id: BackupID) async throws -> BackupOwnerRecord {
        let operation = app.persistence.newOperation()
        let file = try await persistFile("private partial staging", origin: operation, promote: false)
        return try BackupOwnerRecord(subject: .material(.staging(id)), scope: scope, generations: generations,
            origin: operation, lastMutation: operation, revision: 1, state: .staged, resources: [file])
    }

    func manifest(in record: BackupOwnerRecord) throws -> BackupManifest {
        guard case .backup(let manifest) = record.subject else { throw CocoaError(.fileReadCorruptFile) }
        return manifest
    }

    func file(_ resource: RecoveryResource) throws -> ProtectedFileReference {
        guard case .file(let value) = resource.reference else { throw CocoaError(.fileReadCorruptFile) }
        return value
    }

    func deletion(for manifest: BackupManifest, revision: UInt64 = 1) throws -> DeleteAuthorization {
        try DeleteAuthorization(id: UUID(), target: .backup(manifest.id, expectedRevision: revision), owner: .backup,
            operation: app.persistence.newOperation(), scope: manifest.scope, generations: manifest.generations, deadline: deadline)
    }

    func restore(_ manifest: BackupManifest, target: InstalledApplicationRecord) throws -> RestoreRequest {
        let expectation = try InstalledApplicationExpectation(installedApplicationID: target.installedApplicationID,
            key: target.key, revision: target.revision, originalMainBundleID: target.originalMainBundleID, signer: target.signer,
            extensionBundleIDs: target.extensions.map(\.effectiveBundleID))
        let selection = try SelectionContext(scope: target.scope,
            selectedApplications: [.installed(id: target.installedApplicationID, key: target.key, revision: target.revision)],
            configurationRevision: .init(rawValue: 1), generations: generations, interactionPolicy: .foreground, deadline: deadline)
        return try RestoreRequest(backup: manifest, target: expectation, selection: selection, operation: app.persistence.newOperation(),
            planVersion: .init(revision: 1, digest: app.digest(79)), helperNonce: UUID(),
            expectedTransferRootID: UUID(), issuedAt: app.clock.now())
    }

    func transition(_ prior: OperationSnapshot, _ payload: OperationEventPayload, _ journal: OperationJournalStore)
        async throws -> OperationSnapshot {
        let event = app.event(prior, payload)
        let next = try OperationReducer().reduce(prior, event)
        _ = try await journal.journal(.transition(before: prior, event: event, committedSnapshot: next), owner: .backups,
                                      recovery: app.eventResources)
        return next
    }

    func publish(_ record: BackupOwnerRecord, through owner: BackupsRepository, id: UUID = UUID()) async throws -> CommitReceipt {
        let before = try await owner.revision(scope: record.scope, generations: record.generations, deadline: deadline)
        return try await owner.publish(record, expected: before, batchID: id, deadline: deadline)
    }

    func filesPartition() throws -> RecoveryPartition {
        try RecoveryPartition(family: .backupState, scope: scope, storage: .files(rootID: rootID))
    }

    func inventory(_ store: PrivateStore, partition: RecoveryPartition) async throws -> RecoveryInventoryRequest {
        let view = try await ResourceRecoveryView(id: UUID(), revision: store.recoveryStoreRevision(schema: schema),
                                                  deadline: deadline)
        return try RecoveryInventoryRequest(query: .init(view: view, target: .owner(partition)))
    }

    func page(_ store: PrivateStore, owner: BackupsRepository, partition: RecoveryPartition)
        async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        try await owner.inventory(inventory(store, partition: partition))
    }
}

private final class BackupFileFixtureSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [UUID: Data] = [:]

    func set(_ bytes: Data, for id: UUID) { lock.withLock { data[id] = bytes } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        let id: UUID
        switch source {
        case .backup(let content): id = content.id
        case .transfer(let input): id = input.id
        default: throw CocoaError(.fileReadNoSuchFile)
        }
        guard let bytes = lock.withLock({ data[id] }) else { throw CocoaError(.fileReadNoSuchFile) }
        try bytes.withUnsafeBytes(body)
    }
}

private struct BackupFixtureVaultInput: VaultSecretInputAccess {
    let namespace: VaultNamespaceBinding

    init(_ namespace: VaultNamespaceBinding) { self.namespace = namespace }

    func withSecretInput(_ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
                         using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void) throws {
        try Data("secret escrow sentinel".utf8).withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: input.issuer, namespace: namespace))
        }
    }
}

private final class BackupFixtureKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.bak0001")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var secretReads = 0

    var secretReadCalls: Int { lock.withLock { secretReads } }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                synchronizable: false, accessGroup: nil)
            records[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: nil, attributes: attributes)
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            if includeSecret { secretReads += 1; return .failure(errSecInteractionNotAllowed) }
            guard let record = records[account] else { return .failure(errSecItemNotFound) }
            return .success(record)
        }
    }

    func delete(account: String) -> OSStatus { errSecInteractionNotAllowed }
}
