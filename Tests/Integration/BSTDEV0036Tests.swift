import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreInfrastructure

final class BSTDEV0036Tests: XCTestCase {
    func testSelectedGatewayHeartbeatIsLivenessAndEnforcesItsInterval() async throws {
        let fixture = try ObservationFixture(.heartbeat)
        let adapter = try await fixture.adapter(payload: { now in
            .heartbeat(try fixture.heartbeat(at: now, level: .cryptographicallyVerified))
        })
        let gateway = try fixture.gateway(adapter)
        let lease = try await gateway.acquire(fixture.request)
        let result = try await gateway.observe(.heartbeat, lease: lease)
        guard case .query(let observation) = result.result,
              case .heartbeat(let heartbeat) = observation.value else { return XCTFail("Expected liveness") }
        XCTAssertEqual(observation.operation, lease.operation)
        XCTAssertEqual(observation.generations, lease.generations)
        XCTAssertTrue(heartbeat.reachable)
        XCTAssertEqual(heartbeat.evidence.level, .independentlyObserved)
        XCTAssertEqual(observation.evidence.level, .independentlyObserved)
        XCTAssertEqual(result.evidence, .readBackVerified)
        await expect(.unavailable) { _ = try await gateway.observe(.heartbeat, lease: lease) }
        XCTAssertEqual(fixture.calls.reads, 1)
        fixture.clock.set(100_000_010)
        _ = try await gateway.observe(.heartbeat, lease: lease)
        XCTAssertEqual(fixture.calls.reads, 2)
        await gateway.close(lease)
        XCTAssertEqual(fixture.calls.closes, 1)
    }

    func testReplacedSessionRetiresHeartbeatEvenInsideItsInterval() async throws {
        let fixture = try ObservationFixture(.heartbeat)
        let selected = ObservationAuthority(fixture)
        let alternate = try fixture.replacedService()
        let adapter = try await fixture.adapter(current: { await selected.current() }, payload: { now in
            .heartbeat(try fixture.heartbeat(at: now))
        })
        _ = try await adapter.observe(.heartbeat, lease: fixture.lease)
        await selected.replace(with: alternate)
        await expect(.staleGeneration) { _ = try await adapter.observe(.heartbeat, lease: fixture.lease) }
        XCTAssertEqual(fixture.calls.reads, 1)
        XCTAssertEqual(fixture.calls.closes, 1)
    }

    func testCancellationIsCheckedDuringHeartbeatInterval() async throws {
        let fixture = try ObservationFixture(.heartbeat)
        let adapter = try await fixture.adapter(payload: { now in .heartbeat(try fixture.heartbeat(at: now)) })
        _ = try await adapter.observe(.heartbeat, lease: fixture.lease)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await adapter.observe(.heartbeat, lease: fixture.lease)
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        XCTAssertEqual(fixture.calls.reads, 1)
    }

    func testWrongLeaseCapabilityAndServiceDoNotDispatch() async throws {
        let fixture = try ObservationFixture(.heartbeat)
        let adapter = try await fixture.adapter(payload: { now in .heartbeat(try fixture.heartbeat(at: now)) })
        let unrelated = try ObservationFixture(.heartbeat)
        await expect(.staleGeneration) { _ = try await adapter.observe(.heartbeat, lease: unrelated.lease) }
        await expect(.staleGeneration) { _ = try await adapter.observe(.diagnostics, lease: fixture.lease) }
        XCTAssertEqual(fixture.calls.reads, 0)
        _ = await adapter.close()

        let wrongService = try ObservationFixture(.heartbeat, serviceID: "com.apple.mobile.diagnostics_relay")
        await expect(.invalidInput) {
            _ = try await wrongService.adapter(payload: { now in .heartbeat(try wrongService.heartbeat(at: now)) })
        }
        XCTAssertEqual(wrongService.calls.reads, 0)
        XCTAssertEqual(wrongService.calls.closes, 1)
    }

