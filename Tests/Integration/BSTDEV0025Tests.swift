import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTDEV0025Tests: XCTestCase {
    func testRetryDrainsTheOriginalGenerationBeforeIndependentReadiness() async throws {
        let f = try ReconnectFixture()
        let drainGate = ReconnectGate()
        let workflow = try await f.workflow(drain: { selection in
            await f.owner.recordDrain(selection)
            await drainGate.park()
        })
        let task = Task { try await workflow.recover(.retry(f.retry)) }
        await drainGate.waitUntilParked()
        let before = await f.owner.events
        XCTAssertEqual(before, ["drain-1"])
        await expect(.staleGeneration) { _ = try await workflow.recover(.retry(f.retry)) }
        await drainGate.release()
        guard case .ready(let report) = try await task.value else {
            return XCTFail("Expected independent readiness")
        }
        XCTAssertEqual(report.selection.context, f.retry.context)
        let events = await f.owner.events
        XCTAssertEqual(events, ["drain-1", "reconnect-2", "route", "peer", "service", "prerequisites"])
        let routeDeadline = await f.owner.routeDeadline
        XCTAssertEqual(routeDeadline?.instant.uptimeNanoseconds, 750_000_010)
        XCTAssertFalse(String(reflecting: report).contains("192.0.2."))
    }

    func testNativeBorrowIsInvalidatedAndReleasedBeforeReconnect() async throws {
        let f = try ReconnectFixture()
        let context = try NativeOwnerContext(deviceID: f.original.expectedDevice, generations: f.original.context.generations)
        let executor = try NativeBlockingExecutor(deviceID: f.original.expectedDevice)
        let hold = ReconnectNativeHold()
        guard case .acquired(let native) = await NativeHandleOwner.acquire(context: context, executor: executor,
            deadline: f.original.context.deadline, clock: f.clock,
            allocator: NativeHandleAllocator<Int>(allocate: { .success(1) }, release: { _ in nil })) else {
            return XCTFail("Expected the controlled native owner")
        }
        let workflow = try await f.workflow(drain: { selection in
            await f.owner.recordDrain(selection)
            let cleanup = await native.close()
            if let failure = cleanup.failures.first { throw failure }
        }, reconnect: { _, request in
            let previous = await native.lifecycleSnapshot()
            XCTAssertEqual(previous, .closed)
            return try await f.owner.open(request)
        })
        let borrowed = Task {
            await native.withHandle(expectedContext: context, deadline: f.original.context.deadline,
                                    clock: f.clock, semantics: .readOnly) { value in
                hold.park()
                return .success(value)
            }
        }
        var entered = hold.entered.makeAsyncIterator()
        _ = await entered.next()
        let recovery = Task { try await workflow.recover(.retry(f.retry)) }
        let start = ContinuousClock.now
        while await native.lifecycleSnapshot() == .open, start.duration(to: .now) < .seconds(2) {
            await Task.yield()
        }
        let closing = await native.lifecycleSnapshot()
        let events = await f.owner.events
        hold.open()
        XCTAssertEqual(closing, .closing)
        XCTAssertEqual(events, ["drain-1"])
        let nativeResult = await borrowed.value
        guard case .requiresReconciliation(_, let failure) = nativeResult.effectiveOutcome,
              case .ready = try await recovery.value else {
            return XCTFail("The retired generation cannot publish its late result")
        }
        XCTAssertEqual(failure.code, .staleGeneration)
    }

    func testMissingRecordAndExplicitSkipOrCancelDoNotReconnect() async throws {
        let f = try ReconnectFixture(hasPairing: false)
        let retry = try await f.workflow()
        let skip = try await f.workflow()
        let cancel = try await f.workflow()
        guard case .pairingRequired = try await retry.recover(.retry(f.retry)),
              case .skipped = try await skip.recover(.skip),
              case .cancelled = try await cancel.recover(.cancel) else {
            return XCTFail("Expected distinct boot recovery choices")
        }
        let events = await f.owner.events
        XCTAssertEqual(events, [])
    }

    func testTrustFailureAndQuietlyDifferentAttemptIdentityCannotReconnect() async throws {
        let f = try ReconnectFixture()
        let repair = try await f.workflow(cause: f.failure(.integrityFailure))
        guard case .repairRequired(let primary) = try await repair.recover(.retry(f.retry)) else {
            return XCTFail("Trust failure requires owner repair")
        }
        XCTAssertEqual(primary.code, .integrityFailure)
        let wrong = try f.retryWithDifferentParent()
        let retry = try await f.workflow()
        await expect(.staleGeneration) { _ = try await retry.recover(.retry(wrong)) }
        let events = await f.owner.events
        XCTAssertEqual(events, [])
    }

    func testSubmittedJournalOverridesEveryRecoveryChoice() async throws {
        for choice in [0,1,2] {
            let f = try ReconnectFixture()
            let journal = try f.submitted()
            await f.owner.save(journal)
            let workflow = try await f.workflow()
            let action: ReadinessRecoveryAndReconnect.Choice = choice == 0 ? .retry(f.retry) : (choice == 1 ? .skip : .cancel)
            guard case .reconciliationRequired(let original) = try await workflow.recover(action) else {
                return XCTFail("The original submitted effect must be retained")
            }
            XCTAssertEqual(original.journal, journal)
            XCTAssertEqual(original.context, f.original.context)
            XCTAssertEqual(original.reason, .effectOutcomeUnknown)
            let events = await f.owner.events
            XCTAssertEqual(events, [])
        }
    }

    func testStorageFailureCannotEraseOriginalPartialOutcome() async throws {
        let f = try ReconnectFixture()
        let cause = f.failure(.partialEffect, phase: .submitted, certainty: .partial)
        let workflow = try await f.workflow(cause: cause, journal: { _ in
            throw NSError(domain: "private-reconnect-fixture", code: 14)
        })
        guard case .reconciliationRequired(let original) = try await workflow.recover(.cancel) else {
            return XCTFail("Original partial effect remains unresolved")
        }
        XCTAssertEqual(original.failure, cause)
        XCTAssertEqual(original.reason, .partialEffect)
        XCTAssertEqual(original.context, f.original.context)
        XCTAssertNil(original.journal)
        let events = await f.owner.events
        XCTAssertEqual(events, [])
    }

    func testStorageRejectionPreventsAReadinessRecoveryMutation() async throws {
        let f = try ReconnectFixture()
        let workflow = try await f.workflow(journal: { _ in
            throw NSError(domain: "private-reconnect-fixture", code: 14)
        })
        await expect(.persistenceFailure) { _ = try await workflow.recover(.retry(f.retry)) }
        let events = await f.owner.events
        XCTAssertEqual(events, [])
    }

    func testCancellationAndExpiryDuringDrainDoNotRequestAnotherConnection() async throws {
        for expected in [FailureCode.cancelled, .deadlineExceeded] {
            let f = try ReconnectFixture()
            let gate = ReconnectGate()
            let workflow = try await f.workflow(drain: { selection in
                await f.owner.recordDrain(selection)
                await gate.park()
            })
            let task = Task { try await workflow.recover(.retry(f.retry)) }
            await gate.waitUntilParked()
            if expected == .cancelled { task.cancel() } else { f.clock.set(f.retry.context.deadline.instant.uptimeNanoseconds) }
            await gate.release()
            await expect(expected) { _ = try await task.value }
            let events = await f.owner.events
            XCTAssertEqual(events, ["drain-1"])
        }
    }

    func testOriginalDrainFailurePreservesPrimaryAndRemainsUnverified() async throws {
        let f = try ReconnectFixture()
        let primary = f.failure(.transportFailure)
        let workflow = try await f.workflow(cause: primary, drain: { selection in
            await f.owner.recordDrain(selection)
            throw f.failure(.backendFailure, phase: .cleaning)
        })
        guard case .cleanupUnverified(let retained, let cleanup) = try await workflow.recover(.retry(f.retry)) else {
            return XCTFail("Expected attributed original failure and cleanup failure")
        }
        XCTAssertEqual(retained, primary)
        XCTAssertEqual(cleanup.code, .backendFailure)
        XCTAssertEqual(cleanup.attemptID, f.original.context.operation.attemptID)
        let events = await f.owner.events
        XCTAssertEqual(events, ["drain-1"])
    }

    func testForeignReconnectReceiptCannotCloseTheForeignWorker() async throws {
        let f = try ReconnectFixture()
        let foreign = try ReconnectFixture(installationNumber: 40)
        let workflow = try await f.workflow(reconnect: { _, _ in
            try await foreign.owner.open(foreign.retry)
        })
        await expect(.staleGeneration) { _ = try await workflow.recover(.retry(f.retry)) }
        let events = await f.owner.events
        XCTAssertEqual(events, ["drain-1"])
    }

    func testReconnectCannotSubstituteAnotherCapabilityOnTheSameService() async throws {
        let f = try ReconnectFixture()
        let workflow = try await f.workflow(reconnect: { _, request in
            try await f.owner.open(request, capability: .profileRemove)
        })
        await expect(.staleGeneration) { _ = try await workflow.recover(.retry(f.retry)) }
        let events = await f.owner.events
        XCTAssertEqual(events, ["drain-1", "reconnect-2", "drain-2"])
    }

    func testMissingRequestedServiceCannotReportReadiness() async throws {
        let f = try ReconnectFixture()
        await f.owner.setServiceMissing()
        let workflow = try await f.workflow()
        guard case .notReady(let report) = try await workflow.recover(.retry(f.retry)) else {
            return XCTFail("Peer identity alone cannot satisfy the required service")
        }
        XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))
        XCTAssertEqual(report.snapshot.requiredService.state, .unavailable(.transportFailure))
    }

    func testAnEffectRecordedDuringReconnectRetiresOnlyTheCandidate() async throws {
        let f = try ReconnectFixture()
        let journal = try f.submitted()
        let workflow = try await f.workflow(reconnect: { _, request in
            let selected = try await f.owner.open(request)
            await f.owner.save(journal)
            return selected
        })
        guard case .reconciliationRequired(let original) = try await workflow.recover(.retry(f.retry)) else {
            return XCTFail("Pending effects are observed by the original owner")
        }
        XCTAssertEqual(original.journal, journal)
        XCTAssertEqual(original.context, f.original.context)
        let events = await f.owner.events
        XCTAssertEqual(events.last, "drain-2")
        XCTAssertEqual(events.filter { $0 == "reconnect-2" }.count, 1)
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected \(code)")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(String(reflecting: failure).contains("private-reconnect-fixture"))
        } catch {
            XCTFail("Expected a typed recovery result")
        }
    }
}

