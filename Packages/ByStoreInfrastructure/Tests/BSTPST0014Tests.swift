import CryptoKit
import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPST0014Tests: XCTestCase {
    func testRegisteredRootReportsCommittedAndStagedFilesWithoutReadingSourceAgain() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let committed = try await fixture.stageAndPromote(Data("committed".utf8), using: store)
        let staged = try await fixture.stage(Data("staged".utf8), using: store)
        let bindings = [committed, staged].compactMap(RecoveryPhysicalResourceIdentity.from)
        let sourceCallsBefore = fixture.sources.readCalls

        let page = try await fixture.inventory(using: store, bindings: bindings)

        guard case .complete(let evidence) = page.end else {
            return XCTFail("An exactly bound root should be terminal: \(page.end)")
        }
        XCTAssertEqual(evidence.scannedCount, 2)
        XCTAssertEqual(page.entries.count, 2)
        XCTAssertEqual(Set(page.entries.map(\.state)), [.staged, .promoted])
        XCTAssertTrue(page.entries.allSatisfy { $0.generation == .current })
        XCTAssertEqual(page.entries.first(where: { $0.state == .staged })?.lease, .activeOrDraining)
        XCTAssertEqual(page.entries.first(where: { $0.state == .promoted })?.lease, .unleased)
        XCTAssertEqual(fixture.sources.readCalls, sourceCallsBefore, "Inventory must not borrow payloads from the owner source.")
        XCTAssertFalse(String(describing: page).contains("committed"))
        XCTAssertFalse(String(reflecting: page).contains("staged"))
    }

    func testVerifiedEmptyRootIsCompleteButMissingRegisteredResourceIsIncomplete() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let reference = try await fixture.stageAndPromote(Data("removed-before-observation".utf8), using: store)
        let authorization = try fixture.fileScope()
        _ = try await store.files(.remove(reference, expectedRevision: reference.revision), authorization: authorization)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let page = try await fixture.inventory(using: store, bindings: [binding])

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("A missing registered file cannot authorize complete coverage.")
        }
        XCTAssertEqual(issue, .partial)
        XCTAssertTrue(page.entries.isEmpty)

        let emptyFixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: emptyFixture.rootURL) }
        let emptyStore = emptyFixture.makeStore()
        let staged = try await emptyFixture.stage(Data("seed".utf8), using: emptyStore)
        _ = try await emptyStore.files(.cleanupStage(staged, expectedRevision: staged.revision), authorization: emptyFixture.fileScope())
        // The still registered root is empty of live resources; the historical tombstone is metadata.
        let emptyPage = try await emptyFixture.inventory(using: emptyStore, bindings: [])
        guard case .complete(let emptyEvidence) = emptyPage.end else {
            return XCTFail("A successfully examined empty root should be complete: \(emptyPage.end)")
        }
        XCTAssertEqual(emptyEvidence.scannedCount, 0)
        XCTAssertTrue(emptyPage.entries.isEmpty)
    }

    func testAbandonedStageRemainsPresentAndInventoryDoesNotRecoverOrDeleteIt() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        var writer: ProtectedFileStore? = fixture.makeStore()
        let staged = try await fixture.stage(Data("abandoned-but-protected".utf8), using: writer!)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(staged))
        writer = nil // Closing the store leaves the stage as a recovery candidate.
        let candidatePath = try fixture.stagedCandidatePath(for: staged)
        let before = try Data(contentsOf: candidatePath.appendingPathComponent("data"))

        let observer = fixture.makeStore()
        let page = try await fixture.inventory(using: observer, bindings: [binding])

        guard case .complete = page.end else { return XCTFail("The owner-bound abandoned stage remains enumerable.") }
        XCTAssertEqual(page.entries.first?.state, .staged)
        XCTAssertEqual(try Data(contentsOf: candidatePath.appendingPathComponent("data")), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidatePath.path))
    }

    func testDescriptorWalkRejectsSymlinksAndLeavesOutsideTargetUntouched() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let reference = try await fixture.stageAndPromote(Data("protected".utf8), using: store)
        let objects = try fixture.objectsDirectory(for: reference)
        let outside = fixture.rootURL.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent("sentinel")
        try Data("outside".utf8).write(to: outsideFile)
        let linkName = UUID(uuidString: "7f000000-0000-0000-0000-000000001401")!.uuidString.lowercased() + ".r2"
        try FileManager.default.createSymbolicLink(
            at: objects.appendingPathComponent(linkName),
            withDestinationURL: outside
        )
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let page = try await fixture.inventory(using: store, bindings: [binding])

        guard case .incomplete(let issue) = page.end else { return XCTFail("A symlink entry must keep coverage incomplete.") }
        XCTAssertEqual(issue, .corrupt)
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("outside".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: objects.appendingPathComponent(linkName).path))
    }

    func testSymlinkSubstitutionAfterOpeningRecordIsRejectedWithoutFollowingTarget() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let reference = try await fixture.stageAndPromote(Data("substitution".utf8), using: writer)
        let object = try fixture.objectsDirectory(for: reference)
            .appendingPathComponent("\(reference.id.uuidString.lowercased()).r\(reference.revision)", isDirectory: true)
        let saved = object.appendingPathExtension("saved")
        let outside = fixture.rootURL.appendingPathComponent("outside-substitution", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideFile = outside.appendingPathComponent("sentinel")
        try Data("outside".utf8).write(to: outsideFile)
        let substitution = P14DirectorySubstitution(original: object, saved: saved, target: outside)
        let scanner = fixture.makeStore(fault: { point in
            point == .inventoryAfterDirectoryOpen ? substitution.perform() : nil
        })
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let page = try await fixture.inventory(using: scanner, bindings: [binding])

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("A name replaced with a symlink after open cannot yield complete coverage.")
        }
        XCTAssertEqual(issue, .corrupt)
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("outside".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.appendingPathComponent("data").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: object.path))
    }

    func testRootReplacementDuringEnumerationInvalidatesPhysicalIdentity() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let reference = try await fixture.stage(Data("root-replacement".utf8), using: writer)
        let root = try fixture.physicalRootDirectory(for: reference)
        let moved = root.deletingLastPathComponent().appendingPathComponent("replaced-root")
        let replacement = P14RootReplacement(root: root, moved: moved)
        let scanner = fixture.makeStore(fault: { point in
            point == .inventoryRootOpened ? replacement.perform() : nil
        })
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let page = try await fixture.inventory(using: scanner, bindings: [binding])

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("A root whose inode changes during the scan cannot be complete.")
        }
        XCTAssertEqual(issue, .stale)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("staging").path))
    }

    func testPhysicalHardlinkAliasAndUnexpectedRecordChildRemainCorrupt() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let reference = try await fixture.stageAndPromote(Data("alias-protected".utf8), using: store)
        let objects = try fixture.objectsDirectory(for: reference)
        let object = objects.appendingPathComponent("\(reference.id.uuidString.lowercased()).r2", isDirectory: true)
        let data = object.appendingPathComponent("data")
        let alias = object.appendingPathComponent("extra-hardlink")
        try FileManager.default.linkItem(at: data, to: alias)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))

        let page = try await fixture.inventory(using: store, bindings: [binding])

        guard case .incomplete(let issue) = page.end else { return XCTFail("A physical alias must not be complete coverage.") }
        XCTAssertEqual(issue, .corrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: data.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alias.path))
    }

    func testGenerationMismatchAndCrossPartitionBindingsFailClosed() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let reference = try await fixture.stage(Data("generation-bound".utf8), using: store)
        let exact = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let wrongGeneration = try RecoveryPhysicalResourceIdentity(
            family: .backupState, storage: .files, rootID: exact.rootID,
            scope: exact.scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 2)),
            resourceID: reference.id
        )
        let mismatch = try await fixture.inventory(using: store, bindings: [wrongGeneration])
        guard case .incomplete(let mismatchIssue) = mismatch.end else {
            return XCTFail("A mismatched generation cannot authorize a complete scan.")
        }
        XCTAssertEqual(mismatchIssue, .stale)
        XCTAssertEqual(mismatch.entries.first?.generation, .stale)

        let otherScope = try Scope(installationID: fixture.installationID, accountID: AccountID(UUID()))
        let foreign = try RecoveryPhysicalResourceIdentity(
            family: .backupState, storage: .files, rootID: fixture.rootID,
            scope: otherScope, generations: fixture.generations, resourceID: fixture.uuid(40_000)
        )
        let crossPartition = try await fixture.inventory(using: store, bindings: [exact, foreign])
        guard case .incomplete(let partitionIssue) = crossPartition.end else {
            return XCTFail("Shared physical roots across partitions must stay fenced.")
        }
        XCTAssertEqual(partitionIssue, .conflicting)
        XCTAssertTrue(crossPartition.entries.allSatisfy { $0.resource.key.partition == fixture.partition })
    }

    func testLargeRootUsesBoundedPagesAndRejectsStaleCursorAfterMutation() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            references.append(try await fixture.stage(
                Data("item-\(index)".utf8), using: store, id: fixture.uuid(10_000 + index)
            ))
        }
        let bindings = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let query = try fixture.query()
        let first = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query), registeredBindings: bindings
        )
        XCTAssertEqual(first.entries.count, RecoveryInventoryPage<RecoveryStorageEntry>.capacity)
        guard case .next(let cursor) = first.end else { return XCTFail("Large roots must continue by cursor.") }
        let second = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query, after: cursor), registeredBindings: bindings
        )
        guard case .complete = second.end else { return XCTFail("The final page should complete the same snapshot.") }
        let identities = first.entries + second.entries
        XCTAssertEqual(identities.count, 129)
        XCTAssertEqual(Set(identities.map { $0.resource.key.id }).count, 129)

        let third = try await fixture.stage(Data("revision-change".utf8), using: store, id: fixture.uuid(20_000))
        let thirdBinding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(third))
        // The old cursor is now consumed, so a fresh query gets a distinct scan. A cursor from
        // the first page of a new query is invalidated by a subsequent namespace mutation.
        let newQuery = try fixture.query()
        let newFirst = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: newQuery), registeredBindings: bindings + [thirdBinding]
        )
        guard case .next(let staleCursor) = newFirst.end else { return XCTFail("Expected a continuation cursor.") }
        let later = try await fixture.stage(Data("later-mutation".utf8), using: store, id: fixture.uuid(20_001))
        let laterBinding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(later))
        let stale = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: newQuery, after: staleCursor),
            registeredBindings: bindings + [thirdBinding, laterBinding]
        )
        guard case .incomplete(let issue) = stale.end else { return XCTFail("Changed roots must invalidate cursors.") }
        XCTAssertEqual(issue, .stale)
    }

    func testLeaseEvidenceAndEpochChangesInvalidateOldObservations() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore()
        let reference = try await fixture.stageAndPromote(Data("leased".utf8), using: store)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let leaseReceipt = try await store.files(
            .read(reference, leaseDeadline: fixture.deadline), authorization: fixture.fileScope()
        )
        guard case .readLease(let lease) = leaseReceipt.outcome else { return XCTFail("Expected read lease.") }
        let query = try fixture.query()
        let request = try RecoveryInventoryRequest(query: query)
        let first = try await store.recoveryStorageInventoryPage(request, registeredBindings: [binding])
        guard case .complete = first.end else { return XCTFail("A stable lease snapshot can complete.") }
        XCTAssertEqual(first.entries.first?.lease, .activeOrDraining)

        try await store.withBorrowedFile(lease, authorization: fixture.fileScope()) { _ in }
        let repeated = try await store.recoveryStorageInventoryPage(request, registeredBindings: [binding])
        guard case .incomplete(let issue) = repeated.end else {
            return XCTFail("A changed file/lease epoch cannot reuse the previous terminal observation.")
        }
        XCTAssertEqual(issue, .stale)
    }

    func testInjectedEnumerationFailureIsNotReportedAsAnEmptyRoot() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let reference = try await fixture.stage(Data("content".utf8), using: writer)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let failed = fixture.makeStore(fault: { point in point == .inventoryEnumeration ? EACCES : nil })

        let page = try await fixture.inventory(using: failed, bindings: [binding])

        guard case .incomplete(let issue) = page.end else { return XCTFail("Failed enumeration is not an empty result.") }
        XCTAssertEqual(issue, .accessDenied)
    }

    func testPerItemStatFailureIsIncompleteAndPreservesTheFile() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let reference = try await fixture.stage(Data("stat-failure".utf8), using: writer)
        let candidate = try fixture.stagedCandidatePath(for: reference)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let scanner = fixture.makeStore(fault: { point in point == .inventoryStat ? EIO : nil })

        let page = try await fixture.inventory(using: scanner, bindings: [binding])

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("A per-item stat failure cannot be reported as complete inventory.")
        }
        XCTAssertEqual(issue, .unavailable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("data").path))
    }

    func testEnumerationFailureAfterCursorContinuationRemainsIncomplete() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let gate = P14FaultGate()
        let store = fixture.makeStore(fault: { point in
            point == .inventoryEnumeration && gate.isArmed ? EACCES : nil
        })
        var bindings: [RecoveryPhysicalResourceIdentity] = []
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            let reference = try await fixture.stage(
                Data("continuation-\(index)".utf8), using: store, id: fixture.uuid(40_000 + index)
            )
            references.append(reference)
            bindings.append(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference)))
        }
        let query = try fixture.query()
        let first = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query), registeredBindings: bindings
        )
        guard case .next(let cursor) = first.end else { return XCTFail("Expected a bounded continuation cursor.") }
        gate.arm()

        let resumed = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query, after: cursor), registeredBindings: bindings
        )

        guard case .incomplete(let issue) = resumed.end else {
            return XCTFail("An enumeration failure after continuation cannot become complete coverage.")
        }
        XCTAssertEqual(issue, .accessDenied)
        for reference in references {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.stagedCandidatePath(for: reference).path))
        }
    }

    func testResourceRecoveryStoreRoutesFilePartitionsAndKeepsUnknownFilesIncomplete() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedFiles = fixture.makeStore()
        let reference = try await fixture.stage(Data("unregistered-resource".utf8), using: protectedFiles)
        let schema = try fixture.schema()
        let privateRoot = fixture.newPrivateStoreRoot()
        defer { try? FileManager.default.removeItem(at: privateRoot) }
        let privateStore = PrivateStore(
            rootURL: privateRoot,
            installationID: fixture.installationID, clock: fixture.clock, writerAuthorized: true
        )
        let readiness = try await privateStore.open(schema)
        guard case .ready = readiness else {
            if case .unavailable(let failure) = readiness { return XCTFail("Private recovery store unavailable: \(failure.code), backend=\(String(describing: failure.backendCode))") }
            return XCTFail("Private recovery store did not open: \(readiness)")
        }
        let recovery = try ResourceRecoveryStore(
            store: privateStore, schema: schema, clock: fixture.clock, protectedFiles: protectedFiles
        )
        let view = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installationID, deadline: fixture.deadline)
        )
        let query = try RecoveryInventoryQuery(view: view, target: .storage(fixture.partition))
        let page = try await recovery.storageInventory(RecoveryInventoryRequest(query: query))

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("An unregistered file must not become an empty or complete inventory.")
        }
        XCTAssertEqual(issue, .unknownOwner)
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries.first?.resource.key.id, reference.id)
        XCTAssertEqual(page.entries.first?.generation, .unavailable)
        await recovery.endRecovery(view)
        try await privateStore.close()
    }

    func testBeginningNewRecoveryReleasesAbandonedProtectedFileSession() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedFiles = fixture.makeStore(inventorySessionLimit: 1)
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            references.append(try await fixture.stage(
                Data("retained-\(index)".utf8), using: protectedFiles, id: fixture.uuid(50_000 + index)
            ))
        }
        let bindings = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let schema = try fixture.schema()
        let privateRoot = fixture.newPrivateStoreRoot()
        defer { try? FileManager.default.removeItem(at: privateRoot) }
        let privateStore = PrivateStore(
            rootURL: privateRoot, installationID: fixture.installationID,
            clock: fixture.clock, writerAuthorized: true
        )
        guard case .ready = try await privateStore.open(schema) else {
            return XCTFail("Private store must open for recovery-view lifecycle validation.")
        }
        let recovery = try ResourceRecoveryStore(
            store: privateStore, schema: schema, clock: fixture.clock, protectedFiles: protectedFiles
        )

        let firstView = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installationID, deadline: fixture.deadline)
        )
        let firstQuery = try RecoveryInventoryQuery(view: firstView, target: .storage(fixture.partition))
        let firstPage = try await protectedFiles.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: firstQuery), registeredBindings: bindings
        )
        guard case .next(let abandonedCursor) = firstPage.end else {
            return XCTFail("The first view should retain a continuation session.")
        }
        let retained = await protectedFiles.recoveryInventoryRetentionForTesting
        XCTAssertEqual(retained.sessionCount, 1)

        let secondView = try await recovery.beginRecovery(
            ResourceRecoveryRequest(installationID: fixture.installationID, deadline: fixture.deadline)
        )
        let secondQuery = try RecoveryInventoryQuery(view: secondView, target: .storage(fixture.partition))
        let secondPage = try await protectedFiles.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: secondQuery), registeredBindings: bindings
        )
        guard case .next = secondPage.end else {
            return XCTFail("Replacing the recovery view must release its abandoned session; got \(secondPage.end).")
        }
        let retainedAfterReplacement = await protectedFiles.recoveryInventoryRetentionForTesting
        XCTAssertEqual(retainedAfterReplacement.sessionCount, 1)

        do {
            _ = try await protectedFiles.recoveryStorageInventoryPage(
                RecoveryInventoryRequest(query: firstQuery, after: abandonedCursor),
                registeredBindings: bindings
            )
            XCTFail("A cursor from a replaced recovery view must be stale.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        await recovery.endRecovery(secondView)
        try await privateStore.close()
    }

    func testInventorySessionCapacityRetryEvictionAndSnapshotRelease() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore(inventorySessionLimit: 2, inventoryEntryLimit: 129)
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            references.append(try await fixture.stage(
                Data("bounded-\(index)".utf8), using: store, id: fixture.uuid(60_000 + index)
            ))
        }
        let bindings = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let firstQuery = try fixture.query()
        let firstRequest = try RecoveryInventoryRequest(query: firstQuery)
        let firstPage = try await store.recoveryStorageInventoryPage(firstRequest, registeredBindings: bindings)
        guard case .next(let firstCursor) = firstPage.end else {
            return XCTFail("A 129-entry snapshot should retain one continuation session.")
        }
        let repeatedFirstPage = try await store.recoveryStorageInventoryPage(
            firstRequest, registeredBindings: bindings
        )
        XCTAssertEqual(repeatedFirstPage, firstPage, "An exact initial retry must replay the cached page.")
        let afterFirstQuery = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(afterFirstQuery.sessionCount, 1, "Repeated identical requests must reuse the session.")
        XCTAssertEqual(afterFirstQuery.snapshotEntryCount, 129)

        let secondQuery = try fixture.query()
        let secondPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: secondQuery), registeredBindings: bindings
        )
        guard case .next(let secondCursor) = secondPage.end else {
            return XCTFail("The second independent query should remain active.")
        }
        let fullActiveState = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(fullActiveState.sessionCount, 2)
        XCTAssertEqual(fullActiveState.snapshotEntryCount, 258, "Each active scan retains at most its bounded snapshot.")
        XCTAssertLessThanOrEqual(fullActiveState.cursorMappingCount, 2)

        let thirdQuery = try fixture.query()
        let blocked = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: thirdQuery), registeredBindings: bindings
        )
        XCTAssertEqual(blocked.end, .incomplete(.unavailable), "Active cursors must not be silently evicted.")
        let stillActive = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(stillActive.sessionCount, 2)

        let firstFinalPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: firstQuery, after: firstCursor), registeredBindings: bindings
        )
        guard case .complete = firstFinalPage.end else {
            return XCTFail("The first active scan must remain resumable after capacity exhaustion.")
        }
        let secondFinalPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: secondQuery, after: secondCursor), registeredBindings: bindings
        )
        guard case .complete = secondFinalPage.end else {
            return XCTFail("The second active scan must remain resumable after capacity exhaustion.")
        }
        let completedState = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(completedState.snapshotEntryCount, 0, "Completed sessions retain only replay pages, not full snapshots.")
        XCTAssertEqual(completedState.cachedPageEntryCount, 258)

        let thirdPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: thirdQuery), registeredBindings: bindings
        )
        guard case .next = thirdPage.end else {
            return XCTFail("A new request should evict the oldest completed session and proceed.")
        }
        do {
            _ = try await store.recoveryStorageInventoryPage(
                RecoveryInventoryRequest(query: firstQuery, after: firstCursor), registeredBindings: bindings
            )
            XCTFail("The cursor mapping for an evicted completed session must be removed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let secondRetry = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: secondQuery, after: secondCursor), registeredBindings: bindings
        )
        XCTAssertEqual(secondRetry, secondFinalPage, "The non-evicted session must preserve exact retry behavior.")
        let afterEviction = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(afterEviction.sessionCount, 2)
        XCTAssertEqual(afterEviction.snapshotEntryCount, 129)
        XCTAssertLessThanOrEqual(afterEviction.cursorMappingCount, 2)

        let overLimitStore = fixture.makeStore(inventorySessionLimit: 2, inventoryEntryLimit: 128)
        let overLimit = try await overLimitStore.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: fixture.query()), registeredBindings: bindings
        )
        XCTAssertEqual(overLimit.end, .incomplete(.partial))
        XCTAssertLessThanOrEqual(overLimit.entries.count, 128)
        let overLimitRetention = await overLimitStore.recoveryInventoryRetentionForTesting
        XCTAssertEqual(overLimitRetention.sessionCount, 0, "An over-limit snapshot must not be retained as complete evidence.")
    }

    func testInvalidatedCursorReleasesSnapshotAndCanBeEvicted() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let store = fixture.makeStore(inventorySessionLimit: 1, inventoryEntryLimit: 130)
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            references.append(try await fixture.stage(
                Data("invalidate-\(index)".utf8), using: store, id: fixture.uuid(70_000 + index)
            ))
        }
        let bindings = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let query = try fixture.query()
        let firstPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query), registeredBindings: bindings
        )
        guard case .next(let cursor) = firstPage.end else {
            return XCTFail("A 129-entry inventory should create a continuation cursor.")
        }

        let additional = try await fixture.stage(
            Data("invalidate-after-snapshot".utf8), using: store, id: fixture.uuid(70_129)
        )
        let updatedBindings = bindings + [try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(additional))]
        let request = try RecoveryInventoryRequest(query: query, after: cursor)
        let stalePage = try await store.recoveryStorageInventoryPage(request, registeredBindings: updatedBindings)
        XCTAssertEqual(stalePage.end, .incomplete(.stale))

        let invalidated = await store.recoveryInventoryRetentionForTesting
        XCTAssertEqual(invalidated.sessionCount, 1, "The stale result remains available for exact retry until eviction.")
        XCTAssertEqual(invalidated.snapshotEntryCount, 0, "An invalidated scan no longer needs its full snapshot.")
        XCTAssertEqual(invalidated.cursorMappingCount, 1, "Only the cursor needed to replay this stale result remains mapped.")

        let repeatedStalePage = try await store.recoveryStorageInventoryPage(
            request, registeredBindings: updatedBindings
        )
        XCTAssertEqual(repeatedStalePage, stalePage, "An invalidated continuation must replay the same incomplete result.")

        let nextQuery = try fixture.query()
        let nextPage = try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: nextQuery), registeredBindings: updatedBindings
        )
        guard case .next = nextPage.end else {
            return XCTFail("A new request should evict the terminal invalidated session instead of remaining blocked.")
        }
        do {
            _ = try await store.recoveryStorageInventoryPage(request, registeredBindings: updatedBindings)
            XCTFail("The evicted stale cursor must no longer resolve to an inventory session.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testDurablePhysicalReservationIsVisibleAtInventoryAdmission() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedFiles = fixture.makeStore()
        let reference = try await fixture.stage(Data("reserved-resource".utf8), using: protectedFiles)
        let identity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let schema = try fixture.schema()
        let privateRoot = fixture.newPrivateStoreRoot()
        defer { try? FileManager.default.removeItem(at: privateRoot) }
        let privateStore = PrivateStore(
            rootURL: privateRoot,
            installationID: fixture.installationID, clock: fixture.clock, writerAuthorized: true
        )
        let readiness = try await privateStore.open(schema)
        guard case .ready = readiness else {
            if case .unavailable(let failure) = readiness { return XCTFail("Private reservation store unavailable: \(failure.code), backend=\(String(describing: failure.backendCode))") }
            return XCTFail("Private reservation store did not open: \(readiness)")
        }
        let revision = try await privateStore.recoveryStoreRevision(schema: schema)
        let nextRevision = try await privateStore.reserveRecoveryResource(
            identity, id: fixture.uuid(30_000), operation: fixture.operation,
            expectedStoreRevision: revision, recoverySessionID: fixture.uuid(30_010), schema: schema
        )
        XCTAssertGreaterThan(nextRevision.value, revision.value)

        let page = try await fixture.inventory(using: protectedFiles, bindings: [identity])

        guard case .incomplete(let issue) = page.end else {
            return XCTFail("A reserved physical resource cannot be reported as an unleased complete inventory.")
        }
        XCTAssertEqual(issue, .conflicting)
        try await privateStore.close()
    }

    func testReservationAddedBetweenPagesInvalidatesTheUnfinishedObservation() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let protectedFiles = fixture.makeStore()
        var references: [ProtectedFileReference] = []
        for index in 0..<129 {
            references.append(try await fixture.stage(
                Data("reservation-page-\(index)".utf8), using: protectedFiles, id: fixture.uuid(50_000 + index)
            ))
        }
        let bindings = try references.map { try XCTUnwrap(RecoveryPhysicalResourceIdentity.from($0)) }
        let identity = try XCTUnwrap(bindings.first)
        let schema = try fixture.schema()
        let privateRoot = fixture.newPrivateStoreRoot()
        defer { try? FileManager.default.removeItem(at: privateRoot) }
        let privateStore = PrivateStore(
            rootURL: privateRoot,
            installationID: fixture.installationID, clock: fixture.clock, writerAuthorized: true
        )
        guard case .ready = try await privateStore.open(schema) else {
            return XCTFail("Private recovery store must open before the reservation transition.")
        }
        let initialStoreRevision = try await privateStore.recoveryStoreRevision(schema: schema)
        let query = try fixture.query()
        let first = try await protectedFiles.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query), registeredBindings: bindings
        )
        guard case .next(let cursor) = first.end else { return XCTFail("Expected a continuation cursor.") }

        _ = try await privateStore.reserveRecoveryResource(
            identity, id: fixture.uuid(30_001), operation: fixture.operation,
            expectedStoreRevision: initialStoreRevision, recoverySessionID: fixture.uuid(30_011), schema: schema
        )
        let resumed = try await protectedFiles.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query, after: cursor), registeredBindings: bindings
        )

        guard case .incomplete(let issue) = resumed.end else {
            return XCTFail("A reservation introduced between pages must invalidate terminal coverage.")
        }
        XCTAssertEqual(issue, .conflicting)
        for reference in references {
            XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.stagedCandidatePath(for: reference).path))
        }
        try await privateStore.close()
    }

    func testCancellationDuringEnumerationIsTypedAndNonDestructive() async throws {
        let fixture = try P14Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let writer = fixture.makeStore()
        let reference = try await fixture.stage(Data("cancel-safe".utf8), using: writer)
        let binding = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
        let cancellation = fixture.makeStore(fault: { point in
            if point == .inventoryRootOpened { withUnsafeCurrentTask { $0?.cancel() } }
            return nil
        })
        do {
            _ = try await fixture.inventory(using: cancellation, bindings: [binding])
            XCTFail("Cancellation during inventory must not produce a terminal page.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.stagedCandidatePath(for: reference).path))
    }

    func testSendableDomainEvidenceAndRedactedDiagnostics() throws {
        requireP14Sendable(RecoveryStorageEntry.self)
        requireP14Sendable(RecoveryInventoryPage<RecoveryStorageEntry>.self)
        requireP14Sendable(RecoveryInventoryAttestation.self)
        XCTAssertEqual(String(describing: RecoveryInventoryIssue.corrupt), "corrupt")
    }
}

private struct P14Fixture {
    let rootURL: URL
    let installationID: InstallationID
    let owner: ProtectedValueOwner = .backup
    let rootID: UUID
    let scope: Scope
    let generations = ContextGenerations()
    let operation: OperationIdentity
    let family: RecoveryResourceFamily = .backupState
    let partition: RecoveryPartition
    let clock = P14Clock()
    let sources = P14SourceAccess()

    init() throws {
        let temporaryPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let physicalPath = temporaryPath.hasPrefix("/var/") ? "/private" + temporaryPath : temporaryPath
        rootURL = URL(fileURLWithPath: physicalPath, isDirectory: true)
            .appendingPathComponent("BSTPST0014-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        installationID = InstallationID(rawValue: UUID())
        rootID = UUID()
        scope = try Scope(
            installationID: installationID,
            accountID: AccountID(UUID())
        )
        operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        partition = try RecoveryPartition(family: family, scope: scope, storage: .files(rootID: rootID))
    }

    var deadline: MonotonicDeadline { MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000_000_000)) }

    func makeStore(
        fault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil,
        inventorySessionLimit: Int = ProtectedFileStore.maximumRetainedRecoveryInventorySessions,
        inventoryEntryLimit: Int = ProtectedFileStore.maximumRecoveryInventoryEntries
    ) -> ProtectedFileStore {
        ProtectedFileStore(rootURL: rootURL, installationID: installationID, sourceAccess: sources,
                           clock: clock, maximumBytes: 4_096,
                           inventorySessionLimit: inventorySessionLimit,
                           inventoryEntryLimit: inventoryEntryLimit, fault: fault)
    }

    func fileScope() throws -> FileScope {
        try FileScope(rootID: rootID, owner: owner, operation: operation, scope: scope,
                      generations: generations, allowedActions: [.write, .read, .rename, .delete], deadline: deadline)
    }

    func stage(_ bytes: Data, using store: ProtectedFileStore, id: UUID = UUID()) async throws -> ProtectedFileReference {
        let content = try BackupContentReference(id: id, byteCount: UInt64(bytes.count),
                                                 digest: SHA256Digest(bytes: Data(SHA256.hash(data: bytes))))
        sources.insert(bytes, for: content.id)
        let stage = try ProtectedFileStage(id: id, source: .backup(content), operation: operation,
                                           scope: scope, generations: generations, digest: content.digest,
                                           byteCount: content.byteCount, deadline: deadline)
        let receipt = try await store.files(.stage(stage), authorization: fileScope())
        guard case .staged(let reference) = receipt.outcome else { throw P14Failure.expectedStage }
        return reference
    }

    func stageAndPromote(_ bytes: Data, using store: ProtectedFileStore) async throws -> ProtectedFileReference {
        let staged = try await stage(bytes, using: store)
        let receipt = try await store.files(.promote(staged, expectedRevision: staged.revision), authorization: fileScope())
        guard case .promoted(let reference) = receipt.outcome else { throw P14Failure.expectedPromotion }
        return reference
    }

    func query() throws -> RecoveryInventoryQuery {
        let storeScope = try Scope(installationID: installationID)
        let revision = try StoreRevision(
            schemaID: StoreSchemaID(rawValue: UUID(uuidString: "70000000-0000-0000-0000-000000001401")!),
            schemaVersion: 1, scope: storeScope, generations: ContextGenerations(), value: 1
        )
        let view = try ResourceRecoveryView(id: UUID(), revision: revision, deadline: deadline)
        return try RecoveryInventoryQuery(view: view, target: .storage(partition))
    }

    func schema() throws -> StoreSchema {
        try StoreSchema(
            id: StoreSchemaID(rawValue: UUID(uuidString: "70000000-0000-0000-0000-000000001401")!),
            version: PrivateStore.recoveryWriterSchemaVersion, minimumReadableVersion: 1
        )
    }

    func newPrivateStoreRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTPST0014-DB-\(UUID().uuidString)", isDirectory: true)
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

    func inventory(
        using store: ProtectedFileStore,
        bindings: [RecoveryPhysicalResourceIdentity]
    ) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        try await store.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query()), registeredBindings: bindings
        )
    }

    func objectsDirectory(for reference: ProtectedFileReference) throws -> URL {
        let installation = rootURL.appendingPathComponent("i-\(installationID.rawValue.uuidString.lowercased())")
            .appendingPathComponent(owner.rawValue)
        let root = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: installation, includingPropertiesForKeys: [.isDirectoryKey]
        ).first)
        return root.appendingPathComponent("objects", isDirectory: true)
    }

    func physicalRootDirectory(for reference: ProtectedFileReference) throws -> URL {
        try objectsDirectory(for: reference).deletingLastPathComponent()
    }

    func stagedCandidatePath(for reference: ProtectedFileReference) throws -> URL {
        let installation = rootURL.appendingPathComponent("i-\(installationID.rawValue.uuidString.lowercased())")
            .appendingPathComponent(owner.rawValue)
        let root = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: installation, includingPropertiesForKeys: [.isDirectoryKey]
        ).first)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let sessions = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])
        for session in sessions {
            let candidate = session.appendingPathComponent("\(reference.id.uuidString.lowercased()).candidate", isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        throw P14Failure.stageNotFound
    }
}

