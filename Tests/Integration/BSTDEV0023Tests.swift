import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTDEV0023Tests: XCTestCase {
    func testSameTargetBackendChangeWithoutAdmissionPreservesOldSession() async throws {
        let fixture = try BackendFixture()
        let replacement = try fixture.selection(.libimobiledevice)
        let gateway = try fixture.gateway()

        await expect(.unavailable) {
            try await gateway.switchTarget(
                from: fixture.currentSession, to: replacement, context: fixture.context, policy: .waitForSafeBoundary
            )
        }
        let policies = await fixture.trace.drains
        XCTAssertEqual(policies, [])
        let lease = try await gateway.acquire(fixture.request(.idevice))
        await gateway.close(lease)
    }

    func testDefaultStartupUsesSelectedIDeviceWithoutDraining() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings()
        let store = BackendConfigurationFixture(preference)
        let selection = BackendSelection(configuration: store, clock: fixture.clock,
            readQualification: fixture.qualification) { request, revision, activation, confirm in
            guard case .startup = activation else { throw UnexpectedCall() }
            XCTAssertEqual(request.key.backend.identifier, "idevice")
            XCTAssertEqual(revision, preference.id)
            try await confirm()
        }
        let request = try fixture.request(.idevice)
        let outcome = try await selection.select(request, saved: preference.id, activation: .startup)
        XCTAssertEqual(outcome, .selected(preference.id, request.key.backend))
        let drains = await fixture.trace.drains
        XCTAssertTrue(drains.isEmpty)
    }

    func testHotSwapDisabledRetainsSavedPreferenceAndActiveLease() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice)
        let store = BackendConfigurationFixture(preference)
        let gateway = try fixture.gateway()
        let previous = try await gateway.acquire(fixture.request(.idevice))
        let selection = try fixture.workflow(store: store, gateway: gateway)
        let outcome = try await selection.select(fixture.request(.libimobiledevice), saved: preference.id,
                                                 activation: .hotSwap(.cancelQueuedWork))
        XCTAssertEqual(outcome, .savedForNextStart(preference.id))
        let saved = try await store.snapshot(preference.scope)
        XCTAssertEqual(saved.id, preference.id)
        let drains = await fixture.trace.drains
        XCTAssertTrue(drains.isEmpty)
        let reads = await fixture.trace.qualificationReads
        XCTAssertEqual(reads, 1)
        await gateway.close(previous)
    }

    func testExplicitQualifiedAlternateDrainsOnceAndInvalidatesPreviousLease() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let previous = try await gateway.acquire(fixture.request(.idevice))
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        let request = try fixture.request(.libimobiledevice)
        let outcome = try await selection.select(request, saved: preference.id, activation: .hotSwap(.waitForSafeBoundary))
        XCTAssertEqual(outcome, .selected(preference.id, request.key.backend))
        let drains = await fixture.trace.drains
        XCTAssertEqual(drains, [.waitForSafeBoundary])
        await expect(.staleGeneration) { _ = try await gateway.observe(.heartbeat, lease: previous) }
        let lease = try await gateway.acquire(request)
        XCTAssertEqual(lease.target, request.target)
        await gateway.close(lease)
    }

    func testUnavailableAlternateNeverClosesOrFallsBackToIDevice() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        await fixture.trace.setAlternateStatus(.qualificationPending([.deviceRuntime]))
        await expect(.unavailable) {
            _ = try await selection.select(fixture.request(.libimobiledevice), saved: preference.id,
                                           activation: .hotSwap(.waitForSafeBoundary))
        }
        await expect(.invalidInput) {
            _ = try await selection.select(fixture.request(.idevice), saved: preference.id,
                                           activation: .hotSwap(.waitForSafeBoundary))
        }
        let drains = await fixture.trace.drains
        XCTAssertTrue(drains.isEmpty)
        let counts = await fixture.port.acquisitions
        XCTAssertEqual(counts, 0)
    }

    func testWrongScopeStaleRevisionMalformedPreferenceAndReadFailureCannotSelect() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let unrelated = try BackendFixture().settings(.libimobiledevice, hotSwap: true)
        let store = BackendConfigurationFixture(preference)
        let selection = try fixture.workflow(store: store, gateway: fixture.gateway())
        let request = try fixture.request(.libimobiledevice)
        let action = BackendSelection.Activation.hotSwap(.cancelQueuedWork)
        for expected in [unrelated.id, fixture.currentSession.configuration] {
            await expect(.staleGeneration) {
                _ = try await selection.select(request, saved: expected, activation: action)
            }
        }
        try await store.replace(fixture.settings(override: SettingValue(string: "private-selection-fixture")))
        await expect(.invalidInput) {
            _ = try await selection.select(request, saved: fixture.currentSession.configuration, activation: action)
        }
        await store.failReads()
        await expect(.unavailable) {
            _ = try await selection.select(request, saved: preference.id, activation: action)
        }
        let reads = await fixture.trace.qualificationReads
        XCTAssertEqual(reads, 0)
    }

    func testDisplacedQualificationAndCancellationKeepTheLastGoodSession() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        let request = try fixture.request(.libimobiledevice)
        let otherRequest = try fixture.request(.idevice)
        await fixture.trace.setQualificationRequest(otherRequest)
        await expect(.staleGeneration) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.cancelQueuedWork))
        }
        await fixture.trace.setQualificationRequest(nil)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await selection.select(request, saved: preference.id, activation: .hotSwap(.cancelQueuedWork))
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        fixture.clock.set(80)
        await expect(.deadlineExceeded) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.cancelQueuedWork))
        }
        let drains = await fixture.trace.drains
        XCTAssertTrue(drains.isEmpty)
    }

    func testSupersededSavedRevisionAfterDrainRequiresReconciliation() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let store = BackendConfigurationFixture(preference)
        let gateway = try fixture.gateway()
        let request = try fixture.request(.libimobiledevice)
        let selection = try fixture.workflow(store: store, gateway: gateway)
        let newer = try ConfigSnapshot(
            id: .init(scope: fixture.scope, schemaVersion: preference.schemaVersion, revision: .init(rawValue: 3)),
            scope: preference.scope, settings: preference.settings
        )
        await fixture.trace.afterDrain { await store.replace(newer) }

        await expect(.staleGeneration, certainty: .unknown) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.waitForSafeBoundary))
        }
        await expect(.unavailable) { _ = try await gateway.acquire(request) }
        await expect(.unavailable) { _ = try await gateway.acquire(fixture.request(.idevice)) }
        let drains = await fixture.trace.drains
        XCTAssertEqual(drains, [.waitForSafeBoundary])
    }

    func testRevocationDuringDrainCannotPublishAnAlternate() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let request = try fixture.request(.libimobiledevice)
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        await fixture.trace.afterDrain { await fixture.trace.setAlternateStatus(.qualificationPending([.deviceRuntime])) }

        await expect(.unavailable, certainty: .unknown) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.waitForSafeBoundary))
        }
        await expect(.unavailable) { _ = try await gateway.acquire(request) }
        let drains = await fixture.trace.drains
        XCTAssertEqual(drains, [.waitForSafeBoundary])
    }

    func testCancellationDuringDrainWaitsForCleanupAndDoesNotPublish() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        let request = try fixture.request(.libimobiledevice)
        let latch = BackendDrainLatch()
        await fixture.trace.afterDrain { await latch.waitForRelease() }
        let switching = Task {
            try await selection.select(request, saved: preference.id, activation: .hotSwap(.waitForSafeBoundary))
        }
        await latch.waitForDrain()
        switching.cancel()
        await expect(.unavailable) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.waitForSafeBoundary))
        }
        await latch.release()
        await expect(.cancelled, certainty: .unknown) { _ = try await switching.value }
        await expect(.unavailable) { _ = try await gateway.acquire(request) }
        let drains = await fixture.trace.drains
        XCTAssertEqual(drains, [.waitForSafeBoundary])
    }

    func testCancellationAtFinalConfirmationCannotPublish() async throws {
        let fixture = try BackendFixture()
        let gateway = try fixture.gateway()
        let request = try fixture.request(.libimobiledevice)
        let replacement = try fixture.selection(.libimobiledevice)
        let switching = Task {
            try await gateway.replaceBackend(from: fixture.currentSession, to: replacement, request: request,
                                             saved: fixture.nextSession.configuration, policy: .waitForSafeBoundary) {
                _ = try await fixture.qualification(request)
                if await fixture.trace.drains == [.waitForSafeBoundary] {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        await expect(.cancelled, certainty: .unknown) { try await switching.value }
        await expect(.unavailable) { _ = try await gateway.acquire(request) }
    }

    func testCleanupFailureLeavesAdmissionClosedAndDoesNotRetry() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let request = try fixture.request(.libimobiledevice)
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        await fixture.trace.failDrain()

        await expect(.backendFailure, certainty: .unknown) {
            _ = try await selection.select(request, saved: preference.id, activation: .hotSwap(.cancelQueuedWork))
        }
        await expect(.unavailable) { _ = try await gateway.acquire(request) }
        let drains = await fixture.trace.drains
        XCTAssertEqual(drains, [.cancelQueuedWork])
    }

    func testExplicitReplanPolicyProtectsExistingLease() async throws {
        let fixture = try BackendFixture()
        let preference = try fixture.settings(.libimobiledevice, hotSwap: true)
        let gateway = try fixture.gateway()
        let lease = try await gateway.acquire(fixture.request(.idevice))
        let selection = try fixture.workflow(store: BackendConfigurationFixture(preference), gateway: gateway)
        await expect(.userRejected) {
            _ = try await selection.select(fixture.request(.libimobiledevice), saved: preference.id,
                                           activation: .hotSwap(.requireExplicitReplan))
        }
        let drains = await fixture.trace.drains
        XCTAssertTrue(drains.isEmpty)
        await gateway.close(lease)
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty? = nil,
                        _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected a typed selection failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            if let certainty { XCTAssertEqual(failure.effectCertainty, certainty) }
            XCTAssertFalse(String(describing: failure).contains("private-selection-fixture"))
            XCTAssertFalse(String(reflecting: failure).contains("private-selection-fixture"))
        } catch {
            XCTFail("Expected a redacted Failure")
        }
    }
}

