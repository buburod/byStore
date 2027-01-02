import ByStoreDomain
import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor final class BSTBGD0006Tests: XCTestCase {
    func testExactBudgetStartsOnceAndDisableStopsTheOwnedPlayer() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        let running = try await owner.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(running.observation.disposition, .runningObserved)
        XCTAssertEqual(running.observation.policyRevision, fixture.policy.configurationRevision)
        XCTAssertEqual(running.observation.serviceGeneration, fixture.policy.serviceGeneration)
        XCTAssertEqual(running.observation.evidence.level, .independentlyObserved)
        let repeated = try await owner.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(repeated.observation.disposition, .runningObserved)
        XCTAssertEqual(audio.starts, 1)

        let disabled = try fixture.policy(lifecycle: .disabled, generation: 2)
        await current.replace(try fixture.authority(policy: disabled, enabled: false, usesBudget: false))
        let stopped = try await owner.update(disabled, budget: nil)
        XCTAssertEqual(stopped.observation.disposition, .stoppedObserved)
        XCTAssertEqual(stopped.observation.serviceGeneration, disabled.serviceGeneration)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.stops, 1)
    }

    func testServiceRestartCannotRelabelOldPlaybackOrExtendItsDeadline() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        _ = try await owner.update(fixture.policy, budget: fixture.budget)

        let replacement = try fixture.policy(generation: 2, until: .init(instant: .init(uptimeNanoseconds: 600)))
        await current.replace(try fixture.authority(policy: replacement))
        let outcome = try await owner.update(replacement, budget: fixture.budget)
        guard case .failed(let reason) = outcome.observation.disposition else {
            XCTFail("Playback begun for an older service generation was credited to its replacement")
            return
        }
        XCTAssertEqual(reason.code, .cancelled)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 1)
    }

    func testWithdrawingTheAuthoritativeBudgetStopsAudioEvenBeforeTheSystemSignal() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        _ = try await owner.update(fixture.policy, budget: fixture.budget)

        await current.replace(try fixture.authority(usesBudget: false))
        let revoked = try await owner.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(revoked.observation.disposition, .unavailable)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.stops, 1)
    }

    func testInterruptionAndSuspensionDoNotReplayAndLateCallbackCannotStopReplacement() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        _ = try await owner.update(fixture.policy, budget: fixture.budget)
        let oldCallback = try XCTUnwrap(audio.callbacks.first)
        oldCallback()
        oldCallback()
        XCTAssertEqual(audio.stops, 1)
        let rejected = try await owner.update(fixture.policy, budget: fixture.budget)
        guard case .failed = rejected.observation.disposition else {
            return XCTFail("An interrupted lease must not silently restart")
        }
        XCTAssertEqual(audio.starts, 1)

        let next = try fixture.lease(ordinal: 2)
        let nextPolicy = try fixture.policy(generation: 2)
        await current.replace(try fixture.authority(policy: nextPolicy, currentBudget: next.budget))
        _ = try await owner.update(nextPolicy, budget: next.budget)
        oldCallback()
        XCTAssertTrue(audio.isPlaying)
        let drained = expectation(description: "exact replacement drained on simulated suspension")
        audio.onStop = { drained.fulfill() }
        next.signal.yield(.systemRevoked)
        next.signal.finish()
        let drainedResult = await XCTWaiter.fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(drainedResult, .completed)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.stops, 2)
    }

    func testAuthorityChangeOrCancellationDuringReadCannotStartAudio() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let gate = AudioAuthorityRead()
        let owner = fixture.owner(audio, authority: gate.read)
        let stale = Task { try await owner.update(fixture.policy, budget: fixture.budget) }
        await gate.waitUntilReading()
        let changed = try fixture.policy(generation: 8)
        await gate.resume(try fixture.authority(policy: changed))
        await denied(.staleGeneration) { try await stale.value }

        let cancelled = Task { try await owner.update(fixture.policy, budget: fixture.budget) }
        await gate.waitUntilReading()
        cancelled.cancel()
        await gate.resume(try fixture.authority())
        await denied(.cancelled) { try await cancelled.value }
        XCTAssertEqual(audio.starts, 0)
        XCTAssertEqual(audio.stops, 0)
    }

    func testForeignBudgetUnqualifiedPolicyAndExpiredRequestNeverPlay() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        let foreign = try fixture.lease(ordinal: 9)
        await denied(.staleGeneration) { try await owner.update(fixture.policy, budget: foreign.budget) }
        let unavailable = try await owner.update(fixture.policy, budget: nil)
        XCTAssertEqual(unavailable.observation.disposition, .unavailable)
        XCTAssertThrowsError(try fixture.policy(qualified: [])) { XCTAssertEqual(($0 as? Failure)?.code, .unavailable) }
        let expired = try fixture.policy(until: .init(instant: fixture.clock.now()))
        await denied(.deadlineExceeded) { try await owner.update(expired, budget: fixture.budget) }
        XCTAssertEqual(audio.starts, 0)
        XCTAssertEqual(audio.stops, 0)
    }

    func testMatchingLeaseIDCannotSubstituteALongerWindow() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let original = try BudgetLease(id: fixture.budget.id, request: fixture.request,
            issuedAt: fixture.clock.now(), deadline: .init(instant: .init(uptimeNanoseconds: 600)),
            cancellationSignal: fixture.budget.cancellationSignal)
        let current = AudioAuthority(try fixture.authority(currentBudget: original))
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        await denied(.staleGeneration) { try await owner.update(fixture.policy, budget: fixture.budget) }
        XCTAssertEqual(audio.starts, 0)
    }

    func testCallerCannotReplaceTheCancellationSignalOfTheCurrentBudget() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        let suppliedSignal = AsyncStream<BudgetLeaseInterruption>.makeStream()
        defer { suppliedSignal.continuation.finish() }
        let supplied = try BudgetLease(id: fixture.budget.id, request: fixture.request,
            issuedAt: fixture.budget.issuedAt, deadline: fixture.budget.deadline, cancellationSignal: suppliedSignal.stream)
        let initial = try await owner.update(fixture.policy, budget: supplied)
        XCTAssertEqual(initial.observation.disposition, .runningObserved)
        let stopped = expectation(description: "authoritative stream stops the audio")
        audio.onStop = { stopped.fulfill() }
        fixture.signal.yield(.systemRevoked)
        fixture.signal.finish()
        let receipt = await XCTWaiter.fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(receipt, .completed)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.stops, 1)
    }

    func testDeadlineUsesTheShorterPolicyWindowAndCleansUp() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let shorter = try fixture.policy(until: .init(instant: .init(uptimeNanoseconds: 450)))
        let current = AudioAuthority(try fixture.authority(policy: shorter))
        let scheduled = XCTestExpectation(description: "deadline is armed")
        let released = AsyncStream<Void>.makeStream()
        let owner = fixture.owner(audio, authority: { try await current.read($0) }, wait: { duration in
            XCTAssertEqual(duration, 350)
            scheduled.fulfill()
            for await _ in released.stream { break }
            try Task.checkCancellation()
        })
        _ = try await owner.update(shorter, budget: fixture.budget)
        let scheduledResult = await XCTWaiter.fulfillment(of: [scheduled], timeout: 5)
        XCTAssertEqual(scheduledResult, .completed)
        let stopped = expectation(description: "the scheduled expiry stops the original player")
        audio.onStop = { stopped.fulfill() }
        released.continuation.yield(())
        released.continuation.finish()
        let stoppedResult = await XCTWaiter.fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(stoppedResult, .completed)
        let replay = try await owner.update(shorter, budget: fixture.budget)
        guard case .failed(let failure) = replay.observation.disposition else { return XCTFail("Expected expired lease") }
        XCTAssertEqual(failure.code, .deadlineExceeded)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 1)
    }

    func testStartAndCleanupFailurePreservePrimaryErrorAndLastGoodRevision() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        audio.failStart = true
        audio.failStop = true
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        let uncertain = try await owner.update(fixture.policy, budget: fixture.budget)
        guard case .unknown(let primary) = uncertain.observation.disposition else {
            return XCTFail("An unconfirmed stop must remain unknown")
        }
        XCTAssertEqual(primary.code, .unavailable)
        XCTAssertEqual(primary.phase, .acquiring)
        XCTAssertEqual(uncertain.cleanupFailure?.code, .unknownOutcome)
        XCTAssertEqual(uncertain.cleanupFailure?.phase, .cleaning)
        let location = KeepaliveServiceObservation(service: .location, policyRevision: fixture.policy.configurationRevision,
            serviceGeneration: fixture.policy.serviceGeneration, disposition: .stoppedObserved,
            observedAt: fixture.clock.now(), evidence: .init(level: .independentlyObserved))
        let state = try ServiceState(policy: fixture.policy, observations: [uncertain.observation, location],
            cellularRestoration: nil, lastGoodPolicyRevision: .init(rawValue: 1))
        XCTAssertEqual(state.effectCertainty, .unknown)
        XCTAssertEqual(state.lastGoodPolicyRevision?.rawValue, 1)
        for text in [String(describing: primary), String(reflecting: uncertain), String(reflecting: state)] {
            for privateValue in ["fixture-private-audio-error", fixture.policy.scope.installationID.rawValue.uuidString] {
                XCTAssertFalse(text.contains(privateValue))
            }
        }

        audio.failStop = false
        let recovered = try await owner.update(fixture.policy, budget: fixture.budget)
        XCTAssertNil(recovered.cleanupFailure)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 2)
        XCTAssertFalse(audio.isPlaying)
    }

    func testConfigurationReadFailurePreservesTheExistingBudgetAndDoesNotStartReplacement() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        _ = try await owner.update(fixture.policy, budget: fixture.budget)
        let unavailable = Failure(classification: .init(domain: .persistence, code: .persistenceFailure,
            phase: .acquiring, retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
        await current.failWith(unavailable)
        await denied(.persistenceFailure) { try await owner.update(fixture.policy, budget: fixture.budget) }
        XCTAssertTrue(audio.isPlaying)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 0)
        let disabled = try fixture.policy(lifecycle: .logout, generation: 2)
        await current.replace(try fixture.authority(policy: disabled, usesBudget: false))
        let stopped = try await owner.update(disabled, budget: nil)
        XCTAssertEqual(stopped.observation.disposition, .stoppedObserved)
    }

    func testGrantedPlaybackRetainsItsCleanupOwnerUntilBudgetRevocation() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        let current = AudioAuthority(try fixture.authority())
        var owner: BackgroundAudioKeepalive? = fixture.owner(audio, authority: { try await current.read($0) })
        weak var retained = owner
        _ = try await owner?.update(fixture.policy, budget: fixture.budget)
        owner = nil
        guard retained != nil else {
            try audio.stop()
            return XCTFail("The admitted player lost its only cleanup owner before the budget ended")
        }
        let stopped = expectation(description: "cleanup owner stops playback after its caller is released")
        audio.onStop = { stopped.fulfill() }
        fixture.signal.yield(.systemRevoked)
        fixture.signal.finish()
        let receipt = await XCTWaiter.fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(receipt, .completed)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.stops, 1)
    }

    func testSynchronousInterruptionDuringActivationCannotPublishRunning() async throws {
        let fixture = try AudioFixture()
        let audio = AudioProbe()
        audio.interruptOnStart = true
        let current = AudioAuthority(try fixture.authority())
        let owner = fixture.owner(audio, authority: { try await current.read($0) })
        let result = try await owner.update(fixture.policy, budget: fixture.budget)
        guard case .failed(let stopped) = result.observation.disposition else {
            return XCTFail("An interruption during activation must stop playback before delivery")
        }
        XCTAssertEqual(stopped.code, .unavailable)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.starts, 1)
        XCTAssertEqual(audio.stops, 1)
    }

    func testPlatformAdapterWithoutAudioBackgroundModeDoesNotAcquireAnAudioSession() throws {
        let bundle = Bundle(for: Self.self)
        let modes = bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        guard !modes.contains("audio") else { return XCTFail("The admission fixture must lack the audio background mode") }
        let adapter = AudioKeepaliveAdapter(bundle: bundle)
        XCTAssertThrowsError(try adapter.start { XCTFail("No session should be acquired") }) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        XCTAssertFalse(adapter.isPlaying)
        try adapter.stop()
    }

    private func denied(_ code: FailureCode, _ work: () async throws -> BackgroundAudioKeepalive.Outcome,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Expected a typed rejection", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct AudioFixture: Sendable {
    typealias Authority = BackgroundAudioKeepalive.Authority

    private static let ids = DeterministicTestIdentifiers(namespace: 6)
    let clock = DeterministicTestClock(instant: .init(uptimeNanoseconds: 100))
    let policy: KeepalivePolicy
    let request: BudgetRequest
    let budget: BudgetLease
    let signal: AsyncStream<BudgetLeaseInterruption>.Continuation

    init() throws {
        let scope = try Scope(installationID: Self.ids.installation(), deviceID: Self.ids.device())
        let generations = ContextGenerations(device: .init(rawValue: 4))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 1_000))
        policy = try .init(scope: scope, generations: generations, configurationRevision: .init(rawValue: 2),
            serviceGeneration: .init(rawValue: 1), deadline: deadline, lifecycle: .active, desiredServices: [.audio],
            permittedServices: [.audio], qualifiedServices: [.audio])
        let trigger = try BackgroundTrigger(id: .init(Self.ids.request(1).rawValue), source: .fetch, scope: scope,
            generations: generations, deadline: deadline, completionToken: BackgroundCompletionToken())
        let work = try BackgroundWorkReference(identity: .init(operationID: Self.ids.operation(),
            attemptID: Self.ids.attempt(), requestID: Self.ids.request(2)), kind: .profileRefresh,
            scope: scope, generations: generations)
        let grant = try BackgroundExecutionAuthorization(triggerID: trigger.id, scope: scope, generations: generations,
            deadline: deadline, permission: .userEnabledBackgroundRefresh(policy.configurationRevision), authorizedWork: [work])
        request = try .init(requestID: Self.ids.request(3), trigger: trigger, work: [work],
            minimumDurationNanoseconds: 10, authorization: grant)
        let stream = AsyncStream<BudgetLeaseInterruption>.makeStream()
        signal = stream.continuation
        budget = try .init(id: .init(Self.ids.request(4).rawValue), request: request,
            issuedAt: clock.now(), deadline: deadline, cancellationSignal: stream.stream)
    }

    func lease(ordinal: UInt32) throws -> (budget: BudgetLease, signal: AsyncStream<BudgetLeaseInterruption>.Continuation) {
        let stream = AsyncStream<BudgetLeaseInterruption>.makeStream()
        let lease = try BudgetLease(id: .init(Self.ids.effect(ordinal).rawValue), request: request,
            issuedAt: clock.now(), deadline: budget.deadline, cancellationSignal: stream.stream)
        return (lease, stream.continuation)
    }

    func policy(lifecycle: KeepaliveLifecycle = .active, generation: UInt64 = 1, until: MonotonicDeadline? = nil,
                qualified: Set<KeepaliveService> = [.audio]) throws -> KeepalivePolicy {
        try .init(scope: policy.scope, generations: policy.generations, configurationRevision: policy.configurationRevision,
            serviceGeneration: .init(rawValue: generation), deadline: until ?? policy.deadline, lifecycle: lifecycle,
            desiredServices: lifecycle == .active ? [.audio] : [], permittedServices: [.audio], qualifiedServices: qualified)
    }

    func authority(policy: KeepalivePolicy? = nil, currentBudget: BudgetLease? = nil,
                   enabled: Bool = true, usesBudget: Bool = true) throws -> Authority {
        let selected = policy ?? self.policy
        let global = try SettingScope(identity: Scope(installationID: selected.scope.installationID))
        let setting = ConfigurationSetting(identity: .init(id: try SettingID(M14Settings.backgroundServiceEnabledSettingID),
            scope: global), value: .init(boolean: enabled), businessOwner: .background)
        let snapshot = try ConfigSnapshot(id: .init(scope: global.identity, schemaVersion: SettingSchema.v1Version,
            revision: selected.configurationRevision), scope: global, settings: [setting])
        let configuration = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: global)
        return .init(policy: selected, configuration: configuration, activeBudget: usesBudget ? (currentBudget ?? budget) : nil)
    }

    @MainActor
    func owner(_ audio: AudioProbe, authority: @escaping BackgroundAudioKeepalive.ReadAuthority,
               wait: @escaping @Sendable (UInt64) async throws -> Void = { _ in
                   let idle = AsyncStream<Void>.makeStream()
                   defer { idle.continuation.finish() }
                   for await _ in idle.stream { break }
                   try Task.checkCancellation()
               }) -> BackgroundAudioKeepalive {
        .init(installationID: policy.scope.installationID, clock: clock, readAuthority: authority,
            start: audio.start, readPlaying: { audio.isPlaying }, stop: audio.stop, wait: wait)
    }
}

