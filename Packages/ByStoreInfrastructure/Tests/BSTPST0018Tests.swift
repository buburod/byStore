import XCTest
import Foundation
import CryptoKit
import Security
import Darwin
import Dispatch
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPST0018Tests: XCTestCase {
    func testAttemptBoundFileCleanupReceiptPreservesCreationIdentity() throws {
        let installation = InstallationID(rawValue: UUID())
        let scope = try Scope(installationID: installation)
        let rootID = UUID()
        let creation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let attempt = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let file = try ProtectedFileReference(
            id: UUID(), rootID: rootID, owner: .backup, operation: creation,
            scope: scope, generations: ContextGenerations(),
            digest: SHA256Digest(bytes: Data(repeating: 0x71, count: 32)),
            byteCount: 1, revision: 1
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        let authorization = try FileScope(
            rootID: rootID, owner: .backup, operation: attempt, scope: scope,
            generations: ContextGenerations(), allowedActions: [.delete], deadline: deadline
        )
        let command = ProtectedFileCommand.cleanup(file, attempt: attempt, expectedRevision: file.revision)
        let receipt = try FileReceipt(command: command, authorization: authorization, outcome: .cleaned(file),
                                      at: MonotonicInstant(uptimeNanoseconds: 1))

        XCTAssertEqual(receipt.operation, attempt)
        XCTAssertEqual(receipt.outcome, .cleaned(file))
        XCTAssertNotEqual(receipt.operation, file.operation)
    }

    func testProductionCompositionKeepsDispatchDisabledAfterExactOwnerApproval() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(enableIsolatedDispatch: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let revisionBefore = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)

        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("Owner approval alone cannot enable production cleanup dispatch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let revisionAfter = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let persisted = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(revisionAfter, revisionBefore)
        XCTAssertEqual(persisted?.record.phase, .authorized)
        XCTAssertEqual(fixture.keychain?.itemCount, 1, "A disabled production composition leaves the protected item intact")
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0, "The recovery path must not read secret bytes")
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testIsolatedVaultDispatchRequiresExactApprovalAndIndependentReadback() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .completed = receipt.state else {
            return XCTFail(
                "Expected verified completion: \(receipt.state), items=\(fixture.keychain?.itemCount ?? -1), copies=\(fixture.keychain?.copyCount ?? -1), deletes=\(fixture.keychain?.deleteCount ?? -1)"
            )
        }
        XCTAssertEqual(receipt.journalRevision, 5)
        XCTAssertEqual(fixture.keychain?.itemCount, 0)
        XCTAssertEqual(fixture.keychain?.deleteCount, 1, "One exact authorized dispatch reaches the Vault backend")
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0, "Vault cleanup and independent readback are metadata-only")

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNotNil(durable?.record.completionReceiptID)
        XCTAssertNotNil(durable?.record.completionEvidenceDigest)
        XCTAssertNil(durable?.record.reservationID, "Only verified completion releases the exact reservation")

        await fixture.recovery.endRecovery(view)
        let restoredView = try await fixture.recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let query = try RecoveryInventoryQuery(view: restoredView, target: .storage(fixture.partition))
        let page = try await fixture.recovery.storageInventory(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.entries.isEmpty, "The exact Vault item is absent after verified dispatch")
        guard case .complete(let attestation) = page.end else {
            return XCTFail("Post-cleanup Vault inventory must be complete: \\(page.end)")
        }
        XCTAssertEqual(attestation.query, query)
        await fixture.recovery.endRecovery(restoredView)
        try await fixture.store.close()
        let reopened = PrivateStore(rootURL: fixture.storeRoot, installationID: fixture.installation)
        guard case .ready = try await reopened.open(fixture.schema) else {
            return XCTFail("The completed P18 receipt must survive process restoration")
        }
        let restored = try await reopened.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(restored?.record.phase, .completed)
        XCTAssertEqual(restored?.record.completionReceiptID, durable?.record.completionReceiptID)
        XCTAssertEqual(restored?.record.completionEvidenceDigest, durable?.record.completionEvidenceDigest)
        XCTAssertNil(restored?.record.reservationID)
        try await reopened.close()
    }

    func testFailedReservationReceiptNeverDispatchesVaultBackend() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let revisionBefore = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)

        await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("A failed durable reservation transition must stop before backend dispatch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let revisionAfter = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(revisionAfter, revisionBefore)
        XCTAssertEqual(durable?.record.phase, .authorized)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertEqual(fixture.keychain?.itemCount, 1)
        XCTAssertEqual(fixture.keychain?.deleteCount, 0)
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testFailedReservationReceiptNeverDispatchesProtectedFileBackend() async throws {
        let removal = P18ProtectedFileFaultProbe(armed: false)
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in removal.failure(for: point, at: .remove, code: EIO) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let before = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let revisionBefore = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)

        await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("A failed durable reservation transition must stop before protected-file dispatch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let revisionAfter = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(revisionAfter, revisionBefore)
        XCTAssertEqual(durable?.record.phase, .authorized)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertEqual(removal.count, 0, "The protected-file effect cannot run before the durable reservation receipt")
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), before)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testConcurrentProtectedFileDispatchAttemptCannotEnterWhileFirstEffectIsAdmitted() async throws {
        let removalBarrier = P18ProtectedFileBarrier()
        let readbackCalls = P18ProtectedFileInvocationCounter()
        let fault: @Sendable (ProtectedFileFaultPoint) -> Int32? = { point in
            switch point {
            case .remove:
                removalBarrier.suspendOnce()
                return nil
            case .readback:
                readbackCalls.record()
                return nil
            default:
                return nil
            }
        }
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, fault: fault
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let before = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let readbacksBeforeDispatch = readbackCalls.count

        removalBarrier.arm()
        let first = Task { try await fixture.recovery.executeCleanup(authorization) }
        defer { removalBarrier.release() }
        XCTAssertTrue(removalBarrier.waitUntilSuspended(timeout: 5),
                      "The admitted dispatch pauses after its intent marker and before the protected-file effect")
        XCTAssertEqual(removalBarrier.suspensionCount, 1)
        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.protectedFileRoot)
        #endif
        let suspendedTree = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertNotEqual(suspendedTree, before)
        XCTAssertTrue(suspendedTree.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertFalse(suspendedTree.contains { $0.relativePath.hasSuffix(".done") })
        let executing = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(executing?.record.phase, .executing)
        XCTAssertNotNil(executing?.record.reservationID)
        XCTAssertEqual(readbackCalls.count, readbacksBeforeDispatch,
                       "No backend readback follows while the admitted operation is held before the effect")

        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("A concurrent caller cannot enter the backend while the first operation owns dispatch")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(removalBarrier.suspensionCount, 1, "The rejected caller cannot cross the effect boundary")
        XCTAssertEqual(readbackCalls.count, readbacksBeforeDispatch,
                       "The rejected caller cannot enter backend readback")
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), suspendedTree)

        removalBarrier.release()
        let completed = try await first.value
        guard case .completed = completed.state else {
            return XCTFail("The original admitted attempt should complete after the barrier opens")
        }
        XCTAssertEqual(removalBarrier.suspensionCount, 1)
        let readbacksAfterDispatch = readbackCalls.count
        XCTAssertEqual(readbacksAfterDispatch, readbacksBeforeDispatch + 1,
                       "The admitted dispatch produced one independent readback")
        let afterEffect = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertTrue(afterEffect.contains { $0.relativePath.hasSuffix(".done") })
        XCTAssertTrue(afterEffect.contains { $0.relativePath.hasSuffix(".intent") },
                      "The attempt-bound intent marker remains paired with its terminal marker")
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNil(durable?.record.reservationID)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        let (reopenedStore, reopenedRecovery) = try await fixture.reopenProtectedRecovery(fault: fault)
        let restoredView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        do {
            _ = try await reopenedRecovery.executeCleanup(authorization)
            XCTFail("Restart cannot restore consumed in-process dispatch authority")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(removalBarrier.suspensionCount, 1)
        XCTAssertEqual(readbackCalls.count, readbacksAfterDispatch,
                       "A restarted authorization cannot invoke the backend again")
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), afterEffect)
        let restored = try await reopenedStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(restored?.record.phase, .completed)
        XCTAssertNil(restored?.record.reservationID)
        await reopenedRecovery.endRecovery(restoredView)
        try await reopenedStore.close()
    }

    func testVaultSuccessWithPresentReadbackSettlesOnlyVerifiedTargetIntact() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(
            enableIsolatedDispatch: true,
            deleteBehavior: .retainThenReportSuccess
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .failed(let failure, evidence: .targetIntact(let receiptID)) = receipt.state else {
            return XCTFail("A positive backend status with a present exact target must settle only from independent target-intact readback")
        }
        XCTAssertEqual(failure.effectCertainty, .unavailable)
        XCTAssertNotEqual(receiptID, UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        XCTAssertEqual(fixture.keychain?.itemCount, 1)
        XCTAssertEqual(fixture.keychain?.deleteCount, 1)
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0)

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .failed)
        guard case .verifiedTargetIntact(let persistedReceiptID, let digest)? = durable?.record.failureEvidence else {
            return XCTFail("A target-intact settlement must persist its verified evidence digest")
        }
        XCTAssertEqual(persistedReceiptID, receiptID)
        XCTAssertEqual(digest.utf8.count, 64)
        XCTAssertNil(durable?.record.reservationID, "Only independently verified intact readback may settle and release the exact reservation")

        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
        let reopened = PrivateStore(rootURL: fixture.storeRoot, installationID: fixture.installation)
        guard case .ready = try await reopened.open(fixture.schema) else {
            return XCTFail("Verified target-intact settlement must survive restoration")
        }
        let restored = try await reopened.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(restored?.record, durable?.record)
        XCTAssertEqual(fixture.keychain?.itemCount, 1, "A target-intact receipt must not remove the protected item")
        try await reopened.close()
    }

    func testVaultLeaseEpochChangeAfterApprovalBlocksCleanupBeforeReservation() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard let vault = fixture.vault,
              case .vault(let reference, _) = fixture.identity.resource.reference else {
            return XCTFail("Vault fixture must expose its exact registered backend and resource")
        }
        let borrowScope = try VaultScope(
            owner: reference.owner,
            operation: fixture.identity.operation,
            scope: reference.scope,
            generations: reference.generations,
            allowedActions: [.borrow, .release],
            allowedPurposes: [reference.purpose],
            deadline: fixture.deadline
        )
        let borrowed = try await vault.vault(
            .borrow(reference, operation: fixture.identity.operation, leaseDeadline: fixture.deadline),
            authorization: borrowScope
        )
        guard case .borrowed(let lease) = borrowed.outcome else {
            return XCTFail("The isolated fixture must acquire an exact active lease")
        }

        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("An active lease acquired after owner approval must stale the proposal before reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .authorized)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertEqual(fixture.keychain?.itemCount, 1)
        XCTAssertEqual(fixture.keychain?.deleteCount, 0)
        _ = try await vault.vault(.release(lease), authorization: borrowScope)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testVaultProtectionEpochChangeDuringEffectRetainsReservationAsUnknown() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(
            enableIsolatedDispatch: true,
            deleteBehavior: .revokeProtectionThenRemove
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = receipt.state else {
            return XCTFail("A protection-epoch change across the effect boundary cannot be settled as completion")
        }
        XCTAssertEqual(fixture.keychain?.itemCount, 0)
        XCTAssertEqual(fixture.keychain?.deleteCount, 1)
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0)

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .outcomeUnknown)
        XCTAssertNotNil(durable?.record.reservationID,
                        "A protection-state change prevents settlement and retains the physical reservation")
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testLostVaultDeleteResponseRemainsUnknownWithoutRedispatch() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(
            enableIsolatedDispatch: true,
            deleteBehavior: .removeThenReportFailure
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = receipt.state else {
            return XCTFail("A lost backend result must remain uncertain even when a read sees absence")
        }
        XCTAssertEqual(fixture.keychain?.itemCount, 0)
        XCTAssertEqual(fixture.keychain?.deleteCount, 1)
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .outcomeUnknown)
        XCTAssertNotNil(durable?.record.reservationID)
        XCTAssertNil(durable?.record.completionReceiptID)
        await fixture.recovery.endRecovery(view)

        let firstReconciliationView = try await fixture.recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let unresolved = try await fixture.recovery.reconcileCleanup(
            fixture.identity, in: firstReconciliationView
        )
        guard case .reconciliationRequired = unresolved.state else {
            return XCTFail("Metadata absence without an attempt-bound Vault tombstone must remain unresolved")
        }
        await fixture.recovery.endRecovery(firstReconciliationView)

        let retryView = try await fixture.recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let repeated = try await fixture.recovery.reconcileCleanup(fixture.identity, in: retryView)
        guard case .reconciliationRequired = repeated.state else {
            return XCTFail("Repeated reconciliation cannot infer completion or dispatch again")
        }
        XCTAssertEqual(fixture.keychain?.deleteCount, 1)
        XCTAssertEqual(fixture.keychain?.itemCount, 0)
        let stillReserved = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(stillReserved?.record.phase, .reconciliationRequired)
        XCTAssertEqual(stillReserved?.record.reservationID, durable?.record.reservationID)
        XCTAssertNil(stillReserved?.record.completionReceiptID)
        await fixture.recovery.endRecovery(retryView)
        try await fixture.store.close()
    }

    func testCancellationAfterWriteAheadReceiptBlocksBackendEntry() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let executing = try await fixture.advanceToExecuting()
        let probe = P18BackendEntryProbe()

        let invocation = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.store.invokeReservedCleanup(
                fixture.identity, executing: executing, schema: fixture.schema
            ) { _ in
                await probe.recordEntry()
                return true
            }
        }.value

        guard case .denied(let failure) = invocation else {
            XCTFail("Cancellation after the durable executing receipt must stop before backend entry")
            return
        }
        XCTAssertEqual(failure.code, .cancelled)
        let backendEntries = await probe.entryCount
        XCTAssertEqual(backendEntries, 0)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .executing)
        XCTAssertEqual(durable?.record.executionStoreRevision, executing.appliedStoreRevision)
        XCTAssertEqual(durable?.record.reservationID, fixture.identity.operation.attemptID.rawValue)
        try await fixture.store.close()
    }

    func testCancellationBeforeCleanupReservationDoesNotWriteReceiptOrCallVault() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openVault(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.recovery.executeCleanup(authorization)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Pre-cancelled cleanup must not reserve or invoke the backend")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .authorized)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertEqual(fixture.keychain?.itemCount, 1)
        XCTAssertEqual(fixture.keychain?.deleteCount, 0)
        XCTAssertEqual(fixture.keychain?.secretReadCount, 0)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testIsolatedProtectedFileDispatchRemovesOnlyExactReservedTarget() async throws {
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .completed = receipt.state else { return XCTFail("Expected verified completion") }
        XCTAssertEqual(receipt.journalRevision, 5)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNotNil(durable?.record.completionEvidenceDigest)
        XCTAssertNil(durable?.record.reservationID)

        await fixture.recovery.endRecovery(view)
        let restoredView = try await fixture.recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let query = try RecoveryInventoryQuery(view: restoredView, target: .storage(fixture.partition))
        let page = try await fixture.recovery.storageInventory(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.entries.isEmpty, "The exact protected file is absent after verified dispatch")
        guard case .complete(let attestation) = page.end else {
            return XCTFail("Post-cleanup file inventory must be complete: \(page.end)")
        }
        XCTAssertEqual(attestation.query, query)
        await fixture.recovery.endRecovery(restoredView)
        try await fixture.store.close()
    }

    func testProtectedFileReconciliationAfterRestartDoesNotMutateManagedTree() async throws {
        let unlinkProbe = P18ProtectedFileFaultProbe()
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in unlinkProbe.failure(for: point, at: .unlink, code: EIO) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        let first = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = first.state else {
            return XCTFail("An unlink failure after the attempt moved to trash must remain uncertain")
        }
        XCTAssertEqual(unlinkProbe.count, 1)
        let beforeRestartValue = try await fixture.store.readCleanupDispatchRecord(
            fixture.identity, schema: fixture.schema
        )
        let beforeRestart = try XCTUnwrap(beforeRestartValue)
        XCTAssertEqual(beforeRestart.record.phase, .outcomeUnknown)
        XCTAssertNotNil(beforeRestart.record.reservationID)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        var reopenedStore = PrivateStore(
            rootURL: fixture.storeRoot, installationID: fixture.installation, clock: BSTPST0018Clock()
        )
        guard case .ready = try await reopenedStore.open(fixture.schema) else {
            return XCTFail("The uncertain receipt must survive process restoration")
        }
        let reopenedFiles = ProtectedFileStore(
            rootURL: fixture.protectedFileRoot, installationID: fixture.installation,
            clock: BSTPST0018Clock(), maximumBytes: 4_096
        )
        var reopenedRecovery = try ResourceRecoveryStore(
            store: reopenedStore, schema: fixture.schema, clock: BSTPST0018Clock(),
            protectedFiles: reopenedFiles
        )
        try await reopenedRecovery.registerOwnerAuthority(fixture.ownerRegistration)
        try await reopenedRecovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [fixture.ownerRegistration.id])
        let restoredView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )

        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.protectedFileRoot)
        #endif
        let treeBefore = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let reconciled = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: restoredView)
        let treeAfter = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)

        guard case .reconciliationRequired = reconciled.state else {
            return XCTFail("An intent marker and retained trash without terminal evidence must remain unresolved")
        }
        XCTAssertEqual(treeAfter, treeBefore, "Observation after restart must not create sessions or repair storage")
        XCTAssertEqual(unlinkProbe.count, 1, "Reconciliation must not repeat the possible file effect")
        let stillReservedValue = try await reopenedStore.readCleanupDispatchRecord(
            fixture.identity, schema: fixture.schema
        )
        let stillReserved = try XCTUnwrap(stillReservedValue)
        XCTAssertEqual(stillReserved.record.phase, .reconciliationRequired)
        XCTAssertEqual(stillReserved.record.reservationID, beforeRestart.record.reservationID)
        await reopenedRecovery.endRecovery(restoredView)

        try await reopenedStore.close()
        let secondStore = PrivateStore(
            rootURL: fixture.storeRoot, installationID: fixture.installation, clock: BSTPST0018Clock()
        )
        guard case .ready = try await secondStore.open(fixture.schema) else {
            return XCTFail("The unresolved receipt must survive a second process restoration")
        }
        let secondFiles = ProtectedFileStore(
            rootURL: fixture.protectedFileRoot, installationID: fixture.installation,
            clock: BSTPST0018Clock(), maximumBytes: 4_096
        )
        let secondRecovery = try ResourceRecoveryStore(
            store: secondStore, schema: fixture.schema, clock: BSTPST0018Clock(), protectedFiles: secondFiles
        )
        try await secondRecovery.registerOwnerAuthority(fixture.ownerRegistration)
        try await secondRecovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [fixture.ownerRegistration.id])
        let secondView = try await secondRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let treeBeforeSecondRestart = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let secondReconciliation = try await secondRecovery.reconcileCleanup(fixture.identity, in: secondView)
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeBeforeSecondRestart)
        guard case .reconciliationRequired = secondReconciliation.state else {
            return XCTFail("Repeated uncertain restart cannot infer completion from an absent target")
        }
        XCTAssertEqual(unlinkProbe.count, 1, "Repeated restart cannot redispatch the possible unlink effect")
        await secondRecovery.endRecovery(secondView)
        reopenedStore = secondStore
        reopenedRecovery = secondRecovery

        let intentMarker = try XCTUnwrap(
            FileManager.default.enumerator(at: fixture.protectedFileRoot, includingPropertiesForKeys: nil, options: [])?
                .compactMap { $0 as? URL }
                .first(where: { $0.lastPathComponent.hasSuffix(".intent") })
        )
        let markerFD = open(intentMarker.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(markerFD, 0)
        if markerFD >= 0 {
            let forged = Data("malformed marker".utf8)
            XCTAssertEqual(ftruncate(markerFD, 0), 0)
            let written = forged.withUnsafeBytes { buffer in
                write(markerFD, buffer.baseAddress, buffer.count)
            }
            XCTAssertEqual(written, forged.count)
            XCTAssertEqual(fsync(markerFD), 0)
            _ = Darwin.close(markerFD)
        }

        let malformedMarkerTree = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let malformedView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let malformedResult = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: malformedView)
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), malformedMarkerTree)
        guard case .reconciliationRequired = malformedResult.state else {
            return XCTFail("Malformed attempt markers must remain protected and unresolved")
        }
        await reopenedRecovery.endRecovery(malformedView)

        let tombstonesDirectory = try XCTUnwrap(
            FileManager.default.enumerator(at: fixture.protectedFileRoot, includingPropertiesForKeys: nil, options: [])?
                .compactMap { $0 as? URL }
                .first(where: { $0.lastPathComponent == "tombstones" })
        )
        let unrelatedMarker = tombstonesDirectory.appendingPathComponent("unrelated-operation.intent")
        try Data("unrelated operation evidence".utf8).write(to: unrelatedMarker, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unrelatedMarker.path)
        let unrelatedMarkerTree = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let unrelatedMarkerView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let unrelatedMarkerResult = try await reopenedRecovery.reconcileCleanup(
            fixture.identity, in: unrelatedMarkerView
        )
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), unrelatedMarkerTree)
        guard case .reconciliationRequired = unrelatedMarkerResult.state else {
            return XCTFail("An unrelated operation marker cannot authorize or settle this exact attempt")
        }
        await reopenedRecovery.endRecovery(unrelatedMarkerView)

        let objectsDirectory = try XCTUnwrap(
            FileManager.default.enumerator(at: fixture.protectedFileRoot, includingPropertiesForKeys: nil, options: [])?
                .compactMap { $0 as? URL }
                .first(where: { $0.lastPathComponent == "objects" })
        )
        try FileManager.default.removeItem(at: objectsDirectory)
        let missingStructureTree = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let missingStructureView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let missingStructureResult = try await reopenedRecovery.reconcileCleanup(
            fixture.identity, in: missingStructureView
        )
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), missingStructureTree)
        guard case .reconciliationRequired = missingStructureResult.state else {
            return XCTFail("Missing internal storage structures must not be repaired during reconciliation")
        }
        await reopenedRecovery.endRecovery(missingStructureView)

        try FileManager.default.removeItem(at: fixture.protectedFileRoot)
        let absentRootView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let absentRootResult = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: absentRootView)
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), [])
        guard case .reconciliationRequired = absentRootResult.state else {
            return XCTFail("An absent file root cannot be initialized or treated as verified completion")
        }
        await reopenedRecovery.endRecovery(absentRootView)
        let afterMissingStorage = try await reopenedStore.readCleanupDispatchRecord(
            fixture.identity, schema: fixture.schema
        )
        XCTAssertEqual(afterMissingStorage?.record.reservationID, beforeRestart.record.reservationID)
        try await reopenedStore.close()
    }

    func testInvalidStagedBindingReadClosesBothOwnedDescriptorsOnRepeatedFailure() async throws {
        let fixture = try await p18MakeStagedFileFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let candidateName = fixture.file.id.uuidString.lowercased() + ".candidate"
        let candidate = try p18Directory(named: candidateName, under: fixture.root)
        let session = candidate.deletingLastPathComponent()
        let binding = candidate.appendingPathComponent("binding")
        try Data("not-json".utf8).write(to: binding, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: binding.path)

        let candidateProbe = open(candidate.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        let sessionProbe = open(session.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(candidateProbe, 0)
        XCTAssertGreaterThanOrEqual(sessionProbe, 0)
        let observedProbePaths = p18OpenDescriptorPaths(matching: [candidate.path, session.path])
        XCTAssertTrue(observedProbePaths.contains(candidate.path), "The descriptor observer must see an open candidate fd")
        XCTAssertTrue(observedProbePaths.contains(session.path), "The descriptor observer must see an open session fd")
        if candidateProbe >= 0 { _ = Darwin.close(candidateProbe) }
        if sessionProbe >= 0 { _ = Darwin.close(sessionProbe) }

        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.root)
        #endif
        let treeBefore = try p18FilesystemSnapshot(under: fixture.root)
        let descriptorsBefore = p18OpenDescriptorPaths(matching: [candidate.path, session.path])
        for attempt in 0..<8 {
            do {
                _ = try await fixture.store.files(
                    .cleanupStage(fixture.file, expectedRevision: fixture.file.revision),
                    authorization: fixture.authorization
                )
                XCTFail("Malformed staged binding must fail closed on attempt \(attempt)")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            XCTAssertEqual(
                p18OpenDescriptorPaths(matching: [candidate.path, session.path]), descriptorsBefore,
                "A failed staged binding read must close both candidate and session descriptors"
            )
            XCTAssertEqual(
                try p18FilesystemSnapshot(under: fixture.root), treeBefore,
                "Failed cleanup-stage reconciliation is observational after the fixture corruption"
            )
        }
    }

    func testInvalidCommittedBindingReadDuringReconciliationDoesNotAccumulateDescriptors() async throws {
        let removeProbe = P18ProtectedFileFaultProbe(armed: false)
        let readbackProbe = P18ProtectedFileFaultProbe(armed: false)
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in
                if let failure = removeProbe.failure(for: point, at: .remove, code: EIO) { return failure }
                return readbackProbe.failure(for: point, at: .readback, code: EIO)
            }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (initialView, authorization) = try await fixture.proposeAndAuthorize()
        removeProbe.arm()
        readbackProbe.arm()
        let uncertain = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = uncertain.state else {
            return XCTFail("The injected pre-rename interruption must persist an uncertain cleanup")
        }
        XCTAssertEqual(removeProbe.count, 1)
        XCTAssertEqual(readbackProbe.count, 1, "A readback failure after the pre-rename interruption creates the unknown outcome")
        await fixture.recovery.endRecovery(initialView)

        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        let directoryName = file.id.uuidString.lowercased() + ".r2"
        let target = try p18Directory(named: directoryName, under: fixture.protectedFileRoot)
        let binding = target.appendingPathComponent("binding")
        try Data("not-json".utf8).write(to: binding, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: binding.path)

        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.protectedFileRoot)
        #endif
        let treeBefore = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let descriptorsBefore = p18OpenDescriptorPaths(matching: [target.path])
        for attempt in 0..<8 {
            let view = try await fixture.recovery.beginRecovery(
                ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
            )
            let receipt = try await fixture.recovery.reconcileCleanup(fixture.identity, in: view)
            guard case .reconciliationRequired = receipt.state else {
                await fixture.recovery.endRecovery(view)
                return XCTFail("Malformed binding remains unresolved on reconciliation attempt \(attempt)")
            }
            XCTAssertEqual(
                p18OpenDescriptorPaths(matching: [target.path]), descriptorsBefore,
                "A failed committed binding read must release its opened directory descriptor"
            )
            XCTAssertEqual(
                try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeBefore,
                "Observation must not mutate the malformed committed resource"
            )
            await fixture.recovery.endRecovery(view)
        }
        XCTAssertEqual(removeProbe.count, 1, "Read-only reconciliation must not redispatch cleanup")
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .reconciliationRequired)
        XCTAssertNotNil(durable?.record.reservationID, "Unknown resource evidence remains reserved")
        try await fixture.store.close()
    }

    func testSuccessfulStagedAndCommittedLookupsReleaseOwnedDescriptors() async throws {
        let staged = try await p18MakeStagedFileFixture()
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let stagedCandidate = try p18Directory(
            named: staged.file.id.uuidString.lowercased() + ".candidate", under: staged.root
        )
        let stagedSession = stagedCandidate.deletingLastPathComponent()
        let stagedDescriptors = p18OpenDescriptorPaths(matching: [stagedCandidate.path, stagedSession.path])
        let stagedReadScope = try FileScope(
            rootID: staged.file.rootID, owner: staged.file.owner, operation: staged.file.operation,
            scope: staged.file.scope, generations: staged.file.generations,
            allowedActions: [.read], deadline: staged.deadline
        )
        let stagedRead = try await staged.store.files(
            .read(staged.file, leaseDeadline: staged.deadline), authorization: stagedReadScope
        )
        guard case .readLease(let stagedLease) = stagedRead.outcome else {
            return XCTFail("A valid staged binding must transfer into a successful read lease")
        }
        XCTAssertEqual(stagedLease.file, staged.file)
        XCTAssertEqual(
            p18OpenDescriptorPaths(matching: [stagedCandidate.path, stagedSession.path]), stagedDescriptors
        )

        let committed = try await P18FunctionalCleanupFixture.openProtectedFile(enableIsolatedDispatch: true)
        defer { try? FileManager.default.removeItem(at: committed.root) }
        guard case .file(let committedFile) = committed.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact committed protected file")
        }
        let committedDirectory = try p18Directory(
            named: committedFile.id.uuidString.lowercased() + ".r2", under: committed.protectedFileRoot
        )
        let committedDescriptors = p18OpenDescriptorPaths(matching: [committedDirectory.path])
        let committedReadScope = try FileScope(
            rootID: committedFile.rootID, owner: committedFile.owner, operation: committedFile.operation,
            scope: committedFile.scope, generations: committedFile.generations,
            allowedActions: [.read], deadline: committed.deadline
        )
        let committedStore = try XCTUnwrap(committed.protectedFiles)
        let committedRead = try await committedStore.files(
            .read(committedFile, leaseDeadline: committed.deadline), authorization: committedReadScope
        )
        guard case .readLease(let committedLease) = committedRead.outcome else {
            return XCTFail("A valid committed binding must transfer into a successful read lease")
        }
        XCTAssertEqual(committedLease.file, committedFile)
        XCTAssertEqual(p18OpenDescriptorPaths(matching: [committedDirectory.path]), committedDescriptors)
        try await committed.store.close()
    }

    func testProtectedFileIntentWriteFailureLeavesTargetIntact() async throws {
        let writeProbe = P18ProtectedFileFaultProbe(armed: false)
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in writeProbe.failure(for: point, at: .write, code: EIO) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        let targetSuffix = "/objects/\(file.id.uuidString.lowercased()).r2/data"

        let before = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        writeProbe.arm()
        let receipt = try await fixture.recovery.executeCleanup(authorization)

        guard case .failed(let failure, evidence: .targetIntact(let receiptID)) = receipt.state else {
            return XCTFail("A failure before intent persistence may settle only from exact target-intact readback")
        }
        XCTAssertEqual(failure.effectCertainty, .unavailable)
        XCTAssertNotEqual(receiptID, UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        XCTAssertEqual(writeProbe.count, 1)
        let after = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertTrue(after.contains { $0.relativePath.hasSuffix(targetSuffix) })
        XCTAssertFalse(after.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertFalse(after.contains { $0.relativePath.hasSuffix(".done") })
        XCTAssertEqual(after.first { $0.relativePath.hasSuffix(targetSuffix) }?.contentDigest,
                       before.first { $0.relativePath.hasSuffix(targetSuffix) }?.contentDigest)

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .failed)
        guard case .verifiedTargetIntact? = durable?.record.failureEvidence else {
            return XCTFail("The failed receipt must retain its independently verified target-intact evidence")
        }
        XCTAssertNil(durable?.record.reservationID)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testProtectedFileIntentMarkerWithoutRenameSettlesOnlyTargetIntact() async throws {
        let removeProbe = P18ProtectedFileFaultProbe(armed: false)
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in removeProbe.failure(for: point, at: .remove, code: EIO) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        let targetSuffix = "/objects/\(file.id.uuidString.lowercased()).r2/data"
        removeProbe.arm()

        let receipt = try await fixture.recovery.executeCleanup(authorization)
        guard case .failed(_, evidence: .targetIntact(let receiptID)) = receipt.state else {
            return XCTFail("An exact intent with no rename may release only after verified target-intact readback")
        }
        XCTAssertNotEqual(receiptID, UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))
        XCTAssertEqual(removeProbe.count, 1)
        let tree = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertTrue(tree.contains { $0.relativePath.hasSuffix(targetSuffix) })
        XCTAssertTrue(tree.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertFalse(tree.contains { $0.relativePath.hasSuffix(".done") })

        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .failed)
        XCTAssertNil(durable?.record.reservationID)
        guard case .verifiedTargetIntact? = durable?.record.failureEvidence else {
            return XCTFail("The exact still-present target is persisted as verified failure evidence")
        }
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testProtectedFileMissingTerminalMarkerRemainsReservedAcrossRestart() async throws {
        let writeProbe = P18ProtectedFileFaultProbe(armed: false, failOnInvocation: 2)
        let removeProbe = P18ProtectedFileFaultProbe(armed: false, failOnInvocation: nil)
        let fault: @Sendable (ProtectedFileFaultPoint) -> Int32? = { point in
            if let error = writeProbe.failure(for: point, at: .write, code: EIO) { return error }
            return removeProbe.failure(for: point, at: .remove, code: EIO)
        }
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, fault: fault
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        writeProbe.arm()
        removeProbe.arm()

        let first = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = first.state else {
            return XCTFail("Missing terminal evidence after the possible file effect must remain unknown")
        }
        XCTAssertEqual(writeProbe.count, 2, "Intent persisted; terminal marker write was interrupted")
        XCTAssertEqual(removeProbe.count, 1, "The protected-file removal boundary was entered exactly once")
        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.protectedFileRoot)
        #endif
        let treeAfterEffect = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertFalse(treeAfterEffect.contains {
            $0.relativePath.hasSuffix("/objects/\(file.id.uuidString.lowercased()).r2/data")
        })
        XCTAssertTrue(treeAfterEffect.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertFalse(treeAfterEffect.contains { $0.relativePath.hasSuffix(".done") })
        let unknown = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(unknown?.record.phase, .outcomeUnknown)
        XCTAssertNotNil(unknown?.record.reservationID)
        do {
            _ = try await fixture.recovery.executeCleanup(authorization)
            XCTFail("An authorization consumed by a possibly executed attempt cannot be redispatched")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(removeProbe.count, 1, "A second call cannot cross the backend effect boundary")
        let afterRejectedRetry = try await fixture.store.readCleanupDispatchRecord(
            fixture.identity, schema: fixture.schema
        )
        XCTAssertEqual(afterRejectedRetry?.record, unknown?.record)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        let (reopenedStore, reopenedRecovery) = try await fixture.reopenProtectedRecovery(
            fault: fault, enableIsolatedDispatch: true
        )
        let firstView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        do {
            _ = try await reopenedRecovery.executeCleanup(authorization)
            XCTFail("A restored process cannot reconstruct dispatch authority from a consumed authorization")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(removeProbe.count, 1, "Restart cannot authorize a second possible effect")
        let unresolved = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: firstView)
        guard case .reconciliationRequired = unresolved.state else {
            return XCTFail("Target absence without the exact terminal marker cannot establish completion")
        }
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAfterEffect)
        XCTAssertEqual(removeProbe.count, 1, "Restart reconciliation is observational and cannot redispatch removal")
        let stillReserved = try await reopenedStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertNotNil(stillReserved?.record.reservationID)
        await reopenedRecovery.endRecovery(firstView)
        try await reopenedStore.close()

        let (secondStore, secondRecovery) = try await fixture.reopenProtectedRecovery(fault: fault)
        let secondView = try await secondRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let repeated = try await secondRecovery.reconcileCleanup(fixture.identity, in: secondView)
        guard case .reconciliationRequired = repeated.state else {
            return XCTFail("Repeated restart cannot reinterpret an absent target without terminal evidence")
        }
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAfterEffect)
        XCTAssertEqual(removeProbe.count, 1)
        let repeatedRecord = try await secondStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(repeatedRecord?.record.reservationID, unknown?.record.reservationID)
        await secondRecovery.endRecovery(secondView)
        try await secondStore.close()
    }

    func testProtectedFileReadbackAndSettlementFailureReconcileTerminalMarkerAfterRestart() async throws {
        let readbackProbe = P18ProtectedFileFaultProbe(
            armed: false, failOnInvocation: 1, suspendsOnFailure: true
        )
        let removeProbe = P18ProtectedFileFaultProbe(armed: false, failOnInvocation: nil)
        let fault: @Sendable (ProtectedFileFaultPoint) -> Int32? = { point in
            if let error = readbackProbe.failure(for: point, at: .readback, code: EIO) { return error }
            return removeProbe.failure(for: point, at: .remove, code: EIO)
        }
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, fault: fault
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        readbackProbe.arm()
        removeProbe.arm()

        let execution = Task { try await fixture.recovery.executeCleanup(authorization) }
        XCTAssertTrue(readbackProbe.waitUntilFailure(timeout: 5),
                      "Readback suspension occurs after terminal-marker durability")
        XCTAssertEqual(readbackProbe.count, 1, "The readback is reached only after terminal-marker durability")
        XCTAssertEqual(removeProbe.count, 1)
        let treeAtTerminalMarker = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertTrue(treeAtTerminalMarker.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertTrue(treeAtTerminalMarker.contains { $0.relativePath.hasSuffix(".done") })
        XCTAssertFalse(treeAtTerminalMarker.contains {
            $0.relativePath.hasSuffix("/objects/\(file.id.uuidString.lowercased()).r2/data")
        })

        await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
        readbackProbe.releaseFailure()
        do {
            _ = try await execution.value
            XCTFail("A failed settlement save must remain an unknown, reserved outcome")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let interrupted = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(interrupted?.record.phase, .executing,
                       "The failed outcome save cannot partially alter the durable executing receipt")
        XCTAssertNotNil(interrupted?.record.reservationID)
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAtTerminalMarker)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        let (reopenedStore, reopenedRecovery) = try await fixture.reopenProtectedRecovery(fault: fault)
        let unknownView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let unknown = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: unknownView)
        guard case .outcomeUnknown = unknown.state else {
            return XCTFail("Restarted executing state first reconciles conservatively to unknown")
        }
        XCTAssertEqual(removeProbe.count, 1)
        await reopenedRecovery.endRecovery(unknownView)

        let settlementView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let settled = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: settlementView)
        guard case .completed = settled.state else {
            return XCTFail("The exact terminal marker supports completion after independent readback recovers")
        }
        XCTAssertEqual(removeProbe.count, 1, "Readback and settlement recovery must not invoke removal again")
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAtTerminalMarker)
        let durable = try await reopenedStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertNotNil(durable?.record.completionEvidenceDigest)
        await reopenedRecovery.endRecovery(settlementView)
        try await reopenedStore.close()
    }

    func testSuccessfulReadbackThenSettlementFailureRemainsReservedAndReconcilesWithoutRedispatch() async throws {
        let readbackBarrier = P18ProtectedFileBarrier()
        let removeProbe = P18ProtectedFileFaultProbe(armed: false, failOnInvocation: nil)
        let fault: @Sendable (ProtectedFileFaultPoint) -> Int32? = { point in
            switch point {
            case .readback:
                readbackBarrier.suspendOnce()
                return nil
            case .remove:
                return removeProbe.failure(for: point, at: .remove, code: EIO)
            default:
                return nil
            }
        }
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, fault: fault
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        guard case .file(let file) = fixture.identity.resource.reference else {
            return XCTFail("Expected the fixture to bind an exact protected file")
        }
        readbackBarrier.arm()
        removeProbe.arm()
        let execution = Task { try await fixture.recovery.executeCleanup(authorization) }
        defer { readbackBarrier.release() }
        XCTAssertTrue(readbackBarrier.waitUntilSuspended(timeout: 5),
                      "The successful independent readback is held before durable settlement")
        XCTAssertEqual(readbackBarrier.invocationCount, 1)
        XCTAssertEqual(removeProbe.count, 1)
        // The barrier still holds the first readback. On macOS setting the
        // backup-exclusion attribute can update directory ctime asynchronously.
        // Establish a stable baseline before allowing any settlement or reopen.
        #if os(macOS)
        try await p18AwaitStableFixture(under: fixture.protectedFileRoot)
        #endif
        let treeAtReadback = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        XCTAssertTrue(treeAtReadback.contains { $0.relativePath.hasSuffix(".intent") })
        XCTAssertTrue(treeAtReadback.contains { $0.relativePath.hasSuffix(".done") })
        XCTAssertFalse(treeAtReadback.contains {
            $0.relativePath.hasSuffix("/objects/\(file.id.uuidString.lowercased()).r2/data")
        })

        await fixture.store.armFaultForTesting(.saveFailedBeforeCommit)
        readbackBarrier.release()
        do {
            _ = try await execution.value
            XCTFail("Verified absence cannot be returned as settled when the durable settlement write fails")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }

        let interrupted = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(interrupted?.record.phase, .executing,
                       "A failed settlement save must preserve the durable executing receipt")
        XCTAssertNotNil(interrupted?.record.reservationID,
                        "Failed settlement cannot release the exact physical reservation")
        XCTAssertNil(interrupted?.record.completionEvidenceDigest)
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAtReadback)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        let (reopenedStore, reopenedRecovery) = try await fixture.reopenProtectedRecovery(fault: fault)
        let recoveryView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let uncertain = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: recoveryView)
        guard case .outcomeUnknown = uncertain.state else {
            return XCTFail("Restored execution first records uncertainty even when the exact terminal marker exists")
        }
        await reopenedRecovery.endRecovery(recoveryView)
        let settlementView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let settled = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: settlementView)
        guard case .completed = settled.state else {
            return XCTFail("A fresh exact readback can settle the committed terminal marker after restart")
        }
        XCTAssertEqual(removeProbe.count, 1, "Reconciliation cannot redispatch the possible file effect")
        XCTAssertEqual(try p18FilesystemSnapshot(under: fixture.protectedFileRoot), treeAtReadback)
        let durable = try await reopenedStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNil(durable?.record.reservationID)
        XCTAssertNotNil(durable?.record.completionEvidenceDigest)
        await reopenedRecovery.endRecovery(settlementView)
        try await reopenedStore.close()
    }

    func testProtectedFileReconciliationRejectsSubstitutedRootWithoutMutation() async throws {
        let unlinkProbe = P18ProtectedFileFaultProbe()
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true,
            fault: { point in unlinkProbe.failure(for: point, at: .unlink, code: EIO) }
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let execution = try await fixture.recovery.executeCleanup(authorization)
        guard case .outcomeUnknown = execution.state else {
            return XCTFail("The injected post-effect failure must create an uncertain receipt")
        }
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()

        let bindingURL = try XCTUnwrap(
            FileManager.default.enumerator(at: fixture.protectedFileRoot, includingPropertiesForKeys: nil, options: [])?
                .compactMap { $0 as? URL }
                .first(where: { $0.lastPathComponent == "root.binding" })
        )
        let actualRoot = bindingURL.deletingLastPathComponent()
        let ownerDirectory = actualRoot.deletingLastPathComponent()
        let savedRoot = ownerDirectory.appendingPathComponent("saved-root", isDirectory: true)
        let decoyRoot = ownerDirectory.appendingPathComponent("decoy-root", isDirectory: true)
        try FileManager.default.moveItem(at: actualRoot, to: savedRoot)
        try FileManager.default.createDirectory(at: decoyRoot, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: decoyRoot.path)
        let privateMetadata = Data("p18-observation-sentinel".utf8)
        let metadataResult = privateMetadata.withUnsafeBytes { bytes in
            decoyRoot.path.withCString { path in
                "com.example.bystore.p18".withCString { name in
                    setxattr(path, name, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
                }
            }
        }
        XCTAssertEqual(metadataResult, 0, "The isolated decoy fixture must carry application-controlled metadata")
        try FileManager.default.createSymbolicLink(atPath: actualRoot.path, withDestinationPath: decoyRoot.lastPathComponent)

        let before = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let linkTargetBefore = try FileManager.default.destinationOfSymbolicLink(atPath: actualRoot.path)
        let (reopenedStore, reopenedRecovery) = try await fixture.reopenProtectedRecovery(
            fault: { point in unlinkProbe.failure(for: point, at: .unlink, code: EIO) }
        )
        let restoredView = try await reopenedRecovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: fixture.deadline)
        )
        let result = try await reopenedRecovery.reconcileCleanup(fixture.identity, in: restoredView)
        let after = try p18FilesystemSnapshot(under: fixture.protectedFileRoot)
        let linkTargetAfter = try FileManager.default.destinationOfSymbolicLink(atPath: actualRoot.path)
        guard case .reconciliationRequired = result.state else {
            return XCTFail("A substituted root cannot be treated as an observed cleanup result")
        }
        XCTAssertEqual(after, before, "Reconciliation cannot follow, repair, or mutate a substituted root")
        XCTAssertEqual(linkTargetAfter, linkTargetBefore)
        XCTAssertEqual(unlinkProbe.count, 1, "Observing a substituted root cannot redispatch the file effect")
        let durable = try await reopenedStore.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertNotNil(durable?.record.reservationID)
        await reopenedRecovery.endRecovery(restoredView)
        try await reopenedStore.close()
    }

    func testCleanupOperationOwnsEvidenceLaneBeforeAdapterEpochSuspension() async throws {
        let epochClock = P18EpochSuspensionClock()
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, monotonicClock: epochClock
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()

        epochClock.arm()
        let admitted = Task { try await fixture.recovery.executeCleanup(authorization) }
        guard epochClock.waitUntilEntered(timeout: 5) else {
            epochClock.release()
            _ = try? await admitted.value
            XCTFail("The admitted execution must suspend at its initial adapter epoch read")
            return
        }

        let rejectedAttempt = P18ExecutionAttemptProbe()
        let competing = Task {
            do {
                _ = try await fixture.recovery.executeCleanup(authorization)
                rejectedAttempt.complete(.accepted)
            } catch let failure as Failure {
                rejectedAttempt.complete(.failed(failure.code))
            } catch {
                rejectedAttempt.complete(.failed(.unavailable))
            }
        }
        guard rejectedAttempt.waitUntilComplete(timeout: 5) else {
            epochClock.release()
            _ = try? await admitted.value
            await competing.value
            XCTFail("A competing execution must be rejected while the first operation owns the lane")
            return
        }
        let competingResult = rejectedAttempt.result
        XCTAssertEqual(competingResult, .failed(.unavailable))

        do {
            try await fixture.recovery.removeOwnerAuthority(fixture.ownerRegistration.id)
            XCTFail("Owner authority cannot be revoked while an admitted evidence operation is suspended")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        epochClock.release()
        let completed = try await admitted.value
        guard case .completed = completed.state else {
            return XCTFail("Releasing the controlled epoch barrier must allow the original operation to finish")
        }
        await competing.value
        XCTAssertEqual(epochClock.blockedReads, 1, "The rejected call never starts its own adapter epoch read")
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(durable?.record.phase, .completed)
        XCTAssertNil(durable?.record.reservationID)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testCancellationDuringAdapterEpochReadReleasesOnlyOwnedLaneBeforeMutation() async throws {
        let epochClock = P18EpochSuspensionClock()
        let fixture = try await P18FunctionalCleanupFixture.openProtectedFile(
            enableIsolatedDispatch: true, monotonicClock: epochClock
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (view, authorization) = try await fixture.proposeAndAuthorize()
        let revisionBefore = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)

        epochClock.arm()
        let cancelled = Task { try await fixture.recovery.executeCleanup(authorization) }
        guard epochClock.waitUntilEntered(timeout: 5) else {
            epochClock.release()
            _ = try? await cancelled.value
            XCTFail("The execution must reach the controlled adapter epoch suspension")
            return
        }
        cancelled.cancel()
        epochClock.release()
        do {
            _ = try await cancelled.value
            XCTFail("Cancellation while reading adapter epochs must stop before reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }

        let revisionAfterCancellation = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let durable = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(revisionAfterCancellation, revisionBefore)
        XCTAssertEqual(durable?.record.phase, .authorized)
        XCTAssertNil(durable?.record.reservationID)

        let retry = try await fixture.recovery.executeCleanup(authorization)
        guard case .completed = retry.state else {
            return XCTFail("The matching lane must be released so a valid retry can proceed")
        }
        let afterRetry = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(afterRetry?.record.phase, .completed)
        XCTAssertNil(afterRetry?.record.reservationID)
        await fixture.recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testOwnerApprovalIdentifierIsDurableSingleUseAcrossAttemptsAndRestart() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let proposed = try await fixture.propose()
        let approvalID = UUID()
        let approvalDigest = String(repeating: "d", count: 64)
        let proofDigest = String(repeating: "e", count: 64)
        let registrationID = UUID()
        let registrationInstanceID = UUID()
        let expected = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let authorized = try await fixture.store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: expected,
                recoverySessionID: fixture.sessionID,
                mutation: .authorize(
                    registrationID: registrationID, instanceID: registrationInstanceID, registrationRevision: 1,
                    approvalID: approvalID, approvalDigest: approvalDigest, proofDigest: proofDigest
                )
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(authorized.ownerApprovalID, approvalID)
        XCTAssertEqual(authorized.ownerApprovalDigest, approvalDigest)
        XCTAssertEqual(authorized.phase, .authorized)
        XCTAssertEqual(proposed.phase, .proposed)

        try await fixture.store.close()
        let reopened = PrivateStore(rootURL: fixture.root, installationID: fixture.installation)
        guard case .ready = try await reopened.open(fixture.schema) else {
            return XCTFail("The durable approval receipt must reopen")
        }
        let restored = try await reopened.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(restored?.record.ownerApprovalID, approvalID)
        XCTAssertEqual(restored?.record.ownerApprovalDigest, approvalDigest)

        let otherOperation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let otherIdentity = try ResourceCleanupIdentity(resource: fixture.identity.resource, operation: otherOperation)
        let otherSessionID = UUID()
        let otherProposal = try await reopened.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: otherIdentity,
                expectedStoreRevision: try await reopened.recoveryStoreRevision(schema: fixture.schema),
                recoverySessionID: otherSessionID,
                mutation: .propose(attestationDigest: String(repeating: "f", count: 64))
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(otherProposal.phase, .proposed)
        let exactRetryAfterUnrelatedWrite = try await reopened.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: expected,
                recoverySessionID: fixture.sessionID,
                mutation: .authorize(
                    registrationID: registrationID, instanceID: registrationInstanceID, registrationRevision: 1,
                    approvalID: approvalID, approvalDigest: approvalDigest, proofDigest: proofDigest
                )
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(exactRetryAfterUnrelatedWrite, authorized,
                       "An exact durable approval retry reconciles after an unrelated store revision advances")
        try await reopened.close()
        let restarted = PrivateStore(rootURL: fixture.root, installationID: fixture.installation)
        guard case .ready = try await restarted.open(fixture.schema) else {
            return XCTFail("The approval store must reopen before exact replay verification")
        }
        let exactRetryAfterRestart = try await restarted.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: expected,
                recoverySessionID: fixture.sessionID,
                mutation: .authorize(
                    registrationID: registrationID, instanceID: registrationInstanceID, registrationRevision: 1,
                    approvalID: approvalID, approvalDigest: approvalDigest, proofDigest: proofDigest
                )
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(exactRetryAfterRestart, authorized)
        let stableBeforeRejectedReuse = try await restarted.recoveryStoreRevision(schema: fixture.schema)

        do {
            _ = try await restarted.transitionCleanupDispatch(
                ResourceCleanupStoreRequest(
                    identity: otherIdentity,
                    expectedStoreRevision: stableBeforeRejectedReuse,
                    recoverySessionID: otherSessionID,
                    mutation: .authorize(
                        registrationID: UUID(), instanceID: UUID(), registrationRevision: 1,
                        approvalID: approvalID, approvalDigest: approvalDigest,
                        proofDigest: String(repeating: "1", count: 64)
                    )
                ),
                schema: fixture.schema
            )
            XCTFail("A durable original-owner approval identifier cannot authorize another attempt")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let afterRejectedReuse = try await restarted.recoveryStoreRevision(schema: fixture.schema)
        let preservedProposal = try await restarted.readCleanupDispatchRecord(otherIdentity, schema: fixture.schema)
        let preservedApproval = try await restarted.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(afterRejectedReuse, stableBeforeRejectedReuse)
        XCTAssertEqual(preservedProposal?.record.phase, .proposed,
                       "Rejected approval reuse must preserve the unrelated proposal")
        XCTAssertEqual(preservedApproval?.record.ownerApprovalID, approvalID)
        try await restarted.close()
    }

    func testPartitionCatalogMustBeSealedAndPagesExactRegisteredPartitions() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let partitions = try (1...129).map { index -> RecoveryPartition in
            let accountUUID = UUID(uuid: (
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(index)
            ))
            let scope = try Scope(
                installationID: fixture.installation,
                accountID: AccountID(rawValue: accountUUID)
            )
            return try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        }
        let registrationID = UUID(uuid: (1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        let registration = try RecoveryOwnerAuthorityRegistration(
            id: registrationID,
            instanceID: UUID(uuid: (1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)),
            owner: .backup,
            families: [.backupState],
            scopes: Set(partitions.map(\.scope)),
            partitions: Set(partitions),
            operations: [.cleanup],
            registrationRevision: 1,
            port: P18OwnerPort()
        )
        let recovery = try ResourceRecoveryStore(
            store: fixture.store, schema: fixture.schema, clock: BSTPST0018Clock()
        )
        try await recovery.registerOwnerAuthority(registration)

        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        var view = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: deadline)
        )
        let query = try RecoveryInventoryQuery(view: view, target: .partitions)
        let unsealed = try await recovery.partitions(RecoveryInventoryRequest(query: query))
        guard case .incomplete(.unavailable) = unsealed.end else {
            return XCTFail("An unsealed catalog cannot claim complete partition coverage")
        }
        await recovery.endRecovery(view)

        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [registrationID])
        view = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: deadline)
        )
        let sealedQuery = try RecoveryInventoryQuery(view: view, target: .partitions)
        let firstRequest = try RecoveryInventoryRequest(query: sealedQuery)
        let first = try await recovery.partitions(firstRequest)
        XCTAssertEqual(first.entries.count, RecoveryInventoryPage<RecoveryPartition>.capacity)
        guard case .next(let cursor) = first.end else {
            return XCTFail("The registered partition catalog must be paged")
        }
        let retry = try await recovery.partitions(firstRequest)
        XCTAssertEqual(retry, first, "An exact initial-page retry returns the same page")

        let nextRequest = try RecoveryInventoryRequest(query: sealedQuery, after: cursor)
        let second = try await recovery.partitions(nextRequest)
        XCTAssertEqual(second.entries.count, 1)
        guard case .complete(let attestation) = second.end else {
            return XCTFail("The terminal page must attest complete coverage")
        }
        XCTAssertEqual(attestation.query, sealedQuery)
        XCTAssertEqual(attestation.inventoryRevision, view.revision.value)
        XCTAssertEqual(attestation.scannedCount, 129)
        XCTAssertEqual(Set(first.entries + second.entries), Set(partitions))
        XCTAssertEqual((first.entries + second.entries).count, Set(first.entries + second.entries).count)

        let terminalRetry = try await recovery.partitions(nextRequest)
        XCTAssertEqual(terminalRetry, second, "An exact terminal-page retry returns the same attestation")
        await recovery.endRecovery(view)

        view = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installation, deadline: deadline)
        )
        let replayQuery = try RecoveryInventoryQuery(view: view, target: .partitions)
        var replayed = try await recovery.partitions(RecoveryInventoryRequest(query: replayQuery))
        var replayEntries = replayed.entries
        while case .next(let replayCursor) = replayed.end {
            replayed = try await recovery.partitions(
                RecoveryInventoryRequest(query: replayQuery, after: replayCursor)
            )
            replayEntries.append(contentsOf: replayed.entries)
        }
        XCTAssertEqual(replayEntries, first.entries + second.entries,
                       "Registered catalog ordering must be deterministic across recovery views")
        await recovery.endRecovery(view)
        try await fixture.store.close()
    }

    func testReceiptReconciliationSurvivesUnrelatedWritesAndRestart() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let executing = try await fixture.advanceToExecuting()
        _ = try await fixture.commitUnrelatedOwnerWrite(revision: 1)
        let current = try await fixture.commitUnrelatedOwnerWrite(revision: 2)
        XCTAssertGreaterThan(current.value, executing.appliedStoreRevision)
        try await fixture.store.close()

        let reopened = PrivateStore(rootURL: fixture.root, installationID: fixture.installation)
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("V5 store must reopen") }
        let receipt = try await reopened.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: try await reopened.recoveryStoreRevision(schema: fixture.schema),
                recoverySessionID: fixture.sessionID,
                mutation: .outcomeUnknown(fixture.unknownFailure)
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(receipt.phase, .outcomeUnknown)
        XCTAssertEqual(receipt.journalRevision, 5)
        XCTAssertEqual(receipt.appliedStoreRevision, current.value + 1)
        XCTAssertEqual(receipt.reservationID, fixture.identity.operation.attemptID.rawValue)

        let next = try await reopened.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: try await reopened.recoveryStoreRevision(schema: fixture.schema),
                recoverySessionID: fixture.sessionID,
                mutation: .requireReconciliation(fixture.unknownFailure)
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(next.phase, .reconciliationRequired)
        XCTAssertEqual(next.reservationID, fixture.identity.operation.attemptID.rawValue)
        let physical = try RecoveryPhysicalResourceIdentity.from(fixture.identity.resource)
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { admission in
                try admission.validate(physical, scope: fixture.scope, storage: .vault)
            }
            XCTFail("Uncertain receipt reconciliation must retain the physical reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await reopened.close()
        try await fixture.store.close()
    }

    func testArbitraryTargetIntactUUIDCannotReleaseReservation() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        _ = try await fixture.advanceToExecuting()
        let failure = Failure(
            classification: FailureClassification(
                domain: .persistence, code: .unavailable, phase: .observing, retry: .never,
                effectCertainty: .unavailable, recoveryAction: .none
            ),
            operationID: fixture.identity.operation.operationID,
            attemptID: fixture.identity.operation.attemptID,
            scope: fixture.identity.resource.key.partition.scope
        )
        do {
            _ = try await fixture.store.transitionCleanupDispatch(
                ResourceCleanupStoreRequest(
                    identity: fixture.identity,
                    expectedStoreRevision: try await fixture.store.recoveryStoreRevision(schema: fixture.schema),
                    recoverySessionID: fixture.sessionID,
                    mutation: .fail(failure, evidence: .targetIntact(receiptID: UUID()))
                ),
                schema: fixture.schema
            )
            XCTFail("An arbitrary UUID cannot prove the original target is intact")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let physical = try RecoveryPhysicalResourceIdentity.from(fixture.identity.resource)
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { admission in
                try admission.validate(physical, scope: fixture.scope, storage: .vault)
            }
            XCTFail("Rejected settlement must retain the reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let persisted = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(persisted?.record.phase, .executing)
        XCTAssertEqual(persisted?.record.reservationID, fixture.identity.operation.attemptID.rawValue)
        XCTAssertEqual(persisted?.record.completionReceiptID, nil)
        try await fixture.store.close()
    }

    func testTargetIntactEvidenceMustMatchTheResourceBackend() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        _ = try await fixture.advanceToExecuting()
        let loaded = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        guard let record = loaded?.record else { return XCTFail("Executing receipt must be durable") }
        let observation = ResourceCleanupTargetIntactObservation(
            identity: fixture.identity,
            backendOperation: fixture.identity.operation,
            generation: fixture.identity.resource.generations,
            receiptID: UUID(),
            backend: .protectedFileDescriptor,
            readbackDigest: String(repeating: "d", count: 64),
            exactTargetPresent: true,
            noPartialRetirement: true
        )

        XCTAssertThrowsError(try VerifiedResourceCleanupTargetIntact.verify(observation, against: record)) { error in
            XCTAssertEqual((error as? Failure)?.code, .integrityFailure)
        }
        let after = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(after?.record, record, "Rejected evidence must not change the durable receipt")
        XCTAssertEqual(after?.record.reservationID, fixture.identity.operation.attemptID.rawValue)
        try await fixture.store.close()
    }

    func testConcurrentConflictingReceiptTransitionsHaveOneCASWinner() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        _ = try await fixture.advanceToExecuting()
        let expected = try await fixture.store.recoveryStoreRevision(schema: fixture.schema)
        let conflictingFailure = Failure(
            classification: FailureClassification(
                domain: .persistence, code: .unknownOutcome, phase: .unknown,
                retry: .afterReconciliation, effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            ),
            operationID: fixture.identity.operation.operationID,
            attemptID: fixture.identity.operation.attemptID,
            scope: fixture.scope
        )

        let outcomes = await withTaskGroup(of: Result<ResourceCleanupDispatchRecord, Failure>.self) { group in
            for failure in [fixture.unknownFailure, conflictingFailure] {
                group.addTask {
                    do {
                        return .success(try await fixture.store.transitionCleanupDispatch(
                            ResourceCleanupStoreRequest(
                                identity: fixture.identity,
                                expectedStoreRevision: expected,
                                recoverySessionID: fixture.sessionID,
                                mutation: .outcomeUnknown(failure)
                            ),
                            schema: fixture.schema
                        ))
                    } catch let failure as Failure {
                        return .failure(failure)
                    } catch {
                        return .failure(fixture.unknownFailure)
                    }
                }
            }
            var results: [Result<ResourceCleanupDispatchRecord, Failure>] = []
            for await result in group { results.append(result) }
            return results
        }

        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(outcomes.filter { if case .success = $0 { true } else { false } }.count, 1)
        let failures = outcomes.compactMap { result -> Failure? in
            guard case .failure(let failure) = result else { return nil }
            return failure
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.code, .staleGeneration)

        let persisted = try await fixture.store.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(persisted?.record.phase, .outcomeUnknown)
        XCTAssertEqual(persisted?.record.journalRevision, 5)
        XCTAssertEqual(persisted?.record.reservationID, fixture.identity.operation.attemptID.rawValue)
        let physical = try RecoveryPhysicalResourceIdentity.from(fixture.identity.resource)
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: fixture.scope, requireLoaded: true) { admission in
                try admission.validate(physical, scope: fixture.scope, storage: .vault)
            }
            XCTFail("The CAS winner must retain its physical reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await fixture.store.close()
    }

    func testPreAuthorizationFailurePersistsWithoutAuthorityMetadata() async throws {
        let fixture = try await P18CleanupFixture.open()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        _ = try await fixture.propose()
        let failure = Failure(
            classification: FailureClassification(
                domain: .persistence, code: .cancelled, phase: .acquiring, retry: .never,
                effectCertainty: .cancelled, recoveryAction: .none
            ),
            operationID: fixture.identity.operation.operationID,
            attemptID: fixture.identity.operation.attemptID,
            scope: fixture.scope
        )
        let failed = try await fixture.store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: fixture.identity,
                expectedStoreRevision: try await fixture.store.recoveryStoreRevision(schema: fixture.schema),
                recoverySessionID: fixture.sessionID,
                mutation: .fail(failure, evidence: .beforeDispatch)
            ),
            schema: fixture.schema
        )
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertEqual(failed.journalRevision, 2)
        XCTAssertNil(failed.ownerRegistrationID)
        XCTAssertNil(failed.ownerRegistrationInstanceID)
        XCTAssertNil(failed.ownerRegistrationRevision)
        XCTAssertNil(failed.authorizationProofDigest)
        XCTAssertNil(failed.reservationID)
        XCTAssertNil(failed.failureEvidence == .beforeDispatch ? nil : "unexpected evidence")

        try await fixture.store.close()
        let reopened = PrivateStore(rootURL: fixture.root, installationID: fixture.installation)
        guard case .ready = try await reopened.open(fixture.schema) else { return XCTFail("Failed receipt must reopen") }
        let saved = try await reopened.readCleanupDispatchRecord(fixture.identity, schema: fixture.schema)
        XCTAssertEqual(saved?.record.phase, .failed)
        XCTAssertEqual(saved?.record.appliedStoreRevision, failed.appliedStoreRevision)
        XCTAssertNil(saved?.record.ownerRegistrationID)
        XCTAssertNil(saved?.record.authorizationProofDigest)
        try await reopened.close()
        try await fixture.store.close()
    }

    func testV1ConfigurationSnapshotSurvivesV1ThroughV5WriterUpgradeAndV4DowngradeIsRejected() async throws {
        XCTAssertNotEqual(RecoveryRecordKind.cleanupDispatch.rawValue, ConfigurationGenerationAdmissionStorage.stateCode)
        XCTAssertNotEqual(RecoveryRecordKind.cleanupDispatch.rawValue, ConfigurationGenerationAdmissionStorage.receiptCode)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0018-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installation = InstallationID(rawValue: UUID())
        let schemaID = StoreSchemaID(rawValue: UUID())
        let scope = try Scope(installationID: installation)
        let generations = ContextGenerations()
        let v1 = try StoreSchema(id: schemaID, version: 1, minimumReadableVersion: 1)
        let v4 = try StoreSchema(id: schemaID, version: PrivateStore.configurationRegistryWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        let v5 = try StoreSchema(id: schemaID, version: PrivateStore.cleanupWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        let snapshotID = ConfigSnapshotID(
            scope: scope,
            schemaVersion: 1,
            revision: ConfigurationRevision(rawValue: 1)
        )
        let snapshot = try ConfigSnapshot(
            id: snapshotID,
            scope: SettingScope(identity: scope),
            settings: []
        )
        let plan = try OwnerMutationPlan(
            id: operation.operationID.rawValue,
            owner: .configuration,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: [.upsert(.configuration(snapshot))]
        )

        let source = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await source.open(v1) else { return XCTFail("V1 fixture must open") }
        let initial = try await source.revision(for: scope, generations: generations)
        _ = try await source.commit(.ownerChanges(plan), expectedRevision: initial)
        try await source.close()

        for version in 2...4 {
            let intermediate = try StoreSchema(id: schemaID, version: UInt32(version), minimumReadableVersion: 1)
            let writer = PrivateStore(rootURL: root, installationID: installation)
            let readiness = try await writer.open(intermediate)
            guard case .ready = readiness else {
                XCTFail("V1→V4 migration failed at writer V\(version): \(readiness)")
                return
            }
            try await writer.close()
        }

        let current = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await current.open(v5) else { return XCTFail("V4→V5 migration must complete") }
        let restored = try await current.read(
            owner: .configuration,
            key: .configuration(snapshot.id),
            scope: scope,
            generations: generations
        )
        XCTAssertEqual(restored, .configuration(snapshot))
        try await current.close()

        let oldWriter = PrivateStore(rootURL: root, installationID: installation)
        let oldResult = try await oldWriter.open(v4)
        XCTAssertEqual(oldResult, .unsupportedSchema(actualVersion: PrivateStore.cleanupWriterSchemaVersion))
    }

    func testExecutingReceiptRestoresAsUncertainAndReservationSurvivesRepeatedReconciliation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0018-cleanup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let installation = InstallationID(rawValue: UUID())
        let schema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.cleanupWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let scope = try Scope(installationID: installation)
        let generations = ContextGenerations()
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let reference = SecretRef(
            id: UUID(), owner: .backup, purpose: .backup, scope: scope,
            generations: generations, protectionClass: .backupMaterial
        )
        let namespaceDigest = try SHA256Digest(bytes: Data(repeating: 0x5A, count: 32))
        let resource = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: namespaceDigest))
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let identity = try ResourceCleanupIdentity(resource: resource, operation: operation)
        let sessionID = UUID()
        let registrationID = UUID()
        let registrationInstanceID = UUID()
        let proofDigest = String(repeating: "a", count: 64)
        let attestationDigest = String(repeating: "b", count: 64)

        let store = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await store.open(schema) else { return XCTFail("V5 store must open") }
        let initial = try await store.recoveryStoreRevision(schema: schema)
        let proposed = try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: initial,
                recoverySessionID: sessionID,
                mutation: .propose(attestationDigest: attestationDigest)
            ),
            schema: schema
        )
        XCTAssertEqual(proposed.phase, .proposed)
        let repeatedProposal = try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: initial,
                recoverySessionID: sessionID,
                mutation: .propose(attestationDigest: attestationDigest)
            ),
            schema: schema
        )
        XCTAssertEqual(repeatedProposal, proposed, "An exact proposal retry must reconcile to its durable receipt")
        let proposedRevision = try await store.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(proposedRevision.value, proposed.appliedStoreRevision)

        do {
            _ = try await store.transitionCleanupDispatch(
                ResourceCleanupStoreRequest(
                    identity: identity,
                    expectedStoreRevision: initial,
                    recoverySessionID: sessionID,
                    mutation: .propose(attestationDigest: String(repeating: "c", count: 64))
                ),
                schema: schema
            )
            XCTFail("A conflicting retry must not inherit the original receipt")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterConflictRevision = try await store.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(afterConflictRevision, proposedRevision)

        let authorized = try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: try await store.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID,
                mutation: .authorize(
                    registrationID: registrationID,
                    instanceID: registrationInstanceID,
                    registrationRevision: 1,
                    approvalID: UUID(),
                    approvalDigest: String(repeating: "c", count: 64),
                    proofDigest: proofDigest
                )
            ),
            schema: schema
        )
        XCTAssertEqual(authorized.phase, .authorized)
        let authorizedRevision = try await store.recoveryStoreRevision(schema: schema)
        try await store.close()

        // Failure after the reservation row is created but before the Core Data save must
        // roll back both the row and its fence with the authorization receipt untouched.
        let failingReservationWriter = PrivateStore(
            rootURL: root, installationID: installation, fault: .failAfterFirstMutation
        )
        guard case .ready = try await failingReservationWriter.open(schema) else {
            return XCTFail("Faulted writer must open before injected transaction failure")
        }
        do {
            _ = try await failingReservationWriter.transitionCleanupDispatch(
                ResourceCleanupStoreRequest(
                    identity: identity,
                    expectedStoreRevision: authorizedRevision,
                    recoverySessionID: sessionID,
                    mutation: .reserve
                ),
                schema: schema
            )
            XCTFail("Injected failure must prevent a partial reservation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let afterFailedReservationRevision = try await failingReservationWriter.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(afterFailedReservationRevision, authorizedRevision)
        let rolledBack = try await failingReservationWriter.readCleanupDispatchRecord(identity, schema: schema)
        XCTAssertEqual(rolledBack?.record.phase, .authorized)
        try await failingReservationWriter.close()

        let reservationWriter = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await reservationWriter.open(schema) else {
            return XCTFail("Writer must reopen after rolled back reservation transaction")
        }

        let pending = try await reservationWriter.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: try await reservationWriter.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID,
                mutation: .reserve
            ),
            schema: schema
        )
        XCTAssertEqual(pending.phase, .pending)
        XCTAssertEqual(pending.reservationID, operation.attemptID.rawValue)

        let executing = try await reservationWriter.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: try await reservationWriter.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID,
                mutation: .beginDispatch
            ),
            schema: schema
        )
        XCTAssertEqual(executing.phase, .executing)
        try await reservationWriter.close()

        // The executing receipt is durable, but a process restart cannot prove whether the
        // external effect crossed its boundary. Recovery must preserve it and never retry it.
        let reopened = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await reopened.open(schema) else { return XCTFail("V5 store must reopen") }
        let restored = try await reopened.readCleanupDispatchRecord(identity, schema: schema)
        XCTAssertEqual(restored?.record.phase, .executing)
        let physicalIdentity = try RecoveryPhysicalResourceIdentity.from(resource)
        do {
            try await PrivateStoreProcessGate.shared.withResourceAdmission(scope: scope, requireLoaded: true) { admission in
                try admission.validate(physicalIdentity, scope: scope, storage: .vault)
            }
            XCTFail("Restored reservation must continue to fence the physical resource")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        let recovery = try ResourceRecoveryStore(
            store: reopened,
            schema: schema,
            clock: BSTPST0018Clock()
        )
        var view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: installation, deadline: deadline))

        // Even a structurally valid synthetic grant cannot activate production cleanup while
        // VAL-0054 and the distinct written authorization condition remain pending.
        let targetQueries: [RecoveryInventoryTarget] = [
            .partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition)
        ]
        let attestations = try Set(targetQueries.map { target -> RecoveryInventoryAttestation in
            let query = try RecoveryInventoryQuery(view: view, target: target)
            return RecoveryInventoryAttestation(
                id: UUID(), query: query, inventoryRevision: view.revision.value,
                scannedCount: target == .partitions || target == .storage(partition) ? 1 : 0
            )
        })
        let candidate = try RecoveryStorageEntry(resource: resource, state: .stored, generation: .current, lease: .unleased)
        let proposal = try ResourceCleanupProposal(
            identity: identity, view: view, candidate: candidate, attestations: attestations
        )
        let authorizationRevision = try StoreRevision(
            schemaID: schema.id, schemaVersion: schema.version, scope: view.revision.scope,
            generations: view.revision.generations, value: view.revision.value + 2
        )
        let authorizationReceipt = try ResourceCleanupReceipt(
            identity: identity, journalRevision: 2, storeRevision: authorizationRevision, state: .authorized
        )
        let syntheticAuthorization = try ResourceCleanupAuthorization(
            proof: Data(repeating: 0x11, count: 32), proposal: proposal, receipt: authorizationReceipt,
            ownerApprovalDigest: String(repeating: "a", count: 64),
            deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1)
        )
        let beforeDisabledExecution = try await reopened.recoveryStoreRevision(schema: schema)
        do {
            _ = try await recovery.executeCleanup(syntheticAuthorization)
            XCTFail("Synthetic authorization must not enable production cleanup")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let afterDisabledExecution = try await reopened.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(afterDisabledExecution, beforeDisabledExecution)

        let visible = try await recovery.readCleanup(identity, in: view)
        XCTAssertEqual(visible?.state, .executing)
        let first = try await recovery.reconcileCleanup(identity, in: view)
        guard case .outcomeUnknown(let unknownFailure) = first.state else {
            return XCTFail("Interrupted executing receipt must reconcile to unknown")
        }
        XCTAssertEqual(unknownFailure.code, .unknownOutcome)
        XCTAssertEqual(unknownFailure.effectCertainty, .unknown)
        XCTAssertEqual(first.journalRevision, 5)
        XCTAssertEqual(first.storeRevision.value, executing.appliedStoreRevision + 1)
        await recovery.endRecovery(view)

        view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: installation, deadline: deadline))
        let second = try await recovery.reconcileCleanup(identity, in: view)
        guard case .reconciliationRequired(let requiredFailure) = second.state else {
            return XCTFail("Unknown outcome must require owner reconciliation")
        }
        XCTAssertEqual(requiredFailure.code, .unknownOutcome)
        XCTAssertEqual(second.journalRevision, 6)
        await recovery.endRecovery(view)

        view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: installation, deadline: deadline))
        let beforeRepeatedRead = try await reopened.recoveryStoreRevision(schema: schema)
        let repeated = try await recovery.reconcileCleanup(identity, in: view)
        let afterRepeatedRead = try await reopened.recoveryStoreRevision(schema: schema)
        XCTAssertEqual(repeated.state, second.state)
        XCTAssertEqual(afterRepeatedRead, beforeRepeatedRead, "Repeated reconciliation must not weaken or rewrite unknown state")

        let retry = ResourceCleanupStoreRequest(
            identity: identity,
            expectedStoreRevision: afterRepeatedRead,
            recoverySessionID: sessionID,
            mutation: .beginDispatch
        )
        do {
            _ = try await reopened.transitionCleanupDispatch(retry, schema: schema)
            XCTFail("A possibly executed attempt must never be redispatched")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let stillFenced = try await reopened.readCleanupDispatchRecord(identity, schema: schema)
        XCTAssertEqual(stillFenced?.record.phase, .reconciliationRequired)
        XCTAssertEqual(stillFenced?.record.reservationID, operation.attemptID.rawValue)
        await recovery.endRecovery(view)
        try await reopened.close()
    }
}

