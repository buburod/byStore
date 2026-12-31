import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTDEV0006Tests: XCTestCase {
    func testSelectedProductReturnsOnlyTheExactQualifiedLeaseAndReadback() async throws {
        let fixture = try GatewayFixture()
        let adapter = try fixture.adapter()
        let lease = try await adapter.acquire(fixture.request)
        let observation = try await adapter.observe(.heartbeat, lease: lease)
        XCTAssertEqual(observation.observedSubjects, [.device(fixture.request.target)])
        XCTAssertEqual(observation.evidence, .readBackVerified)
        await adapter.close(lease)
        await expect(.staleGeneration) { _ = try await adapter.observe(.heartbeat, lease: lease) }
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts, [1, 1, 0, 1])
    }

    func testUnavailableCapabilityDoesNotSelectTheAlternativeOrOpenAService() async throws {
        let fixture = try GatewayFixture()
        let alternate = try GatewayFixture(installation: fixture.installation, preference: .libimobiledevice)
        let adapter = try fixture.adapter()
        await fixture.authority.setStatus(.qualificationPending([.deviceRuntime]))
        await expect(.unavailable) { _ = try await adapter.acquire(fixture.request) }
        await expect(.unavailable) { _ = try await adapter.acquire(alternate.request) }
        let selectedCounts = await fixture.port.counts()
        let alternateCounts = await alternate.port.counts()
        XCTAssertEqual(selectedCounts, [0, 0, 0, 0])
        XCTAssertEqual(alternateCounts, [0, 0, 0, 0])
    }

    func testWrongArtifactRouteCancelledAndExpiredAdmissionCannotOpenAService() async throws {
        let fixture = try GatewayFixture()
        let adapter = try fixture.adapter()
        let wrongArtifact = try fixture.changedRequest(artifact: SHA256Digest(bytes: Data(repeating: 9, count: 32)))
        let wrongRoute = try fixture.changedRequest(route: .usb)
        for request in [wrongArtifact, wrongRoute] {
            await expect(.unavailable) { _ = try await adapter.acquire(request) }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await adapter.acquire(fixture.request)
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        fixture.clock.set(100)
        await expect(.deadlineExceeded) { _ = try await adapter.acquire(fixture.request) }
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts, [0, 0, 0, 0])
    }

    func testLateLeaseFromDisplacedAuthorityClosesExactlyOnce() async throws {
        let fixture = try GatewayFixture()
        let adapter = try fixture.adapter()
        await fixture.port.beforeReturningLease {
            await fixture.authority.displaceService()
        }
        await expect(.staleGeneration) { _ = try await adapter.acquire(fixture.request) }
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts, [1, 0, 0, 1])
    }

    func testExplicitSelectionWaitsForAnInFlightReadAndInvalidatesTheOldLease() async throws {
        let fixture = try GatewayFixture()
        let replacement = try GatewayFixture(installation: fixture.installation, preference: .libimobiledevice)
        let adapter = try fixture.adapter()
        let oldLease = try await adapter.acquire(fixture.request)
        let gate = GatewayTestGate()
        await fixture.port.beforeReturningRead { await gate.pause() }
        let observation = Task { try await adapter.observe(.heartbeat, lease: oldLease) }
        await gate.waitUntilPaused()
        let next = try replacement.selection()
        let switching = Task {
            try await adapter.switchTarget(from: fixture.owner.session, to: next,
                                           context: replacement.request.context, policy: .waitForSafeBoundary)
        }
        await replacement.authority.waitForFirstRead()
        let earlyDrains = await fixture.authority.drainPolicies
        XCTAssertEqual(earlyDrains, [])
        await expect(.unavailable) { _ = try await adapter.acquire(fixture.request) }
        await gate.resume()
        let observed = try await observation.value
        XCTAssertEqual(observed.observedSubjects, [.device(fixture.request.target)])
        try await switching.value
        let drains = await fixture.authority.drainPolicies
        XCTAssertEqual(drains, [.waitForSafeBoundary])
        await expect(.staleGeneration) { _ = try await adapter.observe(.heartbeat, lease: oldLease) }
        let lease = try await adapter.acquire(replacement.request)
        XCTAssertEqual(lease.target, replacement.request.target)
    }

    func testDrainFailureLeavesAdmissionClosedWithoutActivatingReplacement() async throws {
        let fixture = try GatewayFixture()
        let replacement = try GatewayFixture(installation: fixture.installation)
        let adapter = try fixture.adapter()
        _ = try await adapter.acquire(fixture.request)
        let next = try replacement.selection()
        await expect(.userRejected) {
            try await adapter.switchTarget(from: fixture.owner.session, to: next,
                                           context: replacement.request.context, policy: .requireExplicitReplan)
        }
        await fixture.authority.setDrainFailure()
        await expect(.backendFailure, phase: .cleaning) {
            try await adapter.switchTarget(from: fixture.owner.session, to: next,
                                           context: replacement.request.context, policy: .cancelQueuedWork)
        }
        await expect(.unavailable) { _ = try await adapter.acquire(replacement.request) }
        let drains = await fixture.authority.drainPolicies
        let replacementCounts = await replacement.port.counts()
        XCTAssertEqual(drains, [.cancelQueuedWork])
        XCTAssertEqual(replacementCounts[0], 0)
    }

    func testValidatedMutationKeepsUnknownOutcomeAndMakesOneSubmission() async throws {
        let fixture = try GatewayFixture(capability: .profileRemove)
        let adapter = try fixture.adapter()
        let lease = try await adapter.acquire(fixture.request)
        let prior = try SHA256Digest(bytes: Data(repeating: 8, count: 32))
        let command = DeviceCommand.removeProfile(
            target: fixture.request.target, profile: .init(digest: prior), expectedPriorState: .present(revision: 1, digest: prior)
        )
        let context = fixture.request.context
        let effect = EffectIntent(
            operationID: context.operation.operationID, effectID: .init(rawValue: UUID()),
            attemptID: context.operation.attemptID, planVersion: .init(revision: 1, digest: prior),
            kind: .profileMutation, scope: context.scope, generations: context.generations,
            subjectIDs: command.subjectIDs, priorDigest: prior, deadline: .init(instant: .init(uptimeNanoseconds: 50)),
            requiresObservation: true
        )
        let observed = try await adapter.perform(command, lease: lease, effect: effect)
        guard case .effect(let receipt) = observed.result else { return XCTFail("Expected original effect receipt") }
        XCTAssertEqual(receipt.certainty, .unknown)
        XCTAssertEqual(receipt.effectID, effect.effectID)
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts[2], 1)
    }

    func testReadbackFromAReplacedServiceRequiresReconciliation() async throws {
        let fixture = try GatewayFixture(capability: .profileRemove)
        let adapter = try fixture.adapter()
        let lease = try await adapter.acquire(fixture.request)
        let digest = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let command = DeviceCommand.removeProfile(target: lease.target, profile: .init(digest: digest),
            expectedPriorState: .present(revision: 1, digest: digest))
        let effect = EffectIntent(operationID: lease.operation.operationID, effectID: .init(rawValue: UUID()),
            attemptID: lease.operation.attemptID, planVersion: .init(revision: 1, digest: digest), kind: .profileMutation,
            scope: lease.scope, generations: lease.generations, subjectIDs: command.subjectIDs,
            priorDigest: digest, deadline: .init(instant: .init(uptimeNanoseconds: 50)), requiresObservation: true)
        await fixture.port.reportAReplacedService()
        await expect(.unknownOutcome, phase: .observing) {
            _ = try await adapter.perform(command, lease: lease, effect: effect)
        }
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts[2], 1)
    }

    func testExpiredLeaseCannotDispatchAnObservationEvenWithCurrentOwner() async throws {
        let fixture = try GatewayFixture()
        let adapter = try fixture.adapter()
        let lease = try await adapter.acquire(fixture.request)
        fixture.clock.set(70)
        await expect(.deadlineExceeded) { _ = try await adapter.observe(.heartbeat, lease: lease) }
        await adapter.close(lease)
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts, [1, 0, 0, 1])
    }

    func testFutureDatedQualificationDoesNotOpenService() async throws {
        let fixture = try GatewayFixture()
        let adapter = try fixture.adapter()
        await fixture.authority.setQualificationTime(11)
        await expect(.staleGeneration) { _ = try await adapter.acquire(fixture.request) }
        let counts = await fixture.port.counts()
        XCTAssertEqual(counts[0], 0)
    }

    private func expect(_ code: FailureCode, phase: FailurePhase? = nil, operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected a typed device failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            if let phase { XCTAssertEqual(failure.phase, phase) }
            XCTAssertFalse(String(reflecting: failure).contains("private-gateway-device"))
        } catch {
            XCTFail("The gateway returned an untyped failure")
        }
    }
}