private struct P14Clock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private final class P14SourceAccess: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: Data] = [:]
    private var calls = 0

    var readCalls: Int { lock.withLock { calls } }

    func insert(_ data: Data, for id: UUID) { lock.withLock { values[id] = data } }

    func withProtectedFileSource(
        _ source: ProtectedFileSource,
        authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        guard case .backup(let reference) = source else { throw P14Failure.invalidSource }
        let data = try lock.withLock { () throws -> Data in
            calls += 1
            guard let value = values[reference.id] else { throw P14Failure.invalidSource }
            return value
        }
        try data.withUnsafeBytes(body)
    }
}

private final class P14FaultGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false

    var isArmed: Bool { lock.withLock { armed } }

    func arm() { lock.withLock { armed = true } }
}

private final class P14DirectorySubstitution: @unchecked Sendable {
    private let lock = NSLock()
    private var substituted = false
    private let original: URL
    private let saved: URL
    private let target: URL

    init(original: URL, saved: URL, target: URL) {
        self.original = original
        self.saved = saved
        self.target = target
    }

    func perform() -> Int32? {
        lock.withLock {
            guard !substituted else { return nil }
            substituted = true
            do {
                try FileManager.default.moveItem(at: original, to: saved)
                try FileManager.default.createSymbolicLink(at: original, withDestinationURL: target)
                return nil
            } catch let error as NSError {
                return Int32(error.code)
            }
        }
    }
}

private final class P14RootReplacement: @unchecked Sendable {
    private let lock = NSLock()
    private var replaced = false
    private let root: URL
    private let moved: URL

    init(root: URL, moved: URL) {
        self.root = root
        self.moved = moved
    }

    func perform() -> Int32? {
        lock.withLock {
            guard !replaced else { return nil }
            replaced = true
            do {
                try FileManager.default.moveItem(at: root, to: moved)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                return nil
            } catch let error as NSError {
                return Int32(error.code)
            }
        }
    }
}

private enum P14Failure: Error {
    case expectedStage
    case expectedPromotion
    case invalidSource
    case stageNotFound
}

private func requireP14Sendable<T: Sendable>(_ type: T.Type) { _ = type }
