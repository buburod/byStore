import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0012Tests: XCTestCase {
    func testPreferenceUsesM02CASAndPreservesM10SelectionAcrossReopen() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let active = try await fixture.selectInitial(in: stack)
        let before = try await stack.configuration.snapshot(fixture.settings)
        let request = try fixture.frozen(before.id)
        let candidate = try await stack.workflow.previewPreference(.remotePairing, expected: before.id, context: request)
        XCTAssertEqual(candidate.validation.affectedOwners, [.deviceConnectivity])
        XCTAssertEqual(candidate.validation.effects, [.ownerManaged])
        XCTAssertEqual(candidate.validation.transitions, [.drain])
        XCTAssertTrue(candidate.requiresExplicitAuthorization)
        await expect(.userRejected) { _ = try await stack.workflow.savePreference(candidate) }
        let noWrite = try await stack.configuration.snapshot(fixture.settings)
        XCTAssertEqual(noWrite.id, before.id)

        let authorized = try fixture.authorize(candidate)
        let result = try await stack.workflow.savePreference(authorized)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, before.revision.rawValue + 1)
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision)
        let effects = await fixture.settingsEffects.calls
        XCTAssertEqual(effects, ["drain", "apply"])
        let recorded = try await stack.repository.protocolSelection(fixture.context())
        XCTAssertEqual(recorded.selected?.identity, active.identity)
        XCTAssertEqual(recorded.selected?.peer.protocolKind, .lockdown)
        let review = try await stack.workflow.review(fixture.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(review.preferred, .remotePairing)
        XCTAssertEqual(review.recommendation, .choose(preferred: .remotePairing, available: [.lockdown]))

        await expect(.staleGeneration) { _ = try await stack.workflow.savePreference(authorized) }
        let effectsAfterReplay = await fixture.settingsEffects.calls
        XCTAssertEqual(effectsAfterReplay, effects)
        try await stack.store.close()
        let reopened = try await fixture.open()
        let restored = try await reopened.workflow.review(fixture.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(restored.preferred, .remotePairing)
        XCTAssertEqual(restored.owner.selected?.identity, active.identity)

        let reset = try await reopened.workflow.previewPreference(nil, expected: result.savedSnapshot.id,
            context: fixture.frozen(result.savedSnapshot.id))
        let cleared = try await reopened.workflow.savePreference(fixture.authorize(reset))
        let resetView = try await reopened.workflow.review(fixture.context(), expected: cleared.savedSnapshot.id)
        XCTAssertNil(resetView.preferred)
        XCTAssertEqual(resetView.recommendation, .verify(.lockdown))
        XCTAssertEqual(resetView.owner.selected?.identity, active.identity)
    }

    func testBootReviewDistinguishesMissingAndUnselectedRecord() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let before = try await stack.configuration.snapshot(fixture.settings)
        let empty = try await stack.workflow.review(fixture.context(), expected: before.id)
        XCTAssertNil(empty.owner.selected)
        XCTAssertEqual(empty.recommendation, .needsPairing)
        let pending = try await fixture.stage(.remotePairing, generation: 1, revision: 1, selection: 0, in: stack)
        let offered = try await stack.workflow.review(fixture.context(), expected: before.id)
        XCTAssertNil(offered.owner.selected)
        XCTAssertEqual(offered.recommendation, .choose(preferred: nil, available: [.remotePairing]))
        let selected = try await stack.workflow.activate(pending, from: offered.owner, context: fixture.context())
        XCTAssertEqual(selected.status, .authenticated)
        XCTAssertEqual(selected.identity, pending.identity)
        XCTAssertEqual(selected.peer.protocolKind, .remotePairing)
    }

    func testLoadOnlyDrainsNativeCallBeforeVerifyingAndLeavesPreference() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let first = try await fixture.selectInitial(in: stack)
        let initial = try await stack.configuration.snapshot(fixture.settings)
        let preference = try await stack.workflow.previewPreference(.lockdown, expected: initial.id,
            context: fixture.frozen(initial.id))
        let saved = try await stack.workflow.savePreference(fixture.authorize(preference))
        let candidate = try await fixture.stage(.remotePairing, generation: 2, revision: 1, selection: 1, in: stack)
        let requested = fixture.context(generation: 2)
        let previous = try await stack.repository.protocolSelection(requested)

        let (handle, gate, reclaimed) = try await fixture.nativeResource()
        await fixture.owner.useNative(handle: handle)
        let operation = Task {
            try await handle.withHandle(expectedContext: fixture.nativeContext, deadline: fixture.deadline, clock: fixture.clock) { _ in
                gate.enterAndWait()
                return Result<Int, Failure>.success(11)
            }
        }
        defer { gate.release() }
        await gate.waitUntilStarted()

        let switchTask = Task { try await stack.workflow.activate(candidate, from: previous, context: requested) }
        await fixture.owner.waitUntilDrainStarted()
        let incomplete = try await stack.repository.protocolSelection(requested)
        XCTAssertEqual(incomplete.selected?.identity, first.identity)
        XCTAssertEqual(incomplete.revision, 1)
        let eventsAtDrain = await fixture.owner.events
        XCTAssertEqual(eventsAtDrain, ["verify-lockdown", "drain"])
        XCTAssertFalse(reclaimed.value)

        gate.release()
        let oldCall = try await operation.value
        XCTAssertTrue(oldCall.wasInvoked)
        let newRecord = try await switchTask.value
        XCTAssertEqual(newRecord.identity, candidate.identity)
        XCTAssertEqual(newRecord.status, .authenticated)
        XCTAssertTrue(reclaimed.value)
        let events = await fixture.owner.events
        XCTAssertEqual(events, ["verify-lockdown", "drain", "verify-remotePairing"])
        let storedPreference = try await stack.configuration.snapshot(fixture.settings)
        XCTAssertEqual(storedPreference.id, saved.savedSnapshot.id)
        let view = try await stack.workflow.review(fixture.context(generation: 2), expected: storedPreference.id)
        XCTAssertEqual(view.preferred, .lockdown)
        XCTAssertEqual(view.owner.selected?.peer.protocolKind, .remotePairing)
        XCTAssertEqual(view.recommendation, .verify(.lockdown))
        let retained = try await stack.repository.read(scope: fixture.scope, generations: requested.generations)
        XCTAssertEqual(Set(retained.rows.compactMap(\.pairing).map(\.identity)), [first.identity, candidate.identity])
    }

    func testCancellationDuringDrainRetainsExactOriginalProtocol() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let initial = try await fixture.selectInitial(in: stack)
        let target = try await fixture.stage(.remotePairing, generation: 2, revision: 1, selection: 1, in: stack)
        let context = fixture.context(generation: 2)
        let view = try await stack.repository.protocolSelection(context)
        let (handle, gate, reclaimed) = try await fixture.nativeResource()
        await fixture.owner.useNative(handle: handle)
        let operation = Task {
            try await handle.withHandle(expectedContext: fixture.nativeContext, deadline: fixture.deadline, clock: fixture.clock) { _ in
                gate.enterAndWait()
                return Result<Int, Failure>.success(1)
            }
        }
        defer { gate.release() }
        await gate.waitUntilStarted()
        let activation = Task { try await stack.workflow.activate(target, from: view, context: context) }
        await fixture.owner.waitUntilDrainStarted()
        activation.cancel()
        XCTAssertFalse(reclaimed.value)
        gate.release()
        _ = try await operation.value
        await expect(.cancelled) { _ = try await activation.value }
        let after = try await stack.repository.protocolSelection(fixture.context())
        XCTAssertEqual(after.selected?.identity, initial.identity)
        XCTAssertEqual(after.revision, 1)
        XCTAssertTrue(reclaimed.value)
        let events = await fixture.owner.events
        XCTAssertEqual(events, ["verify-lockdown", "drain"])
    }

    func testFailedCleanupAndWrongPeerRetainPriorSelection() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let first = try await fixture.selectInitial(in: stack)
        let candidate = try await fixture.stage(.remotePairing, generation: 2, revision: 1, selection: 1, in: stack)
        let request = fixture.context(generation: 2)
        let review = try await stack.repository.protocolSelection(request)
        await fixture.owner.failDrain()
        await expect(.unavailable) { _ = try await stack.workflow.activate(candidate, from: review, context: request) }
        await fixture.owner.wrongPeerNext()
        await expect(.staleGeneration) { _ = try await stack.workflow.activate(candidate, from: review, context: request) }
        let observed = try await stack.repository.protocolSelection(fixture.context())
        XCTAssertEqual(observed.selected?.identity, first.identity)
        XCTAssertEqual(observed.revision, 1)
    }

    func testStaleSnapshotWrongScopeAndExpiryRejectBeforeDispatch() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        _ = try await fixture.selectInitial(in: stack)
        let snapshot = try await stack.configuration.snapshot(fixture.settings)
        let alien = try SettingScope(installationID: fixture.scope.installationID, deviceID: DeviceID(rawValue: UUID()))
        let stale = ConfigSnapshotID(scope: fixture.scope, schemaVersion: snapshot.schemaVersion,
                                     revision: .init(rawValue: snapshot.revision.rawValue + 1))
        await expect(.staleGeneration) { _ = try await stack.workflow.review(fixture.context(), expected: stale) }
        let wrong = ConfigSnapshotID(scope: alien.identity, schemaVersion: snapshot.schemaVersion, revision: snapshot.revision)
        await expect(.staleGeneration) { _ = try await stack.workflow.review(fixture.context(), expected: wrong) }
        let target = try await fixture.stage(.remotePairing, generation: 2, revision: 1, selection: 1, in: stack)
        let prospective = fixture.context(generation: 2)
        let review = try await stack.repository.protocolSelection(prospective)
        fixture.clock.move(100)
        await expect(.deadlineExceeded) { _ = try await stack.workflow.activate(target, from: review, context: prospective) }
        let events = await fixture.owner.events
        XCTAssertEqual(events, ["verify-lockdown"])
        XCTAssertFalse(String(reflecting: review).contains("private-peer-0012"))
    }

    func testUnknownOwnerWriteUsesOriginalReceiptBeforeRetry() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        _ = try await fixture.selectInitial(in: stack)
        let target = try await fixture.stage(.remotePairing, generation: 2, revision: 1, selection: 1, in: stack)
        let request = fixture.context(generation: 2)
        let previous = try await stack.repository.protocolSelection(request)
        await stack.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { _ = try await stack.workflow.activate(target, from: previous, context: request) }
        await expect(.unavailable) { _ = try await stack.repository.protocolSelection(request) }
        let original = try await stack.repository.reconcile(request.operation)
        XCTAssertEqual(original.intent.deviceLifecycle?.activatedPairing, target.identity)
        let resolved = try await stack.repository.protocolSelection(request)
        XCTAssertEqual(resolved.selected?.identity, target.identity)
        XCTAssertEqual(resolved.revision, 2)
        let calls = await fixture.owner.events
        XCTAssertEqual(calls, ["verify-lockdown", "drain", "verify-remotePairing"])
    }

    func testSavedPreferenceSurvivesFailedOwnerApply() async throws {
        let fixture = try ProtocolFixture()
        let stack = try await fixture.open()
        let active = try await fixture.selectInitial(in: stack)
        let before = try await stack.configuration.snapshot(fixture.settings)
        await fixture.settingsEffects.failOnApply()
        let plan = try await stack.workflow.previewPreference(.remotePairing, expected: before.id, context: fixture.frozen(before.id))
        let result = try await stack.workflow.savePreference(fixture.authorize(plan))
        XCTAssertEqual(result.status, .unknown)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, before.revision.rawValue + 1)
        let read = try await stack.workflow.review(fixture.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(read.preferred, .remotePairing)
        XCTAssertEqual(read.owner.selected?.identity, active.identity)
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected typed protocol failure", file: file, line: line)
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

private struct ProtocolFixture {
    struct Stack {
        let store: PrivateStore
        let repository: DeviceConnectivityRepository
        let configuration: ConfigurationService
        let workflow: PairingProtocolSelection
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTDEV0012-\(UUID())", isDirectory: true)
    let device = DeviceID(rawValue: UUID())
    let schema: StoreSchema
    let authorityID = UUID()
    let scope: Scope
    let settings: SettingScope
    let clock = ProtocolFixtureClock()
    let vault = ProtocolFixtureVault()
    let owner = ProtocolFixtureOwner()
    let settingsEffects = ProtocolFixtureSettingsEffects()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let wall = ProtocolFixtureWall()

    init() throws {
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.deviceLifecycleWriterSchemaVersion, minimumReadableVersion: 1)
        scope = try Scope(installationID: InstallationID(rawValue: UUID()), deviceID: device)
        settings = try SettingScope(identity: scope)
    }

    func open() async throws -> Stack {
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw ProtocolFixtureError.fixture }
        let repository = DeviceConnectivityRepository(store: store, schema: schema, installation: scope.installationID,
            vault: vault, authority: owner, authorityID: authorityID, clock: clock)
        _ = try await store.registerApplicationGenerationOwner(repository.applicationRegistration())
        let settingSchema = try SettingSchema(descriptors: M10Settings.configurationDescriptors())
        let initial = generations(1)
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope: initial], clock: clock)
        let configuration = try ConfigurationService(
            repository: ConfigurationRepository(store: store, schema: schema, settingSchema: settingSchema,
                currentGenerations: { _ in initial }, clock: clock, generationFence: fence),
            schema: settingSchema, ownerPorts: [.init(owner: .deviceConnectivity, port: settingsEffects)], clock: wall
        )
        return Stack(store: store, repository: repository, configuration: configuration,
                     workflow: try PairingProtocolSelection(configuration: configuration, monotonic: clock, wall: wall, devices: repository))
    }

    func generations(_ pairing: UInt64) -> ContextGenerations {
        ContextGenerations(device: DeviceGeneration(rawValue: 1), pairing: PairingGeneration(rawValue: pairing))
    }

    func context(generation: UInt64 = 1) -> DeviceRequestContext {
        .init(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
              scope: scope, generations: generations(generation), deadline: deadline)
    }

    func frozen(_ base: ConfigSnapshotID) throws -> FrozenContext {
        try FrozenContext(operationID: .init(rawValue: UUID()), scope: scope, configurationRevision: base.revision,
            generations: generations(1), deadline: .init(instant: wall.now().addingTimeInterval(30)), interactionPolicy: .foreground)
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let request = try DecisionRequest(id: .init(rawValue: UUID()), operationID: plan.validation.context.operationID,
            attemptID: .init(rawValue: UUID()), generations: plan.validation.context.generations, deadline: deadline, choices: [.approve, .reject])
        let approval = DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                      generations: request.generations, choice: .approve)
        let context = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                generations: request.generations)
        let authorization = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: approval,
            validationContext: context, at: clock.now(), expiresAt: wall.now().addingTimeInterval(20))
        return try plan.authorizing(authorization, at: wall.now())
    }

    func stage(_ kind: PairingProtocol, generation: UInt64, revision: UInt64, selection: UInt64,
               in stack: Stack) async throws -> PairingRecordRef {
        let context = context(generation: generation)
        let digest = try SHA256Digest(bytes: Data(repeating: UInt8(generation), count: 32))
        let publicKey = try SHA256Digest(bytes: Data(repeating: 0x79, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: kind,
            liveIdentifier: DevicePeerIdentifier("private-peer-0012"), publicKeyFingerprint: .init(digest: publicKey))
        let identity = PairingRecordIdentity(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest))
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: context.generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: identity, peer: peer, revision: revision, formatVersion: 1,
            credential: credential, scope: scope, generations: context.generations, status: .unverified)
        try await vault.stage(record)
        let readback = try await stack.repository.read(scope: scope, generations: context.generations)
        _ = try await stack.repository.commit(.stage(record), context: context, expected: readback.writeRevision,
                                              expectedSelectionRevision: selection)
        return record
    }

    func selectInitial(in stack: Stack) async throws -> PairingRecordRef {
        let first = try await stage(.lockdown, generation: 1, revision: 1, selection: 0, in: stack)
        let activated = try await stack.repository.activateProtocol(first, context: context(), expectedSelectionRevision: 0)
        return try XCTUnwrap(activated.selected)
    }

    var nativeContext: NativeOwnerContext {
        get throws { try NativeOwnerContext(deviceID: device, generations: generations(1)) }
    }

    func nativeResource() async throws -> (NativeHandleOwner<Int>, ProtocolFixtureNativeGate, ProtocolFixtureRelease) {
        let lane = try NativeBlockingExecutor(deviceID: device)
        let reclaimed = ProtocolFixtureRelease()
        let acquisition = await NativeHandleOwner.acquire(context: try nativeContext, executor: lane, deadline: deadline, clock: clock,
            allocator: NativeHandleAllocator(allocate: { .success(1) }, release: { _ in reclaimed.mark(); return nil }))
        guard case .acquired(let handle) = acquisition else { throw ProtocolFixtureError.fixture }
        return (handle, ProtocolFixtureNativeGate(), reclaimed)
    }
}

