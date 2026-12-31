@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTCAT0007Tests: XCTestCase {
    func testAppScopedContextCannotRemoveItsWholeSource() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let key = try XCTUnwrap(source.applications.first)
        let appScope = try Scope(installationID: fixture.installation, appID: .catalog(key), sourceID: source.id)
        let revision = try await opened.catalog.revision(deadline: fixture.deadline)
        do {
            _ = try await opened.catalog.remove(source.id, context: fixture.context(appScope),
                expectedSourceRevision: source.revision, expected: revision, batchID: UUID())
            XCTFail("An app-scoped operation removed the entire source")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertFalse(String(reflecting: failure).contains(source.id.rawValue.uuidString))
        }
        let retained = try await opened.catalog.source(source.id, deadline: fixture.deadline)
        let after = try await opened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(retained, source)
        XCTAssertEqual(after, revision)
        try await opened.store.close()
    }

    func testRemovalLeavesPersistedInstalledInputsFrozenAndAnotherSourceAvailable() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let removed = try await fixture.add(to: opened.catalog)
        let other = try await fixture.add(to: opened.catalog, url: "https://sibling.example/feed")
        let current = try fixture.query(removed)
        let observedReleases = try await opened.catalog.releases(current)
        let release = try XCTUnwrap(observedReleases.first)
        let historical = try await fixture.select(release, query: current, in: opened)
        let reinstall = try await fixture.installationRecord(for: release, in: opened)
        let sourceContext = try fixture.context(Scope(installationID: fixture.installation, sourceID: removed.id))
        let inventory = try await opened.catalog.removalInventory(removed.id, context: sourceContext)
        XCTAssertEqual(inventory.installed, [reinstall.record])
        XCTAssertTrue(inventory.caches.isEmpty)
        let siblingContext = try fixture.context(Scope(installationID: fixture.installation, sourceID: other.id))
        let sibling = try await opened.catalog.removalInventory(other.id, context: siblingContext)
        XCTAssertTrue(sibling.installed.isEmpty)
        let workflow = fixture.removal(opened, installed: reinstall.record)
        let plan = try await workflow.prepare(sourceContext, expectedSourceRevision: removed.revision)
        XCTAssertEqual(plan.retainedInstalledAssociations, 1)
        let result = try await workflow.remove(plan, answer: fixture.answer(plan))
        guard case .removed(let receipt, let commit) = result else { return XCTFail("Expected confirmed catalog removal") }
        XCTAssertEqual(receipt.sourceID, removed.id)
        XCTAssertEqual(receipt.previousRevision, removed.revision)
        XCTAssertEqual(receipt.removalRevision, removed.revision + 1)
        XCTAssertTrue(receipt.sourceTombstonePreserved)
        XCTAssertEqual(receipt.retainedInstalledAssociations, 1)
        XCTAssertEqual(receipt.releasedUnleasedCacheEntries, 0)
        XCTAssertEqual(commit.disposition, .committed)
        XCTAssertEqual(commit.resultingRevision, try commit.expectedRevision.successor())
        try await opened.store.close()

        let reopened = try await fixture.open()
        let tombstone = try await reopened.catalog.source(removed.id, deadline: fixture.deadline)
        XCTAssertEqual(tombstone?.generation, try removed.generation.successor())
        XCTAssertEqual(tombstone?.lastGood, removed.lastGood)
        XCTAssertEqual(tombstone?.applications, [])
        XCTAssertEqual(tombstone?.releases, [])
        XCTAssertEqual(tombstone?.tombstoned, true)
        let readBack = try await reopened.store.read(owner: .appManagement,
            key: .installedApplication(reinstall.record.installedApplicationID), scope: reinstall.record.scope, generations: .init())
        XCTAssertEqual(readBack, .installedApplication(reinstall.record))
        let retained = try await reopened.artifacts.retainOriginal(reinstall.original)
        let lease = try XCTUnwrap(retained)
        XCTAssertEqual(lease.lease.artifact, reinstall.artifact)
        XCTAssertEqual(lease.resource.reference, .file(reinstall.file))
        await reopened.artifacts.releaseOriginal(lease)

        let snapshot = try await reopened.catalog.historicalSelection(operation: current.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(snapshot, release)
        XCTAssertEqual(historical.releaseID, release.id)
        await expect(.unavailable) { _ = try await reopened.catalog.releases(current) }
        let otherReleases = try await reopened.catalog.releases(fixture.query(other))
        XCTAssertEqual(otherReleases.first?.key.sourceApplication.originalBundleID, current.sourceApplication.originalBundleID)
        XCTAssertEqual(otherReleases.first?.key.sourceApplication.sourceID, other.id)
        try await reopened.store.close()
    }

    func testUnleasedCatalogHoldRetiresAndLeasedOriginalSurvivesReopening() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        let free = try await fixture.cache(source, context: context, kind: "catalog-icon", in: opened)
        let held = try await fixture.cache(source, context: context, kind: "catalog-screenshot", in: opened)
        let retained = try await opened.artifacts.retainOriginal(held.original)
        let active = try XCTUnwrap(retained)
        let inventory = try await opened.catalog.removalInventory(source.id, context: context)
        XCTAssertEqual(Set(inventory.caches), [free.reference, held.reference])
        let workflow = fixture.removal(opened, caches: inventory.caches, retireCache: { item, context in
            try await opened.catalog.retireCacheAfterRemoval(item, context: context) ? .released : .retainedLease
        })
        let plan = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        let result = try await workflow.remove(plan, answer: fixture.answer(plan))
        guard case .removed(let receipt, _) = result else { return XCTFail("Expected confirmed cache dispositions") }
        XCTAssertEqual(receipt.releasedUnleasedCacheEntries, 1)
        XCTAssertEqual(receipt.retainedLeases, 1)
        let released = try await fixture.cacheRecord(free.reference, in: opened)
        let stillHeld = try await fixture.cacheRecord(held.reference, in: opened)
        XCTAssertNil(released)
        XCTAssertNotNil(stillHeld)
        let next = CatalogRequestContext(operation: context.operation, scope: context.scope, generations: context.generations,
            sourceGeneration: try context.sourceGeneration.successor(), deadline: context.deadline)
        await expect(.userRejected) { try await fixture.retire(held.reference, in: opened, context: next) }
        await opened.artifacts.releaseOriginal(active)

        let fence = SourceRemovalFetchGate()
        let admitted = expectation(description: "The M08 file fence stays active across a suspended retirement")
        let reserved = Task {
            try await opened.artifacts.withUnleasedFile(free.reference.file, deadline: fixture.deadline) {
                admitted.fulfill()
                await fence.wait()
                return true
            }
        }
        await fulfillment(of: [admitted], timeout: 10)
        await expect(.unavailable) { _ = try await opened.artifacts.retainOriginal(free.original) }
        await fence.release()
        let finished = try await reserved.value
        XCTAssertEqual(finished, true)
        try await opened.store.close()

        let reopened = try await fixture.open()
        let stillRetired = try await fixture.cacheRecord(free.reference, in: reopened)
        let retainedBinding = try await fixture.cacheRecord(held.reference, in: reopened)
        XCTAssertNil(stillRetired)
        XCTAssertNotNil(retainedBinding)
        for original in [free.original, held.original] {
            let input = try await reopened.artifacts.retainOriginal(original)
            let lease = try XCTUnwrap(input)
            XCTAssertEqual(lease.lease.artifact.id, original.artifactID)
            await reopened.artifacts.releaseOriginal(lease)
        }
        try await reopened.store.close()
    }

    func testConfirmationIsBoundToOneSourceAttemptAndExplicitRejectionConsumesIt() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        let workflow = fixture.removal(opened)
        let one = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        let two = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        await expect(.staleGeneration) { _ = try await workflow.remove(one, answer: fixture.answer(two)) }
        await expect(.userRejected) { _ = try await workflow.remove(one, answer: fixture.answer(one, choice: .reject)) }
        await expect(.unavailable) { _ = try await workflow.remove(one, answer: fixture.answer(one)) }
        let after = try await opened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertEqual(after, source)

        let result = try await workflow.remove(two, answer: fixture.answer(two))
        guard case .removed = result else { return XCTFail("Fresh authorized choice must have a confirmed outcome") }
        let revision = try await opened.catalog.revision(deadline: fixture.deadline)
        await expect(.unavailable) { _ = try await workflow.remove(two, answer: fixture.answer(two)) }
        let observed = try await opened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(observed, revision)
        try await opened.store.close()
    }

    func testStaleScopeInvalidImpactAndUnavailableRemovalPreserveLastGood() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        let wrong = try fixture.context(Scope(installationID: .init(UUID()), sourceID: source.id))
        let stale = fixture.context(context.scope, generation: .init(rawValue: 9))
        let workflow = fixture.removal(opened)
        await expect(.staleGeneration) { _ = try await workflow.prepare(wrong, expectedSourceRevision: source.revision) }
        await expect(.staleGeneration) { _ = try await workflow.prepare(stale, expectedSourceRevision: source.revision) }
        await expect(.staleGeneration) { _ = try await workflow.prepare(context, expectedSourceRevision: source.revision + 1) }
        let protectedSource = fixture.removal(opened, permitsRemoval: false)
        await expect(.userRejected) { _ = try await protectedSource.prepare(context, expectedSourceRevision: source.revision) }

        let plan = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        let other = try await fixture.add(to: opened.catalog, url: "https://neighbor.example/feed")
        let otherContext = try fixture.context(Scope(installationID: fixture.installation, sourceID: other.id))
        let foreignCache = try await fixture.cache(other, context: otherContext, kind: "catalog-icon", in: opened)
        let invalid = fixture.removal(opened, caches: [foreignCache.reference])
        await expect(.integrityFailure) { _ = try await invalid.prepare(context, expectedSourceRevision: source.revision) }
        await expect(.staleGeneration) { _ = try await workflow.remove(plan, answer: fixture.answer(plan)) }
        let after = try await opened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertEqual(after, source)
        try await opened.store.close()
    }

    func testDeadlineAndPreCancelledRemovalDoNotConsumeExistingSource() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let scope = try Scope(installationID: fixture.installation, sourceID: source.id)
        let expired = fixture.context(scope, deadline: .init(instant: fixture.clock.now()))
        let workflow = fixture.removal(opened)
        await expect(.deadlineExceeded) { _ = try await workflow.prepare(expired, expectedSourceRevision: source.revision) }
        let plan = try await workflow.prepare(fixture.context(scope), expectedSourceRevision: source.revision)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await workflow.remove(plan, answer: fixture.answer(plan))
        }
        await expect(.cancelled) { _ = try await task.value }
        let prior = try await opened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertEqual(prior, source)
        let accepted = try await workflow.remove(plan, answer: fixture.answer(plan))
        guard case .removed = accepted else { return XCTFail("An untouched decision may still be confirmed") }
        try await opened.store.close()
    }

    func testFailedStorageWritePreservesLastGoodAndRequiresFreshDecision() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.add(to: first.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        try await first.store.close()

        let fault = try await fixture.open(fault: .diskFullBeforeSave)
        let workflow = fixture.removal(fault)
        let plan = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        await expect(.persistenceFailure) { _ = try await workflow.remove(plan, answer: fixture.answer(plan)) }
        let value = try await fault.catalog.source(source.id, deadline: fixture.deadline)
        let revision = try await fault.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(value, source)
        XCTAssertEqual(revision, plan.expectedStoreRevision)
        await expect(.unavailable) { _ = try await workflow.remove(plan, answer: fixture.answer(plan)) }
        try await fault.store.close()
    }

    func testUnknownBeforeCommitKeepsLastGoodAndReconciliationCannotRepeatTheWrite() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.add(to: first.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        try await first.store.close()

        let fault = try await fixture.open(fault: .unknownBeforeSave)
        let workflow = fixture.removal(fault)
        let plan = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        let result = try await workflow.remove(plan, answer: fixture.answer(plan))
        guard case .reconciliationRequired(let failure, let receipt) = result else { return XCTFail("Expected uncertainty") }
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        XCTAssertEqual(receipt?.batchID, plan.batchID)
        let observed = try await workflow.reconcile(plan, current: context)
        guard case .reconciliationRequired = observed else { return XCTFail("No ledger must remain unconfirmed") }
        await expect(.unavailable) { _ = try await workflow.remove(plan, answer: fixture.answer(plan)) }
        let readback = try await fault.catalog.source(source.id, deadline: fixture.deadline)
        let revision = try await fault.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(readback, source)
        XCTAssertEqual(revision, plan.expectedStoreRevision)
        try await fault.store.close()
    }

    func testLostOwnerReplyIsReconciledAgainstOriginalLedgerAfterReopen() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.add(to: first.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        let interrupted = fixture.removal(first, afterDetach: {
            throw SourceRemovalFixtureError.unexpected
        })
        let plan = try await interrupted.prepare(context, expectedSourceRevision: source.revision)
        let result = try await interrupted.remove(plan, answer: fixture.answer(plan))
        guard case .reconciliationRequired(let failure, nil) = result else { return XCTFail("Lost reply must retain attempt") }
        XCTAssertEqual(failure.operationID, context.operation.operationID)
        XCTAssertEqual(failure.attemptID, context.operation.attemptID)
        XCTAssertFalse(String(describing: failure).contains(source.id.rawValue.uuidString))
        XCTAssertFalse(String(reflecting: result).contains("private-source-removal"))
        try await first.store.close()

        let reopened = try await fixture.open()
        let reconciler = fixture.removal(reopened)
        let before = try await reopened.catalog.revision(deadline: fixture.deadline)
        let wrong = fixture.context(context.scope)
        await expect(.staleGeneration) { _ = try await reconciler.reconcile(plan, current: wrong) }
        let recovery = CatalogRequestContext(operation: context.operation, scope: context.scope, generations: context.generations,
            sourceGeneration: context.sourceGeneration, deadline: .init(instant: .init(uptimeNanoseconds: 300)))
        let outcome = try await reconciler.reconcile(plan, current: recovery)
        guard case .removed(let receipt, let commit) = outcome else { return XCTFail("Expected the durable original receipt") }
        XCTAssertEqual(commit.batchID, plan.batchID)
        XCTAssertEqual(receipt.removalRevision, source.revision + 1)
        XCTAssertEqual(commit.resultingRevision, before)
        let after = try await reopened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        try await reopened.store.close()
    }

    func testCacheFailureRetainsConfirmedRemovalAndExactOutstandingCandidates() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(to: opened.catalog)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        let first = try await fixture.cache(source, context: context, kind: "catalog-icon", in: opened)
        let second = try await fixture.cache(source, context: context, kind: "catalog-screenshot", in: opened)
        let workflow = fixture.removal(opened, caches: [first.reference, second.reference], retireCache: { entry, _ in
            XCTAssertEqual(entry, first.reference)
            throw SourceRemovalFixtureError.unexpected
        })
        let duplicate = fixture.removal(opened, caches: [first.reference, first.reference])
        await expect(.integrityFailure) { _ = try await duplicate.prepare(context, expectedSourceRevision: source.revision) }
        let plan = try await workflow.prepare(context, expectedSourceRevision: source.revision)
        let result = try await workflow.remove(plan, answer: fixture.answer(plan))
        guard case .cacheRetirementPending(let commit, let retired, let leased, let remaining, let failure) = result else {
            return XCTFail("Expected separate cache recovery after the confirmed catalog effect")
        }
        XCTAssertEqual(commit.disposition, .committed)
        XCTAssertEqual(commit.batchID, plan.batchID)
        XCTAssertEqual(retired, 0)
        XCTAssertEqual(leased, 0)
        XCTAssertEqual(remaining, [first.reference, second.reference])
        XCTAssertEqual(failure.effectCertainty, .partial)
        XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        let current = try await opened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertTrue(current?.tombstoned == true)
        let firstBinding = try await fixture.cacheRecord(first.reference, in: opened)
        let secondBinding = try await fixture.cacheRecord(second.reference, in: opened)
        XCTAssertNotNil(firstBinding)
        XCTAssertNotNil(secondBinding)
        try await opened.store.close()
    }

    func testRemovalCancelsOnlyTheMatchingInFlightRefreshAndFencesItsLateResponse() async throws {
        let fixture = try SourceRemovalFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let removed = try await fixture.add(to: opened.catalog)
        let retained = try await fixture.add(to: opened.catalog, url: "https://retained.example/feed")
        let requests = try await [fixture.refreshRequest(removed), fixture.refreshRequest(retained)]
        let arrivals = expectation(description: "Both catalog transports are pending")
        arrivals.expectedFulfillmentCount = 2
        let cancelled = expectation(description: "The removed source transport receives cancellation")
        let gate = SourceRemovalFetchGate()
        let response = try fixture.feed(version: "2.0.0")
        let refresh = SourceRefreshAndPerSourceErrors(installation: fixture.installation, clock: fixture.clock,
            observe: { try await opened.catalog.refreshBaseline($0) },
            fetch: { request in
                let selected = request.input.context.scope.sourceID
                let wasRemoved = selected == removed.id
                return await withTaskCancellationHandler {
                    arrivals.fulfill()
                    await gate.wait()
                    if !wasRemoved { XCTAssertFalse(Task.isCancelled) }
                    return .feed(.init(data: response, finalURL: request.input.url))
                } onCancel: {
                    XCTAssertTrue(wasRemoved)
                    cancelled.fulfill()
                }
            },
            merge: { try await opened.catalog.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await opened.catalog.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await opened.catalog.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        let task = Task { try await refresh.refresh(requests) }
        await fulfillment(of: [arrivals], timeout: 10)

        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: removed.id))
        let workflow = fixture.removal(opened, cancelRefresh: { id, generation in
            await refresh.cancelForRemoval(id, generation: generation)
        })
        let plan = try await workflow.prepare(context, expectedSourceRevision: removed.revision)
        let removal = try await workflow.remove(plan, answer: fixture.answer(plan))
        await fulfillment(of: [cancelled], timeout: 10)
        await gate.release()
        let results = try await task.value
        guard case .removed = removal else { return XCTFail("Expected committed removal") }
        XCTAssertEqual(results.map(\.sourceID), [removed.id, retained.id])
        guard case .failed(let stopped, let lastGood) = results.first?.outcome else {
            return XCTFail("Expected cancelled source refresh")
        }
        XCTAssertEqual(stopped.code, .cancelled)
        XCTAssertEqual(lastGood, removed.lastGood)
        XCTAssertNil(results.first?.receipt)
        guard case .updated(let updated) = results.last?.outcome else { return XCTFail("Sibling source must still refresh") }
        XCTAssertEqual(updated.sourceID, retained.id)
        let tombstone = try await opened.catalog.source(removed.id, deadline: fixture.deadline)
        XCTAssertEqual(tombstone?.lastGood, removed.lastGood)
        XCTAssertTrue(tombstone?.tombstoned == true)
        try await opened.store.close()
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct SourceRemovalFixture: Sendable {
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let root: URL
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))
    let clock = SourceRemovalClock()
    let bytes = Data("Synthetic independent retained content".utf8)
    let originalBundleID = OriginalBundleID("example.Removal")

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0007-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
    }

    struct Opened {
        let store: PrivateStore
        let catalog: CatalogRepository
        let artifacts: ArtifactsRepository
        let files: ProtectedFileStore
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open(fault: PrivateStoreFault = .none) async throws -> Opened {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"),
            installationID: installation, clock: clock, fault: fault)
        guard case .ready = try await store.open(schema) else { throw SourceRemovalFixtureError.unexpected }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: SourceRemovalBytes(bytes: bytes), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return .init(store: store, catalog: try CatalogRepository(store: store, schema: schema,
            installationID: installation, artifacts: artifacts, clock: clock), artifacts: artifacts, files: files)
    }

    func context(_ scope: Scope, generation: SourceGeneration = .init(rawValue: 1),
                 deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope, generations: .init(), sourceGeneration: generation, deadline: deadline ?? self.deadline)
    }

    func feed(version: String = "1.0.0") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "name": "Synthetic catalog",
            "apps": [[
                "name": "Private Source Removal Fixture", "bundleIdentifier": originalBundleID.rawValue,
                "developerName": "Fixture", "localizedDescription": "Fixture",
                "iconURL": "https://assets.example/icon.png",
                "versions": [["version": version, "date": "2025-01-03", "size": bytes.count,
                              "downloadURL": "https://assets.example/app.ipa", "localizedDescription": "Fixture"]]
            ]]
        ], options: .sortedKeys)
    }

    func add(to repo: CatalogRepository, url: String = "https://source.example/private-source-removal") async throws
        -> CatalogSourceRecord {
        let request = try SourceInput(url: XCTUnwrap(URL(string: url)), context: context(Scope(installationID: installation)))
        let bytes = try feed()
        let admission = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repo.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in .init(data: bytes, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repo.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let addition = try await admission.preview(request, policy: FetchPolicy(context: request.context, expectedRevision: 0))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: addition.candidate,
            trustChoice: .metadataAndReleaseSelection, context: request.context, expiresAt: deadline)
        let result = try await admission.add(addition, consent: consent, batchID: UUID())
        let source = try await repo.source(XCTUnwrap(result.admittedSourceID), deadline: deadline)
        return try XCTUnwrap(source)
    }

    func removal(
        _ opened: Opened, installed: InstalledApplicationRecord? = nil, caches: [CatalogCacheReference] = [],
        permitsRemoval: Bool = true, afterDetach: @escaping @Sendable () throws -> Void = {},
        cancelRefresh: @escaping SourceRemoval.CancelRefresh = { _, _ in },
        retireCache: @escaping SourceRemoval.RetireCache = { _, _ in throw SourceRemovalFixtureError.unexpected }
    ) -> SourceRemoval {
        SourceRemoval(installation: installation, clock: clock, observe: { context in
            let id = try XCTUnwrap(context.scope.sourceID)
            let baseline = try await opened.catalog.removalBaseline(id, context: context)
            var retained: [InstalledApplicationRecord] = []
            if let installed {
                let row = try await opened.store.read(owner: .appManagement,
                    key: .installedApplication(installed.installedApplicationID), scope: installed.scope, generations: .init())
                guard case .installedApplication(let current) = row, current == installed else {
                    throw SourceRemovalFixtureError.unexpected
                }
                retained = [current]
            }
            return .init(source: baseline.source, revision: baseline.revision, installedAssociations: retained,
                cacheReferences: caches, permitsRemoval: permitsRemoval)
        }, detach: { plan in
            let receipt = try await opened.catalog.remove(plan.sourceID, context: plan.context,
                expectedSourceRevision: plan.expectedSourceRevision, expected: plan.expectedStoreRevision, batchID: plan.batchID)
            try afterDetach()
            return receipt
        }, reconcile: { plan, current in
            try await opened.catalog.reconcileRemoval(plan.sourceID, context: current,
                expectedSourceRevision: plan.expectedSourceRevision, expected: plan.expectedStoreRevision, batchID: plan.batchID)
        }, cancelRefresh: cancelRefresh, retireCache: retireCache)
    }

    func answer(_ plan: SourceRemoval.Plan, choice: DecisionChoice = .approve) -> DecisionAnswer {
        .init(requestID: plan.decision.id, operationID: plan.context.operation.operationID,
            attemptID: plan.context.operation.attemptID, generations: plan.context.generations, choice: choice)
    }

    func query(_ source: CatalogSourceRecord) throws -> ReleaseQuery {
        let key = try XCTUnwrap(source.applications.first)
        let scope = try Scope(installationID: installation, appID: .catalog(key), sourceID: source.id)
        return try ReleaseQuery(sourceApplication: key, targetOS: CatalogOSVersion("15.0"), platform: .init("ios"),
            catalogRevision: XCTUnwrap(source.lastGood), context: context(scope, generation: source.generation))
    }

    func select(_ release: ReleaseDescriptor, query: ReleaseQuery, in opened: Opened) async throws -> AcquisitionSpec {
        let target = try TargetCompatibility(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS,
            platform: query.platform, catalogRevision: query.catalogRevision, context: query.context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: release.catalogRevision.corpusDigest)))
        return try await opened.catalog.select(release.id, target: target, expected: opened.catalog.revision(deadline: deadline),
            batchID: UUID())
    }

    func installationRecord(for release: ReleaseDescriptor, in opened: Opened) async throws
        -> (record: InstalledApplicationRecord, artifact: ArtifactRef, file: ProtectedFileReference, original: OriginalPayloadRequest) {
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.Removal.Installed"))
        let scope = try Scope(installationID: installation, deviceID: device, appID: .installed(app),
            sourceID: release.key.sourceApplication.sourceID)
        let context = context(scope)
        let payload = try await retainableArtifact("ipa", context: context, in: opened)
        let installed = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: app,
            revision: .init(rawValue: 1), scope: scope, mainBundlePath: .init(rawValue: "Payload/Fixture.app"),
            originalMainBundleID: originalBundleID, extensions: [], releaseID: release.id, artifactID: payload.artifact.id,
            manifestID: .init(digest: payload.file.digest), profileBindings: [], version: "1.0.0",
            installedAt: Date(timeIntervalSince1970: 1_800_000_100), activity: .active, evidence: .init(level: .independentlyObserved))
        let batch = try OwnerMutationPlan(id: UUID(), owner: .appManagement, operation: context.operation,
            scope: scope, generations: context.generations, deadline: deadline, mutations: [.upsert(.installedApplication(installed))])
        let expected = try await opened.store.revision(for: scope, generations: context.generations)
        let saved = try await opened.store.commit(.ownerChanges(batch), expectedRevision: expected)
        XCTAssertEqual(saved.disposition, .committed)
        return (installed, payload.artifact, payload.file, payload.original)
    }

    func cache(_ source: CatalogSourceRecord, context: CatalogRequestContext, kind: String, in opened: Opened) async throws
        -> (reference: CatalogCacheReference, original: OriginalPayloadRequest) {
        let saved = try await retainableArtifact(kind, context: context, in: opened)
        let lastGood = try XCTUnwrap(source.lastGood)
        let expected = try await opened.store.revision(for: context.scope, generations: context.generations)
        let hold = try await opened.catalog.holdCache(original: saved.original, revision: lastGood, heldRelease: nil,
            context: context, expected: expected, batchID: UUID())
        XCTAssertEqual(hold.disposition, .committed)
        let reference = try CatalogCacheReference(sourceID: source.id, catalogRevision: lastGood, artifact: saved.artifact,
                                                  file: saved.file, heldRelease: nil)
        return (reference, saved.original)
    }

    func cacheRecord(_ ref: CatalogCacheReference, in opened: Opened) async throws -> OwnerStoreRecord? {
        try await opened.store.read(owner: .catalog, key: .catalogOwner(installation, CatalogOwnerRecord.cache(ref).key),
            scope: ref.file.scope, generations: ref.file.generations)
    }

    func retire(_ reference: CatalogCacheReference, in opened: Opened, context: CatalogRequestContext) async throws {
        let expected = try await opened.store.revision(for: reference.file.scope, generations: reference.file.generations)
        let receipt = try await opened.catalog.releaseCache(reference, context: context, expected: expected, batchID: UUID())
        if case .unknown(let failure) = receipt.disposition { throw failure }
    }

    func refreshRequest(_ source: CatalogSourceRecord) async throws -> SourceRefreshRequest {
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: source.id))
        let revision = ConfigurationRevision(rawValue: 1)
        let global = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: globalScope, settings: [])
        let scoped = try ConfigSnapshot(id: .init(scope: sourceScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: sourceScope, settings: [])
        let port = try SourceRemovalConfiguration(snapshots: [globalScope: global, sourceScope: scoped],
            schema: M09Settings.configurationSchema())
        let configuration = try await M09Settings.loadGlobalConfiguration(from: port,
            expectedScope: globalScope, expectedRevision: revision)
        let overrides = try await M09Settings.loadSourceOverrides(from: port,
            expectedScope: sourceScope, expectedRevision: revision)
        let policy = try FetchPolicy(context: context(sourceScope.identity, generation: source.generation),
            expectedRevision: source.revision)
        return try SourceRefreshRequest(policy: policy, configuration: .init(global: configuration, source: overrides))
    }

    private func retainableArtifact(_ kind: String, context: CatalogRequestContext, in opened: Opened) async throws
        -> (artifact: ArtifactRef, file: ProtectedFileReference, original: OriginalPayloadRequest) {
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init(kind)),
            byteCount: UInt64(bytes.count), manifestID: nil, storageReferenceID: UUID())
        let draft = try ProtectedFileStage(id: artifact.storageReferenceID, source: .artifact(artifact),
            operation: context.operation, scope: context.scope, generations: context.generations,
            digest: digest, byteCount: artifact.byteCount, deadline: deadline)
        let authorization = try FileScope(rootID: installation.rawValue, owner: .artifacts, operation: context.operation,
            scope: context.scope, generations: context.generations, allowedActions: [.write, .rename], deadline: deadline)
        let staged = try await opened.files.files(.stage(draft), authorization: authorization)
        guard case .staged(let temporary) = staged.outcome else { throw SourceRemovalFixtureError.unexpected }
        let promoted = try await opened.files.files(.promote(temporary, expectedRevision: temporary.revision), authorization: authorization)
        guard case .promoted(let file) = promoted.outcome else { throw SourceRemovalFixtureError.unexpected }
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        let expected = try await opened.store.revision(for: context.scope, generations: context.generations)
        let saved = try await opened.artifacts.publish(record, operation: context.operation,
            expected: expected, batchID: UUID(), deadline: deadline)
        XCTAssertEqual(saved.disposition, .committed)
        let original = try OriginalPayloadRequest(artifactID: artifact.id, byteCount: artifact.byteCount, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: deadline)
        return (artifact, file, original)
    }
}

private struct SourceRemovalClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private struct SourceRemovalBytes: ProtectedFileSourceAccess {
    let bytes: Data
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source, artifact.byteCount == bytes.count else {
            throw SourceRemovalFixtureError.unexpected
        }
        try bytes.withUnsafeBytes(body)
    }
}

private enum SourceRemovalFixtureError: Error { case unexpected }

private struct SourceRemovalConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let stored = snapshots[scope], schema.validateSnapshot(stored).isEmpty else {
            throw SourceRemovalFixtureError.unexpected
        }
        return stored
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw SourceRemovalFixtureError.unexpected
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw SourceRemovalFixtureError.unexpected }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw SourceRemovalFixtureError.unexpected
    }
}

private actor SourceRemovalFetchGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
