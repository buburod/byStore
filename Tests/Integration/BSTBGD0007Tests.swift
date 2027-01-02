import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest
#if os(iOS)
import CoreLocation
#endif

@MainActor final class BSTBGD0007Tests: XCTestCase {
    func testOneUseForegroundActionRequestsPermissionWithoutStartingLocation() async throws {
        let fixture = try LocationFixture(mode: .location)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let action = fixture.requestID(9)
        let ledger = LocationActionLedger(action)
        let services = fixture.services(platform, read: { _ in await authority.read() },
            consume: { token, policy in await ledger.consume(token, policy: policy, expected: fixture.policy) })
        try await services.location.requestAuthorization(for: fixture.policy, userAction: action)
        await denied(.userRejected) { try await services.location.requestAuthorization(for: fixture.policy, userAction: action) }
        XCTAssertEqual(platform.events, [.prompt])
        platform.granted = false
        let deniedResult = try await services.location.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(deniedResult.observation.disposition, .denied)
        XCTAssertFalse(platform.events.contains(.locationStarted))
        XCTAssertEqual(platform.events.filter { $0 == .prompt }.count, 1)
    }

    func testGenerationChangeDuringConsentRefusesThePermissionHandoff() async throws {
        let fixture = try LocationFixture(mode: .location)
        let replacement = try LocationFixture(mode: .location, revision: 3)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let services = fixture.services(platform, read: { _ in await authority.read() }, consume: { _, _ in
            await authority.replace(replacement.authority)
            return true
        })
        await denied(.staleGeneration) {
            try await services.location.requestAuthorization(for: fixture.policy, userAction: fixture.requestID(9))
        }
        XCTAssertTrue(platform.events.isEmpty)
    }

    func testExpiryAndCancellationBeforePermissionHandoffCannotPrompt() async throws {
        let fixture = try LocationFixture(mode: .location)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let entered = XCTestExpectation(description: "the foreground action is being validated")
        let resume = AsyncStream<Void>.makeStream()
        let services = fixture.services(platform, read: { _ in await authority.read() }, consume: { _, _ in
            entered.fulfill()
            for await _ in resume.stream { break }
            return true
        })
        let action = fixture.requestID(9)
        let expired = try KeepalivePolicy(scope: fixture.policy.scope, generations: fixture.policy.generations,
            configurationRevision: fixture.policy.configurationRevision, serviceGeneration: fixture.policy.serviceGeneration,
            deadline: .init(instant: fixture.clock.now()), lifecycle: .active, desiredServices: [.location],
            permittedServices: [.location], qualifiedServices: [.location])
        await denied(.deadlineExceeded) { try await services.location.requestAuthorization(for: expired, userAction: action) }

        let cancelled = Task { try await services.location.requestAuthorization(for: fixture.policy, userAction: action) }
        let starting = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(starting, .completed)
        cancelled.cancel()
        resume.continuation.finish()
        await denied(.cancelled) { try await cancelled.value }
        XCTAssertTrue(platform.events.isEmpty)
    }

    func testLocationWaitsForAnObservationAndRevocationStopsTheExactSession() async throws {
        let fixture = try LocationFixture(mode: .location)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let services = fixture.services(platform, read: { _ in await authority.read() })
        let pending = try await services.location.update(fixture.policy, budget: fixture.budget)
        guard case .unknown = pending.observation.disposition else { return XCTFail("A start command is not readback") }
        XCTAssertEqual(pending.observation.evidence.level, .claim)
        XCTAssertEqual(pending.observation.policyRevision, fixture.policy.configurationRevision)
        let repeated = try await services.location.update(fixture.policy, budget: fixture.budget)
        guard case .unknown = repeated.observation.disposition else { return XCTFail("The callback has not arrived") }
        XCTAssertEqual(platform.events, [.locationStarted])

        platform.locationStatus = .runningObserved
        let observed = try await services.location.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(observed.observation.disposition, .runningObserved)
        XCTAssertEqual(observed.observation.serviceGeneration, fixture.policy.serviceGeneration)
        XCTAssertEqual(observed.observation.evidence.level, .independentlyObserved)
        let callback = try XCTUnwrap(platform.locationInterruption)
        callback(.userRejected)
        callback(.userRejected)
        let deniedResult = try await services.location.update(fixture.policy, budget: fixture.budget)
        XCTAssertEqual(deniedResult.observation.disposition, .denied)
        XCTAssertEqual(platform.events, [.locationStarted, .locationStopped])
    }

