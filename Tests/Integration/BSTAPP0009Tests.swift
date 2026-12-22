import Combine
import Foundation
import Security
import XCTest
@testable import ByStore
import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

@MainActor
final class BSTAPP0009Tests: XCTestCase {
    func testOrderedPagesSkipAndBackKeepSetupAndCompletionSeparate() async throws {
        let port = OnboardingMemoryPort(try sample())
        let model = OnboardingPagesAndReplay(completion: port)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value
        XCTAssertEqual(model.page?.mode, .initial)
        XCTAssertEqual(model.page?.step, .welcome)
        model.continuePage()
        XCTAssertEqual(model.page?.step, .pairing)
        model.continuePage()
        XCTAssertEqual(model.page?.step, .pairing)
        model.setUpLater()
        XCTAssertEqual(model.page?.step, .externalVPN)
        model.back()
        XCTAssertEqual(model.page?.step, .pairing)
        model.setUpLater()
        model.setUpLater()
        XCTAssertEqual(model.page?.step, .account)
        model.close()
        XCTAssertNil(model.page)
        model.resumeInitialSetup()
        XCTAssertEqual(model.page?.step, .account)
        model.setUpLater()
        XCTAssertEqual(model.page?.step, .completion)
        for step in OnboardingPagesAndReplay.prerequisites { XCTAssertFalse(model.isObserved(step)) }
        XCTAssertEqual(model.saved?.isComplete, false)
        let before = await port.writeCount
        XCTAssertEqual(before, 0)
        await model.finish()?.value
        XCTAssertEqual(model.saved?.isComplete, true)
        XCTAssertNil(model.page)
        let after = await port.writeCount
        XCTAssertEqual(after, 1)
    }