    func testDiagnosticsAllowlistDoesNotExposePrivateOrUnsupportedFields() async throws {
        let fixture = try ObservationFixture(.diagnostics)
        let payload = try makePlist(["routeChanged": true, "readbackUnavailable": true, "serviceUnavailable": false,
                                     "authenticated": true, "PairingSecret": "private-observation-fixture"])
        let adapter = try await fixture.adapter(payload: { _ in .diagnostics(payload) })
        let response = try await adapter.observe(.diagnostics, lease: fixture.lease)
        guard case .query(let observation) = response.result,
              case .diagnostics(let diagnostics) = observation.value else { return XCTFail("Expected flags") }
        XCTAssertEqual(diagnostics.codes, [.routeChanged, .readbackUnavailable])
        XCTAssertEqual(fixture.calls.budget, 16 * 1024)
        XCTAssertFalse(String(reflecting: response).contains("private-observation-fixture"))
        XCTAssertFalse(String(reflecting: DeviceObservationPayload.diagnostics(payload)).contains("private-observation-fixture"))
        _ = await adapter.close()
    }

    func testMalformedOversizedAndUnsupportedDiagnosticsAreSeparateFailures() async throws {
        let payloads: [(Data, FailureCode)] = [
            (Data(repeating: 0, count: 16 * 1024 + 1), .invalidInput),
            (try makePlist(["routeChanged": 1]), .invalidInput),
            (try makePlist(["authenticated": true, "newField": "unknown"]), .unavailable),
            (try makePlist(["routeChanged": true, "other": (0...96).map { "field-\($0)" }]), .invalidInput),
            (Data("bplist00".utf8), .invalidInput)
        ]
        for (payload, code) in payloads {
            let fixture = try ObservationFixture(.diagnostics)
            let adapter = try await fixture.adapter(payload: { _ in .diagnostics(payload) })
            await expect(code) { _ = try await adapter.observe(.diagnostics, lease: fixture.lease) }
            XCTAssertEqual(fixture.calls.closes, 1)
            await expect(.staleGeneration) { _ = try await adapter.observe(.diagnostics, lease: fixture.lease) }
            XCTAssertEqual(fixture.calls.reads, 1)
        }
    }

    func testDeviceValuesRequireTheAuthenticatedPeerAndExactOSBuild() async throws {
        let fixture = try ObservationFixture(.discovery)
        let adapter = try await fixture.adapter(payload: { _ in
            .identity(try DeviceIdentitySnapshot(peer: fixture.selection.record.peer,
                model: "fixtureModel", productType: nil, operatingSystemBuild: fixture.request.key.osBuild,
                evidence: .init(level: .cryptographicallyVerified)))
        })
        let result = try await adapter.observe(.deviceIdentity, lease: fixture.lease)
        guard case .query(let observation) = result.result, case .identity(let identity) = observation.value else {
            return XCTFail("Expected authorized value readback")
        }
        XCTAssertEqual(identity.model, "fixtureModel")
        XCTAssertNil(identity.productType)
        _ = await adapter.close()

        let mismatch = try ObservationFixture(.discovery)
        let wrongBuild = try await mismatch.adapter(payload: { _ in
            .identity(try DeviceIdentitySnapshot(peer: mismatch.selection.record.peer,
                model: nil, productType: nil, operatingSystemBuild: "wrong-build",
                evidence: .init(level: .cryptographicallyVerified)))
        })
        await expect(.integrityFailure) { _ = try await wrongBuild.observe(.deviceIdentity, lease: mismatch.lease) }
    }

    func testProcessObservationBindsAppAndGenerationAndKeepsAbsenceExplicit() async throws {
        let fixture = try ObservationFixture(.processQuery)
        let process = try XCTUnwrap(fixture.process)
        let adapter = try await fixture.adapter(payload: { _ in
            .process(try ProcessSnapshot(bundleID: process.bundleID, processID: 42, generation: process.processGeneration,
                                         evidence: .init(level: .independentlyObserved)))
        })
        let wrongGeneration = try ProcessQuery(bundleID: process.bundleID, processGeneration: .init(rawValue: 3))
        await expect(.invalidInput) { _ = try await adapter.observe(.process(wrongGeneration), lease: fixture.lease) }
        XCTAssertEqual(fixture.calls.reads, 0)
        let result = try await adapter.observe(.process(process), lease: fixture.lease)
        guard case .query(let observation) = result.result,
              case .process(let snapshot) = observation.value else { return XCTFail("Expected process") }
        XCTAssertEqual(snapshot?.processID, 42)
        XCTAssertEqual(observation.subjectIDs, [.device(fixture.lease.target),
            .installedApplication(.init(deviceID: fixture.lease.target, effectiveBundleID: process.bundleID))])
        _ = await adapter.close()

        let missing = try ObservationFixture(.processQuery)
        let absent = try await missing.adapter(payload: { _ in .process(nil) })
        let absentResult = try await absent.observe(.process(XCTUnwrap(missing.process)), lease: missing.lease)
        guard case .query(let read) = absentResult.result, case .process(nil) = read.value else {
            return XCTFail("Expected a complete absent process observation")
        }
        _ = await absent.close()
    }