    func testModeSwitchStopsThePriorServiceBeforeOpeningTheNext() async throws {
        let audio = try LocationFixture(mode: .audio)
        let location = try LocationFixture(mode: .location, revision: 3)
        let again = try LocationFixture(mode: .audio, revision: 4)
        let platform = LocationProbe()
        let authority = LocationAuthority(audio.authority)
        let services = audio.services(platform, read: { _ in await authority.read() })
        _ = try await services.audio.update(audio.policy, budget: audio.budget)
        let oldCallback = try XCTUnwrap(platform.audioInterruption)
        await authority.replace(location.authority)
        _ = try await services.location.update(location.policy, budget: location.budget)
        oldCallback()
        XCTAssertEqual(platform.events, [.audioStarted, .audioStopped, .locationStarted])

        await authority.replace(again.authority)
        _ = try await services.audio.update(again.policy, budget: again.budget)
        XCTAssertEqual(platform.events, [.audioStarted, .audioStopped, .locationStarted, .locationStopped, .audioStarted])
        let stopped = try again.disabled()
        await authority.replace(stopped)
        _ = try await services.audio.update(stopped.policy, budget: nil)
    }

    func testUnknownCleanupPreventsCrossScopeReplacementAndProtectsThePriorScope() async throws {
        let audio = try LocationFixture(mode: .audio, device: 1)
        let location = try LocationFixture(mode: .location, revision: 3, device: 2)
        let platform = LocationProbe()
        let authority = LocationAuthority(audio.authority)
        let services = audio.services(platform, read: { _ in await authority.read() })
        _ = try await services.audio.update(audio.policy, budget: audio.budget)
        platform.failAudioStop = true
        await authority.replace(location.authority)
        let unknown = try await services.location.update(location.policy, budget: location.budget)
        guard case .unknown(let cause) = unknown.observation.disposition else { return XCTFail("The stop is unconfirmed") }
        XCTAssertEqual(cause.scope, location.policy.scope)
        XCTAssertEqual(unknown.cleanupFailure?.scope, location.policy.scope)
        XCTAssertEqual(unknown.cleanupFailure?.code, .unknownOutcome)
        XCTAssertFalse(platform.events.contains(.locationStarted))
        let privateDevice = try XCTUnwrap(audio.policy.scope.deviceID).rawValue.uuidString
        XCTAssertFalse(String(reflecting: unknown).contains(privateDevice))
        XCTAssertFalse(String(reflecting: unknown).contains("fixture-private-location-stop"))

        platform.failAudioStop = false
        _ = try await services.location.update(location.policy, budget: location.budget)
        XCTAssertEqual(platform.events, [.audioStarted, .audioStopped, .audioStopped, .locationStarted])
        let stopped = try location.disabled()
        await authority.replace(stopped)
        _ = try await services.location.update(stopped.policy, budget: nil)
    }

    func testBudgetRevocationDrainsPendingLocationWithoutInventingAnObservation() async throws {
        let fixture = try LocationFixture(mode: .location)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let services = fixture.services(platform, read: { _ in await authority.read() })
        _ = try await services.location.update(fixture.policy, budget: fixture.budget)
        let stopped = expectation(description: "the pending location subscription is retired")
        platform.locationStopped = { stopped.fulfill() }
        fixture.signal.yield(.expired)
        fixture.signal.finish()
        let receipt = await XCTWaiter.fulfillment(of: [stopped], timeout: 5)
        XCTAssertEqual(receipt, .completed)
        let replay = try await services.location.update(fixture.policy, budget: fixture.budget)
        guard case .failed(let reason) = replay.observation.disposition else { return XCTFail("The lease has expired") }
        XCTAssertEqual(reason.code, .deadlineExceeded)
        XCTAssertEqual(platform.events, [.locationStarted, .locationStopped])
    }

    func testNativeAdapterWithNoDeclaredLocationModeDoesNotStartOrPrompt() throws {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        guard !modes.contains("location") else { return XCTFail("The test product must lack the location background mode") }
        let adapter = LocationKeepaliveAdapter()
        XCTAssertThrowsError(try adapter.requestAuthorization()) { XCTAssertEqual(($0 as? Failure)?.code, .unavailable) }
        XCTAssertThrowsError(try adapter.start { _ in XCTFail("The location subscription was not admitted") }) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        XCTAssertEqual(adapter.observation, .stoppedObserved)
        adapter.stop()
    }