private struct BackendFixture: Sendable {
    let scope: Scope
    let context: DeviceRequestContext
    let clock = BackendClock()
    let record: PairingRecordRef
    let currentSession: NativeSessionBinding
    let nextSession: NativeSessionBinding
    let trace = BackendTrace()
    let service = ServiceGenerationReference(
        serviceID: .init(rawValue: "com.apple.mobile.heartbeat"), generation: .init(rawValue: 1)
    )
    let port: BackendFixturePort

    init() throws {
        let device = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device)
        self.scope = scope
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
        context = DeviceRequestContext(
            operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
            scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 80))
        )
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        let peer = try PairingPeerBinding(
            deviceID: device, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-selection-fixture"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest)
        )
        record = try PairingRecordRef(
            identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1,
            credential: SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                  generations: generations, protectionClass: .pairingCredential),
            scope: scope, generations: generations, status: .authenticated
        )
        let endpoint = try DeviceEndpoint(host: "192.0.2.3", port: 49_152, interface: "en0")
        currentSession = NativeSessionBinding(
            scope: scope, id: UUID(), configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .localNetwork, endpoint: endpoint, routeGeneration: .init(rawValue: 1),
            providerGeneration: .init(rawValue: 1), backendArtifact: digest
        )
        nextSession = NativeSessionBinding(
            scope: scope, id: UUID(), configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 2)),
            route: .localNetwork, endpoint: endpoint, routeGeneration: .init(rawValue: 1),
            providerGeneration: .init(rawValue: 2), backendArtifact: try SHA256Digest(bytes: Data(repeating: 2, count: 32))
        )
        port = BackendFixturePort(service: service)
    }

    func request(_ choice: M10GatewayBackendPreference) throws -> CapabilityRequest {
        let session = choice == .idevice ? currentSession : nextSession
        let key = try CapabilityKey(
            backend: revision(choice), artifactDigest: session.backendArtifact,
            osBuild: "fixture-build", deviceFamily: "fixture-family", protocolKind: .lockdown, route: session.route,
            service: service.serviceID, featureVariant: "fixture-selected"
        )
        return try CapabilityRequest(target: record.peer.deviceID, capability: .heartbeat, key: key, context: context)
    }

    func revision(_ choice: M10GatewayBackendPreference) throws -> DeviceBackendRevision {
        try .init(identifier: choice.rawValue, revision: "fixture-pin")
    }

    func gateway() throws -> MinimuxerAdapter {
        let backend = try IDeviceBackend(
            revision: revision(.idevice), artifact: currentSession.backendArtifact, session: currentSession,
            generations: context.generations, servicePort: port, current: { try owner($0, currentSession) },
            qualification: qualification, drain: { await trace.drain($0) }
        )
        return MinimuxerAdapter(preferred: backend, clock: clock)
    }

    func selection(_ choice: M10GatewayBackendPreference) throws -> MinimuxerSelection {
        let session = choice == .idevice ? currentSession : nextSession
        return try MinimuxerSelection(
            preference: choice, revision: revision(choice), artifact: session.backendArtifact,
            session: session, generations: context.generations, servicePort: port,
            current: { try owner($0, session) }, qualification: qualification, drain: { await trace.drain($0) }
        )
    }

    func settings(_ choice: M10GatewayBackendPreference? = nil, hotSwap: Bool = false,
                  override: SettingValue? = nil) throws -> ConfigSnapshot {
        let settingScope = try SettingScope(identity: scope)
        func setting(_ rawID: String, _ value: SettingValue) throws -> ConfigurationSetting {
            .init(identity: SettingIdentity(id: try SettingID(rawID), scope: settingScope),
                  value: value, businessOwner: .deviceConnectivity)
        }
        var saved: [ConfigurationSetting] = []
        if let override {
            saved.append(try setting(M10Settings.gatewayBackendSettingID, override))
        } else if let choice {
            saved.append(try setting(M10Settings.gatewayBackendSettingID, SettingValue(string: choice.rawValue)))
        }
        if hotSwap {
            saved.append(try setting(M10Settings.backendHotswapSettingID, SettingValue(boolean: true)))
        }
        let snapshot = choice == .libimobiledevice ? nextSession.configuration : currentSession.configuration
        return try ConfigSnapshot(id: snapshot, scope: settingScope, settings: saved)
    }

    func workflow(store: BackendConfigurationFixture, gateway: MinimuxerAdapter) throws -> BackendSelection {
        let next = try selection(.libimobiledevice)
        return BackendSelection(configuration: store, clock: clock, readQualification: qualification) {
            request, saved, activation, confirm in
            guard case let .hotSwap(policy) = activation else { throw UnexpectedCall() }
            try await gateway.replaceBackend(from: currentSession, to: next, request: request,
                                             saved: saved, policy: policy, confirm: confirm)
        }
    }

    func qualification(_ expected: CapabilityRequest) async throws -> CapabilitySnapshot {
        try await trace.qualify(expected)
    }

    private func owner(_ request: DeviceRequestContext, _ session: NativeSessionBinding) throws -> IDevicePairingSelection {
        try .init(request: request, record: record, session: session, serviceGeneration: service)
    }
}