private struct BSTPST0018Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1) }
}

private struct P18OwnerPort: ResourceOwnerRecoveryPort {
    let owner: ProtectedValueOwner = .backup

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        throw P18FixtureError.storeUnavailable
    }

    func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        .declined
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw P18FixtureError.storeUnavailable
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        throw P18FixtureError.storeUnavailable
    }
}

private struct P18CleanupFixture {
    let root: URL
    let installation: InstallationID
    let schema: StoreSchema
    let scope: Scope
    let identity: ResourceCleanupIdentity
    let sessionID: UUID
    let store: PrivateStore

    static func open() async throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0018-correction-\(UUID().uuidString)", isDirectory: true)
        let installation = InstallationID(rawValue: UUID())
        let schema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.cleanupWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let scope = try Scope(installationID: installation)
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let reference = SecretRef(
            id: UUID(), owner: .backup, purpose: .backup, scope: scope,
            generations: ContextGenerations(), protectionClass: .backupMaterial
        )
        let resource = try RecoveryResource(
            partition: partition,
            reference: .vault(reference, namespaceDigest: SHA256Digest(bytes: Data(repeating: 0x71, count: 32)))
        )
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let identity = try ResourceCleanupIdentity(resource: resource, operation: operation)
        let store = PrivateStore(rootURL: root, installationID: installation)
        guard case .ready = try await store.open(schema) else {
            throw P18FixtureError.storeUnavailable
        }
        return Self(root: root, installation: installation, schema: schema, scope: scope,
                    identity: identity, sessionID: UUID(), store: store)
    }

    var unknownFailure: Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence, code: .unknownOutcome, phase: .observing,
                retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect
            ),
            operationID: identity.operation.operationID,
            attemptID: identity.operation.attemptID,
            scope: scope
        )
    }

    func propose() async throws -> ResourceCleanupDispatchRecord {
        try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity,
                expectedStoreRevision: try await store.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID,
                mutation: .propose(attestationDigest: String(repeating: "a", count: 64))
            ),
            schema: schema
        )
    }

    func advanceToExecuting() async throws -> ResourceCleanupDispatchRecord {
        _ = try await propose()
        _ = try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity, expectedStoreRevision: try await store.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID,
                mutation: .authorize(
                    registrationID: UUID(), instanceID: UUID(), registrationRevision: 1,
                    approvalID: UUID(), approvalDigest: String(repeating: "c", count: 64),
                    proofDigest: String(repeating: "b", count: 64)
                )
            ), schema: schema
        )
        _ = try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity, expectedStoreRevision: try await store.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID, mutation: .reserve
            ), schema: schema
        )
        return try await store.transitionCleanupDispatch(
            ResourceCleanupStoreRequest(
                identity: identity, expectedStoreRevision: try await store.recoveryStoreRevision(schema: schema),
                recoverySessionID: sessionID, mutation: .beginDispatch
            ), schema: schema
        )
    }

    func commitUnrelatedOwnerWrite(revision: UInt64) async throws -> StoreRevision {
        let state = try M17DatabaseMaintenanceState(
            scope: scope,
            ownerRevision: M17OwnerStateRevision(rawValue: revision),
            recreateDatabaseOnNextStart: nil
        )
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        let expected = try await store.revision(for: scope, generations: ContextGenerations())
        let plan = try OwnerMutationPlan(
            id: operation.operationID.rawValue,
            owner: .persistenceSecurity,
            operation: operation,
            scope: scope,
            generations: ContextGenerations(),
            deadline: deadline,
            mutations: [.upsert(.m17DatabaseMaintenance(state))]
        )
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
        return try await store.recoveryStoreRevision(schema: schema)
    }
}

