import Foundation
import XCTest
@testable import ByStore
import ByStoreDomain
#if os(iOS)
@testable import ByStoreInfrastructure
#endif

final class BSTAPP0008Tests: XCTestCase {
    func testStoreAndMigrationFinishBeforeConfigurationIdentityAndRecovery() async throws {
        let fixture = try BootFixture()
        await fixture.ports.hold(.open)
        let startup = try fixture.startup()
        let input = LaunchInput(sceneReason: .externalAction, pendingAction: PendingActionReference(id: bootUUID(8)))
        let running = Task { try await startup.bootstrap(input) }
        await fixture.ports.waitUntilReached(.open)
        let whileOpening = await fixture.ports.events
        XCTAssertEqual(whileOpening, [.open])
        await fixture.ports.release()

        let result = try await running.value
        let observation = try lifecycleSnapshot(result)
        XCTAssertEqual(observation.launchReason, .externalAction)
        XCTAssertTrue(observation.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(observation.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertFalse(observation.launchState.hasCompletedOnboarding)
        XCTAssertEqual(result.launchSnapshot.schemaReadiness, .ready)
        XCTAssertEqual(result.launchSnapshot.configurationReadiness, .ready)
        XCTAssertEqual(result.launchSnapshot.onboardingSteps, OnboardingStep.allCases)
        XCTAssertEqual(result.launchSnapshot.recovery, .complete)
        XCTAssertTrue(result.launchSnapshot.interruptedOperationIDs.isEmpty)
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.events, [.open, .configuration, .vault, .persist, .recovery, .configuration])
        XCTAssertEqual(evidence.recovery?.installationID, fixture.scope.identity.installationID)
        XCTAssertEqual(evidence.recovery?.deadline.instant.uptimeNanoseconds, 110)
        XCTAssertEqual(evidence.snapshot.revision.rawValue, 1)
        XCTAssertFalse(String(reflecting: result).contains(fixture.scope.identity.installationID.rawValue.uuidString))
    }

    func testUnavailableLockedCorruptAndUnmigratedStoresBlockAllFollowingStages() async throws {
        let failure = bootFailure(.unavailable)
        for blocked in [StoreReadiness.unavailable(failure), .locked(failure), .corrupt(bootFailure(.integrityFailure)),
                        .migrationRequired(actualVersion: 1), .unsupportedSchema(actualVersion: 3)] {
            let fixture = try BootFixture()
            let before = await fixture.ports.committed
            await fixture.ports.setReadiness(blocked)
            let result = try await fixture.startup().bootstrap(BootFixture.launch)
            guard case .storageBlocked(let observed) = result else { return XCTFail("Store did not open") }
            XCTAssertEqual(observed, blocked)
            XCTAssertEqual(result.launchSnapshot.schemaReadiness, .notReady)
            XCTAssertEqual(result.launchSnapshot.configurationReadiness, .notReady)
            let evidence = await fixture.ports.evidence()
            XCTAssertEqual(evidence.events, [.open])
            XCTAssertEqual(evidence.snapshot, before)
        }
    }

    func testStoreOpenFailureOrWrongStoreIdentityCannotFallBackToConfiguration() async throws {
        let fixture = try BootFixture()
        for revision in [
            try StoreRevision(schemaID: fixture.schema.id, schemaVersion: fixture.schema.version,
                              scope: Scope(installationID: InstallationID(bootUUID(9))),
                              generations: ContextGenerations(), value: 1),
            try StoreRevision(schemaID: StoreSchemaID(rawValue: bootUUID(7)), schemaVersion: fixture.schema.version,
                              scope: fixture.scope.identity, generations: ContextGenerations(), value: 1),
            try StoreRevision(schemaID: fixture.schema.id, schemaVersion: 1,
                              scope: fixture.scope.identity, generations: ContextGenerations(), value: 1)
        ] {
            await fixture.ports.setReadiness(.ready(revision))
            await expectFailure(.staleGeneration) { try await fixture.startup().bootstrap(BootFixture.launch) }
        }
        await fixture.ports.failOpen(with: bootFailure(.persistenceFailure))
        await expectFailure(.persistenceFailure) { try await fixture.startup().bootstrap(BootFixture.launch) }
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.events, [.open, .open, .open, .open])
        XCTAssertNil(evidence.snapshot.applicationLaunchState)
    }