    func testDeveloperImageReadbackDistinguishesUnqualifiedOrWrongBuild() async throws {
        let fixture = try ObservationFixture(.developerImageQuery)
        let read = try await fixture.adapter(payload: { _ in
            .developerImage(build: fixture.request.key.osBuild,
                            snapshot: .init(state: .notMounted, evidence: .init(level: .independentlyObserved)))
        })
        let result = try await read.observe(.developerImage, lease: fixture.lease)
        guard case .query(let observation) = result.result, case .developerImage(let image) = observation.value else {
            return XCTFail("Expected image readback")
        }
        XCTAssertEqual(image.state, .notMounted)
        _ = await read.close()

        let other = try ObservationFixture(.developerImageQuery)
        let mismatched = try await other.adapter(payload: { _ in
            .developerImage(build: "other-build",
                            snapshot: .init(state: .notMounted, evidence: .init(level: .independentlyObserved)))
        })
        await expect(.staleGeneration) { _ = try await mismatched.observe(.developerImage, lease: other.lease) }
    }

    func testStaleHeartbeatAndExpiryAfterNativeReadCannotPublish() async throws {
        let stale = try ObservationFixture(.heartbeat)
        let stalled = try await stale.adapter(payload: { now in
            let sample = try stale.heartbeat(at: now)
            stale.clock.set(100_000_010)
            return .heartbeat(sample)
        })
        await expect(.staleGeneration) { _ = try await stalled.observe(.heartbeat, lease: stale.lease) }
        XCTAssertEqual(stale.calls.closes, 1)

        let fixture = try ObservationFixture(.heartbeat)
        let expired = try await fixture.adapter(payload: { now in
            fixture.clock.set(fixture.lease.expiresAt.uptimeNanoseconds)
            return .heartbeat(try fixture.heartbeat(at: now))
        })
        await expect(.deadlineExceeded) { _ = try await expired.observe(.heartbeat, lease: fixture.lease) }
        XCTAssertEqual(fixture.calls.closes, 1)
    }

    func testShutdownDrainsInFlightReadAndReleasesExactlyOnce() async throws {
        let fixture = try ObservationFixture(.heartbeat)
        let (entered, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let adapter = try await fixture.adapter(payload: { now in
            signal.yield(())
            guard release.wait(timeout: .now() + 5) == .success else { throw observationFailure(.deadlineExceeded) }
            return .heartbeat(try fixture.heartbeat(at: now))
        })
        let reading = Task { try await adapter.observe(.heartbeat, lease: fixture.lease) }
        var events = entered.makeAsyncIterator()
        _ = await events.next()
        let shutdown = Task { await adapter.close() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        guard let owner = fixture.calls.owner else { return XCTFail("Expected retained owner") }
        while await owner.lifecycleSnapshot() == .open && ContinuousClock.now < deadline {
            await Task.yield()
        }
        let duringBorrow = await owner.lifecycleSnapshot()
        XCTAssertEqual(duringBorrow, .closing)
        XCTAssertEqual(fixture.calls.closes, 0)
        release.signal()
        await expect(.staleGeneration) { _ = try await reading.value }
        let closed = await shutdown.value
        XCTAssertTrue(closed.failures.isEmpty)
        _ = await adapter.close()
        XCTAssertEqual(fixture.calls.closes, 1)
    }

    func testDeniedServiceRetainsPrimaryAndCleanupEvidence() async throws {
        let fixture = try ObservationFixture(.diagnostics)
        let adapter = try await fixture.adapter(cleanupFailure: .backendFailure, payload: { _ in
            throw observationFailure(.userRejected)
        })
        await expect(.userRejected) { _ = try await adapter.observe(.diagnostics, lease: fixture.lease) }
        let cleanup = await adapter.cleanup
        XCTAssertEqual(cleanup?.failures.map(\.code), [.backendFailure])
        XCTAssertEqual(fixture.calls.closes, 1)
    }

    private func makePlist(_ flags: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: flags, format: .binary, options: 0)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-observation-fixture"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed Failure", file: file, line: line)
        }
    }
}