private struct P18FunctionalCleanupFixture {
    let root: URL
    let storeRoot: URL
    let installation: InstallationID
    let schema: StoreSchema
    let scope: Scope
    let partition: RecoveryPartition
    let identity: ResourceCleanupIdentity
    let store: PrivateStore
    let recovery: ResourceRecoveryStore
    let ownerPort: P18ApprovingOwnerPort
    let ownerRegistration: RecoveryOwnerAuthorityRegistration
    let keychain: P18VaultKeychain?
    let vault: ScopedVault?
    let protectedFiles: ProtectedFileStore?
    let protectedFileRoot: URL
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))

    static func openVault(
        enableIsolatedDispatch: Bool,
        deleteBehavior: P18VaultKeychain.DeleteBehavior = .succeeds
    ) async throws -> Self {
        let root = try makeRoot()
        let storeRoot = root.appendingPathComponent("PrivateStore", isDirectory: true)
        let installation = InstallationID(rawValue: UUID())
        let scope = try Scope(installationID: installation)
        let operation = p18Operation()
        let keychain = P18VaultKeychain(deleteBehavior: deleteBehavior)
        let clock = BSTPST0018Clock()
        let backupDigest = try SHA256Digest(bytes: Data(repeating: 0x18, count: 32))
        let backupID = BackupID(
            recordID: BackupRecordID(rawValue: UUID()),
            manifestDigest: BackupManifestDigest(digest: backupDigest)
        )
        let vault = try ScopedVault(
            keychain: keychain,
            clock: clock,
            inputAccess: P18VaultInputAccess(backupID: backupID),
            referenceAuthority: P18VaultReferenceAuthority(backupID: backupID)
        )
        let authorization = try VaultScope(
            owner: .backup, operation: operation, scope: scope,
            generations: ContextGenerations(), allowedActions: [.store],
            allowedPurposes: [.backup], deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        )
        let input = SecretInput(
            id: UUID(), issuer: .backup, intendedConsumer: .backup, purpose: .backup,
            operation: operation, scope: scope, generations: ContextGenerations(),
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        )
        let vaultReceipt = try await vault.vault(
            .store(input, protectionClass: .backupMaterial), authorization: authorization
        )
        guard case .stored(let secret) = vaultReceipt.outcome else { throw P18FixtureError.storeUnavailable }
        let partition = try RecoveryPartition(family: .backupState, scope: scope, storage: .vault)
        let metadata = try await vault.recoveryMetadataInventoryPage(
            partition: partition, registeredBindings: [], afterAccount: nil,
            limit: RecoveryInventoryPage<RecoveryStorageEntry>.capacity
        )
        guard let resource = metadata.entries.first(where: { $0.resource.key.id == secret.id })?.resource else {
            throw P18FixtureError.storeUnavailable
        }
        return try await build(
            root: root, storeRoot: storeRoot, installation: installation, scope: scope,
            partition: partition, resource: resource, vault: vault, protectedFiles: nil,
            keychain: keychain, enableIsolatedDispatch: enableIsolatedDispatch,
            cleanupOperation: p18Operation(), ownerOperation: operation
        )
    }

    static func openProtectedFile(
        enableIsolatedDispatch: Bool,
        fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil,
        monotonicClock: any MonotonicClock = BSTPST0018Clock()
    ) async throws -> Self {
        let root = try makeRoot()
        let storeRoot = root.appendingPathComponent("PrivateStore", isDirectory: true)
        let installation = InstallationID(rawValue: UUID())
        let scope = try Scope(installationID: installation, accountID: AccountID(rawValue: UUID()))
        let cleanupOperation = p18Operation()
        let creationOperation = p18Operation()
        let rootID = UUID()
        let partition = try RecoveryPartition(
            family: .backupState, scope: scope, storage: .files(rootID: rootID)
        )
        let bytes = Data("p18-protected-content".utf8)
        let contentID = UUID()
        let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let content = try BackupContentReference(id: contentID, byteCount: UInt64(bytes.count), digest: digest)
        let clock = monotonicClock
        let lexicalFileRoot = root.appendingPathComponent("ProtectedFiles", isDirectory: true)
        let lexicalPath = lexicalFileRoot.standardizedFileURL.path
        let physicalFileRoot = URL(
            fileURLWithPath: lexicalPath.hasPrefix("/var/") ? "/private" + lexicalPath : lexicalPath,
            isDirectory: true
        )
        let protectedFiles = ProtectedFileStore(
            rootURL: physicalFileRoot,
            installationID: installation, sourceAccess: P18FileSourceAccess(contentID: contentID, bytes: bytes),
            clock: clock, maximumBytes: 4_096, fault: fault
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        let fileScope = try FileScope(
            rootID: rootID, owner: .backup, operation: creationOperation, scope: scope,
            generations: ContextGenerations(), allowedActions: [.write, .rename, .delete], deadline: deadline
        )
        let stage = try ProtectedFileStage(
            id: UUID(), source: .backup(content), operation: creationOperation, scope: scope,
            generations: ContextGenerations(), digest: digest, byteCount: UInt64(bytes.count), deadline: deadline
        )
        let stagedReceipt = try await protectedFiles.files(.stage(stage), authorization: fileScope)
        guard case .staged(let stagedFile) = stagedReceipt.outcome else { throw P18FixtureError.storeUnavailable }
        let promotedReceipt = try await protectedFiles.files(
            .promote(stagedFile, expectedRevision: stagedFile.revision), authorization: fileScope
        )
        guard case .promoted(let protectedFile) = promotedReceipt.outcome else {
            throw P18FixtureError.storeUnavailable
        }
        let resource = try RecoveryResource(partition: partition, reference: .file(protectedFile))
        #if os(macOS)
        try await p18AwaitStableFixture(under: physicalFileRoot)
        #endif
        let fixture = try await build(
            root: root, storeRoot: storeRoot, installation: installation, scope: scope,
            partition: partition, resource: resource, vault: nil, protectedFiles: protectedFiles,
            keychain: nil, enableIsolatedDispatch: enableIsolatedDispatch,
            cleanupOperation: cleanupOperation, ownerOperation: creationOperation,
            protectedFileRoot: physicalFileRoot
        )
        return fixture
    }

    private static func build(
        root: URL,
        storeRoot: URL,
        installation: InstallationID,
        scope: Scope,
        partition: RecoveryPartition,
        resource: RecoveryResource,
        vault: ScopedVault?,
        protectedFiles: ProtectedFileStore?,
        keychain: P18VaultKeychain?,
        enableIsolatedDispatch: Bool,
        cleanupOperation: OperationIdentity,
        ownerOperation: OperationIdentity,
        protectedFileRoot: URL? = nil
    ) async throws -> Self {
        let schema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.cleanupWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        let store = PrivateStore(rootURL: storeRoot, installationID: installation, clock: BSTPST0018Clock())
        let readiness = try await store.open(schema)
        guard case .ready = readiness else {
            throw P18FixtureError.storeReadiness(String(describing: readiness))
        }
        let recovery = try ResourceRecoveryStore(
            store: store, schema: schema, clock: BSTPST0018Clock(), vault: vault, protectedFiles: protectedFiles
        )

        // Persist the exact resource binding through the journal writer. Inventory must not
        // infer a current generation from an unbound Vault or protected-file object.
        let context = try FrozenContext(
            operationID: ownerOperation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground
        )
        guard let ownerRequestID = ownerOperation.requestID else {
            throw P18FixtureError.storeUnavailable
        }
        let plan = try OperationPlan(
            kind: .backup,
            context: context,
            requestID: ownerRequestID,
            version: OperationPlanVersion(
                revision: 1,
                digest: try SHA256Digest(bytes: Data(repeating: 0x18, count: 32))
            ),
            deadline: deadline
        )
        let initial = try OperationSnapshot(plan: plan, attemptID: ownerOperation.attemptID)
        let journal = OperationJournalStore(store: store, schema: schema)
        _ = try await journal.journal(
            .admit(plan: plan, initialSnapshot: initial),
            owner: .backups,
            recovery: try JournalRecoveryMetadata(operationResources: .replace([resource]))
        )
        let holdIdentity = OperationIdentity(operationID: plan.operationID, attemptID: initial.attemptID)
        let ownerRevision = try await store.revision(for: scope, generations: ContextGenerations())
        let ownerReference = try RecoveryOwnerReference(
            resource: resource, holder: .backups, source: .staged(holdIdentity), committedRevision: ownerRevision
        )
        let ownerPort = P18ApprovingOwnerPort(reference: ownerReference)
        let registrationID = UUID()
        let registration = try RecoveryOwnerAuthorityRegistration(
            id: registrationID, instanceID: UUID(), owner: .backup, families: [.backupState],
            scopes: [scope], partitions: [partition], operations: [.cleanup, .holdResolution],
            registrationRevision: 1, port: ownerPort
        )
        if enableIsolatedDispatch { try await recovery.enableIsolatedCleanupDispatchForValidation() }
        try await recovery.registerOwnerAuthority(registration)
        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [registrationID])

        // Retire this one journal hold through the registered owner's durable approval
        // boundary before the cleanup discovery session. This leaves an exact binding for
        // physical inventory while preserving the original operation history.
        let holdView = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: installation, deadline: deadline)
        )
        let holdRequest = try RecoveryHoldResolutionRequest(
            owner: .backup,
            resource: resource,
            subject: .operation(holdIdentity),
            expectedStoreRevision: holdView.revision,
            resolutionAttemptID: UUID()
        )
        let holdApproval = try RecoveryHoldResolutionApproval(request: holdRequest, approvingOwner: .backup)
        let holdReceipt = try await recovery.resolveHold(holdApproval)
        XCTAssertFalse(holdReceipt.alreadyResolved)
        await recovery.endRecovery(holdView)
        let identity = try ResourceCleanupIdentity(resource: resource, operation: cleanupOperation)
        return Self(
            root: root, storeRoot: storeRoot, installation: installation, schema: schema,
            scope: scope, partition: partition, identity: identity, store: store, recovery: recovery,
            ownerPort: ownerPort, ownerRegistration: registration, keychain: keychain, vault: vault,
            protectedFiles: protectedFiles, protectedFileRoot: protectedFileRoot ?? root
        )
    }

    func proposeAndAuthorize() async throws -> (ResourceRecoveryView, ResourceCleanupAuthorization) {
        let view = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: installation, deadline: deadline)
        )
        let partitionQuery = try RecoveryInventoryQuery(view: view, target: .partitions)
        let partitions = try await recovery.partitions(RecoveryInventoryRequest(query: partitionQuery))
        let partitionAttestation = try p18TerminalAttestation(partitions, label: "partition")
        guard partitions.entries == [partition] else { throw P18FixtureError.incompleteInventory("partition entries") }

        let ownerQuery = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let ownerPage = try await ownerPort.inventory(RecoveryInventoryRequest(query: ownerQuery))
        let ownerAttestation = try p18TerminalAttestation(ownerPage, label: "owner")

        let journalQuery = try RecoveryInventoryQuery(view: view, target: .journal(partition))
        let journal = try await recovery.journalInventory(RecoveryInventoryRequest(query: journalQuery))
        let journalAttestation = try p18TerminalAttestation(journal, label: "journal")

        let outboxQuery = try RecoveryInventoryQuery(view: view, target: .outbox(partition))
        let outbox = try await recovery.outboxEntries(RecoveryInventoryRequest(query: outboxQuery))
        let outboxAttestation = try p18TerminalAttestation(outbox, label: "outbox")

        let storageQuery = try RecoveryInventoryQuery(view: view, target: .storage(partition))
        let storage = try await recovery.storageInventory(RecoveryInventoryRequest(query: storageQuery))
        let storageAttestation = try p18TerminalAttestation(storage, label: "storage")
        guard let candidate = storage.entries.first, storage.entries.count == 1,
              candidate.resource == identity.resource,
              candidate.generation == .current, candidate.lease == .unleased else {
            throw P18FixtureError.incompleteInventory("storage candidate")
        }

        let proposal = try ResourceCleanupProposal(
            identity: identity, view: view, candidate: candidate,
            attestations: [partitionAttestation, ownerAttestation, journalAttestation,
                           outboxAttestation, storageAttestation]
        )
        let proposed = try await recovery.proposeCleanup(proposal)
        let authorization = try await recovery.authorizeCleanup(proposal, proposed: proposed, deadline: deadline)
        return (view, authorization)
    }

    func reopenProtectedRecovery(
        fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil,
        enableIsolatedDispatch: Bool = false
    ) async throws -> (PrivateStore, ResourceRecoveryStore) {
        let reopenedStore = PrivateStore(
            rootURL: storeRoot, installationID: installation, clock: BSTPST0018Clock()
        )
        guard case .ready = try await reopenedStore.open(schema) else {
            throw P18FixtureError.storeUnavailable
        }
        let reopenedFiles = ProtectedFileStore(
            rootURL: protectedFileRoot, installationID: installation,
            clock: BSTPST0018Clock(), maximumBytes: 4_096, fault: fault
        )
        let reopenedRecovery = try ResourceRecoveryStore(
            store: reopenedStore, schema: schema, clock: BSTPST0018Clock(), protectedFiles: reopenedFiles
        )
        if enableIsolatedDispatch {
            try await reopenedRecovery.enableIsolatedCleanupDispatchForValidation()
        }
        try await reopenedRecovery.registerOwnerAuthority(ownerRegistration)
        try await reopenedRecovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [ownerRegistration.id])
        return (reopenedStore, reopenedRecovery)
    }

    private static func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0018-functional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func p18Operation() -> OperationIdentity {
        OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
    }
}

