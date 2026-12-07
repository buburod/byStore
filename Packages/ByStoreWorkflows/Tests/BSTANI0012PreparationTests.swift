import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest
import os

@MainActor
final class BSTANI0012PreparationTests: XCTestCase {
    func testFetchIsCandidateOnlyAndLatestRefreshWinsWithoutDiscardingSavedRows() async throws {
        let fixture = try Fixture()
        let reads = SuspendedCalls<ProviderRegistryEndpoint, Data>()
        let owner = try fixture.workflow(reader: ListReader(reads: reads))
        var updates = try await owner.observeRegistry().makeAsyncIterator()
        let initial = await updates.next()
        XCTAssertEqual(initial?.savedRows, fixture.saved.providerRegistry)
        XCTAssertEqual(initial?.refresh, .idle)
        XCTAssertNil(initial?.lastGood)

        let first = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let firstRead = await reads.next()
        XCTAssertEqual(firstRead.input.canonicalASCII, "https://servers.sidestore.io/servers.json")
        let refreshing = await updates.next()
        XCTAssertEqual(refreshing?.refresh, .refreshing)
        let second = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let secondRead = await reads.next()
        await reads.finish(secondRead, with: .success(Data("[]".utf8)))
        let refreshed = try await second.value
        XCTAssertEqual(refreshed.refresh, .refreshed)
        XCTAssertEqual(refreshed.lastGood?.rows.entries, [])
        XCTAssertEqual(refreshed.lastGood?.registryID, fixture.saved.id)
        XCTAssertEqual(refreshed.savedRows, fixture.saved.providerRegistry)

        await reads.finish(firstRead, with: .success(Self.alternateList))
        await assertFailure(.staleGeneration) { _ = try await first.value }
        var replacement = try await owner.observeRegistry().makeAsyncIterator()
        let replacedObservation = await replacement.next()
        XCTAssertEqual(replacedObservation, refreshed)
        let writes = await fixture.configuration.writes
        XCTAssertEqual(writes, 0)
    }

    func testOfflineAndFailureRetainLastGoodAndCancelOnlyTheRequestedRead() async throws {
        let fixture = try Fixture()
        let reads = SuspendedCalls<ProviderRegistryEndpoint, Data>()
        let owner = try fixture.workflow(reader: ListReader(reads: reads))
        let first = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let firstRead = await reads.next()
        await reads.finish(firstRead, with: .success(Self.alternateList))
        let lastGood = try await first.value.lastGood
        XCTAssertEqual(lastGood?.rows.entries.count, 1)

        let malformed = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let malformedRead = await reads.next()
        await reads.finish(malformedRead, with: .success(Data("[{\"name\":false}]".utf8)))
        let failed = try await malformed.value
        guard case .failed(let failure) = failed.refresh else { return XCTFail("Expected a typed refresh failure") }
        XCTAssertEqual(failure.code, .invalidInput)
        XCTAssertEqual(failed.lastGood, lastGood)
        XCTAssertEqual(failed.savedRows, fixture.saved.providerRegistry)

        let cancelled = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let cancelledRead = await reads.next()
        cancelled.cancel()
        await reads.finish(cancelledRead, with: .success(Data("[]".utf8)))
        await assertFailure(.cancelled) { _ = try await cancelled.value }

        let obsolete = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let obsoleteRead = await reads.next()
        let offline = try fixture.globalSnapshot(revision: 2, rows: .empty, offline: true)
        await fixture.configuration.replace(offline)
        var observation = try await owner.observeRegistry().makeAsyncIterator()
        let offlineUpdate = await observation.next()
        XCTAssertEqual(offlineUpdate?.refresh, .offline)
        XCTAssertEqual(offlineUpdate?.savedRows.entries, [])
        XCTAssertEqual(offlineUpdate?.lastGood, lastGood)
        await reads.finish(obsoleteRead, with: .success(Data("[]".utf8)))
        await assertFailure(.staleGeneration) { _ = try await obsolete.value }
        let refreshOffline = try await owner.refreshRegistry(expected: offline.id, deadline: fixture.deadline)
        XCTAssertEqual(refreshOffline, offlineUpdate)
        let invoked = await reads.callCount
        XCTAssertEqual(invoked, 4)
    }