private struct ReconnectFixture: Sendable {
    let clock = ReconnectClock()
    let owner: ReconnectOwner
    let original: ReadinessRequest
    let retry: ReadinessRequest
    let configuration: ReconnectConfiguration

    init(hasPairing: Bool = true, installationNumber: UInt8 = 2) throws {
        let device = DeviceID(rawValue: Self.id(1))
        let scope = try Scope(installationID: .init(rawValue: Self.id(installationNumber)), deviceID: device)
        let scopeKey = try SettingScope(identity: scope)
        let operation = OperationID(rawValue: Self.id(3))
        let identity = OperationIdentity(operationID: operation, attemptID: .init(rawValue: Self.id(4)),
                                         parentOperationID: .init(rawValue: Self.id(26)), requestID: .init(rawValue: Self.id(27)))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 2_000_000_000))
        let first = DeviceRequestContext(operation: identity, scope: scope,
            generations: .init(device: .init(rawValue: 1), pairing: .init(rawValue: 1)), deadline: deadline)
        let next = DeviceRequestContext(operation: .init(operationID: operation, attemptID: .init(rawValue: Self.id(5)),
                                                         parentOperationID: identity.parentOperationID, requestID: identity.requestID),
            scope: scope, generations: .init(device: .init(rawValue: 2), pairing: .init(rawValue: 1)), deadline: deadline)
        original = try ReadinessRequest(expectedDevice: device, context: first, requiredFacts: [.requiredService, .operationPrerequisites])
        retry = try ReadinessRequest(expectedDevice: device, context: next, requiredFacts: original.requiredFacts)
        let configurationID = ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 1))
        let timeout = ConfigurationSetting(identity: .init(id: try SettingID(M10Settings.deviceProbeTimeoutSettingID), scope: scopeKey),
                                           value: .init(integer: 750), businessOwner: .deviceConnectivity)
        configuration = ReconnectConfiguration(snapshot: try .init(id: configurationID, scope: scopeKey, settings: [timeout]))
        owner = try ReconnectOwner(original: original, configuration: configurationID, clock: clock, hasPairing: hasPairing)
    }

    func workflow(cause: Failure? = nil, journal: ReadinessRecoveryAndReconnect.ReadJournal? = nil,
                  drain: ReadinessRecoveryAndReconnect.Drain? = nil,
                  reconnect: ReadinessRecoveryAndReconnect.Reconnect? = nil) async throws -> ReadinessRecoveryAndReconnect {
        let readiness = DeviceReadiness(configuration: configuration, clock: clock, select: { _ in try await owner.selection() },
            probeRoute: { selection, _, deadline in await owner.probe(selection, deadline: deadline) },
            authenticate: { try await owner.authenticate($0) }, qualify: { try await owner.qualify($0) },
            probeService: { await owner.service($0,$1,$2) }, checkPrerequisites: { _, selection in await owner.prerequisites(selection) })
        let originalReport = try await readiness.inspect(original)
        await owner.clearEvents()
        return try .init(original: originalReport, failure: cause, readiness: readiness, clock: clock,
                         journal: journal ?? { _ in await owner.journal },
                         drain: drain ?? { await owner.recordDrain($0) },
                         reconnect: reconnect ?? { _, request in try await owner.open(request) })
    }

    func retryWithDifferentParent() throws -> ReadinessRequest {
        let context = retry.context
        let identity = OperationIdentity(operationID: context.operation.operationID, attemptID: context.operation.attemptID,
                                         parentOperationID: .init(rawValue: Self.id(58)), requestID: context.operation.requestID)
        return try .init(expectedDevice: retry.expectedDevice, context: .init(operation: identity, scope: context.scope,
                          generations: context.generations, deadline: context.deadline), requiredFacts: retry.requiredFacts)
    }

    func failure(_ code: FailureCode, phase: FailurePhase = .observing, certainty: EffectCertainty = .unavailable) -> Failure {
        let context = original.context
        return Failure(classification: .init(domain: .device, code: code, phase: phase, retry: .safeRead,
                    effectCertainty: certainty, recoveryAction: .restoreConnectivity),
                    operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    func submitted() throws -> OperationSnapshot {
        let original = original.context
        let context = try FrozenContext(operationID: original.operation.operationID, scope: original.scope,
            configurationRevision: configuration.snapshot.revision, generations: original.generations,
            deadline: .init(instant: Date(timeIntervalSince1970: 1_800_000_000)), interactionPolicy: .foreground)
        let digest = try SHA256Digest(bytes: Data(repeating: 25, count: 32))
        let plan = try OperationPlan(kind: .install, context: context, requestID: .init(rawValue: Self.id(27)),
                                     parentOperationID: original.operation.parentOperationID, version: .init(revision: 1, digest: digest), deadline: original.deadline)
        let effect = OperationEffectIntent(operationID: plan.operationID, effectID: .init(rawValue: Self.id(28)),
            attemptID: original.operation.attemptID, planVersion: plan.version, kind: .profileMutation, scope: plan.context.scope,
            generations: original.generations, subjectIDs: [.profile(.init(digest: digest))], desiredDigest: digest,
            deadline: original.deadline, requiresObservation: true)
        return try OperationSnapshot(restoring: plan, attemptID: original.operation.attemptID, revision: .init(rawValue: 3),
            state: .running, phase: .submitted, progress: .init(completedUnits: 0,totalUnits: nil,sequence: .init(rawValue: 0)),
            effects: [.init(restoring: effect, status: .submitted, certainty: .unknown, receipt: nil, observation: nil)],
            cancellationRequested: false, failure: nil, completion: nil, waitingPrerequisite: nil,
            recoveryReason: nil, executionMode: .normal, retryOf: nil)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 25, value))
    }
}