    #if os(iOS)
    func testWhenInUseCannotSustainASubscriptionStartedInTheBackground() {
        XCTAssertTrue(LocationKeepaliveAdapter.canReceiveUpdates(.authorizedAlways, startedInForeground: false))
        XCTAssertFalse(LocationKeepaliveAdapter.canReceiveUpdates(.authorizedWhenInUse, startedInForeground: false))
        XCTAssertTrue(LocationKeepaliveAdapter.canReceiveUpdates(.authorizedWhenInUse, startedInForeground: true))
        XCTAssertFalse(LocationKeepaliveAdapter.canReceiveUpdates(.denied, startedInForeground: true))
        XCTAssertFalse(LocationKeepaliveAdapter.canReceiveUpdates(.restricted, startedInForeground: true))
        XCTAssertFalse(LocationKeepaliveAdapter.canReceiveUpdates(.notDetermined, startedInForeground: true))
    }
    #endif

    func testGlobalDisableRetiresLocationThroughEitherServiceEntryPoint() async throws {
        let fixture = try LocationFixture(mode: .location)
        let platform = LocationProbe()
        let authority = LocationAuthority(fixture.authority)
        let services = fixture.services(platform, read: { _ in await authority.read() })
        _ = try await services.location.update(fixture.policy, budget: fixture.budget)
        let disabled = try fixture.disabled()
        await authority.replace(disabled)
        _ = try await services.audio.update(disabled.policy, budget: nil)
        let effectsAtDisable = platform.events
        _ = try await services.location.update(disabled.policy, budget: nil)
        XCTAssertEqual(effectsAtDisable, [.locationStarted, .locationStopped])
    }

    private func denied(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected a typed rejection", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct LocationFixture: Sendable {
    private let ids = DeterministicTestIdentifiers(namespace: 7)
    let clock = DeterministicTestClock(instant: .init(uptimeNanoseconds: 100))
    let policy: KeepalivePolicy
    let budget: BudgetLease
    let signal: AsyncStream<BudgetLeaseInterruption>.Continuation
    let authority: BackgroundAudioKeepalive.Authority

    init(mode: M14BackgroundServiceMode, revision: UInt32 = 2, device: UInt32 = 1) throws {
        let scope = try Scope(installationID: ids.installation(), deviceID: ids.device(device))
        let generations = ContextGenerations(device: .init(rawValue: UInt64(device)))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 1_000))
        let service: KeepaliveService = mode == .audio ? .audio : .location
        let version = ConfigurationRevision(rawValue: UInt64(revision))
        policy = try .init(scope: scope, generations: generations, configurationRevision: version,
            serviceGeneration: .init(rawValue: UInt64(revision)), deadline: deadline, lifecycle: .active,
            desiredServices: [service], permittedServices: [service], qualifiedServices: [service])
        let trigger = try BackgroundTrigger(id: .init(ids.request(1).rawValue), source: .fetch, scope: scope,
            generations: generations, deadline: deadline, completionToken: BackgroundCompletionToken())
        let work = try BackgroundWorkReference(identity: .init(operationID: ids.operation(),
            attemptID: ids.attempt(), requestID: ids.request(2)), kind: .profileRefresh, scope: scope, generations: generations)
        let grant = try BackgroundExecutionAuthorization(triggerID: trigger.id, scope: scope, generations: generations,
            deadline: deadline, permission: .userEnabledBackgroundRefresh(version), authorizedWork: [work])
        let request = try BudgetRequest(requestID: ids.request(3), trigger: trigger, work: [work],
            minimumDurationNanoseconds: 10, authorization: grant)
        let stream = AsyncStream<BudgetLeaseInterruption>.makeStream()
        signal = stream.continuation
        budget = try .init(id: .init(ids.effect(revision).rawValue), request: request,
            issuedAt: clock.now(), deadline: deadline, cancellationSignal: stream.stream)
        let global = try SettingScope(identity: Scope(installationID: scope.installationID))
        let settings = ConfigurationSetting(identity: .init(id: try SettingID(M14Settings.backgroundServiceModeSettingID),
            scope: global), value: try .init(string: mode.rawValue), businessOwner: .background)
        let snapshot = try ConfigSnapshot(id: .init(scope: global.identity, schemaVersion: SettingSchema.v1Version,
            revision: version), scope: global, settings: [settings])
        let configuration = try M14BackgroundConfiguration(snapshot: snapshot, expectedScope: global)
        authority = .init(policy: policy, configuration: configuration, activeBudget: budget)
    }

    func requestID(_ ordinal: UInt32) -> RequestID { ids.request(ordinal) }

    func disabled() throws -> BackgroundAudioKeepalive.Authority {
        let stopped = try KeepalivePolicy(scope: policy.scope, generations: policy.generations,
            configurationRevision: policy.configurationRevision, serviceGeneration: policy.serviceGeneration.successor(),
            deadline: policy.deadline, lifecycle: .disabled, desiredServices: [], permittedServices: [], qualifiedServices: [])
        return .init(policy: stopped, configuration: authority.configuration, activeBudget: nil)
    }

    @MainActor
    func services(_ platform: LocationProbe, read: @escaping BackgroundAudioKeepalive.ReadAuthority,
                  consume: @escaping BackgroundLocationKeepalive.ConsumeForegroundAction = { _, _ in false })
        -> (audio: BackgroundAudioKeepalive, location: BackgroundLocationKeepalive) {
        let audio = BackgroundAudioKeepalive(installationID: policy.scope.installationID, clock: clock, readAuthority: read,
            start: platform.startAudio, readPlaying: { platform.audioPlaying }, stop: platform.stopAudio, wait: { _ in
                let idle = AsyncStream<Void>.makeStream()
                defer { idle.continuation.finish() }
                for await _ in idle.stream { break }
                try Task.checkCancellation()
            })
        let location = BackgroundLocationKeepalive(audio: audio, start: platform.startLocation,
            observe: { platform.locationStatus }, stop: platform.stopLocation,
            consumeForegroundAction: consume, requestPermission: platform.prompt)
        return (audio, location)
    }
}