    func testCancellingAnObserverLeavesAnotherObserverAndUnavailableAuthorityDistinct() async throws {
        let fixture = try Fixture()
        let owner = try fixture.workflow()
        let waiting = SuspendedCalls<ProviderRegistryObservation, Void>()
        let stream = try await owner.observeRegistry()
        let listener = Task {
            for await observation in stream {
                _ = try await waiting.call(observation)
            }
        }
        let initial = await waiting.next()
        XCTAssertEqual(initial.input.refresh, .unavailable)
        XCTAssertEqual(initial.input.savedRows, fixture.saved.providerRegistry)
        listener.cancel()
        await waiting.finish(initial, with: .success(()))
        try await listener.value
        await fixture.configuration.waitForActiveObservationCount(0)

        var current = try await owner.observeRegistry().makeAsyncIterator()
        let observed = await current.next()
        XCTAssertEqual(observed, initial.input)
        let activeSubscriptions = await fixture.configuration.activeObservationCount
        XCTAssertEqual(activeSubscriptions, 1, "A new observer attaches one fresh M02 subscription")
        let runtime = try await owner.providerStatus(for: fixture.scope, selection: fixture.selection)
        XCTAssertNil(runtime)
        await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }
    }

    func testRegistryObservationSubscribesToTheM02SnapshotAuthority() async throws {
        let fixture = try Fixture()
        let owner = try fixture.workflow()
        var updates = try await owner.observeRegistry().makeAsyncIterator()
        let initial = await updates.next()
        XCTAssertEqual(initial?.savedID, fixture.saved.id)
        let external = try fixture.globalSnapshot(revision: 2, rows: .empty)
        await fixture.configuration.replace(external)
        let changed = await updates.next()
        XCTAssertEqual(changed?.savedID, external.id)
        XCTAssertEqual(changed?.savedRows, .empty)
        XCTAssertEqual(changed?.refresh, .unavailable)
        XCTAssertNil(changed?.lastGood, "A saved edit must not establish live-list evidence")

        let subscriptions = await fixture.configuration.observationSubscriptionCount
        XCTAssertEqual(subscriptions, 1)
    }

    func testNormalM02ObservationCompletionPublishesUnavailableThenTerminatesAndCanRestart() async throws {
        let fixture = try Fixture()
        let owner = try fixture.workflow()
        let stream = try await owner.observeRegistry()
        let terminal = expectation(description: "Downstream observer ends after upstream completion")
        let capture = RegistryObservationCapture()
        let listener = Task { @MainActor in
            var updates = stream.makeAsyncIterator()
            while let update = await updates.next() {
                await capture.append(update)
            }
            await capture.markEnded()
            terminal.fulfill()
        }
        let initial = await capture.value(at: 0)
        XCTAssertEqual(initial?.savedID, fixture.saved.id)
        await fixture.configuration.finishObservations(for: fixture.saved.scope)
        await fulfillment(of: [terminal], timeout: 1.0)
        guard await capture.didEnd else {
            listener.cancel()
            _ = await listener.result
            return XCTFail("The downstream observer remained attached after upstream completion")
        }
        let terminalValues = await capture.values
        guard case .failed(let failure)? = terminalValues.last?.refresh else {
            listener.cancel()
            return XCTFail("Normal upstream completion must publish an explicit unavailable state")
        }
        XCTAssertEqual(failure.code, .unavailable)
        await listener.value
        await fixture.configuration.waitForActiveObservationCount(0)

        var replacement = try await owner.observeRegistry().makeAsyncIterator()
        let restarted = await replacement.next()
        XCTAssertEqual(restarted?.savedID, fixture.saved.id)
        XCTAssertEqual(restarted?.refresh, .unavailable)
        let subscriptionCount = await fixture.configuration.observationSubscriptionCount
        XCTAssertEqual(subscriptionCount, 2)
    }

    func testFailedM02ObservationPublishesFailurePreservesLastGoodAndTerminates() async throws {
        let fixture = try Fixture()
        let reads = SuspendedCalls<ProviderRegistryEndpoint, Data>()
        let owner = try fixture.workflow(reader: ListReader(reads: reads))
        let refreshed = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let pendingRead = await reads.next()
        await reads.finish(pendingRead, with: .success(Self.alternateList))
        let lastGood = try await refreshed.value.lastGood

        let stream = try await owner.observeRegistry()
        let terminal = expectation(description: "Downstream observer ends after upstream failure")
        let capture = RegistryObservationCapture()
        let listener = Task { @MainActor in
            var updates = stream.makeAsyncIterator()
            while let update = await updates.next() {
                await capture.append(update)
            }
            await capture.markEnded()
            terminal.fulfill()
        }
        _ = await capture.value(at: 0)
        await fixture.configuration.finishObservations(
            for: fixture.saved.scope, with: TestFailure.make(.backendFailure)
        )
        await fulfillment(of: [terminal], timeout: 1.0)
        guard await capture.didEnd else {
            listener.cancel()
            _ = await listener.result
            return XCTFail("The downstream observer remained attached after upstream failure")
        }
        let terminalValues = await capture.values
        guard case .failed(let failure)? = terminalValues.last?.refresh else {
            listener.cancel()
            return XCTFail("An upstream failure must be visible before termination")
        }
        XCTAssertEqual(failure.code, .backendFailure)
        XCTAssertEqual(terminalValues.last?.lastGood, lastGood)
        await listener.value
    }

    func testOutOfOrderM02SnapshotFailsClosedWithoutReplacingNewerSavedRegistry() async throws {
        let fixture = try Fixture()
        let owner = try fixture.workflow()
        var updates = try await owner.observeRegistry().makeAsyncIterator()
        _ = await updates.next()

        let current = try fixture.globalSnapshot(revision: 2, rows: .empty)
        await fixture.configuration.replace(current)
        let currentUpdate = await updates.next()
        XCTAssertEqual(currentUpdate?.savedID, current.id)
        XCTAssertEqual(currentUpdate?.savedRows, .empty)

        await fixture.configuration.emit(fixture.saved)
        let rejectedOlderUpdate = await updates.next()
        XCTAssertEqual(rejectedOlderUpdate?.savedID, current.id)
        XCTAssertEqual(rejectedOlderUpdate?.savedRows, .empty)
        guard case .failed(let failure) = rejectedOlderUpdate?.refresh else {
            return XCTFail("An out-of-order M02 observation must fail closed")
        }
        XCTAssertEqual(failure.code, .staleGeneration)
    }

    func testMultipleRegistryObserversShareOneM02SubscriptionAndReceiveExternalChanges() async throws {
        let fixture = try Fixture()
        let owner = try fixture.workflow()
        var first = try await owner.observeRegistry().makeAsyncIterator()
        let firstInitial = await first.next()
        XCTAssertEqual(firstInitial?.savedID, fixture.saved.id)
        var second = try await owner.observeRegistry().makeAsyncIterator()
        let secondInitial = await second.next()
        XCTAssertEqual(secondInitial?.savedID, fixture.saved.id)

        let updated = try fixture.globalSnapshot(revision: 2, rows: .empty, offline: true)
        await fixture.configuration.replace(updated)
        let firstUpdate = await first.next()
        let secondUpdate = await second.next()
        XCTAssertEqual(firstUpdate?.savedID, updated.id)
        XCTAssertEqual(secondUpdate?.savedID, updated.id)
        XCTAssertEqual(firstUpdate?.refresh, .offline)
        XCTAssertEqual(secondUpdate?.savedRows, .empty)
        let subscriptionCount = await fixture.configuration.observationSubscriptionCount
        XCTAssertEqual(subscriptionCount, 1)
    }

    func testExternalM02ChangeSupersedesRefreshWithoutPromotingItsCandidate() async throws {
        let fixture = try Fixture()
        let reads = SuspendedCalls<ProviderRegistryEndpoint, Data>()
        let owner = try fixture.workflow(reader: ListReader(reads: reads))
        var updates = try await owner.observeRegistry().makeAsyncIterator()
        _ = await updates.next()
        let refresh = Task { try await owner.refreshRegistry(expected: fixture.saved.id, deadline: fixture.deadline) }
        let pending = await reads.next()
        _ = await updates.next() // refreshing

        let saved = try fixture.globalSnapshot(revision: 2, rows: .empty)
        await fixture.configuration.replace(saved)
        let external = await updates.next()
        XCTAssertEqual(external?.savedID, saved.id)
        XCTAssertEqual(external?.savedRows, .empty)
        await reads.finish(pending, with: .success(Self.alternateList))
        await assertFailure(.staleGeneration) { _ = try await refresh.value }
        var latest = try await owner.observeRegistry().makeAsyncIterator()
        let latestObservation = await latest.next()
        XCTAssertEqual(latestObservation?.savedID, saved.id)
    }

    func testAcquiredLeaseIsReleasedWhenPostAcquireReadbackBecomesStale() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime(changeStatusAfterAcquire: true)
        let owner = try fixture.workflow(runtime: driver)

        await assertFailure(.staleGeneration) { _ = try await owner.acquire(fixture.request) }

        let activeLeases = await driver.activeLeaseCount
        XCTAssertEqual(activeLeases, 0)
        let releaseCount = await driver.releaseCount
        XCTAssertEqual(releaseCount, 1)
    }

    func testScopeMismatchAndChangedQualificationReleaseRejectedAcquisitions() async throws {
        let scoped = try Fixture(local: true)
        let foreignScope = ProviderScope(
            installationID: InstallationID(rawValue: UUID(uuid: (
                0xB5, 0x57, 0x12, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 8
            ))), owner: scoped.scope.owner,
            revision: scoped.scope.revision
        )
        let wrongScopeRuntime = scoped.runtime(leaseScopeOverride: foreignScope)
        let wrongScopeOwner = try scoped.workflow(runtime: wrongScopeRuntime)
        await assertFailure(.staleGeneration) { _ = try await wrongScopeOwner.acquire(scoped.request) }
        let wrongScopeLeases = await wrongScopeRuntime.activeLeaseCount
        let wrongScopeReleases = await wrongScopeRuntime.releaseCount
        XCTAssertEqual(wrongScopeLeases, 0)
        XCTAssertEqual(wrongScopeReleases, 1)

        let qualified = try Fixture(local: true)
        let qualificationRuntime = qualified.runtime(removeQualificationAfterAcquire: true)
        let qualificationOwner = try qualified.workflow(runtime: qualificationRuntime)
        await assertFailure(.staleGeneration) { _ = try await qualificationOwner.acquire(qualified.request) }
        let remainingLeases = await qualificationRuntime.activeLeaseCount
        let qualificationReleases = await qualificationRuntime.releaseCount
        XCTAssertEqual(remainingLeases, 0)
        XCTAssertEqual(qualificationReleases, 1)
    }

    func testRejectedSecondAcquisitionDoesNotReleaseAnAlreadyTransferredLease() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        let admitted = try await owner.acquire(fixture.request)
        await driver.setChangeStatusAfterAcquire(true)

        await assertFailure(.staleGeneration) { _ = try await owner.acquire(fixture.secondRequest) }
        let afterRejected = await driver.activeLeaseCount
        let rejectedReleaseCount = await driver.releaseCount
        XCTAssertEqual(afterRejected, 1)
        XCTAssertEqual(rejectedReleaseCount, 1)

        try await owner.release(admitted)
        let finalActive = await driver.activeLeaseCount
        XCTAssertEqual(finalActive, 0)
    }

    func testCancellationAfterAcquisitionReturnsLeaseReleasesExactlyOnce() async throws {
        let fixture = try Fixture(local: true)
        let acquires = SuspendedCalls<AnisetteRequest, Void>()
        let driver = fixture.runtime(acquires: acquires)
        let owner = try fixture.workflow(runtime: driver)
        let operation = Task { try await owner.acquire(fixture.request) }
        let pending = await acquires.next()
        operation.cancel()
        await acquires.finish(pending, with: .success(()))
        await assertFailure(.cancelled) { _ = try await operation.value }
        let active = await driver.activeLeaseCount
        let releases = await driver.releaseCount
        XCTAssertEqual(active, 0)
        XCTAssertEqual(releases, 1)
    }

    func testUnknownAcquireOutcomeRetainsExactRequestUntilExplicitReconciliation() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime(acquireOutcome: .untypedAfterAcquisition)
        let owner = try fixture.workflow(runtime: driver)
        do {
            _ = try await owner.acquire(fixture.request)
            XCTFail("An unclassified acquire outcome cannot return a lease")
        } catch let failure as ProviderAcquisitionRecoveryFailure {
            XCTAssertEqual(failure.primaryFailure.code, .unknownOutcome)
            XCTAssertEqual(failure.operationID, fixture.request.operation.operationID)
            XCTAssertEqual(failure.attemptID, fixture.request.operation.attemptID)
            XCTAssertFalse(String(describing: failure).contains(Fixture.sentinel))
            let activeBefore = await driver.activeLeaseCount
            XCTAssertEqual(activeBefore, 1)
            await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }
            try await owner.reconcileAcquisition(fixture.request)
        } catch {
            XCTFail("Expected exact acquisition recovery evidence")
        }
        let activeAfter = await driver.activeLeaseCount
        XCTAssertEqual(activeAfter, 0)
        _ = try await owner.previewTransition(fixture.intent)
    }

    func testUntypedPreparatoryReadFailureDoesNotDispatchOrFenceAcquisition() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime()
        await driver.failNextStatusRead(.untyped)
        let owner = try fixture.workflow(runtime: driver)

        do {
            _ = try await owner.acquire(fixture.request)
            XCTFail("The injected read failure must be returned")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .backendFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        } catch {
            XCTFail("A preparatory read failure must not become acquisition recovery evidence")
        }

        let firstDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(firstDispatchCount, 0)
        let lease = try await owner.acquire(fixture.request)
        try await owner.release(lease)
        let finalDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(finalDispatchCount, 1)
    }

    func testMisclassifiedUnknownReadFailureDoesNotCreateAnAcquisitionFence() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime()
        await driver.failNextStatusRead(.unknown)
        let owner = try fixture.workflow(runtime: driver)

        do {
            _ = try await owner.acquire(fixture.request)
            XCTFail("The injected status failure must be returned")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
        } catch {
            XCTFail("A read-only failure must not become an acquisition recovery record")
        }

        let firstDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(firstDispatchCount, 0)
        let lease = try await owner.acquire(fixture.request)
        try await owner.release(lease)
        let finalDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(finalDispatchCount, 1)
    }

    func testCancellationBeforeAcquireDispatchLeavesNoAcquisitionRecoveryFence() async throws {
        let fixture = try Fixture(local: true)
        let statusReads = SuspendedCalls<ProviderScope, ProviderRuntimeStatus?>()
        let driver = fixture.runtime(statusReads: statusReads)
        let owner = try fixture.workflow(runtime: driver)
        let operation = Task { try await owner.acquire(fixture.request) }
        let pending = await statusReads.next()

        operation.cancel()
        await statusReads.finish(pending, with: .success(fixture.initialStatus))
        await assertFailure(.cancelled) { _ = try await operation.value }

        let firstDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(firstDispatchCount, 0)
        let lease = try await owner.acquire(fixture.request)
        try await owner.release(lease)
        let finalDispatchCount = await driver.acquireInvocationCount
        XCTAssertEqual(finalDispatchCount, 1)
    }

    func testConcurrentAcquisitionReconciliationHasOneOwnerAndCanRetryAfterCancellation() async throws {
        let fixture = try Fixture(local: true)
        let reconciliations = SuspendedCalls<AnisetteRequest, Void>()
        let driver = fixture.runtime(
            reconciliations: reconciliations, acquireOutcome: .untypedAfterAcquisition
        )
        let owner = try fixture.workflow(runtime: driver)

        do {
            _ = try await owner.acquire(fixture.request)
            XCTFail("The unknown acquisition must be fenced")
        } catch is ProviderAcquisitionRecoveryFailure {
            // Continue with the exact request retained by the workflow.
        }

        let first = Task { try await owner.reconcileAcquisition(fixture.request) }
        let pending = await reconciliations.next()
        let duplicate = Task { try await owner.reconcileAcquisition(fixture.request) }
        await assertFailure(.unavailable) { try await duplicate.value }
        let dispatchedWhileFirstOwned = await driver.reconcileInvocationCount
        XCTAssertEqual(dispatchedWhileFirstOwned, 1)

        first.cancel()
        await reconciliations.finish(pending, with: .failure(TestFailure.make(.cancelled)))
        await assertFailure(.cancelled) { try await first.value }
        await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }

        try await owner.reconcileAcquisition(fixture.request)
        let afterRetry = await driver.activeLeaseCount
        XCTAssertEqual(afterRetry, 0)
        let finalReconcileCount = await driver.reconcileInvocationCount
        XCTAssertEqual(finalReconcileCount, 2)
        _ = try await owner.previewTransition(fixture.intent)
    }

    func testRejectedLeaseCleanupFailureRetainsExactOwnerAndRequiresExplicitReconciliation() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime(
            changeStatusAfterAcquire: true,
            releaseOutcome: .fail(TestFailure.make(.unknownOutcome, certainty: .unknown))
        )
        let owner = try fixture.workflow(runtime: driver)
        do {
            _ = try await owner.acquire(fixture.request)
            XCTFail("The stale lease must not be delivered")
        } catch let failure as ProviderCleanupRecoveryFailure {
            XCTAssertEqual(failure.primaryFailure.code, .staleGeneration)
            XCTAssertEqual(failure.cleanupFailure.code, .unknownOutcome)
            XCTAssertNotNil(failure.recoveryResourceID)
            XCTAssertFalse(String(describing: failure).contains(Fixture.sentinel))
            XCTAssertFalse(String(reflecting: failure).contains(Fixture.sentinel))
            await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }

            await driver.setReleaseOutcome(.succeed)
            try await owner.reconcileLeaseRelease(try XCTUnwrap(failure.recoveryResourceID))
        } catch {
            XCTFail("Expected redacted cleanup recovery evidence")
        }
        let active = await driver.activeLeaseCount
        let releases = await driver.releaseCount
        XCTAssertEqual(active, 0)
        XCTAssertEqual(releases, 2, "Only explicit reconciliation retries cleanup")
    }

    func testValidLeaseTransfersToCallerAndExactReleaseCannotReleaseTwice() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        let lease = try await owner.acquire(fixture.request)
        let activeBeforeRelease = await driver.activeLeaseCount
        XCTAssertEqual(activeBeforeRelease, 1)

        try await owner.release(lease)
        let activeAfterRelease = await driver.activeLeaseCount
        let releases = await driver.releaseCount
        XCTAssertEqual(activeAfterRelease, 0)
        XCTAssertEqual(releases, 1)
        await assertFailure(.staleGeneration) { try await owner.release(lease) }
        let finalReleases = await driver.releaseCount
        XCTAssertEqual(finalReleases, 1)
    }

    func testNoDrainTransitionUsesRuntimeAdmissionAndActivationReadback() async throws {
        let fixture = try Fixture(local: true, requiresDrain: false)
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        XCTAssertFalse(preview.status.requiresDrain)

        let result = try await owner.submitTransition(preview, interaction: .foreground)

        guard case .committed(let revision) = result else {
            return XCTFail("Expected activation through the no-drain runtime path")
        }
        XCTAssertEqual(revision.generation.rawValue, 2)
        let effects = await driver.effects
        XCTAssertEqual(effects, [.commit])
    }

    func testNoDrainPathRejectsSupersededPreviewAndPreservesCancellationAndUnknownCommitSemantics() async throws {
        let staleFixture = try Fixture(local: true, requiresDrain: false)
        let staleRuntime = staleFixture.runtime()
        let staleOwner = try staleFixture.workflow(runtime: staleRuntime)
        let older = try await staleOwner.previewTransition(staleFixture.intent)
        let current = try await staleOwner.previewTransition(staleFixture.intent)
        await assertFailure(.staleGeneration) { _ = try await staleOwner.submitTransition(older, interaction: .foreground) }
        let staleEffects = await staleRuntime.effects
        XCTAssertEqual(staleEffects, [])
        guard case .committed = try await staleOwner.submitTransition(current, interaction: .foreground) else {
            return XCTFail("The current no-drain preview should commit")
        }
        let currentEffects = await staleRuntime.effects
        XCTAssertEqual(currentEffects, [.commit])

        let cancellationFixture = try Fixture(local: true, requiresDrain: false)
        let commits = SuspendedCalls<ProviderActivation, Void>()
        let cancellationRuntime = cancellationFixture.runtime(commits: commits)
        let cancellationOwner = try cancellationFixture.workflow(runtime: cancellationRuntime)
        let cancellationPreview = try await cancellationOwner.previewTransition(cancellationFixture.intent)
        let operation = Task {
            try await cancellationOwner.submitTransition(cancellationPreview, interaction: .foreground)
        }
        let pendingCommit = await commits.next()
        operation.cancel()
        await commits.finish(pendingCommit, with: .success(()))
        guard case .committed = try await operation.value else {
            return XCTFail("A confirmed no-drain commit survives observer cancellation")
        }
        let cancellationEffects = await cancellationRuntime.effects
        XCTAssertEqual(cancellationEffects, [.commit])

        let unknownFixture = try Fixture(local: true, requiresDrain: false)
        let unknownCommits = SuspendedCalls<ProviderActivation, Void>()
        let unknownRuntime = unknownFixture.runtime(commits: unknownCommits)
        let unknownOwner = try unknownFixture.workflow(runtime: unknownRuntime)
        let unknownPreview = try await unknownOwner.previewTransition(unknownFixture.intent)
        let unknownOperation = Task {
            try await unknownOwner.submitTransition(unknownPreview, interaction: .foreground)
        }
        let unknownCommit = await unknownCommits.next()
        await unknownCommits.finish(unknownCommit, with: .failure(
            TestFailure.make(.unknownOutcome, certainty: .unknown)
        ))
        guard case .recoveryRequired(let failure) = try await unknownOperation.value else {
            return XCTFail("An unknown no-drain activation outcome must remain fenced")
        }
        XCTAssertEqual(failure.effectCertainty, .unknown)
        let unknownEffects = await unknownRuntime.effects
        XCTAssertEqual(unknownEffects, [])
        await assertFailure(.unavailable) { _ = try await unknownOwner.previewTransition(unknownFixture.intent) }
    }

    func testRequiredDrainCannotBeSkippedByCallingRuntimeActivationDirectly() async throws {
        let fixture = try Fixture(local: true, requiresDrain: true)
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        do {
            _ = try await driver.activate(ProviderActivation(preview: preview, decisionID: nil))
            XCTFail("Runtime independently requires the exact completed drain")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let effects = await driver.effects
        XCTAssertEqual(effects, [])
    }

    func testConsentIsOwnerOriginatedAndOneUseAndDrainIsBoundToSameTransition() async throws {
        let fixture = try Fixture()
        let answers = SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>()
        let drains = SuspendedCalls<ProviderActivation, Void>()
        let driver = fixture.runtime(drains: drains)
        let owner: any AnisettePreparationPort = try fixture.workflow(runtime: driver, decisions: Decisions(answers: answers))
        let preview = try await owner.previewTransition(fixture.intent)
        XCTAssertTrue(preview.status.requiresDrain)
        XCTAssertEqual(preview.disclosure?.operatorOrigin, "https://fixture-provider.example")
        XCTAssertEqual(preview.disclosure?.endpointDigest, fixture.row.endpoint.digest)
        XCTAssertEqual(preview.disclosure?.dataCategories, [.providerIdentifier, .adiState, .provisioningMessages])
        XCTAssertFalse(String(reflecting: preview).contains(Fixture.sentinel))
        let before = await driver.effects
        XCTAssertEqual(before, [])

        let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
        let decision = await answers.next()
        XCTAssertEqual(decision.input.disclosure, preview.disclosure)
        XCTAssertEqual(decision.input.request.choices, [.approve, .reject])
        XCTAssertEqual(decision.input.request.generations, fixture.intent.generations)
        XCTAssertEqual(decision.input.request.attemptID, fixture.intent.operation.attemptID)
        let waiting = await owner.transitionState(id: preview.id)
        XCTAssertEqual(waiting, .awaitingConsent)
        await assertFailure(.staleGeneration) { _ = try await owner.submitTransition(preview, interaction: .foreground) }
        await answers.finish(decision, with: .success(Self.answer(decision.input.request)))
        let drain = await drains.next()
        XCTAssertEqual(drain.input.preview, preview)
        XCTAssertEqual(drain.input.decisionID, decision.input.request.id)
        let draining = await owner.transitionState(id: preview.id)
        XCTAssertEqual(draining, .draining)
        await drains.finish(drain, with: .success(()))
        let result = try await operation.value
        guard case .committed(let revision) = result else { return XCTFail("Expected exact commit") }
        XCTAssertEqual(revision.providerID, fixture.selection.providerID)
        XCTAssertEqual(revision.generation.rawValue, 2)
        let effects = await driver.effects
        XCTAssertEqual(effects, [.drain, .commit])
        await assertFailure(.staleGeneration) { _ = try await owner.submitTransition(preview, interaction: .foreground) }
        let writes = await fixture.configuration.writes
        XCTAssertEqual(writes, 0)
    }

    func testDeclineExpirationCancellationAndHeadlessCannotReachDrain() async throws {
        let fixture = try Fixture()
        let answers = SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>()
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver, decisions: Decisions(answers: answers))
        let preview = try await owner.previewTransition(fixture.intent)
        await assertFailure(.unavailable) { _ = try await owner.submitTransition(preview, interaction: .backgroundReadOnly) }
        let noHeadlessPrompt = await answers.callCount
        XCTAssertEqual(noHeadlessPrompt, 0)

        for reason: FailureCode in [.userRejected, .deadlineExceeded, .cancelled, .unavailable] {
            let current = try await owner.previewTransition(fixture.intent)
            let operation = Task { try await owner.submitTransition(current, interaction: .foreground) }
            let pending = await answers.next()
            switch reason {
            case .userRejected:
                await answers.finish(pending, with: .success(Self.answer(pending.input.request, choice: .reject)))
            case .cancelled:
                operation.cancel()
                await answers.finish(pending, with: .success(Self.answer(pending.input.request)))
            default:
                await answers.finish(pending, with: .failure(TestFailure.make(reason)))
            }
            let result = try await operation.value
            XCTAssertEqual(Self.failureCode(result), reason)
        }
        let effects = await driver.effects
        XCTAssertTrue(effects.isEmpty)
    }

    func testGenericDecisionAdapterCannotDiscardDisclosure() async throws {
        let fixture = try Fixture()
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        let result = try await owner.submitTransition(preview, interaction: .foreground)
        XCTAssertEqual(Self.failureCode(result), .unavailable)
        let effects = await driver.effects
        XCTAssertTrue(effects.isEmpty)
    }

    func testOwnerRejectsAnApprovalReturnedAtItsExactDeadline() async throws {
        guard #available(macOS 13.0, iOS 16.0, *) else { throw XCTSkip("Requires the mutable test clock") }
        let fixture = try Fixture()
        let clock = MutableFixtureClock()
        let answers = SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>()
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver, decisions: Decisions(answers: answers), clock: clock)
        let preview = try await owner.previewTransition(fixture.intent)
        let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
        let pending = await answers.next()
        clock.set(pending.input.request.deadline.instant)
        await answers.finish(pending, with: .success(Self.answer(pending.input.request)))
        let result = try await operation.value
        let effects = await driver.effects
        XCTAssertEqual(Self.failureCode(result), .deadlineExceeded)
        XCTAssertTrue(effects.isEmpty)
    }

    func testAnswerFromARealSupersededRequestCannotAuthorizeAnotherPreview() async throws {
        let fixture = try Fixture()
        let answers = SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>()
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver, decisions: Decisions(answers: answers))
        let first = try await owner.previewTransition(fixture.intent)
        let original = Task { try await owner.submitTransition(first, interaction: .foreground) }
        let abandoned = await answers.next()
        let delayedApproval = Self.answer(abandoned.input.request)
        original.cancel()
        await answers.finish(abandoned, with: .failure(TestFailure.make(.cancelled)))
        let cancelled = try await original.value
        XCTAssertEqual(Self.failureCode(cancelled), .cancelled)

        let second = try await owner.previewTransition(fixture.intent)
        let replacement = Task { try await owner.submitTransition(second, interaction: .foreground) }
        let current = await answers.next()
        XCTAssertNotEqual(current.input.request.id, delayedApproval.requestID)
        await answers.finish(current, with: .success(delayedApproval))
        let result = try await replacement.value
        XCTAssertEqual(Self.failureCode(result), .staleGeneration)
        let effects = await driver.effects
        XCTAssertTrue(effects.isEmpty)
    }

    func testObsoleteDecisionAndChangeOfDisclosureOrSettingsRejectBeforeDrain() async throws {
        for change in ["request", "policy", "settings", "registry"] {
            let fixture = try Fixture()
            let answers = SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>()
            let driver = fixture.runtime()
            let owner = try fixture.workflow(runtime: driver, decisions: Decisions(answers: answers))
            let preview = try await owner.previewTransition(fixture.intent)
            let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
            let pending = await answers.next()
            let answer: DecisionAnswer
            if change == "request" {
                answer = Self.answer(pending.input.request, requestID: DecisionID(rawValue: UUID()))
            } else {
                answer = Self.answer(pending.input.request)
            }
            if change == "policy" { await driver.replace(try fixture.status(revision: 2)) }
            if change == "settings" { await fixture.configuration.replace(try fixture.settingsSnapshot(revision: 2)) }
            if change == "registry" {
                await fixture.configuration.replace(try fixture.globalSnapshot(revision: 2, rows: .empty))
            }
            await answers.finish(pending, with: .success(answer))
            let result = try await operation.value
            XCTAssertEqual(Self.failureCode(result), .staleGeneration, change)
            let effects = await driver.effects
            XCTAssertTrue(effects.isEmpty, change)
        }
    }

    func testEndpointAndScopeAreMatchedAgainstIndependentReadbacks() async throws {
        let fixture = try Fixture()
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        await driver.replace(try fixture.status(revision: 2, matchingEndpoint: false))
        await assertFailure(.staleGeneration) { _ = try await owner.previewTransition(fixture.intent) }
        let wrongOwner = ProviderScope(
            installationID: fixture.scope.installationID,
            owner: .account(AccountID(rawValue: UUID())), revision: fixture.scope.revision
        )
        await assertFailure(.staleGeneration) { _ = try await owner.providerStatus(for: wrongOwner, selection: fixture.selection) }
        await driver.replace(try fixture.status(revision: 3))
        let current = try await owner.providerStatus(for: fixture.scope, selection: fixture.selection)
        XCTAssertEqual(current?.revision.rawValue, 3)
        await driver.replace(nil)
        let absent = try await owner.providerStatus(for: fixture.scope, selection: fixture.selection)
        XCTAssertNil(absent)
        await driver.replace(try fixture.status(revision: 2))
        await assertFailure(.staleGeneration) { _ = try await owner.providerStatus(for: fixture.scope, selection: fixture.selection) }
    }

    func testLocalQualificationIsReportedAndRecheckedBeforeAcquisitionAndActivation() async throws {
        let fixture = try Fixture(local: true)
        let driver = fixture.runtime()
        let owner = try fixture.workflow(runtime: driver)
        for (index, gates) in [LocalAnisetteCapability.unknown, Fixture.missingRights, Fixture.missingTechnical].enumerated() {
            await driver.replace(try fixture.status(revision: UInt64(index + 2), gates: gates))
            let read = try await owner.providerStatus(for: fixture.scope, selection: fixture.selection)
            XCTAssertEqual(read?.localCapability, gates)
            XCTAssertEqual(read?.isEligible, false)
            await assertFailure(.unavailable) { _ = try await owner.acquire(fixture.request) }
            let preview = try await owner.previewTransition(fixture.intent)
            await assertFailure(.unavailable) { _ = try await owner.submitTransition(preview, interaction: .foreground) }
        }
        await driver.replace(try fixture.status(revision: 5, gates: Fixture.eligible))
        let lease = try await owner.acquire(fixture.request)
        XCTAssertEqual(lease.scope, fixture.request.scope)
        let preview = try await owner.previewTransition(fixture.intent)
        await driver.replace(try fixture.status(revision: 6, gates: Fixture.missingRights))
        let rejected = try await owner.submitTransition(preview, interaction: .foreground)
        XCTAssertEqual(Self.failureCode(rejected), .staleGeneration)
        XCTAssertEqual(lease.scope, fixture.request.scope)
        let effects = await driver.effects
        XCTAssertEqual(effects, [.acquire])
    }

    func testStalePreviewAndCancellationDuringDrainPreserveFrozenLeaseAndNeverActivate() async throws {
        let fixture = try Fixture(local: true)
        let drains = SuspendedCalls<ProviderActivation, Void>()
        let driver = fixture.runtime(drains: drains)
        let owner = try fixture.workflow(runtime: driver)
        let lease = try await owner.acquire(fixture.request)
        let older = try await owner.previewTransition(fixture.intent)
        let current = try await owner.previewTransition(fixture.intent)
        await assertFailure(.staleGeneration) { _ = try await owner.submitTransition(older, interaction: .foreground) }
        let operation = Task { try await owner.submitTransition(current, interaction: .foreground) }
        let drain = await drains.next()
        await assertFailure(.unavailable) { _ = try await owner.acquire(fixture.request) }
        operation.cancel()
        await drains.finish(drain, with: .success(()))
        let result = try await operation.value
        XCTAssertEqual(Self.failureCode(result), .cancelled)
        XCTAssertEqual(lease.operation, fixture.request.operation)
        XCTAssertEqual(lease.scope, fixture.scope)
        let effects = await driver.effects
        XCTAssertEqual(effects, [.acquire, .drain, .abandon])
    }

    func testChangesDuringDrainAndDuringAtomicActivationRejectWithoutMutating() async throws {
        let fixture = try Fixture(local: true)
        let drains = SuspendedCalls<ProviderActivation, Void>()
        let commits = SuspendedCalls<ProviderActivation, Void>()
        let driver = fixture.runtime(drains: drains, commits: commits)
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
        let drain = await drains.next()
        await driver.replace(try fixture.status(revision: 2, gates: Fixture.missingRights))
        await drains.finish(drain, with: .success(()))
        let first = try await operation.value
        XCTAssertEqual(Self.failureCode(first), .staleGeneration)
        let afterDrainRejection = await driver.effects
        XCTAssertEqual(afterDrainRejection, [.drain, .abandon])

        await driver.replace(try fixture.status(revision: 3))
        let next = try await owner.previewTransition(fixture.intent)
        let nextOperation = Task { try await owner.submitTransition(next, interaction: .foreground) }
        let nextDrain = await drains.next()
        await drains.finish(nextDrain, with: .success(()))
        let committing = await commits.next()
        await fixture.configuration.replace(try fixture.settingsSnapshot(revision: 2))
        await commits.finish(committing, with: .success(()))
        let second = try await nextOperation.value
        XCTAssertEqual(Self.failureCode(second), .staleGeneration)
        let effects = await driver.effects
        XCTAssertEqual(effects, [.drain, .abandon, .drain, .abandon])
    }

    func testDrainFailureAndUnknownOrPartialCommitAreNotSuccessfulOrReplayable() async throws {
        for certainty: EffectCertainty in [.unavailable, .unknown, .partial] {
            let fixture = try Fixture(local: true)
            let drains = SuspendedCalls<ProviderActivation, Void>()
            let commits = SuspendedCalls<ProviderActivation, Void>()
            let drainOutcome: Runtime.DrainOutcome = certainty == .unavailable
                ? .failBeforeEffect(TestFailure.make(.backendFailure)) : .succeed
            let driver = fixture.runtime(drains: drains, commits: commits, drainOutcome: drainOutcome)
            let owner = try fixture.workflow(runtime: driver)
            let preview = try await owner.previewTransition(fixture.intent)
            let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
            let drain = await drains.next()
            await drains.finish(drain, with: .success(()))
            if certainty == .unavailable {
                let result = try await operation.value
                guard case .drainFailed(let failure) = result else { return XCTFail("Expected drain failure") }
                XCTAssertEqual(failure.code, .backendFailure)
                let drainFence = await driver.hasDrainFence
                XCTAssertFalse(drainFence)
                _ = try await owner.previewTransition(fixture.intent)
            } else {
                let commit = await commits.next()
                await commits.finish(commit, with: .failure(TestFailure.make(
                    certainty == .unknown ? .unknownOutcome : .partialEffect, certainty: certainty
                )))
                let result = try await operation.value
                guard case .recoveryRequired(let failure) = result else { return XCTFail("Expected recovery fence") }
                XCTAssertEqual(failure.effectCertainty, certainty)
                await assertFailure(.unavailable) { _ = try await owner.acquire(fixture.request) }
                await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }
            }
            let effects = await driver.effects
            XCTAssertEqual(effects, [.drain])
        }
    }

    func testPartialUnknownAndUnclassifiedDrainEffectsRemainFencedWithoutActivation() async throws {
        let outcomes: [(Runtime.DrainOutcome, EffectCertainty)] = [
            (.partial(TestFailure.make(.partialEffect, certainty: .partial)), .partial),
            (.partial(TestFailure.make(.unknownOutcome, certainty: .unknown)), .unknown),
            (.untypedPartial, .unknown),
            (.partial(TestFailure.make(.cancelled, certainty: .partial)), .partial)
        ]
        for (outcome, certainty) in outcomes {
            let fixture = try Fixture(local: true)
            let driver = fixture.runtime(drainOutcome: outcome)
            let owner = try fixture.workflow(runtime: driver)
            let preview = try await owner.previewTransition(fixture.intent)
            let state = try await owner.submitTransition(preview, interaction: .foreground)
            guard case .recoveryRequired(let failure) = state else {
                return XCTFail("An uncertain drain must require reconciliation")
            }
            XCTAssertEqual(failure.effectCertainty, certainty)
            let drainFence = await driver.hasDrainFence
            let effects = await driver.effects
            XCTAssertTrue(drainFence, "The simulated partial drain remains active")
            XCTAssertEqual(effects, [.drain])
            await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }
            await assertFailure(.unavailable) { _ = try await owner.acquire(fixture.request) }
        }
    }

    func testAbandonFailurePreservesPrimaryAndCleanupFailuresAndKeepsFence() async throws {
        let fixture = try Fixture(local: true)
        let drains = SuspendedCalls<ProviderActivation, Void>()
        let driver = fixture.runtime(
            drains: drains,
            abandonOutcome: .fail(TestFailure.make(.unknownOutcome, certainty: .unknown))
        )
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
        let pendingDrain = await drains.next()
        await driver.replace(try fixture.status(revision: 2, gates: Fixture.missingRights))
        await drains.finish(pendingDrain, with: .success(()))
        let state = try await operation.value
        guard case .cleanupRecoveryRequired(let evidence) = state else {
            return XCTFail("Failed abandonment must retain both failures")
        }
        XCTAssertEqual(evidence.primaryFailure.code, .staleGeneration)
        XCTAssertEqual(evidence.cleanupFailure.effectCertainty, .unknown)
        XCTAssertFalse(String(describing: evidence).contains(Fixture.sentinel))
        XCTAssertFalse(String(reflecting: evidence).contains(Fixture.sentinel))
        let drainFence = await driver.hasDrainFence
        XCTAssertTrue(drainFence)
        await assertFailure(.unavailable) { _ = try await owner.previewTransition(fixture.intent) }
    }

    func testKnownCommitSurvivesObserverCancellationAndCannotReturnOldGeneration() async throws {
        let fixture = try Fixture(local: true)
        let commits = SuspendedCalls<ProviderActivation, Void>()
        let driver = fixture.runtime(commits: commits)
        let owner = try fixture.workflow(runtime: driver)
        let preview = try await owner.previewTransition(fixture.intent)
        let operation = Task { try await owner.submitTransition(preview, interaction: .foreground) }
        let committing = await commits.next()
        operation.cancel()
        await commits.finish(committing, with: .success(()))
        guard case .committed(let revision) = try await operation.value else {
            return XCTFail("Known commit must survive cancellation")
        }
        XCTAssertEqual(revision.generation.rawValue, 2)
        await assertFailure(.staleGeneration) { _ = try await owner.acquire(fixture.request) }
        let effects = await driver.effects
        XCTAssertEqual(effects, [.drain, .commit])
    }

    private static let alternateList = Data(
        #"[{"address":"https://list-candidate.example/","name":"Fetched candidate"}]"#.utf8
    )

    private func assertFailure(_ expected: FailureCode, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected \(expected)")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected)
            XCTAssertFalse(String(describing: failure).contains(Fixture.sentinel))
            XCTAssertFalse(String(reflecting: failure).contains(Fixture.sentinel))
        } catch {
            XCTFail("Expected a typed Failure")
        }
    }

    private static func failureCode(_ state: ProviderTransitionState) -> FailureCode? {
        switch state {
        case .failed(let failure), .drainFailed(let failure), .cancelled(let failure),
             .unavailable(let failure), .recoveryRequired(let failure): failure.code
        default: nil
        }
    }

    private static func answer(
        _ request: DecisionRequest, choice: DecisionChoice = .approve, requestID: DecisionID? = nil
    ) -> DecisionAnswer {
        DecisionAnswer(
            requestID: requestID ?? request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: choice
        )
    }
}