    func testFailedCommittedConfigurationReadStopsVaultWritesAndRecovery() async throws {
        let fixture = try BootFixture()
        await fixture.ports.failConfiguration(with: bootFailure(.integrityFailure))
        await expectFailure(.integrityFailure) { try await fixture.startup().bootstrap(BootFixture.launch) }
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.events, [.open, .configuration])
        XCTAssertNil(evidence.snapshot.applicationLaunchState)
    }

    func testIncompleteOmittedAndUnavailableRecoveryNeverPublishReadiness() async throws {
        for (coverage, omitted) in [(ResourceRecoveryReport.Coverage.incomplete(.unavailable), UInt64(0)),
                                    (.allRegisteredPartitions, 1), (.allRegisteredPartitions, 0)] {
            let fixture = try BootFixture()
            if coverage == .allRegisteredPartitions && omitted == 0 {
                await fixture.ports.failRecovery(with: bootFailure(.unavailable))
            } else {
                await fixture.ports.setReport(try fixture.report(coverage: coverage, omitted: omitted))
            }
            let result = try await fixture.startup().bootstrap(BootFixture.launch)
            let observation = try lifecycleSnapshot(result)
            XCTAssertTrue(observation.recoveryReport.isPendingRecovery)
            XCTAssertFalse(observation.launchState.hasCompletedOnboarding)
            XCTAssertEqual(result.launchSnapshot.recovery, omitted > 0 ? .requiresReview : .observationBlocked)
            XCTAssertTrue(result.launchSnapshot.interruptedOperationIDs.isEmpty)
            XCTAssertEqual(result.launchSnapshot.schemaReadiness, .ready)
            XCTAssertEqual(result.launchSnapshot.configurationReadiness, .notReady)
            let evidence = await fixture.ports.evidence()
            XCTAssertEqual(evidence.snapshot.applicationLaunchState, observation.launchState)
        }
    }

    func testForeignRecoveryReportAndChangedConfigurationCannotPublishStartup() async throws {
        let foreign = try BootFixture()
        await foreign.ports.setReport(try ResourceRecoveryReport(
            installationID: InstallationID(bootUUID(9)),
            coverage: .allRegisteredPartitions, findings: [], omittedFindingCount: 0
        ))
        await expectFailure(.integrityFailure) { try await foreign.startup().bootstrap(BootFixture.launch) }

        let fixture = try BootFixture()
        await fixture.ports.hold(.recovery)
        let startup = try fixture.startup()
        let running = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.recovery)
        try await fixture.ports.completeOnboarding(revising: true)
        await fixture.ports.release()
        await expectFailure(.staleGeneration) { try await running.value }
        let persisted = await fixture.ports.committed
        XCTAssertTrue(persisted.applicationLaunchState?.hasCompletedOnboarding ?? false)
        XCTAssertEqual(persisted.revision.rawValue, 2)
    }

    func testStaleOwnerScopeBlocksAffectedReadinessWithoutClearingItsReference() async throws {
        let fixture = try BootFixture()
        let ownerScope = try SettingScope(installationID: fixture.scope.identity.installationID,
                                          accountID: AccountID(bootUUID(6)))
        let reference = try await fixture.ports.seedLastGoodScope(ownerScope)
        let result = try await fixture.startup().bootstrap(BootFixture.launch)
        let observed = try lifecycleSnapshot(result)
        XCTAssertEqual(observed.recovery, .complete)
        XCTAssertEqual(observed.restoration, .stale)
        XCTAssertEqual(observed.launchState.lastGoodScope, reference)
        XCTAssertTrue(observed.launchState.hasCompletedOnboarding)
        XCTAssertEqual(result.launchSnapshot.schemaReadiness, .ready)
        XCTAssertEqual(result.launchSnapshot.configurationReadiness, .notReady)
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.snapshot.applicationLaunchState?.lastGoodScope, reference)
        XCTAssertFalse(evidence.events.contains(.persist))
    }

    func testConflictingSameRevisionCannotPublishStartup() async throws {
        let fixture = try BootFixture()
        await fixture.ports.hold(.recovery)
        let startup = try fixture.startup()
        let running = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.recovery)
        try await fixture.ports.completeOnboarding(revising: false)
        await fixture.ports.release()
        await expectFailure(.integrityFailure) { try await running.value }
    }

    func testDuplicateObserverSharesOneInitializationAndRetiresOlderCallback() async throws {
        let fixture = try BootFixture()
        await fixture.ports.hold(.open)
        let startup = try fixture.startup()
        let earlier = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.open)
        let newer = Task { try await startup.bootstrap(BootFixture.launch) }
        await expectFailure(.staleGeneration) { try await earlier.value }
        earlier.cancel()
        await expectFailure(.unavailable) {
            try await startup.bootstrap(LaunchInput(sceneReason: .externalAction))
        }
        await fixture.ports.release()
        let result = try await newer.value
        XCTAssertEqual(result.launchSnapshot.configurationReadiness, .ready)
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.events.filter { $0 == .open || $0 == .persist || $0 == .recovery },
                       [.open, .persist, .recovery])
    }

    func testTimeoutReturnsBeforeUncooperativeStoreAndKeepsRetryClosedUntilDrain() async throws {
        let fixture = try BootFixture()
        let timer = BootTestTimer()
        await fixture.ports.hold(.open)
        let startup = try fixture.startup(timer: timer)
        let running = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.open)
        fixture.clock.advance(to: 110)
        await timer.fire()
        await expectFailure(.deadlineExceeded) { try await running.value }
        await expectFailure(.unavailable) { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.release()
        await startup.waitForDrainForTesting()
        let beforeRetry = await fixture.ports.evidence()
        XCTAssertEqual(beforeRetry.events, [.open])
        XCTAssertNil(beforeRetry.snapshot.applicationLaunchState)

        let retried = try await startup.bootstrap(BootFixture.launch)
        XCTAssertEqual(retried.launchSnapshot.configurationReadiness, .ready)
        let events = await fixture.ports.events
        XCTAssertEqual(events.filter { $0 == .open || $0 == .persist || $0 == .recovery },
                       [.open, .open, .persist, .recovery])
    }

    func testCancellationBeforeAdmissionStartsNothingAndLateRecoveryCannotPublish() async throws {
        let fixture = try BootFixture()
        let startup = try fixture.startup()
        let cancellationGate = BootTestTimer()
        let cancelled = Task {
            await cancellationGate.wait()
            return try await startup.bootstrap(BootFixture.launch)
        }
        cancelled.cancel()
        await expectFailure(.cancelled) { try await cancelled.value }
        let before = await fixture.ports.events
        XCTAssertTrue(before.isEmpty)

        await fixture.ports.hold(.recovery)
        let running = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.recovery)
        let committed = await fixture.ports.committed
        running.cancel()
        await expectFailure(.cancelled) { try await running.value }
        await expectFailure(.unavailable) { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.release()
        await startup.waitForDrainForTesting()

        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.snapshot, committed)
        XCTAssertEqual(evidence.events, [.open, .configuration, .vault, .persist, .recovery])
    }

    func testRecoveryTimeoutUsesOneStartupDeadlineAndRetainsCommittedMarker() async throws {
        let fixture = try BootFixture()
        let timer = BootTestTimer()
        await fixture.ports.hold(.open)
        let startup = try fixture.startup(timer: timer)
        let running = Task { try await startup.bootstrap(BootFixture.launch) }
        await fixture.ports.waitUntilReached(.open)
        fixture.clock.advance(to: 99)
        await fixture.ports.release(thenHold: .recovery)
        await fixture.ports.waitUntilReached(.recovery)
        let evidence = await fixture.ports.evidence()
        XCTAssertEqual(evidence.recovery?.deadline.instant.uptimeNanoseconds, 110)
        fixture.clock.advance(to: 110)
        await timer.fire()
        await expectFailure(.deadlineExceeded) { try await running.value }
        await fixture.ports.release()
        await startup.waitForDrainForTesting()
        let after = await fixture.ports.evidence()
        XCTAssertEqual(after.snapshot, evidence.snapshot)
        XCTAssertEqual(after.events, evidence.events)
    }

    func testRestartAfterLostCommitReplyReusesMarkerAndPreservesVaultEvidence() async throws {
        let fixture = try BootFixture()
        await fixture.ports.loseCommitReply()
        await expectFailure(.unknownOutcome) { try await fixture.startup().bootstrap(BootFixture.launch) }
        let first = await fixture.ports.evidence()
        XCTAssertEqual(first.events, [.open, .configuration, .vault, .persist])
        XCTAssertNotNil(first.snapshot.applicationLaunchState?.firstLaunch)

        let restarted = try await fixture.startup().bootstrap(LaunchInput(sceneReason: .sceneConnection))
        let observation = try lifecycleSnapshot(restarted)
        XCTAssertFalse(observation.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(observation.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertEqual(observation.configurationSnapshotID, first.snapshot.id)
        let after = await fixture.ports.evidence()
        XCTAssertEqual(after.snapshot, first.snapshot)
        XCTAssertEqual(after.events.filter { $0 == .persist }, [.persist])
    }

    #if os(iOS)
    func testAppHostedPrivateStoreReopensAfterUnresolvedRecovery() async throws {
        let fixture = try BootFixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTAPP0008-" + UUID().uuidString)
        let schema = try StoreSchema(id: fixture.schema.id, version: PrivateStore.configurationWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        func makeBoot() throws -> (PrivateStore, BootDependencyInitialization) {
            let scope = fixture.scope.identity
            let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: fixture.clock)
            let generations = ContextGenerations()
            let configuration = try ConfigurationRepository(
                store: store, schema: schema, settingSchema: SettingSchema(),
                currentGenerations: generations, clock: fixture.clock,
                generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: fixture.clock)
            )
            let lifecycle = try AppShellLifecycle(installationID: scope.installationID, configuration: configuration,
                launchStatePersistence: configuration, launchVault: fixture.ports, recoveryCoordinator: fixture.ports,
                clock: fixture.clock)
            return (store, try BootDependencyInitialization(openStore: store.open, schema: schema, lifecycle: lifecycle,
                                                            waitForDeadline: { _, _ in try await Task.sleep(nanoseconds: 30_000_000_000) }))
        }
        let (original, firstBoot) = try makeBoot()
        await fixture.ports.setReport(try fixture.report(coverage: .incomplete(.unavailable)))
        let first = try await firstBoot.bootstrap(BootFixture.launch)
        let baseline = try lifecycleSnapshot(first)
        XCTAssertTrue(baseline.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(first.launchSnapshot.configurationReadiness, .notReady)
        XCTAssertEqual(first.launchSnapshot.recovery, .observationBlocked)
        try await original.close()

        let (reopened, restarted) = try makeBoot()
        await fixture.ports.setReport(try fixture.report())
        let second = try await restarted.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        let current = try lifecycleSnapshot(second)
        XCTAssertEqual(second.launchSnapshot.configurationReadiness, .ready)
        XCTAssertEqual(second.launchSnapshot.recovery, .complete)
        XCTAssertFalse(current.firstLaunchIdentity.isFirstLaunch)
        XCTAssertEqual(current.firstLaunchIdentity.vault.presence, .itemsPresent)
        XCTAssertEqual(current.configurationSnapshotID, baseline.configurationSnapshotID)
        XCTAssertEqual(current.launchState, baseline.launchState)
        try await reopened.close()
    }
    #endif

    private func expectFailure(_ code: FailureCode, _ work: () async throws -> BootDependencyResult,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Startup should fail closed", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
        } catch {
            XCTFail("Expected a typed startup failure", file: file, line: line)
        }
    }

    private func lifecycleSnapshot(_ result: BootDependencyResult) throws -> AppShellLifecycleSnapshot {
        guard case .observed(_, let lifecycle) = result else { throw bootFailure(.unavailable) }
        return lifecycle
    }
}

