import ByStoreDomain
@testable import ByStoreInfrastructure
import CryptoKit
import Darwin
import Foundation
import XCTest

final class BSTPST0003Tests: XCTestCase {
    func testReadOnlyRecoveryInventoryPreservesAbandonedStage() async throws {
        let fixture = try Fixture()
        var writer: ProtectedFileStore? = fixture.makeStore()
        let stage = try fixture.stage(Data("stage-must-remain".utf8))
        let receipt = try await writer!.files(
            .stage(stage), authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        writer = nil

        let physicalRoot = fixture.rootURL
            .appendingPathComponent("i-\(fixture.installationID.rawValue.uuidString.lowercased())")
            .appendingPathComponent(ProtectedValueOwner.backup.rawValue)
        let root = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: physicalRoot, includingPropertiesForKeys: [.isDirectoryKey]
        ).first)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let session = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: staging, includingPropertiesForKeys: [.isDirectoryKey]
        ).first)
        let candidate = session.appendingPathComponent("\(reference.id.uuidString.lowercased()).candidate", isDirectory: true)
        let bytesBefore = try Data(contentsOf: candidate.appendingPathComponent("data"))

        let installationScope = try Scope(installationID: fixture.installationID)
        let revision = try StoreRevision(
            schemaID: StoreSchemaID(rawValue: UUID()), schemaVersion: 1,
            scope: installationScope, generations: ContextGenerations(), value: 1
        )
        let view = try ResourceRecoveryView(
            id: UUID(), revision: revision,
            deadline: MonotonicDeadline(instant: try fixture.clock.now().advanced(byNanoseconds: 1_000_000_000))
        )
        let partition = try RecoveryPartition(
            family: .backupState, scope: fixture.scopeValue, storage: .files(rootID: reference.rootID)
        )
        let query = try RecoveryInventoryQuery(view: view, target: .storage(partition))
        let request = try RecoveryInventoryRequest(query: query)
        let observer = fixture.makeStore()

        let page = try await observer.recoveryStorageInventoryPage(request, registeredBindings: [binding])

        guard case .complete = page.end else { return XCTFail("The exact abandoned stage remains enumerable.") }
        XCTAssertEqual(page.entries.first?.state, .staged)
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), bytesBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))
    }

    func testStagePromoteReadAndRemoveUseExactRevisionsAndPreservePreviousFile() async throws {
        let fixture = try Fixture()
        let renameFault = RenameFaultSwitch()
        let store = fixture.makeStore(fault: { point in
            renameFault.failure(for: point)
        })
        let original = Data("synthetic-original-payload".utf8)
        let first = try fixture.stage(original)
        let staged = try await store.files(.stage(first), authorization: fixture.scope(actions: [.write, .read, .rename, .delete]))
        let firstReference = try XCTUnwrap(staged.stagedReference)
        XCTAssertEqual(firstReference.revision, 1)
        XCTAssertEqual(firstReference.digest, first.digest)
        XCTAssertEqual(firstReference.byteCount, UInt64(original.count))

        let promotedReceipt = try await store.files(
            .promote(firstReference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let promoted = try XCTUnwrap(promotedReceipt.promotedReference)
        XCTAssertEqual(promoted.revision, 2)
        let firstRead = try await fixture.read(promoted, from: store)
        XCTAssertEqual(firstRead, original)

        let replacementBytes = Data("synthetic-replacement".utf8)
        let replacementStage = try fixture.stage(replacementBytes)
        let replacementReceipt = try await store.files(
            .stage(replacementStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let replacement = try XCTUnwrap(replacementReceipt.stagedReference)
        renameFault.failNextRename()
        do {
            _ = try await store.files(
                .promote(replacement, expectedRevision: 1),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("An injected rename failure must not report promotion.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        let preservedRead = try await fixture.read(promoted, from: store)
        XCTAssertEqual(preservedRead, original)

        let removed = try await store.files(
            .remove(promoted, expectedRevision: 2),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        guard case .removed(let removedReference) = removed.outcome else {
            return XCTFail("The exact committed revision should be removed.")
        }
        XCTAssertEqual(removedReference, promoted)
        let duplicateRemoval = try await store.files(
            .remove(promoted, expectedRevision: 2),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        guard case .removed = duplicateRemoval.outcome else {
            return XCTFail("A matching persisted tombstone should reconcile the repeated removal.")
        }
    }

    func testWriterFailureLeavesNoCommittedCandidateAndReturnsTypedRedactedFailure() async throws {
        let injectedFailures: [(String, ProtectedFileFaultPoint, Int32)] = [
            ("directory-creation", .directoryCreation, EIO),
            ("file-open", .fileOpen, EIO),
            ("disk-full", .write, ENOSPC),
            ("partial-write", .partialWrite, ENOSPC),
            ("file-sync", .fileSync, EIO),
            ("descriptor-close", .descriptorClose, EIO)
        ]
        for (name, point, code) in injectedFailures {
            let fixture = try Fixture()
            let payload = Data("synthetic-failure-\(name)".utf8)
            let stage = try fixture.stage(payload)
            let fault = FaultSwitch()
            fault.arm(point, code: code)
            let store = fixture.makeStore(fault: { fault.consume($0) })
            do {
                _ = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
                XCTFail("Injected \(name) failure must reject the candidate.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .backendFailure, name)
                XCTAssertEqual(failure.effectCertainty, .unavailable, name)
                XCTAssertFalse(String(describing: failure).contains(String(decoding: payload, as: UTF8.self)), name)
                XCTAssertFalse(String(reflecting: failure).contains(String(decoding: payload, as: UTF8.self)), name)
            }
            XCTAssertTrue(try fixture.candidateDirectories().isEmpty, name)
        }
    }

    func testCandidateIdentifierCollisionCannotReplaceExistingPayload() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let identifier = UUID()
        let firstPayload = Data("first-candidate".utf8)
        let firstStage = try fixture.stage(firstPayload, id: identifier)
        let firstReceipt = try await store.files(
            .stage(firstStage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let first = try XCTUnwrap(firstReceipt.stagedReference)
        let conflictingStage = try fixture.stage(Data("conflicting-candidate".utf8), id: identifier)
        do {
            _ = try await store.files(
                .stage(conflictingStage),
                authorization: fixture.scope(actions: [.write, .read, .delete])
            )
            XCTFail("An identifier collision with different immutable content must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let retained = try await fixture.read(first, from: store)
        XCTAssertEqual(retained, firstPayload)
        XCTAssertEqual(try fixture.candidateDirectories().count, 1)
    }

    func testEEXISTReconciliationAcceptsOnlyTheExactExistingPayload() async throws {
        let fixture = try Fixture()
        let payload = Data("same-content-reconcile".utf8)
        let (store, reference, race, _) = try await prepareEEXISTRace(fixture, payload: payload)
        race.arm()

        let repeated = try fixture.stage(payload, id: reference.id)
        let receipt = try await store.files(
            .stage(repeated),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertEqual(receipt.stagedReference, reference)
        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: race.parkedURL.path))
    }

    func testEEXISTReconciliationRejectsModifiedSameSizeContentAndPreservesCandidate() async throws {
        let fixture = try Fixture()
        let payload = Data("expected-payload-bytes".utf8)
        let (store, reference, race, _) = try await prepareEEXISTRace(fixture, payload: payload)
        let tampered = Data(repeating: 0x58, count: payload.count)
        try tampered.write(to: race.parkedURL.appendingPathComponent("data"), options: .atomic)
        race.arm()

        do {
            _ = try await store.files(
                .stage(try fixture.stage(payload, id: reference.id)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("Matching binding metadata must not bless modified candidate bytes.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), tampered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: race.parkedURL.path))
    }

    func testEEXISTReconciliationRejectsIncorrectSizeAndDigest() async throws {
        for (payload, altered) in [
            (Data("right-size-digest".utf8), Data("short".utf8)),
            (Data("same-size-content".utf8), Data(repeating: 0x31, count: Data("same-size-content".utf8).count))
        ] {
            let fixture = try Fixture()
            let (store, reference, race, _) = try await prepareEEXISTRace(fixture, payload: payload)
            try altered.write(to: race.parkedURL.appendingPathComponent("data"), options: .atomic)
            race.arm()
            do {
                _ = try await store.files(
                    .stage(try fixture.stage(payload, id: reference.id)),
                    authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
                )
                XCTFail("A size or digest mismatch must reject EEXIST reconciliation.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), altered)
        }
    }

    func testEEXISTReconciliationRejectsIncompatibleReferenceIdentity() async throws {
        let fixture = try Fixture()
        let original = Data("candidate-original".utf8)
        let (store, reference, race, _) = try await prepareEEXISTRace(fixture, payload: original)
        let incompatible = Data("different-reference".utf8)
        race.arm()

        do {
            _ = try await store.files(
                .stage(try fixture.stage(incompatible, id: reference.id)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A candidate bound to another digest/reference must not be accepted.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), original)
    }

    func testEEXISTReconciliationRejectsUnexpectedHardLinkedData() async throws {
        let fixture = try Fixture()
        let payload = Data("hard-link-reconciliation".utf8)
        let (store, reference, race, _) = try await prepareEEXISTRace(fixture, payload: payload)
        let outside = fixture.rootURL.appendingPathComponent("outside-hard-link-data")
        try payload.write(to: outside)
        let parkedData = race.parkedURL.appendingPathComponent("data")
        try FileManager.default.removeItem(at: parkedData)
        guard link(outside.path, parkedData.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        race.arm()

        do {
            _ = try await store.files(
                .stage(try fixture.stage(payload, id: reference.id)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A hard-linked candidate data object must not be confirmed as staged.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        var outsideInfo = stat()
        XCTAssertEqual(lstat(outside.path, &outsideInfo), 0)
        XCTAssertEqual(outsideInfo.st_nlink, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(fixture.candidateURL(for: reference.id)).path))
    }

    func testEEXISTVerificationFailureDoesNotOverwriteExistingCandidate() async throws {
        let fixture = try Fixture()
        let payload = Data("verification-error-preserves-candidate".utf8)
        let (store, reference, race, injectedFailure) = try await prepareEEXISTRace(fixture, payload: payload)
        injectedFailure.arm(.readback, code: EIO)
        race.arm()

        do {
            _ = try await store.files(
                .stage(try fixture.stage(payload, id: reference.id)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("An incomplete verification must not report a staged receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }

        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        XCTAssertEqual(try Data(contentsOf: candidate.appendingPathComponent("data")), payload)
    }

    func testConcurrentIncompatibleCandidatesSerializeAndPreserveWinner() async throws {
        let fixture = try Fixture()
        let identifier = UUID()
        let leftBytes = Data("concurrent-left-candidate".utf8)
        let rightBytes = Data("concurrent-right-candidate".utf8)
        let leftProbe = RecoveryProbe()
        let rightProbe = RecoveryProbe()
        let left = fixture.makeStore(fault: { leftProbe.observe($0) })
        let right = fixture.makeStore(fault: { rightProbe.observe($0) })
        let leftStage = try fixture.stage(leftBytes, id: identifier)
        let rightStage = try fixture.stage(rightBytes, id: identifier)

        async let leftResult = Self.captureStage(left, leftStage, fixture: fixture)
        async let rightResult = Self.captureStage(right, rightStage, fixture: fixture)
        let results = await [leftResult, rightResult]
        XCTAssertEqual(leftProbe.sessionLockAcquiredCount, 0)
        XCTAssertEqual(rightProbe.sessionLockAcquiredCount, 0)
        let successes = results.compactMap { result -> ProtectedFileReference? in
            guard case .staged(let reference) = result else { return nil }
            return reference
        }
        let failures = results.compactMap { result -> FailureCode? in
            guard case .failed(let code, _) = result else { return nil }
            return code
        }
        XCTAssertEqual(successes.count, 1)
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first, .integrityFailure, "Failure details: \(results)")
        let winningReference = try XCTUnwrap(successes.first)
        let winningBytes = try await fixture.read(winningReference, from: fixture.makeStore())
        XCTAssertTrue(winningBytes == leftBytes || winningBytes == rightBytes)
        XCTAssertEqual(try fixture.candidateDirectories().count, 1)
    }

    func testRejectedEEXISTReconciliationPreservesLastGoodPromotedFile() async throws {
        let fixture = try Fixture()
        let race = CandidateEEXISTRace()
        let store = fixture.makeStore(fault: { race.inject($0) })
        let identifier = UUID()
        let lastGoodBytes = Data("last-good-promoted-payload".utf8)
        let first = try fixture.stage(lastGoodBytes, id: identifier)
        let staged = try await store.files(
            .stage(first),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let firstReference = try XCTUnwrap(staged.stagedReference)
        let promoted = try await store.files(
            .promote(firstReference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promoted.promotedReference)

        let replacementBytes = Data("replacement-candidate-payload".utf8)
        let replacement = try fixture.stage(replacementBytes, id: identifier)
        let replacementReceipt = try await store.files(
            .stage(replacement),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let replacementReference = try XCTUnwrap(replacementReceipt.stagedReference)
        let candidate = try XCTUnwrap(fixture.candidateURL(for: identifier))
        try race.park(candidate)
        try Data(repeating: 0x58, count: replacementBytes.count)
            .write(to: race.parkedURL.appendingPathComponent("data"), options: .atomic)
        race.arm()

        do {
            _ = try await store.files(
                .stage(try fixture.stage(replacementBytes, id: identifier)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A corrupted candidate cannot be confirmed even when last-good exists.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let preservedLastGood = try await fixture.read(lastGood, from: store)
        XCTAssertEqual(preservedLastGood, lastGoodBytes)
        let retainedCandidate = try XCTUnwrap(fixture.candidateURL(for: identifier))
        XCTAssertEqual(
            try Data(contentsOf: retainedCandidate.appendingPathComponent("data")),
            Data(repeating: 0x58, count: replacementBytes.count)
        )
        XCTAssertEqual(replacementReference.id, identifier)
    }

    private func prepareEEXISTRace(
        _ fixture: Fixture,
        payload: Data,
        id: UUID = UUID()
    ) async throws -> (
        store: ProtectedFileStore,
        reference: ProtectedFileReference,
        race: CandidateEEXISTRace,
        injectedFailure: FaultSwitch
    ) {
        let race = CandidateEEXISTRace()
        let injectedFailure = FaultSwitch()
        let store = fixture.makeStore(fault: { point in
            race.inject(point) ?? injectedFailure.consume(point)
        })
        let stage = try fixture.stage(payload, id: id)
        let receipt = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        try race.park(try XCTUnwrap(fixture.candidateURL(for: id)))
        return (store, reference, race, injectedFailure)
    }

    private static func captureStage(
        _ store: ProtectedFileStore,
        _ stage: ProtectedFileStage,
        fixture: Fixture
    ) async -> CandidateStageResult {
        do {
            let receipt = try await store.files(
                .stage(stage),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            guard case .staged(let reference) = receipt.outcome else { return .failed(.invariantViolation, nil) }
            return .staged(reference)
        } catch let failure as Failure {
            return .failed(failure.code, failure.backendCode)
        } catch {
            return .failed(.backendFailure, (error as NSError).code)
        }
    }

    func testProtectionAndBackupPolicyFailuresLeaveNoCandidate() async throws {
        for failingPoint in ["protection", "backup", "protectionVerification", "backupVerification"] {
            let fixture = try Fixture()
            let stage = try fixture.stage(Data("policy-failure-\(failingPoint)".utf8))
            let store = fixture.makeStore(fault: { point in
                switch (failingPoint, point) {
                case ("protection", .protection), ("backup", .backupExclusion): return EIO
                case ("protectionVerification", .protectionVerification),
                     ("backupVerification", .backupExclusionVerification): return EIO
                default: return nil
                }
            })
            do {
                _ = try await store.files(
                    .stage(stage),
                    authorization: fixture.scope(actions: [.write, .read, .delete])
                )
                XCTFail("A failed protection or backup policy operation must abort candidate creation.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .backendFailure)
            }
            XCTAssertTrue(try fixture.candidateDirectories().isEmpty)
        }
    }

    func testDigestMismatchAndCorruptBindingFailClosed() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let source = Data("original-digest".utf8)
        let stage = try fixture.stage(source)
        let staged = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
        let reference = try XCTUnwrap(staged.stagedReference)
        let dataURL = try XCTUnwrap(fixture.dataURL(for: reference.id))
        try Data("modified-digest".utf8).write(to: dataURL, options: .atomic)

        do {
            _ = try await store.files(
                .read(reference, leaseDeadline: fixture.deadline()),
                authorization: fixture.scope(actions: [.write, .read, .delete])
            )
            XCTFail("A modified protected payload must not issue a read lease.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
    }

    func testFinalComponentSymlinkCannotSubstituteProtectedPayload() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let stage = try fixture.stage(Data("symlink-payload".utf8))
        let receipt = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let dataURL = try XCTUnwrap(fixture.dataURL(for: reference.id))
        let outside = fixture.rootURL.appendingPathComponent("outside-payload")
        let outsideBytes = Data("outside-file-is-not-authorized".utf8)
        try outsideBytes.write(to: outside)
        try FileManager.default.removeItem(at: dataURL)
        try FileManager.default.createSymbolicLink(at: dataURL, withDestinationURL: outside)

        do {
            _ = try await store.files(
                .read(reference, leaseDeadline: fixture.deadline()),
                authorization: fixture.scope(actions: [.read, .delete])
            )
            XCTFail("A final-component symlink cannot substitute protected bytes.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertEqual(try Data(contentsOf: outside), outsideBytes)
    }

    func testHardLinkedProtectedDataIsRejected() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let payload = Data("single-link-protected-data".utf8)
        let stage = try fixture.stage(payload)
        let receipt = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let dataURL = try XCTUnwrap(fixture.dataURL(for: reference.id))
        let alias = fixture.rootURL.appendingPathComponent("hard-link-alias")
        try FileManager.default.linkItem(at: dataURL, to: alias)

        do {
            _ = try await store.files(
                .read(reference, leaseDeadline: fixture.deadline()),
                authorization: fixture.scope(actions: [.read])
            )
            XCTFail("Protected payload identity cannot be extended with an unexpected hard link.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertEqual(try Data(contentsOf: alias), payload)
    }

    func testOperationRevisionAndDeleteAuthorityAreValidated() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let stage = try fixture.stage(Data("operation-bound-file".utf8))
        let receipt = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)

        let otherOperation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()))
        do {
            _ = try await store.files(
                .read(reference, leaseDeadline: fixture.deadline()),
                authorization: fixture.scope(operation: otherOperation, actions: [.read])
            )
            XCTFail("A reference cannot be reused by another operation attempt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        do {
            _ = try await store.files(
                .promote(reference, expectedRevision: 2),
                authorization: fixture.scope(actions: [.rename])
            )
            XCTFail("Promotion must compare the exact current revision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        do {
            _ = try await store.files(
                .remove(reference, expectedRevision: 1),
                authorization: fixture.scope(actions: [.read])
            )
            XCTFail("A read-only scope cannot delete a protected file.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        XCTAssertNotNil(try fixture.candidateURL(for: reference.id))
    }

    func testWrongOwnerScopeGenerationAndInstallationAreRejected() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let stage = try fixture.stage(Data("bound-payload".utf8))
        let staged = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
        let reference = try XCTUnwrap(staged.stagedReference)

        let wrongOwner = fixture.scope(owner: .pairing, actions: [.read, .delete])
        do {
            _ = try await store.files(.read(reference, leaseDeadline: fixture.deadline()), authorization: wrongOwner)
            XCTFail("A different owner cannot address a file reference.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let otherScope = fixture.scope(deviceID: DeviceID(UUID()), actions: [.read, .delete])
        do {
            _ = try await store.files(.read(reference, leaseDeadline: fixture.deadline()), authorization: otherScope)
            XCTFail("A different scope cannot reuse the reference.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let changedGeneration = fixture.scope(
            generations: ContextGenerations(account: AccountGeneration(rawValue: 2)),
            actions: [.read, .delete]
        )
        do {
            _ = try await store.files(.read(reference, leaseDeadline: fixture.deadline()), authorization: changedGeneration)
            XCTFail("A different frozen generation cannot reuse the reference.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let otherInstallation = ProtectedFileStore(
            rootURL: fixture.rootURL,
            installationID: InstallationID(UUID()),
            sourceAccess: fixture.sources,
            clock: fixture.clock
        )
        do {
            _ = try await otherInstallation.files(
                .read(reference, leaseDeadline: fixture.deadline()),
                authorization: fixture.scope(actions: [.read, .delete])
            )
            XCTFail("A root cannot be used by another installation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
    }

    func testAncestorSymlinkIsRejectedWithoutTouchingOutsideDirectory() async throws {
        let fixture = try Fixture()
        let outside = fixture.rootURL.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let symlink = fixture.rootURL.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)
        let redirectedBase = symlink.appendingPathComponent("protected-root", isDirectory: true)
        let store = ProtectedFileStore(
            rootURL: redirectedBase,
            installationID: fixture.installationID,
            sourceAccess: fixture.sources,
            clock: fixture.clock
        )
        let stage = try fixture.stage(Data("outside-must-stay-empty".utf8))
        do {
            _ = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
            XCTFail("A symbolic-link ancestor must not be traversed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testReadLeaseIsBoundedSingleUseAndExpiresAtBoundary() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let bytes = Data("borrowed-synthetic-bytes".utf8)
        let stage = try fixture.stage(bytes)
        let staged = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
        let reference = try XCTUnwrap(staged.stagedReference)
        let read = try await store.files(
            .read(reference, leaseDeadline: fixture.deadline(nanoseconds: 60_000_000_000)),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let lease = try XCTUnwrap(read.readLease)
        XCTAssertLessThanOrEqual(
            lease.deadline.instant.uptimeNanoseconds,
            fixture.clock.now().uptimeNanoseconds + ProtectedFileStore.maximumLeaseDurationNanoseconds
        )
        var received = Data()
        try await store.withBorrowedFile(lease, authorization: fixture.scope(actions: [.write, .read, .delete])) { raw in
            received = Data(bytes: raw.baseAddress!, count: raw.count)
        }
        XCTAssertEqual(received, bytes)
        do {
            try await store.withBorrowedFile(lease, authorization: fixture.scope(actions: [.write, .read, .delete])) { _ in
                XCTFail("Read leases are one-claim.")
            }
            XCTFail("A consumed lease must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let second = try await store.files(
            .read(reference, leaseDeadline: fixture.deadline(nanoseconds: 1_000_000)),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let expiring = try XCTUnwrap(second.readLease)
        fixture.clock.advance(by: 1_000_000)
        do {
            try await store.withBorrowedFile(expiring, authorization: fixture.scope(actions: [.write, .read, .delete])) { _ in
                XCTFail("An expired lease cannot lend bytes.")
            }
            XCTFail("Expiry must be checked at use.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
    }

    func testActiveReadDrainsBeforeQueuedCleanupAndExpiryCannotReportSuccess() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let payload = Data("bounded-active-read".utf8)
        let stage = try fixture.stage(payload)
        let staged = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let authorization = fixture.scope(actions: [.write, .read, .delete])
        let issued = try await store.files(
            .read(reference, leaseDeadline: fixture.deadline(nanoseconds: 1_000_000)),
            authorization: authorization
        )
        let lease = try XCTUnwrap(issued.readLease)
        let mutationStarted = DispatchSemaphore(value: 0)
        let mutationFinished = DispatchSemaphore(value: 0)
        var mutation: Task<FileReceipt, Error>?
        var received = Data()
        do {
            try await store.withBorrowedFile(lease, authorization: authorization) { raw in
                mutation = Task.detached {
                    mutationStarted.signal()
                    defer { mutationFinished.signal() }
                    return try await store.files(
                        .cleanupStage(reference, expectedRevision: 1),
                        authorization: authorization
                    )
                }
                XCTAssertEqual(mutationStarted.wait(timeout: .now() + 1), .success)
                XCTAssertEqual(mutationFinished.wait(timeout: .now() + 0.05), .timedOut)
                received = Data(bytes: raw.baseAddress!, count: raw.count)
                fixture.clock.advance(by: 1_000_000)
            }
            XCTFail("A read that outlives its lease cannot report a successful handoff.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        }
        XCTAssertEqual(received, payload)
        guard let mutation else { return XCTFail("Cleanup should have been queued during the borrow.") }
        let cleanup = try await mutation.value
        XCTAssertEqual(mutationFinished.wait(timeout: .now()), .success)
        guard case .cleaned = cleanup.outcome else {
            return XCTFail("Queued cleanup should run after the active mapping and lock drain.")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
    }

    func testExportLeaseRequiresClaimAndCanBeBorrowedOnlyOnce() async throws {
        let fixture = try Fixture()
        let registry = ProtectedFileExportLeaseRegistry(clock: fixture.clock)
        let store = fixture.makeStore(exportLeases: registry)
        let payload = Data("consented-export-payload".utf8)
        let stage = try fixture.stage(payload)
        let fileAuthorization = fixture.scope(actions: [.write, .read, .delete])
        let receipt = try await store.files(.stage(stage), authorization: fileAuthorization)
        let staged = try XCTUnwrap(receipt.stagedReference)
        let protection = ExportProtection(
            owner: .backup,
            purpose: .backup,
            recipientID: UUID(),
            destination: .shareBridge,
            format: .backupArchive,
            mode: .encrypted,
            explicitConsent: true,
            requiresPassphrase: false,
            passphrase: nil
        )
        let handoff = UUID()
        let lease = try ExportLease(
            id: UUID(),
            stagedOutputID: staged.id,
            rootID: staged.rootID,
            handoffID: handoff,
            owner: .backup,
            protection: protection,
            operation: staged.operation,
            scope: staged.scope,
            generations: staged.generations,
            deadline: fixture.deadline(),
            issuedAt: fixture.clock.now()
        )
        let vaultScope = try fixture.vaultScope(actions: [.export], purposes: [.backup])
        try registry.claim(lease, authorization: vaultScope, at: fixture.clock.now())

        let wrongRecipientProtection = ExportProtection(
            owner: .backup,
            purpose: .backup,
            recipientID: UUID(),
            destination: .shareBridge,
            format: .backupArchive,
            mode: .encrypted,
            explicitConsent: true,
            requiresPassphrase: false,
            passphrase: nil
        )
        let wrongRecipientLease = try ExportLease(
            id: lease.id,
            stagedOutputID: lease.stagedOutputID,
            rootID: lease.rootID,
            handoffID: lease.handoffID,
            owner: .backup,
            protection: wrongRecipientProtection,
            operation: lease.operation,
            scope: lease.scope,
            generations: lease.generations,
            deadline: lease.deadline,
            issuedAt: fixture.clock.now()
        )
        do {
            try await store.withExportOutput(wrongRecipientLease, authorization: fileAuthorization) { _ in
                XCTFail("A recipient different from the exact claimed lease cannot receive bytes.")
            }
            XCTFail("A recipient-mutated lease must not pass the owner's exact claim.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        var transferred = Data()
        try await store.withExportOutput(lease, authorization: fileAuthorization) { raw in
            transferred = Data(bytes: raw.baseAddress!, count: raw.count)
        }
        XCTAssertEqual(transferred, payload)
        let reissuedLease = try fixture.exportLease(for: staged.id, rootID: staged.rootID)
        XCTAssertThrowsError(try registry.claim(reissuedLease, authorization: vaultScope, at: fixture.clock.now()))
        do {
            try await store.withExportOutput(lease, authorization: fileAuthorization) { _ in
                XCTFail("A claimed output cannot be lent twice.")
            }
            XCTFail("The export lease is single-use.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let expiredLease = try ExportLease(
            id: UUID(),
            stagedOutputID: staged.id,
            rootID: staged.rootID,
            handoffID: UUID(),
            owner: .backup,
            protection: protection,
            operation: staged.operation,
            scope: staged.scope,
            generations: staged.generations,
            deadline: fixture.deadline(nanoseconds: 1_000_000),
            issuedAt: fixture.clock.now()
        )
        fixture.clock.advance(by: 1_000_000)
        XCTAssertThrowsError(try registry.claim(expiredLease, authorization: vaultScope, at: fixture.clock.now()))
    }

    func testConcurrentExportClaimsAreAtomicAndGrantOneWinner() throws {
        let fixture = try Fixture()
        let registry = ProtectedFileExportLeaseRegistry(clock: fixture.clock)
        let lease = try fixture.exportLease(for: UUID(), rootID: fixture.rootID(for: fixture.scopeValue, owner: .backup))
        let authorization = try fixture.vaultScope(actions: [.export], purposes: [.backup])
        let results = ClaimRaceResults()

        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            do {
                try registry.claim(lease, authorization: authorization, at: fixture.clock.now())
                results.record(accepted: true, code: nil)
            } catch let failure as Failure {
                results.record(accepted: false, code: failure.code)
            } catch {
                results.record(accepted: false, code: nil)
            }
        }

        let snapshot = results.snapshot()
        XCTAssertEqual(snapshot.accepted, 1)
        XCTAssertEqual(snapshot.rejected, 1)
        XCTAssertEqual(snapshot.failureCodes, [.staleGeneration])
    }

    func testRevocationBlocksNewExportClaimsAndDrainsAnActiveBorrow() async throws {
        let fixture = try Fixture()
        let registry = ProtectedFileExportLeaseRegistry(clock: fixture.clock)
        let store = fixture.makeStore(exportLeases: registry)
        let payload = Data("revocation-drain-payload".utf8)
        let stage = try fixture.stage(payload)
        let fileAuthorization = fixture.scope(actions: [.write, .read, .delete])
        let stagedReceipt = try await store.files(.stage(stage), authorization: fileAuthorization)
        let staged = try XCTUnwrap(stagedReceipt.stagedReference)
        let lease = try fixture.exportLease(for: staged)
        let vaultAuthorization = try fixture.vaultScope(actions: [.export], purposes: [.backup])
        try registry.claim(lease, authorization: vaultAuthorization, at: fixture.clock.now())

        var borrowed = Data()
        try await store.withExportOutput(lease, authorization: fileAuthorization) { raw in
            try registry.revoke(lease, authorization: vaultAuthorization, at: fixture.clock.now())
            borrowed = Data(bytes: raw.baseAddress!, count: raw.count)
        }
        XCTAssertEqual(borrowed, payload, "An admitted borrow drains before revoked state takes effect.")
        XCTAssertThrowsError(try registry.claim(lease, authorization: vaultAuthorization, at: fixture.clock.now()))

        let replacement = try fixture.exportLease(for: staged, id: UUID())
        XCTAssertThrowsError(try registry.claim(replacement, authorization: vaultAuthorization, at: fixture.clock.now()))

        let neverBorrowedStage = try fixture.stage(Data("revoked-before-borrow".utf8))
        let neverBorrowedReceipt = try await store.files(.stage(neverBorrowedStage), authorization: fileAuthorization)
        let neverBorrowedReference = try XCTUnwrap(neverBorrowedReceipt.stagedReference)
        let neverBorrowedLease = try fixture.exportLease(for: neverBorrowedReference)
        try registry.claim(neverBorrowedLease, authorization: vaultAuthorization, at: fixture.clock.now())
        try registry.revoke(neverBorrowedLease, authorization: vaultAuthorization, at: fixture.clock.now())
        var unauthorizedBytesWereLent = false
        do {
            try await store.withExportOutput(neverBorrowedLease, authorization: fileAuthorization) { _ in
                unauthorizedBytesWereLent = true
            }
            XCTFail("A revoked, not-yet-borrowed lease cannot expose bytes.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        XCTAssertFalse(unauthorizedBytesWereLent)
    }

    func testCleanupFailurePreservesCandidateAndExactRetryCompletes() async throws {
        let fixture = try Fixture()
        let fault = FaultSwitch()
        let store = fixture.makeStore(fault: { fault.consume($0) })
        let stage = try fixture.stage(Data("cleanup-retry-candidate".utf8))
        let authorization = fixture.scope(actions: [.write, .read, .delete])
        let receipt = try await store.files(.stage(stage), authorization: authorization)
        let reference = try XCTUnwrap(receipt.stagedReference)
        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        fault.arm(.remove, code: EIO)

        do {
            _ = try await store.files(.cleanupStage(reference, expectedRevision: 1), authorization: authorization)
            XCTFail("A failed cleanup must not claim completion.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.path))

        let retried = try await store.files(.cleanupStage(reference, expectedRevision: 1), authorization: authorization)
        guard case .cleaned(let cleaned) = retried.outcome else {
            return XCTFail("Exact cleanup retry should reconcile the persisted tombstone.")
        }
        XCTAssertEqual(cleaned, reference)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
    }

    func testCancellationAndExpiredStageAreRejectedBeforeCreatingFiles() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let stage = try fixture.stage(Data("deadline-bound".utf8), deadline: fixture.deadline(nanoseconds: 1_000_000))
        fixture.clock.advance(by: 1_000_000)
        do {
            _ = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .delete]))
            XCTFail("Expired stage input must not be written.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        XCTAssertTrue(try fixture.candidateDirectories().isEmpty)

        let cancelledStore = fixture.makeStore()
        let valid = try fixture.stage(Data("cancel-before-effect".utf8), deadline: fixture.deadline())
        let task = Task {
            try await cancelledStore.files(.stage(valid), authorization: fixture.scope(actions: [.write, .read, .delete]))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled work must not report a stage.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testPromotionReconcilesAnUnknownDirectorySyncWithoutOverwriting() async throws {
        let fixture = try Fixture()
        let fault = FaultSwitch()
        let store = fixture.makeStore(fault: { fault.consume($0) })
        let payload = Data("reconcile-exact-candidate".utf8)
        let stage = try fixture.stage(payload)
        let staged = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .rename, .delete]))
        let reference = try XCTUnwrap(staged.stagedReference)
        fault.arm(.directorySync, code: EIO)
        let first = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        guard case .unknown(let failure) = first.outcome else {
            return XCTFail("A post-rename sync failure must retain unknown certainty.")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)

        let recovered = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertEqual(recovered.promotedReference?.revision, 2)
        let recoveredReference = try XCTUnwrap(recovered.promotedReference)
        let recoveredBytes = try await fixture.read(recoveredReference, from: store)
        XCTAssertEqual(recoveredBytes, payload)
    }

    func testPromotionReportsUnknownUntilFinalBackupPolicyIsVerified() async throws {
        let fixture = try Fixture()
        let fault = FaultSwitch()
        let store = fixture.makeStore(fault: { fault.consume($0) })
        let payload = Data("backup-policy-reconciliation".utf8)
        let stage = try fixture.stage(payload)
        let staged = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        fault.arm(.backupExclusionVerification, code: EIO)

        let uncertain = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        guard case .unknown(let failure) = uncertain.outcome else {
            return XCTFail("A post-rename backup-policy failure must not report a committed promotion.")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)

        let recovered = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let promoted = try XCTUnwrap(recovered.promotedReference)
        XCTAssertEqual(promoted.revision, 2)
        let recoveredBytes = try await fixture.read(promoted, from: store)
        XCTAssertEqual(recoveredBytes, payload)
        let dataURL = try XCTUnwrap(fixture.dataURL(for: promoted.id, revision: promoted.revision))
        XCTAssertEqual(
            try dataURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            false
        )
    }

    func testReadbackFailureLeavesCandidateUnpromotedAndRetryable() async throws {
        let fixture = try Fixture()
        let fault = FaultSwitch()
        let store = fixture.makeStore(fault: { fault.consume($0) })
        let stage = try fixture.stage(Data("readback-failure-candidate".utf8))
        let staged = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        fault.arm(.readback, code: EIO)
        do {
            _ = try await store.files(
                .promote(reference, expectedRevision: 1),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A failed candidate readback must prevent promotion.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        XCTAssertNotNil(try fixture.candidateURL(for: reference.id))

        let retry = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertEqual(retry.promotedReference?.revision, 2)
    }

    func testUnlinkFailureAfterRetirementIsUnknownAndExactRetryCleans() async throws {
        let fixture = try Fixture()
        let fault = FaultSwitch()
        let store = fixture.makeStore(fault: { fault.consume($0) })
        let stage = try fixture.stage(Data("retryable-cleanup".utf8))
        let staged = try await store.files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        let authorization = fixture.scope(actions: [.write, .read, .delete])
        fault.arm(.unlink, code: EIO)
        let first = try await store.files(
            .cleanupStage(reference, expectedRevision: 1),
            authorization: authorization
        )
        guard case .unknown(let failure) = first.outcome else {
            return XCTFail("A failed unlink after retirement must preserve unknown effect certainty.")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)

        let retry = try await store.files(
            .cleanupStage(reference, expectedRevision: 1),
            authorization: authorization
        )
        guard case .cleaned = retry.outcome else {
            return XCTFail("An exact cleanup retry must reconcile the retired candidate.")
        }
        XCTAssertNil(try fixture.candidateURL(for: reference.id))
    }

    func testCancellationAfterRenameReturnsUnknownAndReconcilesWithoutLosingLastGood() async throws {
        let fixture = try Fixture()
        let cancellation = CancellationFaultSwitch()
        let store = fixture.makeStore(fault: { point in
            if cancellation.consume(point) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return nil
        })
        let lastGoodPayload = Data("last-good-remains-readable".utf8)
        let firstStage = try fixture.stage(lastGoodPayload)
        let firstStaged = try await store.files(
            .stage(firstStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(firstStaged.stagedReference)
        let firstPromotion = try await store.files(
            .promote(lastGood, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGoodRevision = try XCTUnwrap(firstPromotion.promotedReference)

        let replacementStage = try fixture.stage(Data("replacement-is-uncertain".utf8))
        let replacementStaged = try await store.files(
            .stage(replacementStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let replacement = try XCTUnwrap(replacementStaged.stagedReference)
        let authorization = fixture.scope(actions: [.write, .read, .rename, .delete])
        cancellation.arm()
        let promotion = Task.detached {
            try await store.files(
                .promote(replacement, expectedRevision: 1),
                authorization: authorization
            )
        }
        let failure: Failure
        do {
            _ = try await promotion.value
            return XCTFail("Cancellation after rename must report the effect as unknown.")
        } catch let observed as Failure {
            failure = observed
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        let preserved = try await fixture.read(lastGoodRevision, from: store)
        XCTAssertEqual(preserved, lastGoodPayload)

        let reconciled = try await store.files(
            .promote(replacement, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertEqual(reconciled.promotedReference?.revision, 2)
    }

    func testNewStoreReclaimsAbandonedStagingAndInvalidatesOldLease() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let committedStage = try fixture.stage(Data("last-good-after-restart".utf8))
        let committed = try await originalStore!.files(
            .stage(committedStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let committedCandidate = try XCTUnwrap(committed.stagedReference)
        let promotedReceipt = try await originalStore!.files(
            .promote(committedCandidate, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promotedReceipt.promotedReference)

        let abandonedStage = try fixture.stage(Data("interrupted-stage".utf8))
        let result = try await originalStore!.files(
            .stage(abandonedStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let oldReference = try XCTUnwrap(result.stagedReference)
        let oldCandidate = try XCTUnwrap(fixture.candidateURL(for: oldReference.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldCandidate.path))
        originalStore = nil
        await Task.yield()
        #if os(macOS)
        try assertChildProcessAcquiresLockAndExits(at: fixture.sessionLockURL(for: oldCandidate))
        #endif

        let cleanupFault = FaultSwitch()
        cleanupFault.arm(.cleanup, code: EIO)
        let interruptedRecovery = fixture.makeStore(fault: { cleanupFault.consume($0) })
        do {
            _ = try await interruptedRecovery.files(
                .promote(oldReference, expectedRevision: 1),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A recovery cleanup failure must not be reported as completed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldCandidate.path))

        let restarted = fixture.makeStore()
        do {
            _ = try await restarted.files(
                .promote(oldReference, expectedRevision: 1),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("Unpromoted data from a prior store session is reclaimed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldCandidate.path))
        let recoveredLastGood = try await fixture.read(lastGood, from: restarted)
        XCTAssertEqual(recoveredLastGood, Data("last-good-after-restart".utf8))
    }

    func testActiveSessionLockPreventsRecoveryUntilTheOwnerStops() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let abandoned = try fixture.stage(Data("active-session-candidate".utf8))
        let original = try await originalStore!.files(
            .stage(abandoned),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(original.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))

        let concurrentStore = fixture.makeStore()
        let concurrentStage = try fixture.stage(Data("new-active-session".utf8))
        _ = try await concurrentStore.files(
            .stage(concurrentStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))

        originalStore = nil
        await Task.yield()
        let restarted = fixture.makeStore()
        _ = try await restarted.files(
            .stage(try fixture.stage(Data("after-owner-stopped".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))
    }

    func testRecoveryHoldsBothLocksAcrossCleanupAndSerializesSeparateProcesses() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let abandoned = try fixture.stage(Data("cross-process-recovery".utf8))
        let staged = try await originalStore!.files(
            .stage(abandoned),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let sessionLockURL = fixture.sessionLockURL(for: candidateURL)
        let operationLockURL = fixture.operationLockURL(for: candidateURL)
        originalStore = nil
        await Task.yield()

        let firstProbe = RecoveryProbe(pauseOnCleanup: true)
        let firstStore = fixture.makeStore(fault: { firstProbe.observe($0) })
        let firstTask = Task.detached {
            try await firstStore.files(
                .stage(try fixture.stage(Data("recovery-owner-a".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
        }
        XCTAssertEqual(firstProbe.cleanupEntered.wait(timeout: .now() + 5), .success)

        #if os(macOS)
        try assertChildProcessCannotAcquireLock(at: operationLockURL)
        try assertChildProcessCannotAcquireLock(at: sessionLockURL)
        let (processContender, processOutput) = try startChildWaitingForLock(at: operationLockURL)
        XCTAssertEqual(try readChildProcessLine(from: processOutput.fileHandleForReading), "WAITING")
        #else
        XCTAssertTrue(firstProbe.isPausedInCleanup)
        #endif

        let secondProbe = RecoveryProbe()
        let secondStore = fixture.makeStore(fault: { secondProbe.observe($0) })
        let secondTask = Task.detached {
            try await secondStore.files(
                .stage(try fixture.stage(Data("recovery-owner-b".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
        }
        XCTAssertEqual(secondProbe.operationLockAttempted.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(secondProbe.operationLockAcquiredCount, 0)
        XCTAssertEqual(secondProbe.cleanupCount, 0)

        firstProbe.resumeCleanup()
        _ = try await firstTask.value
        #if os(macOS)
        processContender.waitUntilExit()
        XCTAssertEqual(try readChildProcessLine(from: processOutput.fileHandleForReading), "ACQUIRED")
        XCTAssertEqual(processContender.terminationStatus, 0)
        #endif
        _ = try await secondTask.value
        XCTAssertEqual(firstProbe.cleanupCount, 3, "Two children and the candidate directory are removed under the lock.")
        XCTAssertEqual(secondProbe.cleanupCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))
    }

    func testRecoveryLockAcquisitionFailuresReleaseDescriptorsForRetry() async throws {
        for point in [ProtectedFileFaultPoint.recoveryLockAcquired, .recoverySessionLockAcquired] {
            let fixture = try Fixture()
            var originalStore: ProtectedFileStore? = fixture.makeStore()
            let staged = try await originalStore!.files(
                .stage(try fixture.stage(Data("lock-failure-retry".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            let reference = try XCTUnwrap(staged.stagedReference)
            let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            originalStore = nil
            await Task.yield()

            let failure = FaultSwitch()
            failure.arm(point, code: EIO)
            let failingRecovery = fixture.makeStore(fault: { failure.consume($0) })
            do {
                _ = try await failingRecovery.files(
                    .stage(try fixture.stage(Data("must-not-start".utf8))),
                    authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
                )
                XCTFail("An injected recovery-lock failure cannot claim successful initialization.")
            } catch let observed as Failure {
                XCTAssertEqual(observed.code, .backendFailure)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))

            let retry = fixture.makeStore()
            _ = try await retry.files(
                .stage(try fixture.stage(Data("retry-after-lock-failure".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))
        }
    }

    func testInterruptedPartialRecoveryIsIdempotentAndPreservesLastGood() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let lastGoodStage = try fixture.stage(Data("last-good-survives-recovery".utf8))
        let stagedLastGood = try await originalStore!.files(
            .stage(lastGoodStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGoodCandidate = try XCTUnwrap(stagedLastGood.stagedReference)
        let promoted = try await originalStore!.files(
            .promote(lastGoodCandidate, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promoted.promotedReference)

        let abandoned = try fixture.stage(Data("partially-cleaned-session".utf8))
        let staleReceipt = try await originalStore!.files(
            .stage(abandoned),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let staleReference = try XCTUnwrap(staleReceipt.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: staleReference.id))
        originalStore = nil
        await Task.yield()

        let secondCleanup = CleanupCounter(failOnCall: 2)
        let interrupted = fixture.makeStore(fault: { secondCleanup.inject($0) })
        do {
            _ = try await interrupted.files(
                .stage(try fixture.stage(Data("first-attempt".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A cleanup failure after partial removal must not report initialization success.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))
        let remainingChildren = try FileManager.default.contentsOfDirectory(atPath: candidateURL.path)
        XCTAssertEqual(remainingChildren.count, 1)

        let retry = fixture.makeStore()
        _ = try await retry.files(
            .stage(try fixture.stage(Data("second-attempt".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))
        let preserved = try await fixture.read(lastGood, from: retry)
        XCTAssertEqual(preserved, Data("last-good-survives-recovery".utf8))
    }

    func testMissingOrReplacedRecoveryLockFailsClosedWithoutRemovingSession() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let receipt = try await originalStore!.files(
            .stage(try fixture.stage(Data("replaced-session-lock".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let lockURL = fixture.sessionLockURL(for: candidateURL)
        let displacedLock = lockURL.appendingPathExtension("displaced")
        originalStore = nil
        await Task.yield()

        let replacementSucceeded = ReplacementLockFault(lockURL: lockURL, displacedURL: displacedLock)
        let recovery = fixture.makeStore(fault: { replacementSucceeded.inject($0) })
        do {
            _ = try await recovery.files(
                .stage(try fixture.stage(Data("replacement-must-not-clean".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("Replacing a held lock pathname must fail the inode-binding check.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertTrue(replacementSucceeded.didReplace)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))

        try FileManager.default.removeItem(at: lockURL)
        try FileManager.default.moveItem(at: displacedLock, to: lockURL)
        let retry = fixture.makeStore()
        _ = try await retry.files(
            .stage(try fixture.stage(Data("safe-retry".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))
    }

    func testUnknownSessionArtifactsArePreservedForManualRecovery() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let receipt = try await originalStore!.files(
            .stage(try fixture.stage(Data("unknown-session-artifact".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let unknownPath = candidateURL.appendingPathComponent("unexpected")
        try FileManager.default.createSymbolicLink(
            at: unknownPath,
            withDestinationURL: fixture.rootURL.appendingPathComponent("unrelated")
        )
        originalStore = nil
        await Task.yield()

        let recovery = fixture.makeStore()
        do {
            _ = try await recovery.files(
                .stage(try fixture.stage(Data("must-not-delete-unknown".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("Unknown or symlinked entries are not safe deletion evidence.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidateURL.path))
        var unknownInfo = stat()
        XCTAssertEqual(lstat(unknownPath.path, &unknownInfo), 0)
        XCTAssertEqual(unknownInfo.st_mode & S_IFMT, S_IFLNK)
    }

    func testSessionDirectoryRemovalFailureLeavesRetryableEmptySession() async throws {
        let fixture = try Fixture()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let receipt = try await originalStore!.files(
            .stage(try fixture.stage(Data("session-directory-retry".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        let candidateURL = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let sessionURL = candidateURL.deletingLastPathComponent()
        originalStore = nil
        await Task.yield()

        let fault = FaultSwitch()
        fault.arm(.recoverySessionRemoval, code: EIO)
        let interrupted = fixture.makeStore(fault: { fault.consume($0) })
        do {
            _ = try await interrupted.files(
                .stage(try fixture.stage(Data("must-retry-removal".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A failed session-directory removal must not complete recovery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateURL.path))

        let retry = fixture.makeStore()
        _ = try await retry.files(
            .stage(try fixture.stage(Data("retry-removal".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionURL.path))
    }

    #if os(macOS)
    func testRecoveryProcesses256AbandonedSessionsAndPreservesBoundaries() async throws {
        let fixture = try Fixture()
        let descriptorBaseline = try openDescriptorCount()
        let descriptorLimit = try softFileDescriptorLimit()
        let reserve = 32
        let descriptorsPerStore = 8
        let available = max(0, (descriptorLimit - descriptorBaseline - reserve) / descriptorsPerStore)
        let abandonedSessionCount = min(256, available)
        guard abandonedSessionCount > 0 else {
            throw XCTSkip("The process descriptor limit leaves no safe capacity for the recovery fixture.")
        }

        let unrelatedURL = fixture.rootURL.appendingPathComponent("unrelated-recovery-sentinel")
        let unrelatedContents = Data("outside-authorized-root".utf8)
        try unrelatedContents.write(to: unrelatedURL)

        var activeStores: [ProtectedFileStore] = []
        var lastGoodStore: ProtectedFileStore? = fixture.makeStore()
        let lastGoodPayload = Data("last-good-under-recovery-stress".utf8)
        let stagedLastGood = try await lastGoodStore!.files(
            .stage(try fixture.stage(lastGoodPayload)),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGoodCandidate = try XCTUnwrap(stagedLastGood.stagedReference)
        let promotedReceipt = try await lastGoodStore!.files(
            .promote(lastGoodCandidate, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promotedReceipt.promotedReference)
        activeStores.append(lastGoodStore!)
        lastGoodStore = nil

        var abandoned: [(candidate: URL, session: URL, lock: URL)] = []
        for index in 0..<abandonedSessionCount {
            let store = fixture.makeStore()
            let payload = Data("abandoned-session-\(index)".utf8)
            let receipt = try await store.files(
                .stage(try fixture.stage(payload)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            let reference = try XCTUnwrap(receipt.stagedReference)
            let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            abandoned.append((candidate, candidate.deletingLastPathComponent(), fixture.sessionLockURL(for: candidate)))
            activeStores.append(store)
        }

        let activeDescriptorCount = try openDescriptorCount()
        XCTAssertGreaterThan(activeDescriptorCount, descriptorBaseline + abandonedSessionCount)
        activeStores.removeAll()
        await Task.yield()
        let afterOwnerRelease = try openDescriptorCount()
        XCTAssertLessThanOrEqual(afterOwnerRelease, descriptorBaseline + 32)

        var recoveryStore: ProtectedFileStore? = fixture.makeStore()
        let finalStage = try fixture.stage(Data("post-recovery-stage".utf8))
        let startedAt = ProcessInfo.processInfo.systemUptime
        let finalReceipt = try await recoveryStore!.files(
            .stage(finalStage),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let recoverySeconds = ProcessInfo.processInfo.systemUptime - startedAt
        XCTAssertLessThan(recoverySeconds, 600, "Recovery must finish within the ten-minute accepted command deadline.")
        let finalReference = try XCTUnwrap(finalReceipt.stagedReference)
        let finalCandidate = try XCTUnwrap(fixture.candidateURL(for: finalReference.id))

        for entry in abandoned {
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.candidate.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.session.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.lock.path))
        }
        XCTAssertEqual(try fixture.candidateDirectories().map(\.standardizedFileURL), [finalCandidate.standardizedFileURL])
        XCTAssertEqual(try Data(contentsOf: unrelatedURL), unrelatedContents)
        let recoveredLastGood = try await fixture.read(lastGood, from: recoveryStore!)
        XCTAssertEqual(recoveredLastGood, lastGoodPayload)

        let protectedRoot = fixture.protectedRootURL(for: finalCandidate)
        let remainingStagingSessions = try FileManager.default.contentsOfDirectory(atPath: protectedRoot.appendingPathComponent("staging").path)
        let remainingSessionLocks = try FileManager.default.contentsOfDirectory(atPath: protectedRoot.appendingPathComponent("sessions").path)
            .filter { $0.hasSuffix(".lock") }
        XCTAssertEqual(remainingStagingSessions.count, 1)
        XCTAssertEqual(remainingSessionLocks.count, 1)

        recoveryStore = nil
        await Task.yield()
        let finalDescriptorCount = try openDescriptorCount()
        XCTAssertLessThanOrEqual(finalDescriptorCount, descriptorBaseline + 32)
        print("BSTPST0003 scale recovery: sessions=\(abandonedSessionCount), descriptorBaseline=\(descriptorBaseline), active=\(activeDescriptorCount), afterOwnerRelease=\(afterOwnerRelease), final=\(finalDescriptorCount), recoverySeconds=\(recoverySeconds)")
    }

    func testRecoveryDescriptorCountReturnsNearBaseline() async throws {
        let fixture = try Fixture()
        let descriptorBaseline = try openDescriptorCount()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let staged = try await originalStore!.files(
            .stage(try fixture.stage(Data("descriptor-baseline-candidate".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let reference = try XCTUnwrap(staged.stagedReference)
        let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
        let activeDescriptorCount = try openDescriptorCount()
        originalStore = nil
        await Task.yield()
        let afterOwnerRelease = try openDescriptorCount()
        XCTAssertLessThanOrEqual(afterOwnerRelease, descriptorBaseline + 16)

        var recoveryStore: ProtectedFileStore? = fixture.makeStore()
        let recoveryReceipt = try await recoveryStore!.files(
            .stage(try fixture.stage(Data("descriptor-recovery-trigger".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        XCTAssertNotNil(recoveryReceipt.stagedReference)
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
        let duringRecovery = try openDescriptorCount()
        recoveryStore = nil
        await Task.yield()
        let finalDescriptorCount = try openDescriptorCount()
        XCTAssertLessThanOrEqual(finalDescriptorCount, descriptorBaseline + 16)
        print("BSTPST0003 descriptor baseline: baseline=\(descriptorBaseline), active=\(activeDescriptorCount), afterOwnerRelease=\(afterOwnerRelease), duringRecovery=\(duringRecovery), final=\(finalDescriptorCount)")
    }

    func testRepeatedRecoveryDoesNotAccumulateDescriptorsOrLocks() async throws {
        let fixture = try Fixture()
        let descriptorBaseline = try openDescriptorCount()
        var initialStore: ProtectedFileStore? = fixture.makeStore()
        let lastGoodPayload = Data("repeated-recovery-last-good".utf8)
        let initialStage = try await initialStore!.files(
            .stage(try fixture.stage(lastGoodPayload)),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let initialReference = try XCTUnwrap(initialStage.stagedReference)
        let promoted = try await initialStore!.files(
            .promote(initialReference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promoted.promotedReference)
        initialStore = nil
        await Task.yield()

        var abandoned: [(candidate: URL, session: URL, lock: URL)] = []
        for index in 0..<24 {
            var store: ProtectedFileStore? = fixture.makeStore()
            let payload = Data("recovery-cycle-\(index)".utf8)
            let receipt = try await store!.files(
                .stage(try fixture.stage(payload)),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            let reference = try XCTUnwrap(receipt.stagedReference)
            let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            abandoned.append((candidate, candidate.deletingLastPathComponent(), fixture.sessionLockURL(for: candidate)))
            store = nil
            await Task.yield()
            XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)
        }

        var finalRecovery: ProtectedFileStore? = fixture.makeStore()
        let repeatedReadback = try await fixture.read(lastGood, from: finalRecovery!)
        XCTAssertEqual(repeatedReadback, lastGoodPayload)
        for entry in abandoned {
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.candidate.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.session.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.lock.path))
        }
        let protectedRoot = fixture.protectedRootURL(for: abandoned[0].candidate)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: protectedRoot.appendingPathComponent("staging").path).count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: protectedRoot.appendingPathComponent("sessions").path).filter { $0.hasSuffix(".lock") }.count, 1)
        finalRecovery = nil
        await Task.yield()
        let finalDescriptorCount = try openDescriptorCount()
        XCTAssertLessThanOrEqual(finalDescriptorCount, descriptorBaseline + 16)
        print("BSTPST0003 repeated recovery: runs=24, descriptorBaseline=\(descriptorBaseline), final=\(finalDescriptorCount)")
    }

    func testInterruptedRecoveryAcrossSessionsResumesAndPreservesLastGood() async throws {
        let fixture = try Fixture()
        let descriptorBaseline = try openDescriptorCount()
        var activeStores: [ProtectedFileStore] = []
        var lastGoodStore: ProtectedFileStore? = fixture.makeStore()
        let lastGoodPayload = Data("last-good-multi-session-recovery".utf8)
        let initial = try await lastGoodStore!.files(
            .stage(try fixture.stage(lastGoodPayload)),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let initialReference = try XCTUnwrap(initial.stagedReference)
        let promoted = try await lastGoodStore!.files(
            .promote(initialReference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promoted.promotedReference)
        lastGoodStore = nil
        await Task.yield()

        var abandoned: [(candidate: URL, session: URL, lock: URL)] = []
        for index in 0..<5 {
            let store = fixture.makeStore()
            let receipt = try await store.files(
                .stage(try fixture.stage(Data("interrupted-session-\(index)".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            let reference = try XCTUnwrap(receipt.stagedReference)
            let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            abandoned.append((candidate, candidate.deletingLastPathComponent(), fixture.sessionLockURL(for: candidate)))
            activeStores.append(store)
        }
        activeStores.removeAll()
        await Task.yield()
        XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)

        let injected = RecoverySessionLockFailure(failOnAcquisition: 3)
        var interruptedStore: ProtectedFileStore? = fixture.makeStore(fault: { injected.inject($0) })
        do {
            _ = try await interruptedStore!.files(
                .stage(try fixture.stage(Data("must-not-report-partial-recovery".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTFail("A failure after prior sessions were removed must not report recovery success.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
        }
        interruptedStore = nil
        await Task.yield()
        XCTAssertEqual(try fixture.candidateDirectories().count, 3)
        XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)

        var retryStore: ProtectedFileStore? = fixture.makeStore()
        let retry = try await retryStore!.files(
            .stage(try fixture.stage(Data("recovery-after-partial-failure".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let retryReference = try XCTUnwrap(retry.stagedReference)
        let retryCandidate = try XCTUnwrap(fixture.candidateURL(for: retryReference.id))
        for entry in abandoned {
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.candidate.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.session.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: entry.lock.path))
        }
        XCTAssertEqual(try fixture.candidateDirectories().map(\.standardizedFileURL), [retryCandidate.standardizedFileURL])
        let recoveredLastGood = try await fixture.read(lastGood, from: retryStore!)
        XCTAssertEqual(recoveredLastGood, lastGoodPayload)
        retryStore = nil
        await Task.yield()
        XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)
    }

    func testRecoveryFailsSafelyUnderDescriptorPressureAndRetries() async throws {
        let limit = try softFileDescriptorLimit()
        guard limit <= 128 else {
            throw XCTSkip("Run this case in an isolated test process with a reduced RLIMIT_NOFILE (for example, 64).")
        }
        let fixture = try Fixture()
        let descriptorBaseline = try openDescriptorCount()
        var originalStore: ProtectedFileStore? = fixture.makeStore()
        let lastGoodPayload = Data("last-good-resource-pressure".utf8)
        let stagedLastGood = try await originalStore!.files(
            .stage(try fixture.stage(lastGoodPayload)),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGoodCandidate = try XCTUnwrap(stagedLastGood.stagedReference)
        let promoted = try await originalStore!.files(
            .promote(lastGoodCandidate, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let lastGood = try XCTUnwrap(promoted.promotedReference)
        let abandonedReceipt = try await originalStore!.files(
            .stage(try fixture.stage(Data("abandoned-before-emfile".utf8))),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let abandonedReference = try XCTUnwrap(abandonedReceipt.stagedReference)
        let abandonedCandidate = try XCTUnwrap(fixture.candidateURL(for: abandonedReference.id))
        originalStore = nil
        await Task.yield()

        let retryStage = try fixture.stage(Data("retry-after-descriptor-pressure".utf8))
        let authorization = fixture.scope(actions: [.write, .read, .rename, .delete])
        let exhaustion = RecoveryDescriptorExhaustion()
        defer { exhaustion.releaseDescriptors() }
        let pressuredStore = fixture.makeStore(fault: { exhaustion.inject($0) })

        do {
            _ = try await pressuredStore.files(.stage(retryStage), authorization: authorization)
            XCTFail("Recovery must not report success after descriptor exhaustion interrupts cleanup.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
            XCTAssertEqual(failure.backendCode, Int(EMFILE))
        }
        XCTAssertTrue(exhaustion.didExhaustAtSessionLock, "The resource pressure must begin inside abandoned-session recovery.")
        XCTAssertEqual(exhaustion.openFailure, EMFILE)
        XCTAssertTrue(FileManager.default.fileExists(atPath: abandonedCandidate.path))
        exhaustion.releaseDescriptors()
        XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 24)

        let retried = try await pressuredStore.files(.stage(retryStage), authorization: authorization)
        XCTAssertNotNil(retried.stagedReference)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandonedCandidate.path))
        let recoveredLastGood = try await fixture.read(lastGood, from: pressuredStore)
        XCTAssertEqual(recoveredLastGood, lastGoodPayload)
        print("BSTPST0003 descriptor pressure: limit=\(limit), baseline=\(descriptorBaseline), injectedAt=recoverySessionLockAcquired, failure=EMFILE, retry=PASS")
    }

    func testCancellationAndDeadlineDuringRecoveryReleaseDescriptors() async throws {
        for expireDeadline in [false, true] {
            let fixture = try Fixture()
            let descriptorBaseline = try openDescriptorCount()
            var originalStore: ProtectedFileStore? = fixture.makeStore()
            let abandoned = try await originalStore!.files(
                .stage(try fixture.stage(Data("abandoned-before-cancel-or-expiry".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            let reference = try XCTUnwrap(abandoned.stagedReference)
            let candidate = try XCTUnwrap(fixture.candidateURL(for: reference.id))
            originalStore = nil
            await Task.yield()

            let probe = RecoveryProbe(pauseOnCleanup: true)
            let command = try fixture.stage(Data("must-not-commit-after-recovery".utf8))
            let authorization = fixture.scope(actions: [.write, .read, .rename, .delete])
            do {
                let store = fixture.makeStore(fault: { probe.observe($0) })
                let operation = Task.detached {
                    try await store.files(.stage(command), authorization: authorization)
                }
                XCTAssertEqual(probe.cleanupEntered.wait(timeout: .now() + 5), .success)
                if expireDeadline {
                    fixture.clock.advance(by: 600_000_000_001)
                } else {
                    operation.cancel()
                }
                probe.resumeCleanup()
                do {
                    _ = try await operation.value
                    XCTFail("Recovery may finish safe cleanup, but the cancelled or expired stage must not commit.")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, expireDeadline ? .deadlineExceeded : .cancelled)
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
            XCTAssertTrue(try fixture.candidateDirectories().isEmpty)
            await Task.yield()
            XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)

            var retryStore: ProtectedFileStore? = fixture.makeStore()
            let retry = try await retryStore!.files(
                .stage(try fixture.stage(Data("retry-after-cancel-or-expiry".utf8))),
                authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
            )
            XCTAssertNotNil(retry.stagedReference)
            retryStore = nil
            await Task.yield()
            XCTAssertLessThanOrEqual(try openDescriptorCount(), descriptorBaseline + 16)
        }
    }
    #endif

    func testDirectoryAndFilePermissionsArePrivateAndBackupPolicyFollowsPromotion() async throws {
        let fixture = try Fixture()
        let store = fixture.makeStore()
        let data = Data("user-created-backup".utf8)
        let stage = try fixture.stage(data)
        let staged = try await store.files(.stage(stage), authorization: fixture.scope(actions: [.write, .read, .rename, .delete]))
        let reference = try XCTUnwrap(staged.stagedReference)
        let promoted = try await store.files(
            .promote(reference, expectedRevision: 1),
            authorization: fixture.scope(actions: [.write, .read, .rename, .delete])
        )
        let final = try XCTUnwrap(promoted.promotedReference)
        let dataURL = try XCTUnwrap(fixture.dataURL(for: final.id, revision: final.revision))
        let attributes = try FileManager.default.attributesOfItem(atPath: dataURL.path)
        XCTAssertEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777, 0o600)
        let excluded = try dataURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertNotEqual(excluded, true, "User-created backup payloads are retained in the app container's backup policy.")
    }

    func testSyntheticSourceAndDomainDescriptionsDoNotExposePayload() async throws {
        let fixture = try Fixture()
        let secretLikePayload = Data("synthetic-private-payload-DO-NOT-LOG".utf8)
        let stage = try fixture.stage(secretLikePayload)
        let receipt = try await fixture.makeStore().files(
            .stage(stage),
            authorization: fixture.scope(actions: [.write, .read, .delete])
        )
        let reference = try XCTUnwrap(receipt.stagedReference)
        for description in [String(describing: stage), String(reflecting: stage), String(describing: reference), String(reflecting: receipt)] {
            XCTAssertFalse(description.contains(String(decoding: secretLikePayload, as: UTF8.self)))
        }
        let _: any ProtectedFileSourceAccess = fixture.sources
    }

    private final class Fixture: @unchecked Sendable {
        let rootURL: URL
        let installationID: InstallationID
        let scopeValue: Scope
        let operation: OperationIdentity
        let generations = ContextGenerations()
        let clock = TestClock()
        let sources: SyntheticSourceAccess

        init() throws {
            let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
            let path = temporary.path
            let physicalPath = path.hasPrefix("/var/") ? "/private" + path : path
            let base = URL(fileURLWithPath: physicalPath, isDirectory: true)
            rootURL = base.appendingPathComponent("BSTPST0003-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            installationID = InstallationID(UUID())
            scopeValue = try Scope(installationID: installationID, accountID: AccountID(UUID()))
            operation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()))
            sources = SyntheticSourceAccess()
        }

        deinit {
            try? FileManager.default.removeItem(at: rootURL)
        }

        func makeStore(
            exportLeases: ProtectedFileExportLeaseRegistry? = nil,
            fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil
        ) -> ProtectedFileStore {
            ProtectedFileStore(
                rootURL: rootURL,
                installationID: installationID,
                sourceAccess: sources,
                exportLeases: exportLeases,
                clock: clock,
                maximumBytes: 4_096,
                fault: fault
            )
        }

        func scope(
            owner: ProtectedValueOwner = .backup,
            operation: OperationIdentity? = nil,
            scope: Scope? = nil,
            generations: ContextGenerations? = nil,
            deviceID: DeviceID? = nil,
            actions: Set<FileAction>
        ) -> FileScope {
            let scoped: Scope
            if let scope {
                scoped = scope
            } else if let deviceID {
                scoped = try! Scope(
                    installationID: installationID,
                    accountID: scopeValue.accountID,
                    deviceID: deviceID
                )
            } else {
                scoped = scopeValue
            }
            return try! FileScope(
                rootID: rootID(for: scoped, owner: owner),
                owner: owner,
                operation: operation ?? self.operation,
                scope: scoped,
                generations: generations ?? self.generations,
                allowedActions: actions,
                deadline: deadline()
            )
        }

        func vaultScope(actions: Set<VaultAction>, purposes: Set<ProtectedValuePurpose>) throws -> VaultScope {
            try VaultScope(
                owner: .backup,
                operation: operation,
                scope: scopeValue,
                generations: generations,
                allowedActions: actions,
                allowedPurposes: purposes,
                deadline: deadline()
            )
        }

        func stage(_ bytes: Data, id: UUID = UUID(), deadline: MonotonicDeadline? = nil) throws -> ProtectedFileStage {
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(CryptoKit.SHA256.hash(data: bytes)))
            let source = try BackupContentReference(id: UUID(), byteCount: UInt64(bytes.count), digest: digest)
            sources.insert(bytes, for: source.id)
            return try ProtectedFileStage(
                id: id,
                source: .backup(source),
                operation: operation,
                scope: scopeValue,
                generations: generations,
                digest: digest,
                byteCount: UInt64(bytes.count),
                deadline: deadline ?? self.deadline()
            )
        }

        func exportLease(
            for outputID: UUID,
            rootID: UUID,
            id: UUID = UUID(),
            handoffID: UUID = UUID(),
            recipientID: UUID = UUID(),
            deadline: MonotonicDeadline? = nil
        ) throws -> ExportLease {
            let protection = ExportProtection(
                owner: .backup,
                purpose: .backup,
                recipientID: recipientID,
                destination: .shareBridge,
                format: .backupArchive,
                mode: .encrypted,
                explicitConsent: true,
                requiresPassphrase: false,
                passphrase: nil
            )
            return try ExportLease(
                id: id,
                stagedOutputID: outputID,
                rootID: rootID,
                handoffID: handoffID,
                owner: .backup,
                protection: protection,
                operation: operation,
                scope: scopeValue,
                generations: generations,
                deadline: deadline ?? self.deadline(),
                issuedAt: clock.now()
            )
        }

        func exportLease(for staged: ProtectedFileReference, id: UUID = UUID()) throws -> ExportLease {
            try exportLease(for: staged.id, rootID: staged.rootID, id: id)
        }

        func deadline(nanoseconds: UInt64 = 600_000_000_000) -> MonotonicDeadline {
            MonotonicDeadline(instant: try! clock.now().advanced(byNanoseconds: nanoseconds))
        }

        func rootID(for scope: Scope, owner: ProtectedValueOwner) -> UUID {
            let bytes = Data("\(installationID.rawValue.uuidString)|\(owner.rawValue)|\(scope.deviceID?.rawValue.uuidString ?? "none")".utf8)
            let digest = Data(CryptoKit.SHA256.hash(data: bytes))
            return UUID(uuid: (
                digest[0], digest[1], digest[2], digest[3],
                digest[4], digest[5], digest[6], digest[7],
                digest[8], digest[9], digest[10], digest[11],
                digest[12], digest[13], digest[14], digest[15]
            ))
        }

        func read(_ file: ProtectedFileReference, from store: ProtectedFileStore) async throws -> Data {
            let authorization = scope(actions: [.read, .delete, .write, .rename])
            let receipt = try await store.files(
                .read(file, leaseDeadline: deadline()),
                authorization: authorization
            )
            let lease = try XCTUnwrap(receipt.readLease)
            var bytes = Data()
            try await store.withBorrowedFile(lease, authorization: authorization) { raw in
                bytes = Data(bytes: raw.baseAddress!, count: raw.count)
            }
            return bytes
        }

        func candidateDirectories() throws -> [URL] {
            let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            var results: [URL] = []
            while let url = enumerator?.nextObject() as? URL {
                if url.lastPathComponent.hasSuffix(".candidate") { results.append(url) }
            }
            return results
        }

        func candidateURL(for id: UUID) throws -> URL? {
            try candidateDirectories().first { $0.lastPathComponent == id.uuidString.lowercased() + ".candidate" }
        }

        func dataURL(for id: UUID, revision: UInt64 = 1) throws -> URL? {
            let targetName = revision == 1 ? id.uuidString.lowercased() + ".candidate" : id.uuidString.lowercased() + ".r" + String(revision)
            let enumerator = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let url = enumerator?.nextObject() as? URL {
                if url.lastPathComponent == targetName { return url.appendingPathComponent("data") }
            }
            return nil
        }

        func sessionLockURL(for candidateURL: URL) -> URL {
            let protectedRoot = candidateURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            let session = candidateURL.deletingLastPathComponent().lastPathComponent
            return protectedRoot
                .appendingPathComponent("sessions", isDirectory: true)
                .appendingPathComponent(session + ".lock")
        }

        func protectedRootURL(for candidateURL: URL) -> URL {
            candidateURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
        }

        func operationLockURL(for candidateURL: URL) -> URL {
            let protectedRoot = candidateURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            return protectedRoot.appendingPathComponent("operation.lock")
        }
    }
}

private final class CandidateEEXISTRace: @unchecked Sendable {
    private let lock = NSLock()
    private var candidateURL: URL?
    private var parkedURLStorage: URL?
    private var isArmed = false

    var parkedURL: URL {
        lock.lock()
        defer { lock.unlock() }
        return parkedURLStorage!
    }

    func park(_ candidateURL: URL) throws {
        let parkedURL = candidateURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("parked-candidate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.moveItem(at: candidateURL, to: parkedURL)
        lock.lock()
        self.candidateURL = candidateURL
        parkedURLStorage = parkedURL
        lock.unlock()
    }

    func arm() {
        lock.lock()
        defer { lock.unlock() }
        isArmed = true
    }

    func inject(_ point: ProtectedFileFaultPoint) -> Int32? {
        guard case .rename = point else { return nil }
        lock.lock()
        guard isArmed, let candidateURL, let parkedURL = parkedURLStorage else {
            lock.unlock()
            return nil
        }
        isArmed = false
        lock.unlock()
        do {
            try FileManager.default.moveItem(at: parkedURL, to: candidateURL)
            return nil
        } catch {
            return EIO
        }
    }
}

private enum CandidateStageResult: Sendable {
    case staged(ProtectedFileReference)
    case failed(FailureCode, Int?)
}

private final class RecoveryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let pauseOnCleanup: Bool
    private var didPause = false
    private var paused = false
    private var cleanupCalls = 0
    private var operationLockAcquisitions = 0
    private var sessionLockAcquisitions = 0
    let operationLockAttempted = DispatchSemaphore(value: 0)
    let cleanupEntered = DispatchSemaphore(value: 0)
    private let continueCleanup = DispatchSemaphore(value: 0)

    init(pauseOnCleanup: Bool = false) {
        self.pauseOnCleanup = pauseOnCleanup
    }

    var cleanupCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cleanupCalls
    }

    var operationLockAcquiredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return operationLockAcquisitions
    }

    var sessionLockAcquiredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessionLockAcquisitions
    }

    var isPausedInCleanup: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    func observe(_ point: ProtectedFileFaultPoint) -> Int32? {
        switch point {
        case .recoveryLockAttempt:
            operationLockAttempted.signal()
        case .recoveryLockAcquired:
            lock.lock()
            operationLockAcquisitions += 1
            lock.unlock()
        case .recoverySessionLockAcquired:
            lock.lock()
            sessionLockAcquisitions += 1
            lock.unlock()
        case .cleanup:
            lock.lock()
            cleanupCalls += 1
            let shouldPause = pauseOnCleanup && !didPause
            if shouldPause {
                didPause = true
                paused = true
            }
            lock.unlock()
            if shouldPause {
                cleanupEntered.signal()
                _ = continueCleanup.wait(timeout: .now() + 30)
                lock.lock()
                paused = false
                lock.unlock()
            }
        default:
            break
        }
        return nil
    }

    func resumeCleanup() {
        continueCleanup.signal()
    }
}

private final class CleanupCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let failOnCall: Int
    private var calls = 0

    init(failOnCall: Int) {
        self.failOnCall = failOnCall
    }

    func inject(_ point: ProtectedFileFaultPoint) -> Int32? {
        guard case .cleanup = point else { return nil }
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return calls == failOnCall ? EIO : nil
    }
}

private final class RecoverySessionLockFailure: @unchecked Sendable {
    private let lock = NSLock()
    private let failOnAcquisition: Int
    private var acquisitionCount = 0

    init(failOnAcquisition: Int) {
        self.failOnAcquisition = failOnAcquisition
    }

    func inject(_ point: ProtectedFileFaultPoint) -> Int32? {
        guard case .recoverySessionLockAcquired = point else { return nil }
        lock.lock()
        acquisitionCount += 1
        let shouldFail = acquisitionCount == failOnAcquisition
        lock.unlock()
        return shouldFail ? EIO : nil
    }
}

private final class RecoveryDescriptorExhaustion: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    private var didExhaust = false
    private var exhaustionError: Int32?

    var didExhaustAtSessionLock: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didExhaust
    }

    var openFailure: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return exhaustionError
    }

    func inject(_ point: ProtectedFileFaultPoint) -> Int32? {
        guard case .recoverySessionLockAcquired = point else { return nil }
        lock.lock()
        guard !didExhaust else {
            lock.unlock()
            return nil
        }
        didExhaust = true
        lock.unlock()

        var opened: [Int32] = []
        while true {
            let descriptor = open("/dev/null", O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else {
                let code = errno
                lock.lock()
                descriptors = opened
                exhaustionError = code
                lock.unlock()
                return nil
            }
            opened.append(descriptor)
        }
    }

    func releaseDescriptors() {
        lock.lock()
        let owned = descriptors
        descriptors.removeAll()
        lock.unlock()
        owned.forEach { _ = Darwin.close($0) }
    }
}

private final class ReplacementLockFault: @unchecked Sendable {
    private let lock = NSLock()
    private let lockURL: URL
    private let displacedURL: URL
    private var completed = false

    init(lockURL: URL, displacedURL: URL) {
        self.lockURL = lockURL
        self.displacedURL = displacedURL
    }

    var didReplace: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func inject(_ point: ProtectedFileFaultPoint) -> Int32? {
        guard case .recoverySessionLockAcquired = point else { return nil }
        lock.lock()
        guard !completed else {
            lock.unlock()
            return nil
        }
        completed = true
        lock.unlock()
        do {
            try FileManager.default.moveItem(at: lockURL, to: displacedURL)
            guard FileManager.default.createFile(
                atPath: lockURL.path,
                contents: Data(),
                attributes: [.posixPermissions: 0o600]
            ) else { return EIO }
            return nil
        } catch {
            return EIO
        }
    }
}

#if os(macOS)
private func assertChildProcessAcquiresLockAndExits(at url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        "import fcntl, os, sys; fd=os.open(sys.argv[1], os.O_RDWR); " +
            "fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); os._exit(0)",
        url.path
    ]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "A fresh process must acquire the abandoned session lock before exit.")
}

private func startChildWaitingForLock(at url: URL) throws -> (Process, Pipe) {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        "import fcntl, os, sys; fd=os.open(sys.argv[1], os.O_RDWR); " +
            "os.write(1, b'WAITING\\n'); fcntl.flock(fd, fcntl.LOCK_EX); " +
            "os.write(1, b'ACQUIRED\\n'); os._exit(0)",
        url.path
    ]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    return (process, output)
}

private func readChildProcessLine(from handle: FileHandle) throws -> String? {
    var line = Data()
    while true {
        guard let next = try handle.read(upToCount: 1), !next.isEmpty else {
            return line.isEmpty ? nil : String(data: line, encoding: .utf8)
        }
        if next[0] == 0x0A { return String(data: line, encoding: .utf8) }
        line.append(next[0])
    }
}

private func openDescriptorCount() throws -> Int {
    try FileManager.default.contentsOfDirectory(atPath: "/dev/fd")
        .filter { Int32($0) != nil }
        .count
}

private func softFileDescriptorLimit() throws -> Int {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return Int(limit.rlim_cur)
}

private func assertChildProcessCannotAcquireLock(at url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = [
        "-c",
        "import fcntl, os, sys; fd=os.open(sys.argv[1], os.O_RDWR); " +
            "\ntry: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n" +
            "except BlockingIOError: sys.exit(0)\nelse: sys.exit(12)",
        url.path
    ]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "A separate process acquired a lock held during recovery.")
}
#endif

private final class TestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 1_000_000)

    func now() -> MonotonicInstant {
        lock.lock()
        defer { lock.unlock() }
        return instant
    }

    func advance(by amount: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        instant = try! instant.advanced(byNanoseconds: amount)
    }
}

private final class RenameFaultSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFailNextRename = false

    func failNextRename() {
        lock.lock()
        defer { lock.unlock() }
        shouldFailNextRename = true
    }

    func failure(for point: ProtectedFileFaultPoint) -> Int32? {
        guard case .rename = point else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard shouldFailNextRename else { return nil }
        shouldFailNextRename = false
        return EIO
    }
}

private final class SyntheticSourceAccess: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Data] = [:]

    func insert(_ bytes: Data, for id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        values[id] = bytes
    }

    func withProtectedFileSource(
        _ source: ProtectedFileSource,
        authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        let id: UUID
        switch source {
        case .backup(let reference): id = reference.id
        default: throw Failure(classification: FailureClassification(domain: .authorization, code: .invalidInput, phase: .validating, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        lock.lock()
        let data = values[id]
        lock.unlock()
        guard let data else {
            throw Failure(classification: FailureClassification(domain: .persistence, code: .unavailable, phase: .acquiring, retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
        try data.withUnsafeBytes(body)
    }
}

private final class FaultSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: (ProtectedFileFaultPoint, Int32)?

    func arm(_ point: ProtectedFileFaultPoint, code: Int32) {
        lock.lock()
        defer { lock.unlock() }
        armed = (point, code)
    }

    func consume(_ point: ProtectedFileFaultPoint) -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        guard let armed else { return nil }
        let matches: Bool
        switch (armed.0, point) {
        case (.directoryCreation, .directoryCreation), (.fileOpen, .fileOpen),
             (.write, .write), (.partialWrite, .partialWrite),
             (.fileSync, .fileSync), (.directorySync, .directorySync),
             (.rename, .rename), (.afterRename, .afterRename), (.remove, .remove),
             (.unlink, .unlink), (.descriptorClose, .descriptorClose),
             (.readback, .readback), (.cleanup, .cleanup), (.protection, .protection),
             (.backupExclusion, .backupExclusion),
             (.protectionVerification, .protectionVerification),
             (.backupExclusionVerification, .backupExclusionVerification),
             (.recoveryLockAttempt, .recoveryLockAttempt),
             (.recoveryLockAcquired, .recoveryLockAcquired),
             (.recoverySessionLockAcquired, .recoverySessionLockAcquired),
             (.recoverySessionRemoval, .recoverySessionRemoval):
            matches = true
        default:
            matches = false
        }
        guard matches else { return nil }
        self.armed = nil
        return armed.1
    }
}

private final class CancellationFaultSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var isArmed = false

    func arm() {
        lock.lock()
        defer { lock.unlock() }
        isArmed = true
    }

    func consume(_ point: ProtectedFileFaultPoint) -> Bool {
        guard case .afterRename = point else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard isArmed else { return false }
        isArmed = false
        return true
    }
}

private final class ClaimRaceResults: @unchecked Sendable {
    private let lock = NSLock()
    private var accepted = 0
    private var rejected = 0
    private var failureCodes: [FailureCode] = []

    func record(accepted: Bool, code: FailureCode?) {
        lock.lock()
        defer { lock.unlock() }
        if accepted {
            self.accepted += 1
        } else {
            rejected += 1
            if let code { failureCodes.append(code) }
        }
    }

    func snapshot() -> (accepted: Int, rejected: Int, failureCodes: [FailureCode]) {
        lock.lock()
        defer { lock.unlock() }
        return (accepted, rejected, failureCodes)
    }
}

private extension FileReceipt {
    var stagedReference: ProtectedFileReference? {
        guard case .staged(let reference) = outcome else { return nil }
        return reference
    }

    var readLease: ProtectedFileReadLease? {
        guard case .readLease(let lease) = outcome else { return nil }
        return lease
    }
}