private actor ReconnectOwner {
    typealias Fixture = ReconnectFixture
    private var request: ReadinessRequest
    private let configuration: ConfigSnapshotID
    private let clock: ReconnectClock
    private let capability: CapabilityKey
    private let peer: PairingPeerBinding
    private let pairing: PairingRecordIdentity
    private let hasPairing: Bool
    private var connectionStarted = false
    private var serviceMissing = false
    private var requestedCapability: DeviceCapability = .profileInstall
    private(set) var journal: OperationSnapshot?
    private(set) var events: [String] = []
    private(set) var routeDeadline: MonotonicDeadline?

    init(original: ReadinessRequest, configuration: ConfigSnapshotID, clock: ReconnectClock, hasPairing: Bool) throws {
        self.request = original
        self.configuration = configuration
        self.clock = clock
        self.hasPairing = hasPairing
        let digest = try SHA256Digest(bytes: Data(repeating: 25, count: 32))
        let backend = try DeviceBackendRevision(identifier: M10GatewayBackendPreference.idevice.rawValue, revision: "fixture")
        capability = try .init(backend: backend, artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone",
                               protocolKind: .lockdown, route: .localNetwork, service: .init("fixture.misagent"), featureVariant: "fixture")
        peer = try PairingPeerBinding(deviceID: original.expectedDevice, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-reconnect-fixture"), publicKeyFingerprint: .init(digest: digest))
        pairing = .init(recordID: .init(rawValue: Fixture.id(6)), contentDigest: .init(digest: digest))
    }

    func clearEvents() { events.removeAll() }
    func save(_ journal: OperationSnapshot) { self.journal = journal }
    func setServiceMissing() { serviceMissing = true }
    func recordDrain(_ selection: DeviceReadinessSelection) { events.append("drain-\(selection.generation.rawValue)") }
    func open(_ request: ReadinessRequest, capability: DeviceCapability = .profileInstall) throws -> DeviceReadinessSelection {
        requestedCapability = capability
        connectionStarted = true
        self.request = request
        events.append("reconnect-2")
        return try selection()
    }

    func selection() throws -> DeviceReadinessSelection {
        let context = request.context
        let record = try hasPairing ? PairingRecordRef(identity: pairing, peer: peer, revision: 1, formatVersion: 1,
            credential: .init(id: Fixture.id(7), owner: .pairing, purpose: .pairingCredential, scope: context.scope,
                              generations: context.generations, protectionClass: .pairingCredential),
            scope: context.scope, generations: context.generations, status: .authenticated) : nil
        return try .init(context: context, configuration: configuration, generation: .init(rawValue: connectionStarted ? 2 : 1),
            route: .localNetwork, endpoint: .init(host: "192.0.2.25", port: 62078, interface: "utun25"),
            backend: capability.backend, artifact: capability.artifactDigest, protocolKind: capability.protocolKind,
            pairingRecord: record, loadedPairing: record?.identity, stackStarted: connectionStarted,
            service: .init(target: request.expectedDevice, capability: requestedCapability, key: capability, context: context))
    }

    func probe(_ selection: DeviceReadinessSelection, deadline: MonotonicDeadline)
        -> DeviceReadinessObservation<DeviceReadinessRouteObservation> {
        events.append("route")
        routeDeadline = deadline
        let proof = ReadinessFactState.observed(.init(level: .independentlyObserved))
        return sample(.init(vpnConfigured: proof, vpnConnected: proof,
                            route: connectionStarted ? proof : .unavailable(.transportFailure)), selection)
    }

    func authenticate(_ selection: DeviceReadinessSelection) throws -> DeviceReadinessObservation<DeviceReadinessSession> {
        events.append("peer")
        let identity = try DeviceIdentitySnapshot(peer: peer,model: nil,productType: "fixture",operatingSystemBuild: "fixture",
                                                  evidence: .init(level: .cryptographicallyVerified))
        return sample(.init(id: Fixture.id(8), pairing: pairing, identity: identity, deviceFamily: "iPhone"), selection)
    }

    func qualify(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        try .init(target: request.target, capability: request.capability, key: request.key,
                  status: .qualified(.init(rawValue: Fixture.id(9))), generations: request.context.generations,
                  observedAt: clock.now(), expiresAt: .init(uptimeNanoseconds: 1_000_000_000))
    }

    func service(_ request: CapabilityRequest, _ session: DeviceReadinessSession, _ selection: DeviceReadinessSelection)
        -> DeviceReadinessObservation<DeviceReadinessServiceObservation> {
        events.append("service")
        return sample(.init(sessionID: session.id, generation: .init(serviceID: request.key.service, generation: .init(rawValue: 2)),
                            state: serviceMissing ? .unavailable(.transportFailure) : .observed(.init(level: .independentlyObserved))), selection)
    }

    func prerequisites(_ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<ReadinessFactState> {
        events.append("prerequisites")
        return sample(.observed(.init(level: .independentlyObserved)), selection)
    }

    private func sample<T: Sendable>(_ value: T, _ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<T> {
        .init(selection: selection, value: value, observedAt: clock.now(), expiresAt: .init(uptimeNanoseconds: 1_000_000_000))
    }
}

private struct ReconnectConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard scope == snapshot.scope else { throw rejection }
        return snapshot
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw rejection }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw rejection }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw rejection }

    private var rejection: NSError { NSError(domain: "private-reconnect-fixture", code: 20) }
}

private final class ReconnectClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func set(_ value: UInt64) { lock.withLock { ticks = value } }
}

private actor ReconnectGate {
    private var hold: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { pending in
            hold = pending
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilParked() async {
        if hold != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        hold?.resume()
        hold = nil
    }
}

private final class ReconnectNativeHold: @unchecked Sendable {
    let entered: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let released = DispatchSemaphore(value: 0)

    init() {
        (entered, signal) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
    }

    func park() {
        signal.yield()
        signal.finish()
        _ = released.wait(timeout: .now() + .seconds(5))
    }

    func open() { released.signal() }
}