private struct BootFixture {
    static let launch = LaunchInput(sceneReason: .processStart)
    let scope: SettingScope
    let schema: StoreSchema
    let clock = BootTestClock()
    let ports: BootTestPorts

    init() throws {
        scope = try SettingScope(installationID: InstallationID(bootUUID(1)))
        schema = try StoreSchema(id: StoreSchemaID(rawValue: bootUUID(2)), version: 2, minimumReadableVersion: 1)
        ports = try BootTestPorts(scope: scope, schema: schema)
    }

    func startup(timer: BootTestTimer = BootTestTimer()) throws -> BootDependencyInitialization {
        let lifecycle = try AppShellLifecycle(installationID: scope.identity.installationID, configuration: ports,
            launchStatePersistence: ports, launchVault: ports, recoveryCoordinator: ports, clock: clock)
        return try BootDependencyInitialization(openStore: ports.open, schema: schema, lifecycle: lifecycle,
            timeoutNanoseconds: 100, waitForDeadline: { _, _ in
                await timer.wait()
                try Task.checkCancellation()
            })
    }

    func report(coverage: ResourceRecoveryReport.Coverage = .allRegisteredPartitions,
                omitted: UInt64 = 0) throws -> ResourceRecoveryReport {
        try ResourceRecoveryReport(installationID: scope.identity.installationID, coverage: coverage,
                                   findings: [], omittedFindingCount: omitted)
    }
}