private struct FixedClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10) }
}

@available(macOS 13.0, iOS 16.0, *)
private final class MutableFixtureClock: MonotonicClock {
    private let time = OSAllocatedUnfairLock(initialState: MonotonicInstant(uptimeNanoseconds: 10))
    func now() -> MonotonicInstant { time.withLock { $0 } }
    func set(_ instant: MonotonicInstant) { time.withLock { $0 = instant } }
}

private struct Fixture: Sendable {
    static let sentinel = "PRIVATE-URL-QUERY-SENTINEL"
    static let eligible = LocalAnisetteCapability(
        implementation: .verified, technicalQualification: .verified, rights: .verified,
        executionGates: .verified, ownerAuthorization: .verified
    )
    static let missingRights = LocalAnisetteCapability(
        implementation: .verified, technicalQualification: .verified, rights: .missing,
        executionGates: .verified, ownerAuthorization: .verified
    )
    static let missingTechnical = LocalAnisetteCapability(
        implementation: .verified, technicalQualification: .unknown, rights: .verified,
        executionGates: .verified, ownerAuthorization: .verified
    )

    let row: ProviderRegistryEntry
    let selection: AnisetteSelection
    let scope: ProviderScope
    let saved: ConfigSnapshot
    let settings: ConfigSnapshot
    let configuration: ConfigurationReader
    let intent: ProviderTransitionIntent
    let initialStatus: ProviderRuntimeStatus
    let request: AnisetteRequest
    let secondRequest: AnisetteRequest
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))

    init(local: Bool = false, requiresDrain: Bool = true) throws {
        let installation = InstallationID(rawValue: Self.id(1))
        let account = AccountID(rawValue: Self.id(2))
        row = try ProviderRegistryEntry(
            id: Self.id(3), name: "Saved fixture provider",
            endpoint: ProviderRegistryEndpoint("https://fixture-provider.example/path?\(Self.sentinel)")
        )
        let selectedID = row.bridgedProviderID
        selection = local ? .local(providerID: selectedID) : .remote(rowID: row.id, providerID: selectedID)
        let activeID = local ? selectedID : ProviderID(rawValue: "prior-fixture-provider")
        scope = ProviderScope(
            installationID: installation, owner: .account(account),
            revision: ProviderRevision(
                providerID: activeID, configurationRevision: ProviderConfigurationRevision(rawValue: 1),
                generation: ProviderGeneration(rawValue: 1)
            )
        )
        let global = try SettingScope(identity: Scope(installationID: installation))
        saved = try Self.snapshot(global, revision: 1, settings: [], rows: ProviderRegistrySnapshot(entries: [row]))
        let provider = try SettingScope(identity: scope.protectedStorageScope(), providerID: selectedID)
        settings = try Self.snapshot(provider, revision: 1, settings: [
            Self.setting("SET-068", scope: provider, value: SettingValue(boolean: local)),
            Self.setting("SET-009", scope: provider, value: SettingValue(string: row.endpoint.canonicalASCII))
        ])
        configuration = ConfigurationReader([saved, settings])
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.id(4)), attemptID: AttemptID(rawValue: Self.id(5))
        )
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        intent = try ProviderTransitionIntent(
            operation: operation, scope: scope, selection: selection, settingsID: settings.id,
            registryID: saved.id, generations: generations, deadline: deadline
        )
        initialStatus = ProviderRuntimeStatus(
            scope: scope, revision: ProviderStateRevision(rawValue: 1), generations: generations,
            selection: selection, availability: .available, localCapability: Self.eligible,
            endpointDigest: local ? nil : row.endpoint.digest, registryID: local ? nil : saved.id,
            requiresDrain: requiresDrain
        )
        request = try AnisetteRequest(
            operation: operation, scope: scope, purpose: AnisettePurpose(rawValue: "fixture"), deadline: deadline
        )
        let secondOperation = OperationIdentity(
            operationID: OperationID(rawValue: Self.id(6)), attemptID: AttemptID(rawValue: Self.id(7))
        )
        secondRequest = try AnisetteRequest(
            operation: secondOperation, scope: scope, purpose: AnisettePurpose(rawValue: "fixture"), deadline: deadline
        )
    }

    func workflow(
        reader: ListReader? = nil, runtime: Runtime? = nil, decisions: any DecisionPort = GenericDecision(),
        clock: any MonotonicClock = FixedClock()
    ) throws -> AnisettePreparationWorkflow {
        return try AnisettePreparationWorkflow(
            owner: scope.owner,
            registry: AnisetteRegistryObservation(
                installationID: scope.installationID, configuration: configuration, reader: reader, clock: clock
            ),
            decisions: decisions, runtime: runtime, clock: clock
        )
    }

    func runtime(
        drains: SuspendedCalls<ProviderActivation, Void>? = nil,
        commits: SuspendedCalls<ProviderActivation, Void>? = nil,
        acquires: SuspendedCalls<AnisetteRequest, Void>? = nil,
        statusReads: SuspendedCalls<ProviderScope, ProviderRuntimeStatus?>? = nil,
        reconciliations: SuspendedCalls<AnisetteRequest, Void>? = nil,
        acquireOutcome: Runtime.AcquireOutcome = .succeed,
        changeStatusAfterAcquire: Bool = false,
        removeQualificationAfterAcquire: Bool = false,
        leaseScopeOverride: ProviderScope? = nil,
        drainOutcome: Runtime.DrainOutcome = .succeed,
        releaseOutcome: Runtime.ReleaseOutcome = .succeed,
        abandonOutcome: Runtime.AbandonOutcome = .succeed
    ) -> Runtime {
        Runtime(
            status: initialStatus, configuration: configuration, drains: drains, commits: commits,
            changeStatusAfterAcquire: changeStatusAfterAcquire,
            removeQualificationAfterAcquire: removeQualificationAfterAcquire,
            leaseScopeOverride: leaseScopeOverride, acquires: acquires, statusReads: statusReads,
            reconciliations: reconciliations,
            acquireOutcome: acquireOutcome, drainOutcome: drainOutcome,
            releaseOutcome: releaseOutcome, abandonOutcome: abandonOutcome
        )
    }

    func status(
        revision: UInt64, gates: LocalAnisetteCapability = Self.eligible, matchingEndpoint: Bool = true
    ) throws -> ProviderRuntimeStatus {
        let digest = matchingEndpoint ? row.endpoint.digest : try ProviderRegistryEndpoint("https://other.example/").digest
        return ProviderRuntimeStatus(
            scope: scope, revision: ProviderStateRevision(rawValue: revision), generations: intent.generations,
            selection: selection, availability: .available, localCapability: gates,
            endpointDigest: selection.mode == .remote ? digest : nil,
            registryID: selection.mode == .remote ? saved.id : nil, requiresDrain: true
        )
    }

    func globalSnapshot(revision: UInt64, rows: ProviderRegistrySnapshot, offline: Bool = false) throws -> ConfigSnapshot {
        try Self.snapshot(saved.scope, revision: revision, settings: [
            Self.setting("SET-103", scope: saved.scope, value: SettingValue(boolean: offline))
        ], rows: rows)
    }

    func settingsSnapshot(revision: UInt64) throws -> ConfigSnapshot {
        try Self.snapshot(settings.scope, revision: revision, settings: settings.settings)
    }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0xB5, 0x57, 0x12, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, value))
    }

    private static func snapshot(
        _ scope: SettingScope, revision: UInt64, settings: [ConfigurationSetting], rows: ProviderRegistrySnapshot? = nil
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity, schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope, settings: settings, providerRegistry: rows
        )
    }

    private static func setting(_ raw: String, scope: SettingScope, value: SettingValue) throws -> ConfigurationSetting {
        try ConfigurationSetting(
            identity: SettingIdentity(id: SettingID(raw), scope: scope), value: value, businessOwner: .anisette
        )
    }
}