private struct P18FilesystemSnapshotEntry: Equatable {
    let relativePath: String
    let type: String
    let size: Int
    let permissions: Int
    let modificationTime: TimeInterval
    let changeTime: TimeInterval
    let fileFlags: UInt32
    let device: Int
    let inode: Int
    let contentDigest: String?
    let extendedAttributesDigest: String
    let linkDestination: String?
}

private struct P18StagedFileFixture {
    let root: URL
    let store: ProtectedFileStore
    let file: ProtectedFileReference
    let authorization: FileScope
    let deadline: MonotonicDeadline
}

private final class P18EpochSuspensionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private var armed = false
    private var blockedReadCount = 0

    var blockedReads: Int {
        lock.lock()
        defer { lock.unlock() }
        return blockedReadCount
    }

    func arm() {
        lock.lock()
        armed = true
        lock.unlock()
    }

    func waitUntilEntered(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func release() {
        released.signal()
    }

    func now() -> MonotonicInstant {
        lock.lock()
        let shouldPause = armed
        if shouldPause {
            armed = false
            blockedReadCount += 1
        }
        lock.unlock()
        if shouldPause {
            entered.signal()
            released.wait()
        }
        return MonotonicInstant(uptimeNanoseconds: 1)
    }
}

private enum P18ExecutionAttemptResult: Equatable, Sendable {
    case accepted
    case failed(FailureCode)
}