@MainActor private final class LocationProbe {
    enum Event: Equatable { case prompt, audioStarted, audioStopped, locationStarted, locationStopped }
    private(set) var events: [Event] = []
    private(set) var audioPlaying = false
    var granted = true
    var failAudioStop = false
    var locationStatus: KeepaliveServiceDisposition = .stoppedObserved
    var locationStopped: (() -> Void)?
    private(set) var audioInterruption: BackgroundAudioKeepalive.Interruption?
    private(set) var locationInterruption: BackgroundLocationKeepalive.Interruption?

    func startAudio(_ interrupted: @escaping BackgroundAudioKeepalive.Interruption) {
        audioInterruption = interrupted
        audioPlaying = true
        events.append(.audioStarted)
    }

    func stopAudio() throws {
        events.append(.audioStopped)
        if failAudioStop { throw NSError(domain: "fixture-private-location-stop", code: 10) }
        audioPlaying = false
    }

    func startLocation(_ interrupted: @escaping BackgroundLocationKeepalive.Interruption) throws {
        guard granted else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .acquiring,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability))
        }
        events.append(.locationStarted)
        locationInterruption = interrupted
        locationStatus = .unknown(.init(classification: .init(domain: .system, code: .unknownOutcome, phase: .observing,
            retry: .safeRead, effectCertainty: .unknown, recoveryAction: .retrySafeRead)))
    }

    func stopLocation() {
        events.append(.locationStopped)
        locationStatus = .stoppedObserved
        locationStopped?()
    }

    func prompt() { events.append(.prompt) }
}

private actor LocationAuthority {
    private var current: BackgroundAudioKeepalive.Authority
    init(_ initial: BackgroundAudioKeepalive.Authority) { current = initial }
    func read() -> BackgroundAudioKeepalive.Authority { current }
    func replace(_ value: BackgroundAudioKeepalive.Authority) { current = value }
}

private actor LocationActionLedger {
    private var action: RequestID?
    init(_ action: RequestID) { self.action = action }

    func consume(_ proposed: RequestID, policy: KeepalivePolicy, expected: KeepalivePolicy) -> Bool {
        guard proposed == action, policy == expected else { return false }
        action = nil
        return true
    }
}