private actor ConfigurationReader: ConfigurationPort {
    private struct Observer {
        let scope: SettingScope
        let continuation: AsyncThrowingStream<ConfigSnapshot, Error>.Continuation
    }
    private var snapshots: [SettingScope: ConfigSnapshot]
    private var observers: [UUID: Observer] = [:]
    private var observerWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var writes = 0
    private(set) var observationSubscriptionCount = 0
    var activeObservationCount: Int { observers.count }

    init(_ snapshots: [ConfigSnapshot]) {
        self.snapshots = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.scope, $0) })
    }

    func replace(_ snapshot: ConfigSnapshot) {
        snapshots[snapshot.scope] = snapshot
        for observer in observers.values where observer.scope == snapshot.scope {
            observer.continuation.yield(snapshot)
        }
    }

    func emit(_ snapshot: ConfigSnapshot) {
        for observer in observers.values where observer.scope == snapshot.scope {
            observer.continuation.yield(snapshot)
        }
    }

    func finishObservations(for scope: SettingScope, with failure: Failure? = nil) {
        let matching = observers.filter { $0.value.scope == scope }
        for (id, observer) in matching {
            observers.removeValue(forKey: id)
            if let failure {
                observer.continuation.finish(throwing: failure)
            } else {
                observer.continuation.finish()
            }
        }
        resumeObserverWaiters()
    }

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let value = snapshots[scope] else { throw TestFailure.make(.unavailable) }
        return value
    }

    func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        guard let value = snapshots[scope] else { throw TestFailure.make(.unavailable) }
        let id = UUID()
        let pair = AsyncThrowingStream<ConfigSnapshot, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = Observer(scope: scope, continuation: pair.continuation)
        observationSubscriptionCount += 1
        resumeObserverWaiters()
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        pair.continuation.yield(value)
        return pair.stream
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw TestFailure.make(.unavailable) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw TestFailure.make(.unavailable) }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot {
        writes += 1
        throw TestFailure.make(.unavailable)
    }

    func waitForActiveObservationCount(_ expected: Int) async {
        if observers.count == expected { return }
        await withCheckedContinuation { observerWaiters.append((expected, $0)) }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
        resumeObserverWaiters()
    }

    private func resumeObserverWaiters() {
        let ready = observerWaiters.filter { $0.0 == observers.count }
        observerWaiters.removeAll { $0.0 == observers.count }
        for (_, waiter) in ready { waiter.resume() }
    }
}