private struct ObservationFixture: Sendable {
    let request: CapabilityRequest
    let lease: DeviceLease
    let selection: IDevicePairingSelection
    let process: ProcessQuery?
    let clock = ObservationClock()
    let calls = ObservationCalls()

    init(_ capability: DeviceCapability, serviceID: String? = nil) throws {
        let installation = InstallationID(rawValue: UUID())
        let target = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: installation, deviceID: target)
        let generations = ContextGenerations(device: .init(rawValue: 5), pairing: .init(rawValue: 7))
        let digest = try SHA256Digest(bytes: Data(repeating: 7, count: 32))
        let peer = try PairingPeerBinding(deviceID: target, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-observation-fixture"), publicKeyFingerprint: .init(digest: digest))
        let secret = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                               generations: generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: secret, scope: scope, generations: generations,
            status: .authenticated)
        let context = DeviceRequestContext(
            operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())), scope: scope,
            generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 600_000_000))
        )
        let session = NativeSessionBinding(scope: scope, id: UUID(),
            configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)), route: .usb,
            endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1),
            backendArtifact: digest)
        let service = DeviceServiceID(rawValue: serviceID ??
            (capability == .heartbeat ? "com.apple.mobile.heartbeat" : "fixture.observation.service"))
        let generation = ServiceGenerationReference(serviceID: service, generation: .init(rawValue: 1))
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"),
            artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "fixture-family", protocolKind: .lockdown,
            route: .usb, service: service, featureVariant: "bounded-observation")
        request = try CapabilityRequest(target: target, capability: capability, key: key, context: context)
        selection = try IDevicePairingSelection(request: context, record: record, session: session, serviceGeneration: generation)
        lease = try DeviceLease(id: UUID(), request: request, capability: Self.qualify(request), serviceGeneration: generation,
            expiresAt: .init(uptimeNanoseconds: 500_000_000), now: clock.now())
        process = capability == .processQuery
            ? try ProcessQuery(bundleID: .init(rawValue: "example.private-observation-fixture"),
                               processGeneration: .init(rawValue: 2)) : nil
    }

    private static func qualify(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: UUID())), generations: request.context.generations,
            observedAt: .init(uptimeNanoseconds: 1), expiresAt: .init(uptimeNanoseconds: 550_000_000))
    }

    func heartbeat(at now: MonotonicInstant, level: EvidenceLevel = .independentlyObserved) throws -> DeviceHeartbeatSnapshot {
        try DeviceHeartbeatSnapshot(checkedAt: now, intervalNanoseconds: 100_000_000, reachable: true,
                                    evidence: .init(level: level))
    }

    func replacedService() throws -> (DeviceLease, IDevicePairingSelection) {
        let service = ServiceGenerationReference(serviceID: lease.serviceGeneration.serviceID, generation: .init(rawValue: 2))
        return (
            try DeviceLease(id: lease.id, request: request, capability: Self.qualify(request), serviceGeneration: service,
                            expiresAt: lease.expiresAt, now: clock.now()),
            try IDevicePairingSelection(request: request.context, record: selection.record, session: selection.session,
                                        serviceGeneration: service)
        )
    }

    func adapter(
        current: DeviceObservationAdapter<ObservationCalls>.ReadCurrent? = nil,
        cleanupFailure: FailureCode? = nil,
        payload: @escaping @Sendable (MonotonicInstant) throws -> DeviceObservationPayload
    ) async throws -> DeviceObservationAdapter<ObservationCalls> {
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: selection.session)
        let executor = try NativeBlockingExecutor(deviceID: lease.target)
        let acquisition = await NativeHandleOwner.acquire(context: native, executor: executor,
            deadline: request.context.deadline, clock: clock, allocator: NativeHandleAllocator(
                allocate: { .success(calls) },
                release: { calls in
                    calls.close()
                    return cleanupFailure.map { observationFailure($0) }
                }
            ))
        switch acquisition {
        case .failed(let issue, _): throw issue
        case .acquired(let handle):
            calls.retainForInspection(handle)
            do {
                return try DeviceObservationAdapter(request: request, lease: lease, selection: selection, handle: handle,
                    process: process, clock: clock, read: { calls, _, _, budget in
                        calls.read(budget: budget)
                        let now = clock.now()
                        do { return .success(DeviceObservationSample(checkedAt: now, payload: try payload(now))) }
                        catch let failure as Failure { return .failure(failure) }
                        catch { return .failure(observationFailure(.backendFailure)) }
                    }, current: current ?? { (lease, selection) })
            } catch {
                _ = await handle.close()
                throw error
            }
        }
    }

    func gateway(_ adapter: DeviceObservationAdapter<ObservationCalls>) throws -> MinimuxerAdapter {
        let service = ObservationPort(lease: lease, request: request, adapter: adapter)
        let backend = try IDeviceBackend(revision: request.key.backend, artifact: request.key.artifactDigest,
            session: selection.session, generations: lease.generations, servicePort: service,
            current: { _ in selection }, qualification: Self.qualify, drain: { _ in await adapter.close() })
        return MinimuxerAdapter(preferred: backend, clock: clock)
    }
}