private struct GatewayFixture: Sendable {
    let installation: InstallationID
    let preference: M10GatewayBackendPreference
    let request: CapabilityRequest
    let owner: IDevicePairingSelection
    let clock = GatewayClock()
    let authority: GatewayAuthority
    let port: GatewayPort

    init(
        installation: InstallationID = .init(rawValue: UUID()),
        preference: M10GatewayBackendPreference = .idevice,
        capability: DeviceCapability = .heartbeat
    ) throws {
        self.installation = installation
        self.preference = preference
        let target = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: installation, deviceID: target)
        let generations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        let peer = try PairingPeerBinding(deviceID: target, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-gateway-device"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(
            identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential,
            scope: scope, generations: generations, status: .authenticated
        )
        let context = DeviceRequestContext(
            operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
            scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 100))
        )
        let session = try NativeSessionBinding(
            scope: scope, id: UUID(), configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .localNetwork, endpoint: DeviceEndpoint(host: "192.0.2.7", port: 49_152, interface: "en0"),
            routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: digest
        )
        let service = DeviceServiceID(rawValue: capability == .heartbeat ? "com.apple.mobile.heartbeat" : "com.apple.misagent")
        let generation = ServiceGenerationReference(serviceID: service, generation: .init(rawValue: 1))
        let revision = try DeviceBackendRevision(identifier: preference.rawValue, revision: "fixture-revision")
        let key = try CapabilityKey(backend: revision, artifactDigest: digest, osBuild: "fixture-build",
                                    deviceFamily: "fixture-family", protocolKind: .lockdown, route: session.route,
                                    service: service, featureVariant: "fixture-variant")
        owner = try IDevicePairingSelection(request: context, record: record, session: session, serviceGeneration: generation)
        request = try CapabilityRequest(target: target, capability: capability, key: key, context: context)
        authority = GatewayAuthority(owner: owner)
        port = GatewayPort(service: generation)
    }

    func adapter() throws -> MinimuxerAdapter {
        let authority = self.authority
        let preferred = try IDeviceBackend(
            revision: request.key.backend, artifact: request.key.artifactDigest, session: owner.session,
            generations: owner.request.generations, servicePort: port, current: { try await authority.current($0) },
            qualification: { try await authority.qualification($0) }, drain: { await authority.drain($0) }
        )
        return MinimuxerAdapter(preferred: preferred, clock: clock)
    }

    func selection() throws -> MinimuxerSelection {
        let authority = self.authority
        return try MinimuxerSelection(
            preference: preference, revision: request.key.backend, artifact: request.key.artifactDigest,
            session: owner.session, generations: owner.request.generations, servicePort: port,
            current: { try await authority.current($0) }, qualification: { try await authority.qualification($0) },
            drain: { await authority.drain($0) }
        )
    }

    func changedRequest(artifact: SHA256Digest? = nil, route: DeviceRouteKind? = nil) throws -> CapabilityRequest {
        let key = request.key
        let changed = try CapabilityKey(
            backend: key.backend, artifactDigest: artifact ?? key.artifactDigest, osBuild: key.osBuild,
            deviceFamily: key.deviceFamily, protocolKind: key.protocolKind, route: route ?? key.route,
            service: key.service, featureVariant: key.featureVariant
        )
        return try CapabilityRequest(target: request.target, capability: request.capability, key: changed, context: request.context)
    }
}