private final class BackendClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
    func set(_ value: UInt64) { lock.withLock { tick = value } }
}

private actor BackendTrace {
    private(set) var drains: [DrainPolicy] = []
    private(set) var qualificationReads = 0
    private var alternateStatus: CapabilityStatus = .qualified(.init(rawValue: UUID()))
    private var qualificationRequest: CapabilityRequest?
    private var drainFailure = false
    private var didDrain: (@Sendable () async -> Void)?

    func setAlternateStatus(_ status: CapabilityStatus) { alternateStatus = status }
    func setQualificationRequest(_ request: CapabilityRequest?) { qualificationRequest = request }
    func failDrain() { drainFailure = true }
    func afterDrain(_ operation: @escaping @Sendable () async -> Void) { didDrain = operation }

    func drain(_ policy: DrainPolicy) async -> NativeCloseReceipt {
        drains.append(policy)
        let completion = didDrain
        didDrain = nil
        await completion?()
        if drainFailure {
            let failure = Failure(classification: .init(domain: .device, code: .backendFailure, phase: .cleaning,
                retry: .never, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
            return .init(failures: [failure])
        }
        return .init(failures: [])
    }

    func qualify(_ requested: CapabilityRequest) throws -> CapabilitySnapshot {
        qualificationReads += 1
        let request = qualificationRequest ?? requested
        let status: CapabilityStatus = request.key.backend.identifier == "idevice"
            ? .qualified(.init(rawValue: UUID())) : alternateStatus
        return try CapabilitySnapshot(
            target: request.target, capability: request.capability, key: request.key,
            status: status, generations: request.context.generations,
            observedAt: .init(uptimeNanoseconds: 1), expiresAt: .init(uptimeNanoseconds: 70)
        )
    }
}

private actor BackendFixturePort: DeviceConnectivityPort {
    let service: ServiceGenerationReference
    private(set) var acquisitions = 0

    init(service: ServiceGenerationReference) { self.service = service }

    func acquire(_ request: CapabilityRequest) throws -> DeviceLease {
        acquisitions += 1
        let qualified = try CapabilitySnapshot(
            target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: UUID())), generations: request.context.generations,
            observedAt: .init(uptimeNanoseconds: 1), expiresAt: .init(uptimeNanoseconds: 70)
        )
        return try .init(id: UUID(), request: request, capability: qualified, serviceGeneration: service,
                         expiresAt: .init(uptimeNanoseconds: 65), now: .init(uptimeNanoseconds: 10))
    }

    func close(_ lease: DeviceLease) {}
    func discover(_ request: DiscoveryRequest) throws -> AsyncThrowingStream<DeviceCandidate, Error> {
        throw UnexpectedCall()
    }
    func pair(_ request: PairingRequest, decisions: DecisionPort) throws -> PairingRecordRef { throw UnexpectedCall() }
    func importRecord(_ input: PairingInput, expected: DeviceID) throws -> PairingRecordRef { throw UnexpectedCall() }
    func exportRecord(_ record: PairingRecordRef, protection: ExportProtection) throws -> ExportLease { throw UnexpectedCall() }
    func removeRecord(_ record: PairingRecordRef, authorization: DeleteAuthorization) throws { throw UnexpectedCall() }
    func readiness(_ request: ReadinessRequest) throws -> ReadinessSnapshot { throw UnexpectedCall() }
    func capabilities(_ target: DeviceID) throws -> CapabilitySnapshot { throw UnexpectedCall() }
    func perform(_ command: DeviceCommand, lease: DeviceLease, effect: EffectIntent) throws -> DeviceObservation {
        throw UnexpectedCall()
    }
    func observe(_ query: DeviceQuery, lease: DeviceLease) throws -> DeviceObservation { throw UnexpectedCall() }
    func switchTarget(_ target: DeviceID, policy: DrainPolicy) throws { throw UnexpectedCall() }
}

private actor BackendConfigurationFixture: ConfigurationPort {
    private var saved: ConfigSnapshot
    private var failing = false

    init(_ snapshot: ConfigSnapshot) { saved = snapshot }
    func replace(_ snapshot: ConfigSnapshot) { saved = snapshot }
    func failReads() { failing = true }
    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard !failing, scope == saved.scope else { throw UnexpectedCall() }
        return saved
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw UnexpectedCall() }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw UnexpectedCall() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw UnexpectedCall() }
}

private actor BackendDrainLatch {
    private var draining = false
    private var drainWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitForDrain() async {
        if !draining { await withCheckedContinuation { drainWaiter = $0 } }
    }

    func waitForRelease() async {
        await withCheckedContinuation {
            releaseWaiter = $0
            draining = true
            drainWaiter?.resume()
            drainWaiter = nil
        }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private struct UnexpectedCall: Error {}