private final class P18ExecutionAttemptProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let completed = DispatchSemaphore(value: 0)
    private var storedResult: P18ExecutionAttemptResult?

    var result: P18ExecutionAttemptResult? {
        lock.lock()
        defer { lock.unlock() }
        return storedResult
    }

    func complete(_ result: P18ExecutionAttemptResult) {
        lock.lock()
        storedResult = result
        lock.unlock()
        completed.signal()
    }

    func waitUntilComplete(timeout: TimeInterval) -> Bool {
        completed.wait(timeout: .now() + timeout) == .success
    }
}

#if os(macOS)
private func p18AwaitStableFixture(under root: URL) async throws {
    // macOS may update directory change times several seconds after backup exclusion
    // reads back as applied. Delays over ten seconds outlasted the previous eight-second
    // quiet period. Settle only during setup. Every post-operation comparison stays exact.
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(40)
    let quietPeriod: Duration = .seconds(15)
    var previous = try p18FilesystemSnapshot(under: root)
    var stableSince = clock.now
    while clock.now < deadline {
        try await clock.sleep(for: .milliseconds(200))
        let current = try p18FilesystemSnapshot(under: root)
        let observedAt = clock.now
        if current != previous {
            previous = current
            stableSince = observedAt
        } else if observedAt - stableSince >= quietPeriod {
            return
        }
    }
    throw POSIXError(.ETIMEDOUT)
}
#endif