private final class GatewayClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10

    func set(_ value: UInt64) { lock.withLock { tick = value } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
}

private actor GatewayAuthority {
    let owner: IDevicePairingSelection
    private var serviceIsDisplaced = false
    private var status = CapabilityStatus.qualified(.init(rawValue: UUID()))
    private var qualificationTime: UInt64 = 1
    private var shouldFailDrain = false
    private var readCount = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var drainPolicies: [DrainPolicy] = []

    init(owner: IDevicePairingSelection) { self.owner = owner }

    func setStatus(_ status: CapabilityStatus) { self.status = status }
    func setQualificationTime(_ value: UInt64) { qualificationTime = value }
    func displaceService() { serviceIsDisplaced = true }
    func setDrainFailure() { shouldFailDrain = true }

    func current(_ request: DeviceRequestContext) throws -> IDevicePairingSelection {
        readCount += 1
        let readers = waiting
        waiting.removeAll()
        for reader in readers { reader.resume() }
        let service = serviceIsDisplaced ? owner.serviceGeneration.map {
            ServiceGenerationReference(serviceID: $0.serviceID, generation: .init(rawValue: 2))
        } : owner.serviceGeneration
        return try IDevicePairingSelection(request: request, record: owner.record, session: owner.session,
                                           serviceGeneration: service)
    }

    func qualification(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key, status: status,
                               generations: request.context.generations, observedAt: .init(uptimeNanoseconds: qualificationTime),
                               expiresAt: .init(uptimeNanoseconds: 90))
    }

    func drain(_ policy: DrainPolicy) -> NativeCloseReceipt {
        drainPolicies.append(policy)
        return NativeCloseReceipt(failures: shouldFailDrain ? [GatewayPort.unavailable(.backendFailure)] : [])
    }

    func waitForFirstRead() async {
        if readCount == 0 { await withCheckedContinuation { waiting.append($0) } }
    }
}

