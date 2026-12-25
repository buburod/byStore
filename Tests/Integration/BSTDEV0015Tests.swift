import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0015Tests: XCTestCase {
    func testListenerUsesInstallationBeforePeerAndStagesWithoutChangingActiveSelection() async throws {
        let f = try await fixture()
        let previous = try await f.owner.installPrevious()
        XCTAssertNil(f.request.context.scope.deviceID)
        XCTAssertEqual(f.request.context.generations, ContextGenerations())
        let result = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        XCTAssertEqual(result.record.status, .unverified)
        XCTAssertEqual(result.record.peer, f.binding)
        XCTAssertNil(result.cleanupFailure)
        let prior = try await f.repo.protocolSelection(f.pairing.context)
        XCTAssertEqual(prior.selected?.identity, previous.identity)
        let receipt = try await f.repo.reconcile(f.request.context.operation)
        XCTAssertNotNil(receipt.ownerCommit)
        XCTAssertEqual(receipt.intent.operation, f.request.context.operation)
        let marks = await f.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
        let events = await f.owner.lifecycle
        XCTAssertEqual(events, ["listen", "identify", "pair", "identify", "identify", "identify", "identify",
                                "stage", "stop", "drained"])
        XCTAssertFalse(String(reflecting: result).contains("private-"))
    }

    func testUnsupportedListenerAndChangedConfigurationNeverStartAdvertising() async throws {
        let f = try await fixture()
        await f.owner.setAvailability(.sourceAvailable)
        await expect(.unavailable, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        await f.owner.setAvailability(.qualified(ObservationID(rawValue: UUID())))
        await f.owner.useDifferentConfiguration()
        await expect(.staleGeneration, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let events = await f.owner.lifecycle
        XCTAssertTrue(events.isEmpty)
    }

    func testForeignListenerCallbackCannotOfferConsent() async throws {
        let f = try await fixture()
        await f.owner.useDifferentAttempt()
        await expect(.staleGeneration, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let events = await f.owner.lifecycle
        let marks = await f.prompts.marks
        XCTAssertEqual(events, ["listen", "stop", "drained"])
        XCTAssertTrue(marks.isEmpty)
    }

    func testCallbackMustArriveOnTheSelectedInterface() async throws {
        let f = try await fixture()
        await f.owner.useForeignReceivingInterface()
        await expect(.staleGeneration, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let marks = await f.prompts.marks
        let events = await f.owner.lifecycle
        XCTAssertTrue(marks.isEmpty)
        XCTAssertEqual(events, ["listen", "stop", "drained"])
        XCTAssertThrowsError(try WirelessPairingListenerRequest(context: f.pairing.context, interface: f.request.interface,
            key: f.request.key, configurationRevision: f.request.configurationRevision)) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testDisconnectDuringListenDrainsWithoutStaging() async throws {
        let f = try await fixture()
        await f.owner.disconnectOnListen()
        await expect(.transportFailure, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let events = await f.owner.lifecycle
        XCTAssertEqual(events, ["listen", "stop", "drained"])
        let rows = try await f.repo.read(scope: f.pairing.context.scope, generations: f.pairing.context.generations)
        XCTAssertTrue(rows.rows.isEmpty)
    }

    func testStopIsBoundToOriginalInterfaceAndBlocksAnotherListenerUntilDrain() async throws {
        let f = try await fixture()
        let awaitingPeer = PassivePairingGate()
        let draining = PassivePairingGate()
        await f.owner.holdListen(awaitingPeer)
        await f.owner.holdDrain(draining)
        let run = Task { try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts) }
        await awaitingPeer.arrived()
        let wrong = try f.makeListener(interface: "en8")
        await expect(.staleGeneration, context: wrong.context) { try await f.server.stop(wrong) }
        let stopping = Task { try await f.server.stop(f.request) }
        await draining.arrived()
        await expect(.unavailable, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        await draining.open()
        try await stopping.value
        await expect(.cancelled, context: f.request.context) { _ = try await run.value }
        let events = await f.owner.lifecycle
        XCTAssertEqual(events, ["listen", "stop", "drained"])
    }

    func testIdleDeadlineRevokesAndDrainsTheOriginalListener() async throws {
        let sleeping = PassivePairingGate()
        let f = try await fixture(sleep: { _ in await sleeping.park() })
        let awaitingPeer = PassivePairingGate()
        await f.owner.holdListen(awaitingPeer)
        let run = Task { try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts) }
        await awaitingPeer.arrived()
        await sleeping.arrived()
        f.clock.advanceToExpiry()
        await sleeping.open()
        await expect(.deadlineExceeded, context: f.request.context) { _ = try await run.value }
        let events = await f.owner.lifecycle
        XCTAssertEqual(events, ["listen", "stop", "drained"])
    }

    func testCancellationClearsLateOwnedPINOnlyAfterListenerRevocation() async throws {
        let f = try await fixture()
        let previous = try await f.owner.installPrevious()
        let prompt = PassivePairingGate()
        await f.prompts.holdPIN(prompt)
        let stopped = PassivePairingGate()
        await f.owner.holdDrain(stopped)
        let run = Task { try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts) }
        await prompt.arrived()
        run.cancel()
        await stopped.arrived()
        await prompt.open()
        await stopped.open()
        await expect(.cancelled, context: f.request.context) { _ = try await run.value }
        let marks = await f.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "discard"])
        let state = try await f.repo.protocolSelection(f.pairing.context)
        XCTAssertEqual(state.selected?.identity, previous.identity)
    }

    func testStaleDeviceGenerationCannotReachTheConsentDecision() async throws {
        let f = try await fixture()
        await f.owner.useStaleDeviceGeneration()
        await expect(.staleGeneration, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let marks = await f.prompts.marks
        XCTAssertTrue(marks.isEmpty)
    }

    func testWrongChallengeAndUserRejectionNeverClaimPIN() async throws {
        for reject in [false, true] {
            let f = try await fixture()
            let old = try await f.owner.installPrevious()
            if reject { await f.prompts.reject() } else { await f.owner.useForeignChallenge() }
            await expect(reject ? .userRejected : .staleGeneration, context: f.pairing.context) {
                _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
            }
            let marks = await f.prompts.marks
            XCTAssertEqual(marks, ["consent"])
            let state = try await f.repo.protocolSelection(f.pairing.context)
            XCTAssertEqual(state.selected?.identity, old.identity)
        }
    }

    func testProtectedListenerSessionPINDoesNotEnterTheDecisionOrInputPort() async throws {
        let f = try await fixture(pinSource: .protectedListenerSession)
        let result = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        XCTAssertEqual(result.record.status, .unverified)
        XCTAssertNil(result.cleanupFailure)
        let marks = await f.prompts.marks
        XCTAssertEqual(marks, ["consent"])
    }

    func testUnknownStorePublicationRetainsOriginalAttemptAndPreviousSelection() async throws {
        let f = try await fixture()
        let previous = try await f.owner.installPrevious()
        await f.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome, context: f.pairing.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        await expect(.unavailable, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        let events = await f.owner.lifecycle
        XCTAssertEqual(events.filter { $0 == "listen" }.count, 1)
        let receipt = try await f.repo.reconcile(f.request.context.operation)
        XCTAssertEqual(receipt.intent.operation, f.request.context.operation)
        XCTAssertNotNil(receipt.ownerCommit)
        let selected = try await f.repo.protocolSelection(f.pairing.context)
        XCTAssertEqual(selected.selected?.identity, previous.identity)
        // Draining a listener cannot settle the owner's uncertain write.
        try await f.server.stop(f.request)
        await f.owner.useForeignReadback()
        await expect(.staleGeneration, context: f.pairing.context) { _ = try await f.server.reconcile(f.request) }
        await expect(.unavailable, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        await f.owner.useOriginalReadback()
        guard case .staged(let recovered) = try await f.server.reconcile(f.request) else {
            XCTFail("Expected the original durable candidate")
            return
        }
        XCTAssertEqual(recovered.peer, f.binding)
        XCTAssertEqual(recovered.status, .unverified)
        let final = try await f.repo.protocolSelection(f.pairing.context)
        XCTAssertEqual(final.selected?.identity, previous.identity)
        let marks = await f.owner.lifecycle
        XCTAssertEqual(marks.filter { $0 == "pair" }.count, 1)
    }

    func testAuthoritativeNoCommitReadbackUnfencesTheOriginalPartialAttempt() async throws {
        let f = try await fixture()
        let previous = try await f.owner.installPrevious()
        await f.owner.failPairBeforePublication()
        await expect(.partialEffect, context: f.pairing.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        guard case .noCommit = try await f.server.reconcile(f.request) else {
            XCTFail("Expected the original no-commit readback")
            return
        }
        await expect(.staleGeneration, context: f.request.context) { _ = try await f.server.reconcile(f.request) }
        let selected = try await f.repo.protocolSelection(f.pairing.context)
        XCTAssertEqual(selected.selected?.identity, previous.identity)
        let events = await f.owner.lifecycle
        XCTAssertFalse(events.contains("stage"))
    }

    func testFailedNativeDrainKeepsLifetimeUntilExactCleanupRetry() async throws {
        let f = try await fixture()
        await f.owner.failNextDrain()
        let result = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        XCTAssertEqual(result.record.status, .unverified)
        XCTAssertEqual(result.cleanupFailure?.code, .unknownOutcome)
        XCTAssertEqual(result.cleanupFailure?.attemptID, f.request.context.operation.attemptID)
        XCTAssertEqual(result.cleanupFailure?.phase, .cleaning)
        let before = await f.prompts.marks
        XCTAssertEqual(before, ["consent", "request", "claim"])
        await expect(.unavailable, context: f.request.context) {
            _ = try await f.server.run(f.request, decisions: f.prompts, pins: f.prompts)
        }
        try await f.server.stop(f.request)
        let after = await f.prompts.marks
        XCTAssertEqual(after, ["consent", "request", "claim", "discard"])
        let events = await f.owner.lifecycle
        XCTAssertEqual(events.filter { $0 == "pair" }.count, 1)
        XCTAssertEqual(events.suffix(3), ["stop", "stop", "drained"])
    }

    private func fixture(pinSource: WirelessPairingListenerPINSource = .protectedInput,
                         sleep: @escaping WirelessPairingServer.Sleep = { _ in
                             try await Task.sleep(nanoseconds: 60_000_000_000)
                         }) async throws -> PassivePairingFixture
    {
        let temp = ProcessInfo.processInfo.environment["BYSTORE_PAIRING_SERVER_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = temp.appendingPathComponent("BSTDEV0015-\(UUID())", isDirectory: true)
        return try await PassivePairingFixture(root: root, pinSource: pinSource, sleep: sleep) { store in
            addTeardownBlock {
                try await store.close()
                try FileManager.default.removeItem(at: root)
            }
        }
    }

    private func expect(_ code: FailureCode, context: DeviceRequestContext, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected failure for the original pairing attempt", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, context.operation.attemptID, file: file, line: line)
            XCTAssertEqual(failure.scope, context.scope, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-"), file: file, line: line)
        } catch {
            XCTFail("Expected typed redacted failure", file: file, line: line)
        }
    }
}

@MainActor
private struct PassivePairingFixture {
    let request: WirelessPairingListenerRequest
    let pairing: PairingRequest
    let binding: PairingPeerBinding
    let clock = PassivePairingClock()
    let prompts = PassivePairingPrompts()
    let store: PrivateStore
    let repo: DeviceConnectivityRepository
    let owner: PassivePairingOwner
    let server: WirelessPairingServer

    init(root: URL, pinSource: WirelessPairingListenerPINSource, sleep: @escaping WirelessPairingServer.Sleep,
         registerCleanup: (PrivateStore) -> Void) async throws {
        let installation = InstallationID(rawValue: UUID())
        let device = DeviceID(rawValue: UUID())
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
        let beforePeer = DeviceRequestContext(operation: operation, scope: try Scope(installationID: installation),
            generations: ContextGenerations(), deadline: deadline)
        let target = try Scope(installationID: installation, deviceID: device)
        let generations = ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 1))
        let knownPeer = DeviceRequestContext(operation: operation, scope: target, generations: generations, deadline: deadline)
        binding = try PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-peer-0015"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: SHA256Digest(bytes: Data(repeating: 0x15, count: 32))))
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "IDevice", revision: "synthetic-0015"),
            artifactDigest: binding.publicKeyFingerprint.digest, osBuild: "fixture-iOS26", deviceFamily: "fixture",
            protocolKind: .remotePairing, route: .localNetwork, service: DeviceServiceID(rawValue: "wireless-pairing"),
            featureVariant: "passive-listener")
        request = try WirelessPairingListenerRequest(context: beforePeer, interface: M10ServerInterfaceID("en7-192.0.2.7"), key: key,
                                                     configurationRevision: ConfigurationRevision(rawValue: 1))
        let candidate = try DeviceCandidate(id: UUID(), displayName: "private-selected-peer",
            endpoint: DeviceEndpoint(host: "fixture.invalid", port: 49153, interface: "en7"),
            route: .localNetwork, protocols: [.remotePairing])
        let consent = try DecisionRequest(id: .init(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: generations, deadline: deadline, choices: [.approve, .reject])
        pairing = try PairingRequest(candidate: candidate, expectedDevice: device, protocolKind: .remotePairing,
            role: .passive, context: knownPeer, decision: consent, interaction: .foreground)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: PrivateStore.deviceLifecycleWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        store = PrivateStore(rootURL: root, installationID: installation, clock: clock, writerAuthorized: true)
        registerCleanup(store)
        guard case .ready = try await store.open(schema) else { throw PassivePairingFixtureError.fixture }
        let vault = PassivePairingVault()
        repo = DeviceConnectivityRepository(store: store, schema: schema, installation: installation,
            vault: vault, authority: PassivePairingRepositoryAuthority(), authorityID: UUID(), clock: clock)
        owner = PassivePairingOwner(request: request, pairing: pairing, binding: binding, pinSource: pinSource,
                                    repo: repo, vault: vault, prompts: prompts)
        let owner = owner
        let prompts = prompts
        server = WirelessPairingServer(clock: clock, admit: { try await owner.admit($0) },
            listen: { try await owner.listen($0) }, identifyPeer: { try await owner.identify($0) },
            pair: { try await owner.pair($0, $1, $2, $3) }, stopAndDrain: { try await owner.stop($0) },
            discardPIN: { try await prompts.discard($0, context: $1) },
            reconcile: { try await owner.reconcile($0, context: $1) }, sleep: sleep)
    }

    func makeListener(interface: String) throws -> WirelessPairingListenerRequest {
        try WirelessPairingListenerRequest(context: request.context, interface: M10ServerInterfaceID(interface), key: request.key,
                                          configurationRevision: request.configurationRevision)
    }
}

private enum PassivePairingFixtureError: Error { case fixture }

private final class PassivePairingClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func advanceToExpiry() { lock.withLock { time = 100 } }
}

private actor PassivePairingGate {
    private var reached = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func park() async {
        reached = true
        observer?.resume()
        observer = nil
        if !released { await withCheckedContinuation { waiter = $0 } }
    }

    func arrived() async { if !reached { await withCheckedContinuation { observer = $0 } } }

    func open() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private actor PassivePairingPrompts: DecisionPort, PairingPINPort {
    private(set) var marks: [String] = []
    private var choice = DecisionChoice.approve
    private var pause: PassivePairingGate?
    private var secret: (SecretInput, Data)?

    func reject() { choice = .reject }
    func holdPIN(_ gate: PassivePairingGate) { pause = gate }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        marks.append("consent")
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: choice)
    }

    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput {
        marks.append("request")
        if let pause { await pause.park() }
        let context = challenge.context
        let input = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .pairing,
            purpose: .pairingChallenge, operation: context.operation, scope: context.scope,
            generations: context.generations, deadline: context.deadline)
        secret = (input, Data("512769".utf8))
        return input
    }

    func claim(_ input: SecretInput) throws -> Data {
        guard let (reference, data) = secret, reference == input else { throw PassivePairingFixtureError.fixture }
        secret = nil
        marks.append("claim")
        return data
    }

    func discard(_ input: SecretInput, context: DeviceRequestContext) throws {
        guard input.operation == context.operation, input.scope == context.scope else { throw PassivePairingFixtureError.fixture }
        if secret?.0 == input { secret = nil }
        marks.append("discard")
    }
}

private actor PassivePairingOwner {
    private let request: WirelessPairingListenerRequest
    private let pairing: PairingRequest
    private let binding: PairingPeerBinding
    private let pinSource: WirelessPairingListenerPINSource
    private let repo: DeviceConnectivityRepository
    private let vault: PassivePairingVault
    private let prompts: PassivePairingPrompts
    private var availability: CapabilityStatus = .qualified(ObservationID(rawValue: UUID()))
    private var changedConfiguration = false
    private var foreignAttempt = false
    private var foreignReceivingInterface = false
    private var foreignReadback = false
    private var staleDevice = false
    private var wrongChallenge = false
    private var disconnected = false
    private var fenced = false
    private var failDrain = false
    private var failBeforePublication = false
    private var waiting: PassivePairingGate?
    private var draining: PassivePairingGate?
    private(set) var lifecycle: [String] = []

    init(request: WirelessPairingListenerRequest, pairing: PairingRequest, binding: PairingPeerBinding,
         pinSource: WirelessPairingListenerPINSource, repo: DeviceConnectivityRepository,
         vault: PassivePairingVault, prompts: PassivePairingPrompts) {
        self.request = request
        self.pairing = pairing
        self.binding = binding
        self.pinSource = pinSource
        self.repo = repo
        self.vault = vault
        self.prompts = prompts
    }

    func setAvailability(_ status: CapabilityStatus) { availability = status }
    func useDifferentAttempt() { foreignAttempt = true }
    func useForeignReceivingInterface() { foreignReceivingInterface = true }
    func useDifferentConfiguration() { changedConfiguration = true }
    func useStaleDeviceGeneration() { staleDevice = true }
    func useForeignChallenge() { wrongChallenge = true }
    func disconnectOnListen() { disconnected = true }
    func failNextDrain() { failDrain = true }
    func failPairBeforePublication() { failBeforePublication = true }
    func useForeignReadback() { foreignReadback = true }
    func useOriginalReadback() { foreignReadback = false }
    func holdListen(_ gate: PassivePairingGate) { waiting = gate }
    func holdDrain(_ gate: PassivePairingGate) { draining = gate }

    func admit(_ value: WirelessPairingListenerRequest) throws -> WirelessPairingListenerAdmission {
        guard value == request else { throw PassivePairingFixtureError.fixture }
        let current = changedConfiguration
            ? try WirelessPairingListenerRequest(context: request.context, interface: request.interface, key: request.key,
                                                 configurationRevision: ConfigurationRevision(rawValue: 2))
            : request
        return .init(request: current, status: availability, observedAt: .init(uptimeNanoseconds: 0),
                     expiresAt: .init(uptimeNanoseconds: 100))
    }

    func listen(_ value: WirelessPairingListenerRequest) async throws -> WirelessPairingListenerObservation {
        guard value == request else { throw PassivePairingFixtureError.fixture }
        lifecycle.append("listen")
        if let waiting { await waiting.park() }
        if fenced { throw failure(.cancelled, value.context, certainty: .cancelled) }
        if disconnected { throw failure(.transportFailure, value.context) }
        let origin: WirelessPairingListenerRequest
        if foreignAttempt {
            let operation = OperationIdentity(operationID: value.context.operation.operationID, attemptID: .init(rawValue: UUID()))
            let context = DeviceRequestContext(operation: operation, scope: value.context.scope,
                generations: value.context.generations, deadline: value.context.deadline)
            origin = try WirelessPairingListenerRequest(context: context, interface: value.interface, key: value.key,
                                                        configurationRevision: value.configurationRevision)
        } else {
            origin = value
        }
        let interface = foreignReceivingInterface ? try M10ServerInterfaceID("en8-192.0.2.8") : value.interface
        return .init(listener: origin, receivingInterface: interface, candidate: pairing.candidate)
    }

    func identify(_ observation: WirelessPairingListenerObservation) throws -> WirelessPairingListenerPeer {
        guard observation.listener == request, observation.candidate == pairing.candidate else {
            throw PassivePairingFixtureError.fixture
        }
        lifecycle.append("identify")
        let current = staleDevice ? ContextGenerations(device: DeviceGeneration(rawValue: 2), pairing: PairingGeneration(rawValue: 1))
            : pairing.context.generations
        let capability = try CapabilitySnapshot(target: binding.deviceID, capability: .pairPassive, key: request.key,
            status: availability, generations: current, observedAt: .init(uptimeNanoseconds: 0),
            expiresAt: .init(uptimeNanoseconds: 100))
        let admission = WirelessPairingAdmission(scope: pairing.context.scope, generations: current,
            candidate: observation.candidate, peer: binding, capability: capability, platformSupportsActivePairing: false)
        return .init(pairing: pairing, admission: admission, pinSource: pinSource)
    }

    func pair(_ original: WirelessPairingListenerRequest, _ value: PairingRequest, _ decisions: any DecisionPort,
              _ pins: any PairingPINPort) async throws -> PairingRecordRef {
        guard original == request, value == pairing, !fenced else {
            throw failure(.staleGeneration, value.context)
        }
        lifecycle.append("pair")
        _ = try await decisions.request(value.decision, interaction: .foreground)
        if pinSource == .protectedInput {
            let peer = wrongChallenge
                ? try PairingPeerBinding(deviceID: binding.deviceID, protocolKind: .remotePairing,
                    liveIdentifier: DevicePeerIdentifier("private-other-peer"), publicKeyFingerprint: binding.publicKeyFingerprint)
                : binding
            let challenge = try PairingPINChallenge(peer: peer, context: value.context)
            let input = try await pins.requestPIN(for: challenge)
            guard !fenced, try await prompts.claim(input) == Data("512769".utf8) else {
                throw failure(.userRejected, value.context)
            }
        }
        guard !fenced else { throw failure(.cancelled, value.context, certainty: .cancelled) }
        if failBeforePublication { throw failure(.partialEffect, value.context, certainty: .partial) }
        lifecycle.append("stage")
        return try await stage(value.context)
    }

    func stop(_ value: WirelessPairingListenerRequest) async throws {
        guard value == request else { throw PassivePairingFixtureError.fixture }
        fenced = true
        lifecycle.append("stop")
        await waiting?.open()
        if let draining { await draining.park() }
        if failDrain {
            failDrain = false
            throw PassivePairingFixtureError.fixture
        }
        lifecycle.append("drained")
    }

    func reconcile(_ listener: WirelessPairingListenerRequest,
                   context: DeviceRequestContext) async throws -> WirelessPairingListenerReadback {
        guard listener == request, context == pairing.context else { throw PassivePairingFixtureError.fixture }
        if failBeforePublication, !lifecycle.contains("stage") {
            return WirelessPairingListenerReadback(listener: listener, context: context, outcome: .noCommit)
        }
        let original = try await repo.reconcile(context.operation)
        let rows = try await repo.read(scope: context.scope, generations: context.generations)
        guard original.ownerCommit != nil,
              let record = rows.rows.first(where: { $0.operation == context.operation })?.pairing else {
            throw PassivePairingFixtureError.fixture
        }
        return WirelessPairingListenerReadback(listener: listener,
            context: foreignReadback ? newOperation(from: context) : context, outcome: .staged(record))
    }

    func installPrevious() async throws -> PairingRecordRef {
        let before = newOperation(from: pairing.context)
        let staged = try await stage(before)
        let result = try await repo.activateProtocol(staged, context: newOperation(from: before), expectedSelectionRevision: 0)
        return try XCTUnwrap(result.selected)
    }

    private func newOperation(from context: DeviceRequestContext) -> DeviceRequestContext {
        DeviceRequestContext(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
                             scope: context.scope, generations: context.generations, deadline: context.deadline)
    }

    private func stage(_ context: DeviceRequestContext) async throws -> PairingRecordRef {
        let selected = try await repo.protocolSelection(context)
        let rows = try await repo.read(scope: context.scope, generations: context.generations)
        let revision = UInt64(rows.rows.compactMap(\.pairing).count + 1)
        let digest = try SHA256Digest(bytes: Data(repeating: UInt8(revision), count: 32))
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: context.scope,
                                   generations: context.generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: binding, revision: revision, formatVersion: 1, credential: credential,
            scope: context.scope, generations: context.generations, status: .unverified)
        try await vault.stage(record)
        _ = try await repo.commit(.stage(record), context: context, expected: rows.writeRevision,
                                  expectedSelectionRevision: selected.revision)
        return record
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .observing, retry: .never,
            effectCertainty: certainty, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }
}