/// Controlled downstream owner I/O. It independently checks the exact drain and saved/active
/// revisions at its commit and acquisition boundaries. There are no system or service calls.
private actor Runtime: AnisettePreparationRuntime {
    enum Effect: Equatable { case acquire, drain, commit, abandon, release }
    enum StatusReadFailure: Sendable { case untyped, unknown }
    enum AcquireOutcome: Sendable { case succeed, failBeforeEffect(Failure), untypedAfterAcquisition }
    enum DrainOutcome: Sendable { case succeed, failBeforeEffect(Failure), partial(Failure), untypedPartial }
    enum ReleaseOutcome: Sendable { case succeed, fail(Failure), untypedUnknown }
    enum AbandonOutcome: Sendable { case succeed, fail(Failure), untypedUnknown }
    private var status: ProviderRuntimeStatus?
    private var drained: ProviderActivation?
    private let configuration: ConfigurationReader
    private let drains: SuspendedCalls<ProviderActivation, Void>?
    private let commits: SuspendedCalls<ProviderActivation, Void>?
    private var changeStatusAfterAcquire: Bool
    private let removeQualificationAfterAcquire: Bool
    private let leaseScopeOverride: ProviderScope?
    private let acquires: SuspendedCalls<AnisetteRequest, Void>?
    private let statusReads: SuspendedCalls<ProviderScope, ProviderRuntimeStatus?>?
    private let reconciliations: SuspendedCalls<AnisetteRequest, Void>?
    private let acquireOutcome: AcquireOutcome
    private let drainOutcome: DrainOutcome
    private var releaseOutcome: ReleaseOutcome
    private let abandonOutcome: AbandonOutcome
    private var activeLeases: [UUID: AnisetteLease] = [:]
    private var nextStatusReadFailure: StatusReadFailure?
    private(set) var statusReadInvocationCount = 0
    private(set) var acquireInvocationCount = 0
    private(set) var reconcileInvocationCount = 0
    private(set) var releaseCount = 0
    private(set) var effects: [Effect] = []

    init(
        status: ProviderRuntimeStatus, configuration: ConfigurationReader,
        drains: SuspendedCalls<ProviderActivation, Void>?, commits: SuspendedCalls<ProviderActivation, Void>?,
        changeStatusAfterAcquire: Bool, removeQualificationAfterAcquire: Bool,
        leaseScopeOverride: ProviderScope?, acquires: SuspendedCalls<AnisetteRequest, Void>?,
        statusReads: SuspendedCalls<ProviderScope, ProviderRuntimeStatus?>?,
        reconciliations: SuspendedCalls<AnisetteRequest, Void>?,
        acquireOutcome: AcquireOutcome, drainOutcome: DrainOutcome,
        releaseOutcome: ReleaseOutcome, abandonOutcome: AbandonOutcome
    ) {
        self.status = status
        self.configuration = configuration
        self.drains = drains
        self.commits = commits
        self.changeStatusAfterAcquire = changeStatusAfterAcquire
        self.removeQualificationAfterAcquire = removeQualificationAfterAcquire
        self.leaseScopeOverride = leaseScopeOverride
        self.acquires = acquires
        self.statusReads = statusReads
        self.reconciliations = reconciliations
        self.acquireOutcome = acquireOutcome
        self.drainOutcome = drainOutcome
        self.releaseOutcome = releaseOutcome
        self.abandonOutcome = abandonOutcome
    }

    func replace(_ status: ProviderRuntimeStatus?) { self.status = status }
    func setChangeStatusAfterAcquire(_ value: Bool) { changeStatusAfterAcquire = value }
    func failNextStatusRead(_ failure: StatusReadFailure) { nextStatusReadFailure = failure }

    func readStatus(for scope: ProviderScope, selection: AnisetteSelection?) async throws -> ProviderRuntimeStatus? {
        statusReadInvocationCount += 1
        if statusReadInvocationCount == 1, let statusReads {
            _ = try await statusReads.call(scope)
        }
        if let failure = nextStatusReadFailure {
            nextStatusReadFailure = nil
            switch failure {
            case .untyped:
                throw UnclassifiedTestError()
            case .unknown:
                throw TestFailure.make(.unknownOutcome, certainty: .unknown)
            }
        }
        return status
    }

    func drain(_ activation: ProviderActivation) async throws {
        guard status == activation.preview.status, drained == nil else { throw TestFailure.make(.staleGeneration) }
        effects.append(.drain)
        if let drains { try await drains.call(activation) }
        switch drainOutcome {
        case .succeed:
            drained = activation
        case .failBeforeEffect(let failure):
            throw failure
        case .partial(let failure):
            drained = activation
            throw failure
        case .untypedPartial:
            drained = activation
            throw UnclassifiedTestError()
        }
    }

    func abandonDrain(_ activation: ProviderActivation) throws {
        guard drained == activation else { throw TestFailure.make(.unknownOutcome, certainty: .unknown) }
        effects.append(.abandon)
        switch abandonOutcome {
        case .succeed:
            drained = nil
        case .fail(let failure):
            throw failure
        case .untypedUnknown:
            throw UnclassifiedTestError()
        }
    }

    func activate(_ activation: ProviderActivation) async throws -> ProviderActivationReceipt {
        if let commits { try await commits.call(activation) }
        let preview = activation.preview
        let intent = preview.intent
        let scope = try SettingScope(identity: intent.settingsID.scope, providerID: intent.selection.providerID)
        let global = try SettingScope(identity: intent.registryID.scope)
        let drainAdmitted = status?.requiresDrain == true ? drained == activation : drained == nil
        guard try await configuration.snapshot(scope).id == intent.settingsID,
              try await configuration.snapshot(global).id == intent.registryID,
              status == preview.status, let status, status.isEligible, drainAdmitted,
              (activation.decisionID != nil) == (intent.selection.mode == .remote) else {
            throw TestFailure.make(.staleGeneration)
        }
        let next = ProviderRevision(
            providerID: intent.selection.providerID,
            configurationRevision: try status.scope.revision.configurationRevision.successor(),
            generation: try status.scope.revision.generation.successor()
        )
        let newScope = ProviderScope(installationID: intent.scope.installationID, owner: intent.scope.owner, revision: next)
        self.status = ProviderRuntimeStatus(
            scope: newScope, revision: ProviderStateRevision(rawValue: status.revision.rawValue + 1),
            generations: status.generations, selection: status.selection, availability: status.availability,
            localCapability: status.localCapability, endpointDigest: status.endpointDigest,
            registryID: status.registryID, requiresDrain: status.requiresDrain
        )
        drained = nil
        effects.append(.commit)
        return ProviderActivationReceipt(
            transitionID: preview.id, previousScope: intent.scope, activatedScope: newScope,
            settingsID: intent.settingsID, registryID: intent.registryID
        )
    }

    func acquire(_ request: AnisetteRequest, matching expected: ProviderRuntimeStatus) async throws -> AnisetteLease {
        acquireInvocationCount += 1
        guard status == expected, expected.isEligible, drained == nil else { throw TestFailure.make(.unavailable) }
        if case .failBeforeEffect(let failure) = acquireOutcome { throw failure }
        effects.append(.acquire)
        let leaseRequest = try AnisetteRequest(
            operation: request.operation, scope: leaseScopeOverride ?? request.scope,
            purpose: request.purpose, deadline: request.deadline
        )
        let lease = try AnisetteLease(
            request: leaseRequest,
            headers: AnisetteHeaders(entries: []),
            acquiredAt: FixedClock().now()
        )
        activeLeases[lease.leaseID] = lease
        if let acquires { try await acquires.call(request) }
        if case .untypedAfterAcquisition = acquireOutcome { throw UnclassifiedTestError() }
        if changeStatusAfterAcquire || removeQualificationAfterAcquire {
            self.status = ProviderRuntimeStatus(
                scope: expected.scope,
                revision: ProviderStateRevision(rawValue: expected.revision.rawValue + 1),
                generations: expected.generations,
                selection: expected.selection,
                availability: removeQualificationAfterAcquire ? .unavailable : expected.availability,
                localCapability: expected.localCapability,
                endpointDigest: expected.endpointDigest,
                registryID: expected.registryID,
                requiresDrain: expected.requiresDrain
            )
        }
        return lease
    }

    func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        reconcileInvocationCount += 1
        if reconcileInvocationCount == 1, let reconciliations {
            try await reconciliations.call(request)
        }
        let matching = activeLeases.filter { _, lease in
            lease.operation == request.operation && lease.scope == request.scope && lease.purpose == request.purpose
                && lease.deadline == request.deadline
        }
        guard matching.count <= 1 else { throw TestFailure.make(.integrityFailure) }
        for id in matching.keys { activeLeases.removeValue(forKey: id) }
    }

    func release(_ lease: AnisetteLease) throws {
        effects.append(.release)
        releaseCount += 1
        guard activeLeases[lease.leaseID] == lease else { throw TestFailure.make(.staleGeneration) }
        switch releaseOutcome {
        case .succeed:
            activeLeases.removeValue(forKey: lease.leaseID)
        case .fail(let failure):
            throw failure
        case .untypedUnknown:
            throw UnclassifiedTestError()
        }
    }

    func setReleaseOutcome(_ outcome: ReleaseOutcome) { releaseOutcome = outcome }
    var hasDrainFence: Bool { drained != nil }
    var activeLeaseCount: Int { activeLeases.count }
}