private func p18FilesystemSnapshot(under root: URL) throws -> [P18FilesystemSnapshotEntry] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    let enumerator = try XCTUnwrap(
        FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [])
    )
    var entries: [P18FilesystemSnapshotEntry] = []
    for case let url as URL in enumerator {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let type = try XCTUnwrap(attributes[.type] as? FileAttributeType)
        let contentDigest: String?
        if type == .typeRegular {
            let bytes = try Data(contentsOf: url)
            contentDigest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } else {
            contentDigest = nil
        }
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let modificationDate = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let linkDestination = type == .typeSymbolicLink
            ? try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            : nil
        let extendedAttributesDigest = try p18ExtendedAttributesDigest(atPath: url.path)
        entries.append(P18FilesystemSnapshotEntry(
            relativePath: String(url.path.dropFirst(root.path.count + 1)),
            type: type.rawValue,
            size: (attributes[.size] as? NSNumber)?.intValue ?? -1,
            permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1,
            modificationTime: modificationDate.timeIntervalSince1970,
            changeTime: TimeInterval(metadata.st_ctimespec.tv_sec) + TimeInterval(metadata.st_ctimespec.tv_nsec) / 1_000_000_000,
            fileFlags: metadata.st_flags,
            device: (attributes[.systemNumber] as? NSNumber)?.intValue ?? -1,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.intValue ?? -1,
            contentDigest: contentDigest,
            extendedAttributesDigest: extendedAttributesDigest,
            linkDestination: linkDestination
        ))
    }
    return entries.sorted { $0.relativePath < $1.relativePath }
}