    func testReplayStartsAtWelcomeAndNeverReadsOrWritesCompletion() async throws {
        let saved = try sample(complete: true)
        let port = OnboardingMemoryPort(saved)
        let model = OnboardingPagesAndReplay(completion: port)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value
        XCTAssertNil(model.page)
        model.openReplay()
        XCTAssertEqual(model.page?.mode, .replay)
        XCTAssertEqual(model.page?.step, .welcome)
        for _ in 0..<4 { model.continuePage() }
        XCTAssertEqual(model.page?.step, .completion)
        XCTAssertNil(model.finish())
        XCTAssertNil(model.page)
        XCTAssertEqual(model.saved, saved)
        let reads = await port.readCount
        let writes = await port.writeCount
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 0)
    }

    func testSetupActionsRequireCurrentOwnerEvidenceAndNeverRunInReplay() async throws {
        let saved = try sample()
        let foreign = try sample()
        let port = OnboardingMemoryPort(saved)
        let projector = OnboardingOwnerFixture(snapshot: saved.snapshotID)
        let model = OnboardingPagesAndReplay(completion: port, owners: projector.presentation)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value

        model.continuePage()
        XCTAssertTrue(model.isObserved(.pairing))
        XCTAssertTrue(model.canPresent(.importPairingFile))
        model.present(.signIn)
        XCTAssertTrue(projector.actions.isEmpty)
        model.present(.importPairingFile)
        XCTAssertEqual(projector.actions, [.importPairingFile])
        projector.snapshot = foreign.snapshotID
        model.present(.importPairingFile)
        XCTAssertEqual(projector.actions, [.importPairingFile])
        XCTAssertFalse(model.isObserved(.pairing))

        model.close()
        projector.snapshot = saved.snapshotID
        model.openReplay()
        model.continuePage()
        model.present(.importPairingFile)
        XCTAssertEqual(projector.actions, [.importPairingFile])
        model.continuePage()
        XCTAssertEqual(model.page?.step, .externalVPN)
    }

    func testSceneInterruptionPreservesThePageAndNewSceneStartsFresh() async throws {
        let port = OnboardingMemoryPort(try sample())
        let model = OnboardingPagesAndReplay(completion: port)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value
        model.continuePage()
        model.setUpLater()
        model.setSceneActive(false)
        model.setUpLater()
        XCTAssertEqual(model.page?.step, .externalVPN)
        await model.setSceneActive(true)?.value
        XCTAssertEqual(model.page?.step, .externalVPN)
        model.stopScene()
        XCTAssertNil(model.saved)
        model.setSceneActive(true)
        XCTAssertNil(model.page)
        await model.startupDidFinish(schemaReady: true)?.value
        XCTAssertEqual(model.page?.step, .welcome)
        let writes = await port.writeCount
        XCTAssertEqual(writes, 0)
    }

    func testCancelledObserverCannotPublishCommitAndActiveReadReconcilesIt() async throws {
        let saved = try sample()
        let port = OnboardingMemoryPort(saved, writeBehavior: .suspendedCommit)
        let model = OnboardingPagesAndReplay(completion: port)
        await reachCompletion(model)
        let writing = try XCTUnwrap(model.finish())
        await port.waitForWrite()
        XCTAssertNil(model.finish())
        model.setSceneActive(false)
        await port.resumeWrite()
        await writing.value
        XCTAssertEqual(model.saved, saved)
        XCTAssertEqual(model.page?.step, .completion)
        await model.setSceneActive(true)?.value
        XCTAssertNil(model.page)
        XCTAssertEqual(model.saved?.isComplete, true)
        let writes = await port.writeCount
        XCTAssertEqual(writes, 1)
    }

    func testUnknownCommitRequiresReadbackWithoutResubmittingAndRetainsLastGoodOnFailure() async throws {
        let saved = try sample()
        let port = OnboardingMemoryPort(saved, writeBehavior: .unknownAfterCommit)
        let model = OnboardingPagesAndReplay(completion: port)
        await reachCompletion(model)
        await model.finish()?.value
        XCTAssertEqual(model.problem, .unknownOutcome)
        XCTAssertEqual(model.saved, saved)
        XCTAssertNil(model.finish())
        await port.failNextRead()
        await model.refresh()?.value
        XCTAssertEqual(model.problem, .persistenceFailure)
        XCTAssertEqual(model.saved, saved)
        XCTAssertNil(model.finish())
        await model.refresh()?.value
        XCTAssertNil(model.problem)
        XCTAssertTrue(model.saved?.isComplete == true)
        XCTAssertNil(model.page)
        let writes = await port.writeCount
        XCTAssertEqual(writes, 1)
    }

    func testStorageRejectingCompletionPreservesTheCurrentPageUntilExplicitRetry() async throws {
        let saved = try sample()
        let port = OnboardingMemoryPort(saved, writeBehavior: .failFirstWrite)
        let model = OnboardingPagesAndReplay(completion: port)
        await reachCompletion(model)
        await model.finish()?.value
        XCTAssertEqual(model.problem, .persistenceFailure)
        XCTAssertEqual(model.page?.step, .completion)
        XCTAssertEqual(model.saved, saved)
        XCTAssertNil(model.finish())
        await model.refresh()?.value
        XCTAssertEqual(model.saved, saved)
        let writesBeforeRetry = await port.writeCount
        XCTAssertEqual(writesBeforeRetry, 1)
        await model.finish()?.value
        XCTAssertEqual(model.saved?.isComplete, true)
    }

    func testDeadlineRetiresTheResponseAndWaitsForProducerBeforeReadback() async throws {
        let port = OnboardingMemoryPort(try sample(), writeBehavior: .suspendedCommit)
        let clock = OnboardingFixtureClock()
        let expiry = OnboardingManualTimer()
        let model = OnboardingPagesAndReplay(
            completion: port, clock: clock, lifetime: 100,
            waitForDeadline: { deadline, _ in try await expiry.wait(deadline) }
        )
        await reachCompletion(model)
        let writing = try XCTUnwrap(model.finish())
        await port.waitForWrite()
        let deadlineObserved = expectation(description: "UI deadline")
        let observation = model.$problem.sink { if $0 == .deadlineExceeded { deadlineObserved.fulfill() } }
        await expiry.expire(at: clock)
        let outcome = await XCTWaiter.fulfillment(of: [deadlineObserved], timeout: 2)
        observation.cancel()
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(model.problem, .deadlineExceeded)
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.finish())
        await port.resumeWrite()
        await writing.value
        XCTAssertEqual(model.saved?.isComplete, false)
        await model.refresh()?.value
        XCTAssertEqual(model.saved?.isComplete, true)
        let writes = await port.writeCount
        XCTAssertEqual(writes, 1)
    }

    func testMalformedAndStaleResultsKeepLastGoodCompletion() async throws {
        let original = try sample(revision: 4)
        let port = OnboardingMemoryPort(original)
        let model = OnboardingPagesAndReplay(completion: port)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: false)?.value
        XCTAssertNil(model.page)
        XCTAssertNil(model.saved)
        await model.startupDidFinish(schemaReady: true)?.value
        XCTAssertEqual(model.saved, original)
        await port.replace(try sample(revision: 5))
        await model.refresh()?.value
        XCTAssertEqual(model.problem, .staleGeneration)
        XCTAssertEqual(model.saved, original)
        let oldRevision = OnboardingCompletion(
            snapshotID: ConfigSnapshotID(scope: original.snapshotID.scope, schemaVersion: 1,
                                         revision: ConfigurationRevision(rawValue: 3)), isComplete: true
        )
        await port.replace(oldRevision)
        await model.refresh()?.value
        XCTAssertEqual(model.problem, .staleGeneration)
        XCTAssertEqual(model.saved, original)
        XCTAssertFalse(String(reflecting: original).contains(original.snapshotID.scope.installationID.rawValue.uuidString))
    }

    func testResetConfirmationFailsClosedAfterSceneRetirementOrRevisionChange() async throws {
        let saved = try sample(complete: true)
        let port = OnboardingMemoryPort(saved)
        let model = OnboardingPagesAndReplay(completion: port)
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value
        let retired = try XCTUnwrap(model.proposeReset())
        model.setSceneActive(false)
        await model.setSceneActive(true)?.value
        XCTAssertNil(model.resetCompletion(retired))
        let superseded = try XCTUnwrap(model.proposeReset())
        let latest = OnboardingCompletion(
            snapshotID: ConfigSnapshotID(scope: saved.snapshotID.scope, schemaVersion: 1,
                                         revision: try saved.snapshotID.revision.successor()), isComplete: true
        )
        await port.replace(latest)
        await model.refresh()?.value
        XCTAssertNil(model.resetCompletion(superseded))
        let writesBeforeReset = await port.writeCount
        XCTAssertEqual(writesBeforeReset, 0)
        let confirmation = try XCTUnwrap(model.proposeReset())
        await model.resetCompletion(confirmation)?.value
        XCTAssertEqual(model.saved?.isComplete, false)
        XCTAssertNil(model.page)
    }

    func testRealCompositionCommitsAndRestartsWithoutTouchingFirstLaunchOrVault() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTAPP0009-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = OnboardingFixtureClock()
        let vault = OnboardingReadOnlyKeychain()
        let first = try startup(at: root, clock: clock, keychain: vault)
        let startupInput = LaunchInput(sceneReason: .processStart)
        let initialResult = try await first.app.observe(startupInput)
        XCTAssertEqual(initialResult.launchSnapshot.configurationReadiness, .notReady)
        let repository = try configuration(first.binding, clock: clock)
        let scope = try SettingScope(installationID: first.binding.installationID)
        let before = try await repository.snapshot(scope)
        let context = try await first.app.readOnboardingCompletion()

        let scene = OnboardingPagesAndReplay(completion: first.app, clock: clock)
        await reachCompletion(scene)
        await scene.finish()?.value
        let saved = try await repository.snapshot(scope)
        XCTAssertEqual(saved.revision.rawValue, before.revision.rawValue + 1)
        XCTAssertEqual(saved.applicationLaunchState?.hasCompletedOnboarding, true)
        XCTAssertEqual(saved.applicationLaunchState?.firstLaunch, before.applicationLaunchState?.firstLaunch)
        XCTAssertEqual(saved.applicationLaunchState?.lastGoodScope, before.applicationLaunchState?.lastGoodScope)
        XCTAssertEqual(saved.settings, before.settings)
        XCTAssertEqual(saved.providerRegistry, before.providerRegistry)
        XCTAssertEqual(saved.compatibilityEntries, before.compatibilityEntries)
        XCTAssertEqual(vault.presenceReads, 1)
        do {
            _ = try await first.app.writeOnboardingCompletion(
                false, expected: context.snapshotID, before: MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: clock)
            )
            XCTFail("Stale completion consent must not update P01")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await first.binding.store.close()

        let restored = try startup(at: root, clock: clock, keychain: vault)
        let afterRestart = try await restored.app.observe(startupInput)
        XCTAssertTrue(afterRestart.launchSnapshot.onboardingSteps.isEmpty)
        XCTAssertEqual(afterRestart.launchSnapshot.configurationReadiness, .notReady)
        XCTAssertEqual(restored.binding.installationID, first.binding.installationID)
        let resumed = OnboardingPagesAndReplay(completion: restored.app, clock: clock)
        resumed.setSceneActive(true)
        await resumed.startupDidFinish(schemaReady: true)?.value
        resumed.openReplay()
        for _ in 0..<4 { resumed.continuePage() }
        XCTAssertNil(resumed.finish())
        let reopenedRepo = try configuration(restored.binding, clock: clock)
        let afterReplay = try await reopenedRepo.snapshot(scope)
        XCTAssertEqual(afterReplay, saved)
        XCTAssertEqual(vault.presenceReads, 2)
        let resetConfirmation = try XCTUnwrap(resumed.proposeReset())
        await resumed.resetCompletion(resetConfirmation)?.value
        XCTAssertNil(resumed.page)
        let reset = try await reopenedRepo.snapshot(scope)
        XCTAssertEqual(reset.revision.rawValue, saved.revision.rawValue + 1)
        XCTAssertEqual(reset.applicationLaunchState?.hasCompletedOnboarding, false)
        XCTAssertEqual(reset.applicationLaunchState?.firstLaunch, saved.applicationLaunchState?.firstLaunch)
        XCTAssertEqual(reset.applicationLaunchState?.lastGoodScope, saved.applicationLaunchState?.lastGoodScope)
        XCTAssertEqual(reset.settings, saved.settings)
        XCTAssertEqual(vault.presenceReads, 2)
        XCTAssertEqual(vault.mutations, 0)
        try await restored.binding.store.close()
    }

    private func reachCompletion(_ model: OnboardingPagesAndReplay) async {
        model.setSceneActive(true)
        await model.startupDidFinish(schemaReady: true)?.value
        model.continuePage()
        for _ in 0..<3 { model.setUpLater() }
        XCTAssertEqual(model.page?.step, .completion)
    }

    private func sample(complete: Bool = false, revision: UInt64 = 1) throws -> OnboardingCompletion {
        let scope = try Scope(installationID: InstallationID(UUID()))
        return OnboardingCompletion(
            snapshotID: ConfigSnapshotID(scope: scope, schemaVersion: 1, revision: ConfigurationRevision(rawValue: revision)),
            isComplete: complete
        )
    }

    private func startup(at root: URL, clock: OnboardingFixtureClock, keychain: OnboardingReadOnlyKeychain) throws
        -> (app: RecoveryStartupComposition, binding: PrivateStore.ApplicationBinding) {
        let binding = try PrivateStore.applicationStartup(rootURL: root, clock: clock)
        let app = try RecoveryStartupComposition(
            clock: clock, makeStore: { binding }, makeVault: { try ScopedVault(keychain: keychain, clock: $0) },
            makeFiles: { ProtectedFileStore(rootURL: root.appendingPathComponent("ProtectedFiles"),
                                            installationID: $0, clock: $1) },
            checkProtection: { true }
        )
        return (app, binding)
    }

    private func configuration(_ binding: PrivateStore.ApplicationBinding, clock: OnboardingFixtureClock) throws
        -> ConfigurationRepository {
        let scope = try SettingScope(installationID: binding.installationID)
        return ConfigurationRepository(
            store: binding.store, schema: binding.schema, settingSchema: try SettingSchema(descriptors: []),
            currentGenerations: { _ in ContextGenerations() }, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()], clock: clock)
        )
    }
}

