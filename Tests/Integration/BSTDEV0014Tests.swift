import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0014Tests: XCTestCase {
    func testScopedConsentPINAndOwnerCommitStageOnly() async throws {
        let fixture = try await makeFixture()
        let before = try await fixture.installPreviousRecord()
        let prepared = try fixture.request()
        let result = try await fixture.client.run(prepared.request, capability: prepared.capability,
            decisions: fixture.prompts, pins: fixture.prompts)
        XCTAssertEqual(result.record.status, .unverified)
        XCTAssertEqual(result.record.peer, fixture.peer)
        XCTAssertNil(result.cleanupFailure)
        let selected = try await fixture.repository.protocolSelection(prepared.request.context)
        XCTAssertEqual(selected.selected?.identity, before.identity)
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(Set(rows.rows.compactMap(\.pairing).map(\.identity)), [before.identity, result.record.identity])
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
        XCTAssertFalse(String(reflecting: result).contains(fixture.peer.liveIdentifier.rawValue))
        // Replay protection is owned by M10's original durable attempt and scope.
        await expect(.duplicateIdentity) {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let unchangedMarks = await fixture.prompts.marks
        XCTAssertEqual(unchangedMarks, marks)
    }

    func testUnsupportedPlatformAndUnqualifiedArtifactNeverAskForConsent() async throws {
        let fixture = try await makeFixture()
        let prepared = try fixture.request()
        await fixture.owner.set(platformSupported: false)
        await expect(.unavailable) {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        await fixture.owner.set(platformSupported: true, qualified: false)
        await expect(.unavailable) {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertTrue(marks.isEmpty)
    }

    func testRejectedConsentNeverOpensPINOrStoresCandidate() async throws {
        let fixture = try await makeFixture()
        let previous = try await fixture.installPreviousRecord()
        let input = try fixture.request()
        await fixture.prompts.answer(.reject)
        await expect(.userRejected) {
            _ = try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity), [previous.identity])
    }

    func testStaleConsentAnswerCannotOpenThePINPrompt() async throws {
        let fixture = try await makeFixture()
        let input = try fixture.request()
        await fixture.prompts.answerFromWrongAttempt()
        await expect(.staleGeneration) {
            _ = try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertTrue(rows.rows.isEmpty)
    }

    func testBadPINConsumesOnlyOriginalHandleAndPreservesPreviousRecord() async throws {
        let fixture = try await makeFixture()
        let previous = try await fixture.installPreviousRecord()
        let input = try fixture.request()
        await fixture.prompts.useInvalidPIN()
        await expect(.userRejected) {
            _ = try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity), [previous.identity])
    }

    func testWrongPeerChallengeNeverLendsPIN() async throws {
        let fixture = try await makeFixture()
        let prepared = try fixture.request()
        await fixture.owner.useWrongChallenge()
        await expect(.staleGeneration) {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent"])
    }

    func testForeignPINHandleCannotBeClaimedOrDiscarded() async throws {
        let fixture = try await makeFixture()
        let input = try fixture.request()
        await fixture.prompts.useForeignHandle()
        await expect(.staleGeneration) {
            _ = try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request"])
    }

    func testPINReturnedAfterExpiryIsDiscardedWithoutSubmission() async throws {
        let fixture = try await makeFixture()
        let input = try fixture.request()
        let gate = WirelessFixtureBarrier()
        await fixture.prompts.pausePIN(at: gate)
        let task = Task {
            try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        await gate.wait()
        fixture.clock.move(to: 100)
        await gate.release()
        await expect(.deadlineExceeded) { _ = try await task.value }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "discard"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertTrue(rows.rows.isEmpty)
    }

    func testCancelledPINWaitClearsOwnedInputAndPreservesOldState() async throws {
        let fixture = try await makeFixture()
        let previous = try await fixture.installPreviousRecord()
        let input = try fixture.request()
        let gate = WirelessFixtureBarrier()
        await fixture.prompts.pausePIN(at: gate)
        let task = Task {
            try await fixture.client.run(input.request, capability: input.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { _ = try await task.value }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "discard"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity), [previous.identity])
    }

    func testStorageUnknownHasOriginalM10WitnessAndClearsPIN() async throws {
        let fixture = try await makeFixture()
        let previous = try await fixture.installPreviousRecord()
        let prepared = try fixture.request()
        await fixture.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let receipt = try await fixture.repository.reconcile(prepared.request.context.operation)
        XCTAssertNotNil(receipt.ownerCommit)
        XCTAssertEqual(receipt.intent.operation, prepared.request.context.operation)
        let selected = try await fixture.repository.protocolSelection(prepared.request.context)
        XCTAssertEqual(selected.selected?.identity, previous.identity)
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
    }

    func testForeignPairingFailureRequiresReconciliationOfOriginalAttempt() async throws {
        let fixture = try await makeFixture()
        let previous = try await fixture.installPreviousRecord()
        let prepared = try fixture.request()
        let context = prepared.request.context
        let wrongAttempt = AttemptID(rawValue: UUID())
        await fixture.owner.failAfterPIN(.init(classification: .init(domain: .device, code: .unavailable,
            phase: .submitted, retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
            operationID: context.operation.operationID, attemptID: wrongAttempt, scope: context.scope))
        do {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
            XCTFail("Expected original attempt to require reconciliation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.operationID, context.operation.operationID)
            XCTAssertEqual(failure.attemptID, context.operation.attemptID)
            XCTAssertEqual(failure.scope, context.scope)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity), [previous.identity])
    }

    func testOriginalPartialPairingOutcomeSurvivesCleanupFailure() async throws {
        let fixture = try await makeFixture()
        let prepared = try fixture.request()
        let context = prepared.request.context
        let original = Failure(classification: .init(domain: .device, code: .partialEffect, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .partial, recoveryAction: .reconcileEffect),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        await fixture.owner.failAfterPIN(original)
        await fixture.prompts.failOnDiscard()
        do {
            _ = try await fixture.client.run(prepared.request, capability: prepared.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
            XCTFail("Expected original partial outcome")
        } catch let failure as Failure {
            XCTAssertEqual(failure, original)
        }
        let marks = await fixture.prompts.marks
        XCTAssertEqual(marks, ["consent", "request", "claim", "discard"])
    }

    func testCleanupFailureKeepsCommittedOutcomeAndPrimaryFailure() async throws {
        let fixture = try await makeFixture()
        let input = try fixture.request()
        await fixture.prompts.failOnDiscard()
        let result = try await fixture.client.run(input.request, capability: input.capability,
            decisions: fixture.prompts, pins: fixture.prompts)
        XCTAssertEqual(result.record.status, .unverified)
        XCTAssertEqual(result.cleanupFailure?.phase, .cleaning)
        XCTAssertFalse(String(reflecting: result.cleanupFailure).contains("private-"))
        let another = try fixture.request()
        await fixture.prompts.useInvalidPIN()
        await expect(.userRejected) {
            _ = try await fixture.client.run(another.request, capability: another.capability,
                decisions: fixture.prompts, pins: fixture.prompts)
        }
        let rows = try await fixture.repository.read(scope: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(rows.rows.compactMap(\.pairing).map(\.identity), [result.record.identity])
    }

    func testDiscoveryIsDeduplicatedAndDoesNotInspectOrClaimPIN() async throws {
        let fixture = try await makeFixture()
        let context = try fixture.request().request.context
        let request = try DiscoveryRequest(context: context, protocols: [.remotePairing],
                                           routeKinds: [.localNetwork], maximumCandidates: 3)
        let stream = try await fixture.client.discover(request)
        var offered: [DeviceCandidate] = []
        for try await candidate in stream { offered.append(candidate) }
        XCTAssertEqual(offered, [fixture.candidate])
        let marks = await fixture.prompts.marks
        XCTAssertTrue(marks.isEmpty)
    }

    private func makeFixture() async throws -> WirelessFixture {
        let parent = ProcessInfo.processInfo.environment["BYSTORE_PAIRING_CLIENT_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("BSTDEV0014-\(UUID())", isDirectory: true)
        return try await WirelessFixture(root: root) { store in
            addTeardownBlock {
                try await store.close()
                try FileManager.default.removeItem(at: root)
            }
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected typed wireless pairing failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if code == .unknownOutcome {
                XCTAssertEqual(failure.recoveryAction, .reconcileEffect, file: file, line: line)
            }
            XCTAssertFalse(String(reflecting: failure).contains("private-"), file: file, line: line)
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

@MainActor
private struct WirelessFixture {
    let device = DeviceID(rawValue: UUID())
    let scope: Scope
    let generations = ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: 1))
    let peer: PairingPeerBinding
    let candidate: DeviceCandidate
    let store: PrivateStore
    let repository: DeviceConnectivityRepository
    let clock = WirelessFixtureClock()
    let prompts = WirelessFixturePrompts()
    let vault = WirelessFixtureVault()
    let owner: WirelessFixtureOwner
    let client: WirelessPairingClient

    init(root: URL, registerCleanup: (PrivateStore) -> Void) async throws {
        scope = try Scope(installationID: InstallationID(rawValue: UUID()), deviceID: device)
        peer = try PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-wireless-peer-0014"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: SHA256Digest(bytes: Data(repeating: 0x14, count: 32))))
        candidate = try DeviceCandidate(id: UUID(), displayName: "private-selected-fixture",
            endpoint: DeviceEndpoint(host: "fixture.invalid", port: 49152, interface: "en0"),
            route: .localNetwork, protocols: [.remotePairing])
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.deviceLifecycleWriterSchemaVersion, minimumReadableVersion: 1)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
        registerCleanup(store)
        guard case .ready = try await store.open(schema) else { throw WirelessFixtureError.fixture }
        repository = DeviceConnectivityRepository(store: store, schema: schema, installation: scope.installationID,
            vault: vault, authority: WirelessFixtureAuthority(), authorityID: UUID(), clock: clock)
        owner = try WirelessFixtureOwner(candidate: candidate, peer: peer, repo: repository, vault: vault, prompts: prompts, clock: clock)
        let owner = owner
        let prompts = prompts
        let discovered = candidate
        client = WirelessPairingClient(clock: clock, discover: { _ in
            AsyncThrowingStream {
                $0.yield(discovered)
                $0.yield(discovered)
                $0.finish()
            }
        }, observe: { request, capability in
            try await owner.observe(request, capability)
        }, pair: { request, decisions, pins in
            try await owner.pair(request, decisions: decisions, pins: pins)
        }, discardPIN: { input, context in
            try await prompts.discard(input, context: context)
        })
    }

    func request() throws -> (request: PairingRequest, capability: CapabilityRequest) {
        let op = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: op.operationID, attemptID: op.attemptID,
            generations: generations, deadline: context.deadline, choices: [.approve, .reject])
        let request = try PairingRequest(candidate: candidate, expectedDevice: device, protocolKind: .remotePairing,
                                         role: .active, context: context, decision: decision, interaction: .foreground)
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "IDevice", revision: "synthetic-0014"),
            artifactDigest: peer.publicKeyFingerprint.digest, osBuild: "fixture-iOS26", deviceFamily: "fixture",
            protocolKind: .remotePairing, route: candidate.route, service: DeviceServiceID(rawValue: "wireless-pairing"),
            featureVariant: "active-client")
        return (request, try CapabilityRequest(target: device, capability: .pairActive, key: key, context: context))
    }

    func installPreviousRecord() async throws -> PairingRecordRef {
        let request = try request().request
        let candidate = try await owner.stage(request)
        let selected = try await repository.activateProtocol(candidate, context: try self.request().request.context,
                                                               expectedSelectionRevision: 0)
        return try XCTUnwrap(selected.selected)
    }
}

private enum WirelessFixtureError: Error { case fixture }

private final class WirelessFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(to time: UInt64) { lock.withLock { self.time = time } }
}

private actor WirelessFixturePrompts: DecisionPort, PairingPINPort {
    private var choice = DecisionChoice.approve
    private var staleConsent = false
    private var invalidPIN = false
    private var foreign = false
    private var cleanupFailure = false
    private var slots: [SecretInput: Data] = [:]
    private var pause: WirelessFixtureBarrier?
    private(set) var marks: [String] = []

    func answer(_ choice: DecisionChoice) { self.choice = choice }
    func answerFromWrongAttempt() { staleConsent = true }
    func useInvalidPIN() { invalidPIN = true }
    func useForeignHandle() { foreign = true }
    func failOnDiscard() { cleanupFailure = true }
    func pausePIN(at pause: WirelessFixtureBarrier) { self.pause = pause }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        marks.append("consent")
        let attempt = staleConsent ? AttemptID(rawValue: UUID()) : request.attemptID
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: attempt,
                              generations: request.generations, choice: choice)
    }

    func requestPIN(for challenge: PairingPINChallenge) async throws -> SecretInput {
        marks.append("request")
        if let pause {
            self.pause = nil
            await pause.arrive()
        }
        let context = challenge.context
        let original = context.operation
        let operation = foreign ? OperationIdentity(operationID: original.operationID, attemptID: .init(rawValue: UUID())) : original
        let input = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .pairing, purpose: .pairingChallenge,
            operation: operation, scope: context.scope, generations: context.generations, deadline: context.deadline)
        slots[input] = Data((invalidPIN ? "710299" : "431726").utf8)
        return input
    }

    func claim(_ input: SecretInput) throws -> Data {
        guard let data = slots.removeValue(forKey: input) else { throw WirelessFixtureError.fixture }
        marks.append("claim")
        return data
    }

    func discard(_ input: SecretInput, context: DeviceRequestContext) throws {
        guard input.operation == context.operation, input.scope == context.scope else { throw WirelessFixtureError.fixture }
        slots.removeValue(forKey: input)
        marks.append("discard")
        if cleanupFailure { throw NSError(domain: "private-input-disposal-0014", code: 4) }
    }
}

private actor WirelessFixtureBarrier {
    private var resumed = false
    private var reached = false
    private var observer: CheckedContinuation<Void, Never>?
    private var callback: CheckedContinuation<Void, Never>?

    func arrive() async {
        reached = true
        observer?.resume()
        observer = nil
        if !resumed { await withCheckedContinuation { callback = $0 } }
    }

    func wait() async { if !reached { await withCheckedContinuation { observer = $0 } } }
    func release() {
        resumed = true
        callback?.resume()
        callback = nil
    }
}

private actor WirelessFixtureOwner {
    private let candidate: DeviceCandidate
    private let peer: PairingPeerBinding
    private let repo: DeviceConnectivityRepository
    private let vault: WirelessFixtureVault
    private let prompts: WirelessFixturePrompts
    private let clock: WirelessFixtureClock
    private let lane: NativeBlockingExecutor
    private var platformSupported = true
    private var qualified = true
    private var wrongChallenge = false
    private var postPINFailure: Failure?

    init(candidate: DeviceCandidate, peer: PairingPeerBinding, repo: DeviceConnectivityRepository,
         vault: WirelessFixtureVault, prompts: WirelessFixturePrompts, clock: WirelessFixtureClock) throws {
        self.candidate = candidate
        self.peer = peer
        self.repo = repo
        self.vault = vault
        self.prompts = prompts
        self.clock = clock
        lane = try NativeBlockingExecutor(deviceID: peer.deviceID)
    }

    func set(platformSupported: Bool, qualified: Bool = true) {
        self.platformSupported = platformSupported
        self.qualified = qualified
    }
    func useWrongChallenge() { wrongChallenge = true }
    func failAfterPIN(_ failure: Failure) { postPINFailure = failure }

    func observe(_ request: PairingRequest, _ capability: CapabilityRequest) throws -> WirelessPairingAdmission {
        let observed = try CapabilitySnapshot(target: peer.deviceID, capability: capability.capability, key: capability.key,
            status: qualified ? .qualified(ObservationID(rawValue: UUID())) : .sourceAvailable,
            generations: request.context.generations, observedAt: .init(uptimeNanoseconds: 0),
            expiresAt: .init(uptimeNanoseconds: 100))
        return .init(scope: request.context.scope, generations: request.context.generations, candidate: candidate, peer: peer,
                     capability: observed, platformSupportsActivePairing: platformSupported)
    }

    func pair(_ request: PairingRequest, decisions: any DecisionPort, pins: any PairingPINPort) async throws -> PairingRecordRef {
        let context = request.context
        let previous = try await repo.read(scope: context.scope, generations: context.generations)
        guard !previous.rows.contains(where: { $0.operation == context.operation }) else {
            throw failure(.duplicateIdentity, context)
        }
        _ = try await decisions.request(request.decision, interaction: request.interaction)
        let challengedPeer: PairingPeerBinding
        if wrongChallenge {
            challengedPeer = try PairingPeerBinding(deviceID: peer.deviceID, protocolKind: .remotePairing,
                liveIdentifier: DevicePeerIdentifier("private-foreign-peer-0014"), publicKeyFingerprint: peer.publicKeyFingerprint)
        } else {
            challengedPeer = peer
        }
        let challenge = try PairingPINChallenge(peer: challengedPeer, context: context)
        let input = try await pins.requestPIN(for: challenge)
        let supplied = try await prompts.claim(input)
        let denied = failure(.userRejected, context)
        let receipt = await lane.execute(deadline: context.deadline, clock: clock, semantics: .readOnly) {
            supplied == Data("431726".utf8) ? .success(true) : .failure(denied)
        }
        _ = try receipt.rawResult.get()
        if let postPINFailure { throw postPINFailure }
        return try await stage(request)
    }

    func stage(_ request: PairingRequest) async throws -> PairingRecordRef {
        let context = request.context
        let previous = try await repo.protocolSelection(context)
        let rows = try await repo.read(scope: context.scope, generations: context.generations)
        let revision = UInt64(rows.rows.compactMap(\.pairing).count + 1)
        let quote = try SHA256Digest(bytes: Data(repeating: UInt8(revision), count: 32))
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: context.scope,
                                   generations: context.generations, protectionClass: .pairingCredential)
        let result = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: quote)),
            peer: peer, revision: revision, formatVersion: 1, credential: credential,
            scope: context.scope, generations: context.generations, status: .unverified)
        try await vault.stage(result)
        _ = try await repo.commit(.stage(result), context: context, expected: rows.writeRevision,
                                  expectedSelectionRevision: previous.revision)
        return result
    }

    private func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }
}

private actor WirelessFixtureAuthority: DeviceRepositoryAuthority {
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        try DeviceIdentitySnapshot(peer: record.peer, model: nil, productType: nil, operatingSystemBuild: "fixture-0014",
            evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {}
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {}
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {}
}

private actor WirelessFixtureVault: DevicePairingMetadataReading {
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
            nextAccount: nil, scannedCount: UInt64(resources.count), leaseEpoch: 1, protectionEpoch: 1,
            metadataEpoch: 1, issue: resources.contains(where: { $0.generation == .unavailable }) ? .unknownOwner : nil)
    }
}