private func p18MakeStagedFileFixture() async throws -> P18StagedFileFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("BSTPST0018-staged-descriptor-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let installation = InstallationID(rawValue: UUID())
    let scope = try Scope(installationID: installation, accountID: AccountID(rawValue: UUID()))
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: UUID()),
        attemptID: AttemptID(rawValue: UUID()),
        requestID: RequestID(rawValue: UUID())
    )
    let rootID = UUID()
    let bytes = Data("p18-staged-binding-descriptor-fixture".utf8)
    let contentID = UUID()
    let digest = try SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
    let content = try BackupContentReference(id: contentID, byteCount: UInt64(bytes.count), digest: digest)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
    let lexicalFileRoot = root.appendingPathComponent("ProtectedFiles", isDirectory: true)
    let lexicalPath = lexicalFileRoot.standardizedFileURL.path
    let physicalFileRoot = URL(
        fileURLWithPath: lexicalPath.hasPrefix("/var/") ? "/private" + lexicalPath : lexicalPath,
        isDirectory: true
    )
    let authorization = try FileScope(
        rootID: rootID, owner: .backup, operation: operation, scope: scope,
        generations: ContextGenerations(), allowedActions: [.write, .rename, .read, .delete], deadline: deadline
    )
    let store = ProtectedFileStore(
        rootURL: physicalFileRoot,
        installationID: installation,
        sourceAccess: P18FileSourceAccess(contentID: contentID, bytes: bytes),
        clock: BSTPST0018Clock(), maximumBytes: 4_096
    )
    let stage = try ProtectedFileStage(
        id: UUID(), source: .backup(content), operation: operation, scope: scope,
        generations: ContextGenerations(), digest: digest, byteCount: UInt64(bytes.count), deadline: deadline
    )
    let receipt = try await store.files(.stage(stage), authorization: authorization)
    guard case .staged(let file) = receipt.outcome else { throw P18FixtureError.storeUnavailable }
    return P18StagedFileFixture(
        root: physicalFileRoot,
        store: store, file: file, authorization: authorization, deadline: deadline
    )
}