@MainActor
private final class OnboardingOwnerFixture {
    var snapshot: ConfigSnapshotID
    private(set) var actions: [OnboardingOwnerAction] = []

    init(snapshot: ConfigSnapshotID) { self.snapshot = snapshot }

    var presentation: OnboardingOwnerPresentation {
        OnboardingOwnerPresentation(
            current: { [self] _ in .init(snapshotID: snapshot, observed: [.pairing], availableActions: [.importPairingFile]) },
            present: { [self] action, value in
                XCTAssertEqual(value, snapshot)
                actions.append(action)
            }
        )
    }
}

private actor OnboardingMemoryPort: OnboardingCompletionPort {
    enum WriteBehavior { case normal, failFirstWrite, unknownAfterCommit, suspendedCommit }

    private var current: OnboardingCompletion
    private let writeBehavior: WriteBehavior
    private var failsRead = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var commitWaiter: CheckedContinuation<Void, Never>?
    private(set) var readCount = 0
    private(set) var writeCount = 0

    init(_ initial: OnboardingCompletion, writeBehavior: WriteBehavior = .normal) {
        current = initial
        self.writeBehavior = writeBehavior
    }

    func readOnboardingCompletion() throws -> OnboardingCompletion {
        readCount += 1
        if failsRead { failsRead = false; throw Self.failure(.persistenceFailure) }
        return current
    }

    func writeOnboardingCompletion(
        _ isComplete: Bool, expected: ConfigSnapshotID, before deadline: MonotonicDeadline
    ) async throws -> OnboardingCompletion {
        writeCount += 1
        if writeBehavior == .failFirstWrite, writeCount == 1 { throw Self.failure(.persistenceFailure) }
        if writeBehavior == .suspendedCommit {
            await withCheckedContinuation { continuation in
                commitWaiter = continuation
                entryWaiter?.resume()
                entryWaiter = nil
            }
        }
        guard expected == current.snapshotID else { throw Self.failure(.staleGeneration) }
        current = OnboardingCompletion(
            snapshotID: ConfigSnapshotID(scope: expected.scope, schemaVersion: expected.schemaVersion,
                                         revision: try expected.revision.successor()),
            isComplete: isComplete
        )
        if writeBehavior == .unknownAfterCommit { throw Self.failure(.unknownOutcome) }
        return current
    }

    func waitForWrite() async {
        if commitWaiter == nil {
            await withCheckedContinuation { entryWaiter = $0 }
        }
    }

    func resumeWrite() {
        commitWaiter?.resume()
        commitWaiter = nil
    }

    func replace(_ value: OnboardingCompletion) { current = value }
    func failNextRead() { failsRead = true }

    private static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence, code: code, phase: .committing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
    }
}