private actor PassivePairingRepositoryAuthority: DeviceRepositoryAuthority {
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        try DeviceIdentitySnapshot(peer: record.peer, model: nil, productType: nil, operatingSystemBuild: "fixture-0015",
                                   evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {}
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {}
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {}
}

private actor PassivePairingVault: DevicePairingMetadataReading {
    private var entries: [RecoveryResource] = []

    func stage(_ record: PairingRecordRef) throws {
        let partition = try RecoveryPartition(family: .pairingState, scope: record.scope, storage: .vault)
        let namespace = try ScopedVault.recoveryNamespaceDigest(for: .pairing(identity: record.identity, protocolKind: record.peer.protocolKind))
        entries.append(try RecoveryResource(partition: partition, reference: .vault(record.credential, namespaceDigest: namespace)))
    }

    func recoveryMetadataInventoryPage(partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
                                       afterAccount: String?, limit: Int) async throws -> ScopedVaultRecoveryMetadataPage {
        let resources = try entries.filter { $0.key.partition == partition }.map { resource in
            let registered = registeredBindings.contains { $0.resourceID == resource.key.id }
            return try RecoveryStorageEntry(resource: resource, state: .stored,
                generation: registered ? .current : .unavailable, lease: registered ? .unleased : .unavailable)
        }
        return ScopedVaultRecoveryMetadataPage(entries: resources, revision: UInt64(entries.count + 1),
            nextAccount: nil, scannedCount: UInt64(entries.count), leaseEpoch: 1, protectionEpoch: 1,
            metadataEpoch: 1, issue: resources.contains(where: { $0.generation == .unavailable }) ? .unknownOwner : nil)
    }
}