private actor RegistryObservationCapture {
    private(set) var values: [ProviderRegistryObservation] = []
    private(set) var didEnd = false
    private var waiters: [(Int, CheckedContinuation<ProviderRegistryObservation?, Never>)] = []

    func append(_ value: ProviderRegistryObservation) {
        values.append(value)
        let ready = waiters.filter { $0.0 < values.count }
        waiters.removeAll { $0.0 < values.count }
        for (index, waiter) in ready { waiter.resume(returning: values[index]) }
    }

    func value(at index: Int) async -> ProviderRegistryObservation? {
        if values.indices.contains(index) { return values[index] }
        if didEnd { return nil }
        return await withCheckedContinuation { waiters.append((index, $0)) }
    }

    func markEnded() {
        didEnd = true
        let pending = waiters
        waiters.removeAll()
        for (_, waiter) in pending { waiter.resume(returning: nil) }
    }
}

private struct UnclassifiedTestError: Error {}

private enum TestFailure {
    static func make(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: FailureClassification(
            domain: .authentication, code: code, phase: .validating, retry: .newAttempt,
            effectCertainty: certainty, recoveryAction: .none
        ))
    }
}

private struct ListReader: ProviderListReader {
    let reads: SuspendedCalls<ProviderRegistryEndpoint, Data>
    func readList(at endpoint: ProviderRegistryEndpoint, deadline: MonotonicDeadline) async throws -> Data {
        try await reads.call(endpoint)
    }
}