private final class OnboardingFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: time) } }
    func set(_ instant: MonotonicInstant) { lock.withLock { time = instant.uptimeNanoseconds } }
}

@MainActor
private final class OnboardingManualTimer {
    private struct Waiter {
        let deadline: MonotonicDeadline
        let continuation: CheckedContinuation<Void, Never>
    }

    private var waiting: [UUID: Waiter] = [:]

    func wait(_ deadline: MonotonicDeadline) async throws {
        // The timer task is cancelled normally once the matching read finishes.
        try Task.checkCancellation()
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(); return }
                waiting[id] = Waiter(deadline: deadline, continuation: continuation)
            }
        } onCancel: { Task { @MainActor in self.waiting.removeValue(forKey: id)?.continuation.resume() } }
        try Task.checkCancellation()
    }

    func expire(at clock: OnboardingFixtureClock) async {
        while waiting.isEmpty { await Task.yield() }
        guard let (id, waiter) = waiting.max(by: { $0.value.deadline.instant < $1.value.deadline.instant }) else { return }
        clock.set(waiter.deadline.instant)
        waiting.removeValue(forKey: id)?.continuation.resume()
    }
}

private final class OnboardingReadOnlyKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.bystore.bstapp0009.fixture")
    private let lock = NSLock()
    private var calls = 0
    private var writes = 0

    var presenceReads: Int { lock.withLock { calls } }
    var mutations: Int { lock.withLock { writes } }

    func launchPresenceStatus() -> OSStatus {
        lock.withLock { calls += 1 }
        return errSecSuccess
    }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock { writes += 1 }
        return .status(errSecUnimplemented)
    }
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        XCTFail("Onboarding must not read secret bytes")
        return .failure(errSecUnimplemented)
    }
    func delete(account: String) -> OSStatus {
        lock.withLock { writes += 1 }
        return errSecUnimplemented
    }
}