private struct ObservationPort: DeviceConnectivityPort {
    let lease: DeviceLease
    let request: CapabilityRequest
    let adapter: DeviceObservationAdapter<ObservationCalls>

    func acquire(_ request: CapabilityRequest) throws -> DeviceLease {
        guard request == self.request else { throw observationFailure(.unavailable) }
        return lease
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        try await adapter.observe(query, lease: lease)
    }

    func close(_ lease: DeviceLease) async { if lease == self.lease { _ = await adapter.close() } }
    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) throws -> DeviceObservation { throw observationFailure(.unavailable) }
    func discover(_ request: DiscoveryRequest) throws -> AsyncThrowingStream<DeviceCandidate, Error> { throw observationFailure(.unavailable) }
    func pair(_ request: PairingRequest, decisions: any DecisionPort) throws -> PairingRecordRef { throw observationFailure(.unavailable) }
    func importRecord(_ input: PairingInput, expected: DeviceID) throws -> PairingRecordRef { throw observationFailure(.unavailable) }
    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) throws -> ExportLease { throw observationFailure(.unavailable) }
    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) throws { throw observationFailure(.unavailable) }
    func readiness(_ request: ReadinessRequest) throws -> ReadinessSnapshot { throw observationFailure(.unavailable) }
    func capabilities(_ target: DeviceID) throws -> CapabilitySnapshot { throw observationFailure(.unavailable) }
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) throws { throw observationFailure(.unavailable) }
}

private actor ObservationAuthority {
    var registration: (DeviceLease, IDevicePairingSelection)
    init(_ fixture: ObservationFixture) { registration = (fixture.lease, fixture.selection) }
    func replace(with value: (DeviceLease, IDevicePairingSelection)) { registration = value }
    func current() -> (DeviceLease, IDevicePairingSelection) { registration }
}

private final class ObservationClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nowValue: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { nowValue = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: nowValue) } }
}

private final class ObservationCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = 0
    private var released = 0
    private var maximum = 0
    private weak var native: NativeHandleOwner<ObservationCalls>?

    var reads: Int { lock.withLock { entered } }
    var closes: Int { lock.withLock { released } }
    var budget: Int { lock.withLock { maximum } }
    var owner: NativeHandleOwner<ObservationCalls>? { lock.withLock { native } }
    func read(budget: Int) { lock.withLock { entered += 1; maximum = budget } }
    func close() { lock.withLock { released += 1 } }
    func retainForInspection(_ owner: NativeHandleOwner<ObservationCalls>) { lock.withLock { native = owner } }
}

private func observationFailure(_ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: .device, code: code, phase: .observing, retry: .never,
                                 effectCertainty: .unavailable, recoveryAction: .none))
}