private actor GatewayTestGate {
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            held = $0
            waiter?.resume()
            waiter = nil
        }
    }

    func waitUntilPaused() async {
        if held == nil { await withCheckedContinuation { waiter = $0 } }
    }

    func resume() {
        held?.resume()
        held = nil
    }
}

private actor GatewayPort: DeviceConnectivityPort {
    private let service: ServiceGenerationReference
    private var acquisitions = 0
    private var reads = 0
    private var writes = 0
    private var replacedService = false
    private var closes = 0
    private var onLease: (@Sendable () async -> Void)?
    private var onRead: (@Sendable () async -> Void)?

    init(service: ServiceGenerationReference) { self.service = service }
    func reportAReplacedService() { replacedService = true }
    func counts() -> [Int] { [acquisitions, reads, writes, closes] }
    func beforeReturningLease(_ handler: @escaping @Sendable () async -> Void) { onLease = handler }
    func beforeReturningRead(_ handler: @escaping @Sendable () async -> Void) { onRead = handler }

    func acquire(_ request: CapabilityRequest) async throws -> DeviceLease {
        acquisitions += 1
        let snapshot = try CapabilitySnapshot(
            target: request.target, capability: request.capability, key: request.key, status: .qualified(.init(rawValue: UUID())),
            generations: request.context.generations, observedAt: .init(uptimeNanoseconds: 1),
            expiresAt: .init(uptimeNanoseconds: 90)
        )
        let lease = try DeviceLease(id: UUID(), request: request, capability: snapshot, serviceGeneration: service,
                                   expiresAt: .init(uptimeNanoseconds: 70), now: .init(uptimeNanoseconds: 10))
        await onLease?()
        return lease
    }

    func observe(_ query: DeviceQuery, lease: DeviceLease) async throws -> DeviceObservation {
        reads += 1
        await onRead?()
        let evidence = RedactedEvidence(level: .independentlyObserved)
        let heartbeat = try DeviceHeartbeatSnapshot(checkedAt: .init(uptimeNanoseconds: 10),
            intervalNanoseconds: 100_000_000, reachable: true, evidence: evidence)
        let value = try DeviceQueryObservation(id: .init(rawValue: UUID()), operation: lease.operation, scope: lease.scope,
            generations: lease.generations, observedAt: .init(uptimeNanoseconds: 10), subjectIDs: [.device(lease.target)],
            value: .heartbeat(heartbeat), evidence: evidence)
        return try DeviceObservation(result: .query(value), observedSubjects: value.subjectIDs, backendCode: nil,
                                     evidence: .readBackVerified)
    }

    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) async throws -> DeviceObservation {
        writes += 1
        let identity = replacedService
            ? ServiceGenerationReference(serviceID: service.serviceID, generation: .init(rawValue: 2))
            : lease.serviceGeneration
        let receipt = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, serviceGeneration: identity, subjectIDs: effect.subjectIDs,
            recordedAt: Date(timeIntervalSince1970: 0), certainty: .unknown, evidence: .init(level: .claim))
        return try DeviceObservation(result: .effect(receipt), observedSubjects: receipt.subjectIDs, backendCode: nil,
                                     evidence: .transportAcknowledged)
    }

    func close(_ lease: DeviceLease) { closes += 1 }
    func discover(_ request: DiscoveryRequest) throws -> AsyncThrowingStream<DeviceCandidate, Error> { throw Self.unavailable() }
    func pair(_ request: PairingRequest, decisions: any DecisionPort) throws -> PairingRecordRef { throw Self.unavailable() }
    func importRecord(_ input: PairingInput, expected: DeviceID) throws -> PairingRecordRef { throw Self.unavailable() }
    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) throws -> ExportLease { throw Self.unavailable() }
    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) throws { throw Self.unavailable() }
    func readiness(_ request: ReadinessRequest) throws -> ReadinessSnapshot { throw Self.unavailable() }
    func capabilities(_ target: DeviceID) throws -> CapabilitySnapshot { throw Self.unavailable() }
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) throws { throw Self.unavailable() }

    nonisolated static func unavailable(_ code: FailureCode = .unavailable) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .validating,
                                      retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