private final class BootTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var uptime: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: uptime) } }
    func advance(to value: UInt64) { lock.withLock { uptime = value } }
}

private actor BootTestTimer {
    private var waiting: (UUID, AsyncStream<Void>.Continuation)?
    private var fired = false

    func fire() {
        if let (_, continuation) = waiting {
            continuation.yield(())
        } else {
            fired = true
        }
    }

    func wait() async {
        if fired {
            fired = false
            return
        }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiting = (id, continuation)
        for await _ in stream { break }
        if waiting?.0 == id { waiting = nil }
        continuation.finish()
    }
}

private actor BootTestPorts: ConfigurationPort, M01LaunchStatePersistencePort,
                             LaunchVaultObservationPort, ResourceRecoveryCoordinatorPort {
    enum Event: Equatable, Hashable { case open, configuration, vault, persist, recovery }

    private(set) var events: [Event] = []
    private(set) var committed: ConfigSnapshot
    private var openResult: StoreReadiness
    private var recoveryReport: ResourceRecoveryReport
    private var recoveryRequest: ResourceRecoveryRequest?
    private var openFailure: Failure?
    private var configurationFailure: Failure?
    private var recoveryFailure: Failure?
    private var commitReplyLost = false
    private var target: ConfigSnapshot?
    private var heldEvent: Event?
    private var held: CheckedContinuation<Void, Never>?
    private var eventWaiters: [Event: CheckedContinuation<Void, Never>] = [:]

    init(scope: SettingScope, schema: StoreSchema) throws {
        openResult = .ready(try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope.identity,
                                             generations: ContextGenerations(), value: 1))
        committed = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 0)),
            scope: scope, settings: []
        )
        recoveryReport = try ResourceRecoveryReport(installationID: scope.identity.installationID,
            coverage: .allRegisteredPartitions, findings: [], omittedFindingCount: 0)
    }

    func setReadiness(_ readiness: StoreReadiness) { openResult = readiness }
    func setReport(_ report: ResourceRecoveryReport) { recoveryReport = report }
    func failOpen(with failure: Failure) { openFailure = failure }
    func failConfiguration(with failure: Failure) { configurationFailure = failure }
    func failRecovery(with failure: Failure) { recoveryFailure = failure }
    func loseCommitReply() { commitReplyLost = true }

    func evidence() -> (events: [Event], snapshot: ConfigSnapshot, recovery: ResourceRecoveryRequest?) {
        (events, committed, recoveryRequest)
    }

    func hold(_ event: Event) { heldEvent = event }
    func waitUntilReached(_ event: Event) async {
        guard !events.contains(event) else { return }
        await withCheckedContinuation { eventWaiters[event] = $0 }
    }

    func release(thenHold next: Event? = nil) {
        heldEvent = next
        let suspended = held
        held = nil
        suspended?.resume()
    }

    private func record(_ event: Event) async {
        events.append(event)
        eventWaiters.removeValue(forKey: event)?.resume()
        if event == heldEvent { await withCheckedContinuation { held = $0 } }
    }

    func open(_ schema: StoreSchema) async throws -> StoreReadiness {
        await record(.open)
        if let openFailure { throw openFailure }
        return openResult
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        await record(.configuration)
        if let configurationFailure { throw configurationFailure }
        if let target, target.scope == scope { return target }
        guard scope == committed.scope else { throw bootFailure(.unavailable) }
        return committed
    }

    func observeLaunchVault(_ request: LaunchVaultRequest) async throws -> LaunchVaultObservation {
        await record(.vault)
        return try LaunchVaultObservation(request: request, presence: .itemsPresent, observedAt: request.requestedAt)
    }

    func persistApplicationLaunchState(
        _ state: M01LaunchState, installationScope: SettingScope, expectedSnapshotID: ConfigSnapshotID, context: FrozenContext
    ) async throws -> ConfigSnapshot {
        await record(.persist)
        guard committed.scope == installationScope, committed.id == expectedSnapshotID,
              context.scope == installationScope.identity else { throw bootFailure(.staleGeneration) }
        try update(state, revising: true)
        if commitReplyLost {
            commitReplyLost = false
            throw bootFailure(.unknownOutcome)
        }
        return committed
    }

    func seedLastGoodScope(_ scope: SettingScope) throws -> M01LastGoodScope {
        let reference = try M01LastGoodScope(settingScope: scope, schemaVersion: 1,
                                             revision: ConfigurationRevision(rawValue: 1))
        target = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 2)),
            scope: scope, settings: []
        )
        let state = try M01LaunchState(firstLaunch: Date(), hasCompletedOnboarding: true, lastGoodScope: reference)
        try update(state, revising: true)
        return reference
    }

    func completeOnboarding(revising: Bool) throws {
        let state = try M01LaunchState(firstLaunch: committed.applicationLaunchState?.firstLaunch,
                                       hasCompletedOnboarding: true)
        try update(state, revising: revising)
    }

    private func update(_ state: M01LaunchState, revising: Bool) throws {
        let revision = revising ? try committed.revision.successor() : committed.revision
        let id = ConfigSnapshotID(scope: committed.id.scope, schemaVersion: committed.schemaVersion, revision: revision)
        committed = try ConfigSnapshot(id: id, scope: committed.scope, settings: [], applicationLaunchState: state)
    }

    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        recoveryRequest = request
        await record(.recovery)
        if let recoveryFailure { throw recoveryFailure }
        return recoveryReport
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw bootFailure(.invariantViolation) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw bootFailure(.invariantViolation) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw bootFailure(.invariantViolation) }
}

private func bootFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(domain: .application, code: code, phase: .observing,
        retry: .never, effectCertainty: code == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none))
}

private func bootUUID(_ last: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last))
}