private enum ProtocolFixtureError: Error { case fixture }

private struct ProtocolFixtureWall: ConfigurationWorkflowClock {
    func now() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }
}

private final class ProtocolFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ value: UInt64) { lock.withLock { time = value } }
}

private actor ProtocolFixtureSettingsEffects: ConfigurationOwnerTransitionPort {
    private(set) var calls: [String] = []
    private var fail = false
    func failOnApply() { fail = true }
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { calls.append("drain") }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        calls.append("apply")
        if fail { throw NSError(domain: "private-config-sentinel", code: 4) }
    }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { calls.append("restart") }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        calls.append("reprobe")
        throw ProtocolFixtureError.fixture
    }
}

private actor ProtocolFixtureOwner: DeviceRepositoryAuthority {
    private(set) var events: [String] = []
    private var handle: NativeHandleOwner<Int>?
    private var drainFailure = false
    private var wrongPeer = false
    private var entered = false
    private var wait: CheckedContinuation<Void, Never>?

    func useNative(handle: NativeHandleOwner<Int>) {
        self.handle = handle
        entered = false
    }
    func failDrain() { drainFailure = true }
    func wrongPeerNext() { wrongPeer = true }
    func waitUntilDrainStarted() async {
        guard !entered else { return }
        await withCheckedContinuation { wait = $0 }
    }
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        events.append("verify-" + record.peer.protocolKind.rawValue)
        let peer: PairingPeerBinding
        if wrongPeer {
            wrongPeer = false
            peer = try PairingPeerBinding(deviceID: DeviceID(rawValue: UUID()), protocolKind: record.peer.protocolKind,
                liveIdentifier: DevicePeerIdentifier("private-wrong-peer-0012"), publicKeyFingerprint: record.peer.publicKeyFingerprint)
        } else {
            peer = record.peer
        }
        return try DeviceIdentitySnapshot(peer: peer, model: nil, productType: nil, operatingSystemBuild: "fixture-0012",
                                           evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {
        events.append("drain")
        entered = true
        wait?.resume()
        wait = nil
        if drainFailure {
            drainFailure = false
            throw NSError(domain: "private-native-cleanup-sentinel", code: 4)
        }
        if let handle {
            self.handle = nil
            let receipt = await handle.close()
            if let failure = receipt.failures.first { throw failure }
        }
    }
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {}
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {}
}

private final class ProtocolFixtureNativeGate: Sendable {
    private let entered = ProtocolFixtureSignal()
    private let semaphore = DispatchSemaphore(value: 0)
    func enterAndWait() {
        Task { await entered.signal() }
        semaphore.wait()
    }
    func waitUntilStarted() async { await entered.wait() }
    func release() { semaphore.signal() }
}

private actor ProtocolFixtureSignal {
    private var ready = false
    private var pending: CheckedContinuation<Void, Never>?
    func signal() { ready = true; pending?.resume(); pending = nil }
    func wait() async {
        if !ready { await withCheckedContinuation { pending = $0 } }
    }
}

private final class ProtocolFixtureRelease: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    var value: Bool { lock.withLock { released } }
    func mark() { lock.withLock { released = true } }
}