private struct GenericDecision: DecisionPort {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) throws -> DecisionAnswer {
        XCTFail("A provider disclosure cannot use the generic decision path")
        throw TestFailure.make(.unavailable)
    }
}

private struct Decisions: DecisionPort {
    let answers: SuspendedCalls<ProviderConsentPrompt, DecisionAnswer>
    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        XCTAssertEqual(interaction, .foreground)
        return try await answers.call(prompt)
    }
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) throws -> DecisionAnswer {
        try GenericDecision().request(request, interaction: interaction)
    }
}

/// Deterministically reports when an awaited boundary is reached and permits explicit release,
/// including callbacks that arrive after their caller is cancelled.
private actor SuspendedCalls<Input: Sendable, Output: Sendable> {
    struct Call: Sendable { let id: Int; let input: Input }
    private(set) var callCount = 0
    private var unobserved: [Call] = []
    private var waiting: CheckedContinuation<Call, Never>?
    private var replies: [Int: CheckedContinuation<Output, any Error>] = [:]

    func call(_ input: Input) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            callCount += 1
            let call = Call(id: callCount, input: input)
            replies[call.id] = continuation
            if let waiting {
                self.waiting = nil
                waiting.resume(returning: call)
            } else {
                unobserved.append(call)
            }
        }
    }

    func next() async -> Call {
        if !unobserved.isEmpty { return unobserved.removeFirst() }
        return await withCheckedContinuation { waiting = $0 }
    }

    func finish(_ call: Call, with result: Result<Output, Failure>) {
        replies.removeValue(forKey: call.id)?.resume(with: result)
    }
}