@MainActor private final class AudioProbe {
    private(set) var callbacks: [BackgroundAudioKeepalive.Interruption] = []
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var isPlaying = false
    var failStart = false
    var failStop = false
    var interruptOnStart = false
    var onStop: (() -> Void)?

    func start(_ callback: @escaping BackgroundAudioKeepalive.Interruption) throws {
        starts += 1
        callbacks.append(callback)
        isPlaying = true
        if interruptOnStart { callback() }
        if failStart { throw NSError(domain: "fixture-private-audio-error", code: 9) }
    }

    func stop() throws {
        stops += 1
        if failStop { throw NSError(domain: "fixture-private-audio-error", code: 10) }
        isPlaying = false
        onStop?()
    }
}

private actor AudioAuthority {
    private var current: BackgroundAudioKeepalive.Authority
    private var failure: Failure?

    init(_ initial: BackgroundAudioKeepalive.Authority) { current = initial }

    func read(_ policy: KeepalivePolicy) throws -> BackgroundAudioKeepalive.Authority {
        if let failure { throw failure }
        return current
    }

    func failWith(_ result: Failure) { failure = result }

    func replace(_ value: BackgroundAudioKeepalive.Authority) {
        current = value
        failure = nil
    }
}

private actor AudioAuthorityRead {
    private var waiting: CheckedContinuation<BackgroundAudioKeepalive.Authority, Never>?
    private var observed: CheckedContinuation<Void, Never>?

    func read(_ policy: KeepalivePolicy) async -> BackgroundAudioKeepalive.Authority {
        await withCheckedContinuation { continuation in
            waiting = continuation
            observed?.resume()
            observed = nil
        }
    }

    func waitUntilReading() async {
        if waiting != nil { return }
        await withCheckedContinuation { observed = $0 }
    }

    func resume(_ authority: BackgroundAudioKeepalive.Authority) {
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: authority)
    }
}