private actor ProtocolFixtureVault: DevicePairingMetadataReading {
    private var entries: [RecoveryResource] = []
    func stage(_ record: PairingRecordRef) throws {
        let partition = try RecoveryPartition(family: .pairingState, scope: record.scope, storage: .vault)
        let namespace = try ScopedVault.recoveryNamespaceDigest(for: .pairing(identity: record.identity, protocolKind: record.peer.protocolKind))
        entries.append(try RecoveryResource(partition: partition, reference: .vault(record.credential, namespaceDigest: namespace)))
    }

    func recoveryMetadataInventoryPage(partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
                                       afterAccount: String?, limit: Int) async throws -> ScopedVaultRecoveryMetadataPage {
        let matching = entries.filter { $0.key.partition == partition }
        let resources = try matching.map { resource in
            let registered = registeredBindings.contains { $0.resourceID == resource.key.id }
            return try RecoveryStorageEntry(resource: resource, state: .stored,
                generation: registered ? .current : .unavailable, lease: registered ? .unleased : .unavailable)
        }
        return ScopedVaultRecoveryMetadataPage(entries: resources, revision: UInt64(entries.count + 1),
            nextAccount: nil, scannedCount: UInt64(resources.count), leaseEpoch: 1, protectionEpoch: 1,
            metadataEpoch: 1, issue: resources.contains(where: { $0.generation == .unavailable }) ? .unknownOwner : nil)
    }
}