private func p18Directory(named name: String, under root: URL) throws -> URL {
    let enumerator = try XCTUnwrap(
        FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [])
    )
    guard let directory = enumerator.compactMap({ $0 as? URL }).first(where: { $0.lastPathComponent == name }) else {
        throw P18FixtureError.storeUnavailable
    }
    return directory
}

/// Counts only descriptors resolving to the unique paths in one isolated test fixture.
/// This avoids comparing a process-wide descriptor total that unrelated tests can perturb.
private func p18OpenDescriptorPaths(matching rawPaths: [String]) -> [String] {
    let expected = Set(rawPaths.compactMap(p18CanonicalFilesystemPath))
    let limit = Int(getdtablesize())
    guard limit > 0 else { return [] }
    var found: [String] = []
    for descriptor in 0..<limit {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBufferPointer { pointer -> Int32 in
            guard let baseAddress = pointer.baseAddress else { return -1 }
            return fcntl(Int32(descriptor), F_GETPATH, baseAddress)
        }
        guard result == 0, let terminator = buffer.firstIndex(of: 0) else { continue }
        let path = String(decoding: buffer[..<terminator].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if let canonicalPath = p18CanonicalFilesystemPath(path), expected.contains(canonicalPath) {
            found.append(canonicalPath)
        }
    }
    return found.sorted()
}

private func p18CanonicalFilesystemPath(_ path: String) -> String? {
    var resolved = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    let result = resolved.withUnsafeMutableBufferPointer { buffer -> UnsafeMutablePointer<CChar>? in
        guard let baseAddress = buffer.baseAddress else { return nil }
        return path.withCString { realpath($0, baseAddress) }
    }
    guard result != nil, let terminator = resolved.firstIndex(of: 0) else { return nil }
    return String(decoding: resolved[..<terminator].map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func p18ExtendedAttributesDigest(atPath path: String) throws -> String {
    let option = XATTR_NOFOLLOW
    let required = path.withCString { listxattr($0, nil, 0, option) }
    guard required >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    if required == 0 { return "empty" }
    var names = [CChar](repeating: 0, count: required)
    let actual = names.withUnsafeMutableBufferPointer { buffer in
        path.withCString { listxattr($0, buffer.baseAddress, buffer.count, option) }
    }
    guard actual >= 0, actual <= names.count else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    var payload = Data()
    var cursor = 0
    while cursor < actual {
        guard let terminator = names[cursor..<actual].firstIndex(of: 0), terminator > cursor else {
            throw POSIXError(.EIO)
        }
        let name = String(decoding: names[cursor..<terminator].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let valueSize = path.withCString { pathPointer in
            name.withCString { namePointer in getxattr(pathPointer, namePointer, nil, 0, 0, option) }
        }
        guard valueSize >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var value = [UInt8](repeating: 0, count: valueSize)
        let valueCount = value.withUnsafeMutableBytes { bytes in
            path.withCString { pathPointer in
                name.withCString { namePointer in
                    getxattr(pathPointer, namePointer, bytes.baseAddress, bytes.count, 0, option)
                }
            }
        }
        guard valueCount == valueSize else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        payload.append(contentsOf: name.utf8)
        payload.append(0)
        payload.append(contentsOf: value)
        cursor = terminator + 1
    }
    return SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
}

private final class P18ProtectedFileFaultProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let failOnInvocation: Int?
    private let suspendsOnFailure: Bool
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private var armed: Bool
    private var matchingCalls = 0

    init(armed: Bool = true, failOnInvocation: Int? = 1, suspendsOnFailure: Bool = false) {
        self.armed = armed
        self.failOnInvocation = failOnInvocation
        self.suspendsOnFailure = suspendsOnFailure
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return matchingCalls
    }

    func arm() {
        lock.lock()
        armed = true
        matchingCalls = 0
        lock.unlock()
    }

    func waitUntilFailure(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func releaseFailure() {
        released.signal()
    }

    func failure(for point: ProtectedFileFaultPoint, at expected: ProtectedFileFaultPoint, code: Int32) -> Int32? {
        guard Self.matches(point, expected) else { return nil }
        lock.lock()
        guard armed else {
            lock.unlock()
            return nil
        }
        matchingCalls += 1
        let shouldFail = matchingCalls == failOnInvocation
        lock.unlock()
        if shouldFail, suspendsOnFailure {
            entered.signal()
            released.wait()
        }
        return shouldFail ? code : nil
    }

    private static func matches(_ point: ProtectedFileFaultPoint, _ expected: ProtectedFileFaultPoint) -> Bool {
        switch (point, expected) {
        case (.unlink, .unlink), (.write, .write), (.readback, .readback), (.remove, .remove):
            true
        default:
            false
        }
    }
}

private final class P18ProtectedFileBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    private var armed = false
    private var suspended = false
    private var calls = 0

    var suspensionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return suspended ? 1 : 0
    }

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func arm() {
        lock.lock()
        armed = true
        suspended = false
        calls = 0
        lock.unlock()
    }

    func waitUntilSuspended(timeout: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeout) == .success
    }

    func release() {
        released.signal()
    }

    func suspendOnce() {
        lock.lock()
        calls += 1
        guard armed, !suspended else {
            lock.unlock()
            return
        }
        suspended = true
        lock.unlock()
        entered.signal()
        released.wait()
    }
}

private final class P18ProtectedFileInvocationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func record() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

private actor P18ApprovingOwnerPort: ResourceOwnerRecoveryPort {
    nonisolated let owner: ProtectedValueOwner = .backup
    private let reference: RecoveryOwnerReference
    private var retired = false
    private var inventoryRevision: UInt64 = 1

    init(reference: RecoveryOwnerReference) {
        self.reference = reference
    }

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner = request.query.target else {
            throw P18FixtureError.incompleteInventory("owner query")
        }
        let entries = retired ? [] : [reference]
        let terminal = RecoveryInventoryAttestation(
            id: UUID(), query: request.query, inventoryRevision: inventoryRevision,
            scannedCount: UInt64(entries.count)
        )
        return try RecoveryInventoryPage(request: request, entries: entries, end: .complete(terminal))
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        guard request.owner == owner, request.resource == reference.resource,
              case .operation(let operation) = request.subject,
              case .staged(let ownerOperation) = reference.source,
              operation == ownerOperation, !retired else {
            throw P18FixtureError.storeUnavailable
        }
        // The owner confirms retirement of this exact hold. If the private-store CAS fails,
        // the conservative result is an extra retained binding, never premature cleanup.
        retired = true
        inventoryRevision = 2
        return try RecoveryHoldResolutionApproval(request: request, approvingOwner: owner)
    }

    func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        guard retired, proposal.identity.resource == reference.resource else { return .declined }
        let approval = try ResourceCleanupOwnerApproval(
            approvalID: UUID(), proposal: proposal, proposedReceipt: proposed,
            ownerAuthorityRevision: 1, evidenceDigest: String(repeating: "9", count: 64),
            deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1)
        )
        return .approved(approval)
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw P18FixtureError.storeUnavailable
    }
}

private struct P18VaultInputAccess: VaultSecretInputAccess {
    let backupID: BackupID

    func withSecretInput(
        _ input: SecretInput,
        authorization: VaultScope,
        at now: MonotonicInstant,
        using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
    ) throws {
        try Data([0x50, 0x18, 0xA5]).withUnsafeBytes {
            try body($0, VaultInputBinding(issuer: input.issuer, namespace: .backup(backupID)))
        }
    }
}

private struct P18VaultReferenceAuthority: VaultReferenceAuthority {
    let backupID: BackupID

    func expectedNamespaceBinding(
        for authorization: VaultScope,
        reference: SecretRef
    ) throws -> VaultNamespaceBinding? {
        guard authorization.owner == .backup,
              authorization.scope == reference.scope,
              authorization.generations == reference.generations,
              reference.owner == .backup,
              reference.purpose == .backup,
              reference.protectionClass == .backupMaterial else {
            throw P18FixtureError.storeUnavailable
        }
        return .backup(backupID)
    }
}

private struct P18FileSourceAccess: ProtectedFileSourceAccess {
    let contentID: UUID
    let bytes: Data

    func withProtectedFileSource(
        _ source: ProtectedFileSource,
        authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        guard case .backup(let content) = source,
              content.id == contentID, content.byteCount == UInt64(bytes.count),
              authorization.owner == .backup else { throw P18FixtureError.storeUnavailable }
        try bytes.withUnsafeBytes(body)
    }
}

private struct P18VaultStoredItem {
    let metadata: Data
    let secret: Data
    let attributes: ScopedVaultKeychainAttributes
}

private actor P18BackendEntryProbe {
    private(set) var entryCount = 0

    func recordEntry() {
        entryCount += 1
    }
}

private final class P18VaultKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    enum DeleteBehavior: Equatable, Sendable {
        case succeeds
        case retainThenReportSuccess
        case removeThenReportFailure
        case revokeProtectionThenRemove
    }

    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.example.bystore.pst0018")
    private let deleteBehavior: DeleteBehavior
    private let lock = NSLock()
    private var records: [String: P18VaultStoredItem] = [:]
    private var revision: UInt64 = 1
    private var currentProtectionEpoch: UInt64 = 1
    private var secretReads = 0
    private var copies = 0
    private var deletions = 0

    init(deleteBehavior: DeleteBehavior = .succeeds) {
        self.deleteBehavior = deleteBehavior
    }

    var itemCount: Int { lock.withLock { records.count } }
    var secretReadCount: Int { lock.withLock { secretReads } }
    var copyCount: Int { lock.withLock { copies } }
    var deleteCount: Int { lock.withLock { deletions } }
    var protectionEpoch: UInt64 { lock.withLock { currentProtectionEpoch } }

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
            records[account] = P18VaultStoredItem(
                metadata: metadata, secret: Data(bytes: baseAddress, count: secret.count), attributes: attributes
            )
            revision += 1
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            copies += 1
            if includeSecret { secretReads += 1 }
            guard let item = records[account] else { return .failure(errSecItemNotFound) }
            return .success(ScopedVaultKeychainRecord(
                metadata: item.metadata, secret: includeSecret ? item.secret : nil, attributes: item.attributes
            ))
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock {
            deletions += 1
            guard records[account] != nil else { return errSecItemNotFound }
            if deleteBehavior == .retainThenReportSuccess { return errSecSuccess }
            records.removeValue(forKey: account)
            revision += 1
            if deleteBehavior == .revokeProtectionThenRemove {
                currentProtectionEpoch += 1
            }
            return (deleteBehavior == .succeeds || deleteBehavior == .revokeProtectionThenRemove)
                ? errSecSuccess : errSecIO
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

private func p18TerminalAttestation<Entry: Hashable & Sendable>(
    _ page: RecoveryInventoryPage<Entry>,
    label: String
) throws -> RecoveryInventoryAttestation {
    switch page.end {
    case .complete(let attestation): return attestation
    case .next: throw P18FixtureError.incompleteInventory("\(label):next")
    case .incomplete(let issue): throw P18FixtureError.incompleteInventory("\(label):\(issue.rawValue)")
    }
}

private enum P18FixtureError: Error {
    case storeUnavailable
    case storeReadiness(String)
    case incompleteInventory(String)
}
