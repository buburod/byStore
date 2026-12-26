import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTDEV0021Tests: XCTestCase {
    func testRemoteReviewUsesExactConfiguredOrCanonicalDefaultEndpointWithoutLocalVPN() async throws {
        for address in [nil, "192.0.2.21", "2001:db8::21"] as [String?] {
            let f = try RemoteModeFixture(address: address, acceptsIPv6: address?.contains(":") == true)
            let binding = try await f.binding()
            let report = binding.report
            XCTAssertEqual(report.selection.route, .remote)
            XCTAssertEqual(report.selection.endpoint?.host, address ?? "10.7.0.1")
            XCTAssertNil(report.selection.endpoint?.interface)
            XCTAssertEqual(report.snapshot.vpnConfigured.state, .notApplicable(.remoteRoute))
            XCTAssertEqual(report.snapshot.vpnConnected.state, .notApplicable(.remoteRoute))
            XCTAssertTrue(report.satisfiesRequest(at: f.clock.now()))
            XCTAssertFalse(String(reflecting: binding).contains(address ?? "10.7.0.1"))
            let events = await f.owner.events
            XCTAssertEqual(events, ["remote-route", "peer", "qualification", "service", "prerequisites"])
        }
    }

    func testModePreviewUsesTheRealScopedM02SchemaWithoutSavingOrDraining() async throws {
        let f = try RemoteModeFixture()
        let scope = try SettingScope(identity: f.context.scope)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("BSTDEV0021-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let store = PrivateStore(rootURL: root, installationID: scope.identity.installationID, clock: f.clock, writerAuthorized: true)
        let schema = try StoreSchema(id: .init(rawValue: RemoteModeFixture.id(15)),
                                     version: PrivateStore.deviceLifecycleWriterSchemaVersion, minimumReadableVersion: 1)
        guard case .ready = try await store.open(schema) else { return XCTFail("Fixture store did not open") }
        addTeardownBlock { try await store.close() }
        let settings = try M10Settings.configurationSchema()
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: f.context.generations], clock: f.clock)
        let repository = ConfigurationRepository(store: store, schema: schema, settingSchema: settings,
            currentGenerations: { _ in f.context.generations }, clock: f.clock, generationFence: fence)
        let service = try ConfigurationService(repository: repository, schema: settings, ownerPorts: [])
        let saved = try await service.snapshot(scope)
        let freeze = try FrozenContext(operationID: f.context.operation.operationID, scope: saved.id.scope,
            configurationRevision: saved.revision, generations: f.context.generations,
            deadline: .init(instant: Date().addingTimeInterval(60)), interactionPolicy: .foreground)
        let workflow = f.workflow(configuration: service)
        let plan = try await workflow.preview(.remoteServer, expected: saved.id, context: freeze)
        XCTAssertEqual(plan.baseSnapshotID, saved.id)
        XCTAssertEqual(plan.validation.changes.map(\.identity.id.rawValue), [M10Settings.useLocalVPNSettingID])
        XCTAssertEqual(plan.validation.effects, [.ownerManaged])
        XCTAssertEqual(plan.validation.transitions, [.drain])
        XCTAssertEqual(plan.validation.affectedOwners, [.deviceConnectivity])
        XCTAssertTrue(plan.requiresExplicitAuthorization)
        let after = try await service.snapshot(scope)
        XCTAssertEqual(after, saved)
    }

    func testRemoteModeWaitsForActiveRevisionAndRetainsLocalPreferenceBranch() async throws {
        let local = try RemoteModeFixture(local: true)
        guard case .localVPN(let localID) = try await local.workflow().review(local.request, expected: local.configurationID) else {
            return XCTFail("Expected explicit local mode")
        }
        XCTAssertEqual(localID, local.configurationID)
        let f = try RemoteModeFixture()
        let next = try await f.configuration.changeAddress("192.0.2.22")
        let report = try await f.workflow().review(f.request, expected: next)
        guard case .awaitingActivation(let saved, let active) = report else { return XCTFail("Expected pending activation") }
        XCTAssertEqual(saved, next)
        XCTAssertEqual(active, f.configurationID)
        let checks = await f.owner.events
        XCTAssertTrue(checks.isEmpty)
    }

    func testWrongEndpointWrongProtocolPortAndForeignBackendAreRejectedBeforeProbing() async throws {
        let wrongAddress = try RemoteModeFixture()
        try await wrongAddress.owner.changeEndpoint("192.0.2.99")
        await expect(.integrityFailure, fixture: wrongAddress) { _ = try await wrongAddress.binding() }
        let wrongPort = try RemoteModeFixture(protocolKind: .remotePairing, pairingPortOverride: 62105)
        try await wrongPort.owner.changeEndpoint("192.0.2.21", port: 62106)
        await expect(.integrityFailure, fixture: wrongPort) { _ = try await wrongPort.binding() }
        let wrongBackend = try RemoteModeFixture()
        try await wrongBackend.owner.setBackend(.libimobiledevice)
        await expect(.staleGeneration, fixture: wrongBackend) { _ = try await wrongBackend.binding() }
        for f in [wrongAddress, wrongPort, wrongBackend] {
            let traces = await f.owner.events
            XCTAssertTrue(traces.isEmpty)
        }
    }

    func testAuthenticatedPeerAndServiceGateMutationBinding() async throws {
        let f = try RemoteModeFixture()
        for state in [RemoteModeOwner.Fault.peer, .service, .prerequisite] {
            await f.owner.fail(state)
            let route = try await f.binding()
            XCTAssertFalse(route.report.satisfiesRequest(at: f.clock.now()))
            await expect(.unavailable, fixture: f) {
                _ = try await f.workflow().bind(f.command, lease: f.lease, effect: f.effect, route: route)
            }
        }
        let local = try RemoteModeFixture(address: "2001:db8::21")
        await expect(.invalidInput, fixture: local) { _ = try await local.binding() }
    }

    func testForeignLeaseKeepsOriginalAuthorityWhenAdmissionRejectsIt() async throws {
        let f = try RemoteModeFixture()
        let binding = try await f.binding()
        let foreign = try f.makeLease(capability: .profileRemove)
        await expect(.staleGeneration, fixture: f) {
            _ = try await f.workflow().bind(f.command, lease: foreign, effect: f.effect, route: binding)
        }
    }

    func testEndpointEditDuringSubmittedMutationRetainsOriginalRouteAndRequiresReconciliation() async throws {
        let f = try RemoteModeFixture()
        let workflow = f.workflow()
        let bound = try await f.submission()
        let journaled = try f.submitted()
        let gate = RemoteModeGate()
        let inFlight = Task {
            try await workflow.observeSubmitted(bound, journaled: journaled) { original in
                XCTAssertEqual(original.route.report.selection.endpoint, bound.route.report.selection.endpoint)
                XCTAssertEqual(original.effect, f.effect)
                await gate.park()
                return try f.observation(certainty: .confirmed)
            }
        }
        await gate.untilParked()
        let updated = try await f.configuration.changeAddress("192.0.2.22")
        try await f.owner.changeEndpoint("192.0.2.22", active: updated)
        await gate.release()
        let outcome = try await inFlight.value
        assertRecovery(outcome, original: bound, reason: .effectOutcomeUnknown, code: .staleGeneration, certainty: .unknown)

        let noReplay = try await workflow.observeSubmitted(bound, journaled: journaled) { _ in
            XCTFail("Configured replacement endpoint must not receive the original read")
            return try f.observation(certainty: .confirmed)
        }
        assertRecovery(noReplay, original: bound, reason: .effectOutcomeUnknown, code: .staleGeneration, certainty: .unknown)
        let replacement = try await workflow.review(f.request, expected: updated)
        guard case .remote(let replacementRoute) = replacement else { return XCTFail("Replacement needs its own route") }
        XCTAssertEqual(replacementRoute.report.selection.endpoint?.host, "192.0.2.22")
        XCTAssertEqual(bound.route.report.selection.endpoint?.host, "192.0.2.21")
        XCTAssertEqual(journaled.status, .submitted)
    }

    func testReadbackRequiresOriginalLeaseServiceGenerationAndMatchingEffectDigest() async throws {
        let f = try RemoteModeFixture()
        let workflow = f.workflow()
        let bound = try await f.submission()
        let submitted = try f.submitted()
        let exact = try f.observation(certainty: .confirmed)
        let outcome = try await workflow.observeSubmitted(bound, journaled: submitted) { _ in exact }
        guard case .readBack(let original, let result) = outcome else { return XCTFail("Expected verified original readback") }
        XCTAssertEqual(original.effect, f.effect)
        XCTAssertEqual(result, exact)

        let foreign = try f.observation(certainty: .confirmed, foreignService: true)
        let invalid = try await workflow.observeSubmitted(bound, journaled: submitted) { _ in foreign }
        assertRecovery(invalid, original: bound, reason: .effectOutcomeUnknown, code: .staleGeneration, certainty: .unknown)
        let mismatched = try await workflow.observeSubmitted(bound, journaled: submitted) { _ in
            try f.observation(certainty: .confirmed, wrongDigest: true)
        }
        assertRecovery(mismatched, original: bound, reason: .effectOutcomeUnknown, code: .integrityFailure, certainty: .unknown)

        let intended = OperationEffect(intent: f.effect)
        await expect(.staleGeneration, fixture: f) {
            _ = try await workflow.observeSubmitted(bound, journaled: intended) { _ in
                XCTFail("Unsubmitted effect cannot supply readback")
                return exact
            }
        }
    }

    func testPartialCancellationAndExpiryPreserveOriginalSubmittedOperation() async throws {
        let f = try RemoteModeFixture()
        let workflow = f.workflow()
        let bound = try await f.submission()
        let submitted = try f.submitted()
        let partial = try await workflow.observeSubmitted(bound, journaled: submitted) { _ in
            try f.observation(certainty: .partial)
        }
        assertRecovery(partial, original: bound, reason: .partialEffect, code: .partialEffect, certainty: .partial)
        for code in [FailureCode.cancelled, .deadlineExceeded] {
            f.clock.move(10)
            let gate = RemoteModeGate()
            let attempt = Task {
                try await workflow.observeSubmitted(bound, journaled: submitted) { _ in
                    await gate.park()
                    return try f.observation(certainty: .confirmed)
                }
            }
            await gate.untilParked()
            if code == .cancelled { attempt.cancel() } else { f.clock.move(100) }
            await gate.release()
            let outcome = try await attempt.value
            assertRecovery(outcome, original: bound, reason: .effectOutcomeUnknown, code: code, certainty: .unknown)
        }
    }

    private func assertRecovery(_ result: RemoteServerMode.SubmittedOutcome, original: RemoteServerMode.Submission,
                                reason: OperationRecoveryReason, code: FailureCode, certainty: EffectCertainty,
                                file: StaticString = #filePath, line: UInt = #line) {
        guard case .recoveryRequired(let retained, let actual, let failure) = result else {
            return XCTFail("Expected reconciliation of the original effect", file: file, line: line)
        }
        XCTAssertEqual(retained.route.report.selection, original.route.report.selection, file: file, line: line)
        XCTAssertEqual(retained.effect, original.effect, file: file, line: line)
        XCTAssertEqual(actual, reason, file: file, line: line)
        XCTAssertEqual(failure.code, code, file: file, line: line)
        XCTAssertEqual(failure.operationID, original.effect.operationID, file: file, line: line)
        XCTAssertEqual(failure.attemptID, original.effect.attemptID, file: file, line: line)
        XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
        XCTAssertEqual(failure.recoveryAction, .reconcileEffect, file: file, line: line)
        XCTAssertFalse(String(reflecting: result).contains("192.0.2."), file: file, line: line)
    }

    private func expect(_ expected: FailureCode, fixture: RemoteModeFixture,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.context.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("192.0.2."), file: file, line: line)
        } catch {
            XCTFail("Expected typed Failure", file: file, line: line)
        }
    }
}

private struct RemoteModeFixture: Sendable {
    let clock = RemoteModeClock()
    let context: DeviceRequestContext
    let request: ReadinessRequest
    let configuration: RemoteModeConfiguration
    let configurationID: ConfigSnapshotID
    let owner: RemoteModeOwner
    let lease: DeviceLease
    let command: DeviceCommand
    let effect: EffectIntent
    let capability: CapabilityRequest
    let digest: SHA256Digest

    init(address: String? = "192.0.2.21", acceptsIPv6: Bool = false, local: Bool = false,
         protocolKind: PairingProtocol = .lockdown, pairingPortOverride: UInt16? = nil) throws {
        let device = DeviceID(rawValue: Self.id(1))
        let scope = try Scope(installationID: .init(rawValue: Self.id(2)), deviceID: device)
        let settings = try SettingScope(identity: scope)
        let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        context = .init(operation: .init(operationID: .init(rawValue: Self.id(3)), attemptID: .init(rawValue: Self.id(4))),
            scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        request = try .init(expectedDevice: device, context: context, requiredFacts: [.requiredService, .operationPrerequisites])
        configurationID = .init(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 1))
        var rows: [(String, SettingValue)] = [(M10Settings.useLocalVPNSettingID, .init(boolean: local)),
                                            (M10Settings.acceptIPv6ConnectionSettingID, .init(boolean: acceptsIPv6))]
        if let address { rows.append((M10Settings.remoteServerAddressSettingID, try .init(string: address))) }
        if let pairingPortOverride {
            rows.append((M10Settings.remotePairingPortOverrideSettingID, .init(integer: Int64(pairingPortOverride))))
        }
        let values = try rows.map { id, value in
            ConfigurationSetting(identity: .init(id: try SettingID(id), scope: settings), value: value, businessOwner: .deviceConnectivity)
        }
        configuration = RemoteModeConfiguration(try .init(id: configurationID, scope: settings, settings: values))
        digest = try SHA256Digest(bytes: Data(repeating: 21, count: 32))
        let backend = try DeviceBackendRevision(identifier: M10GatewayBackendPreference.idevice.rawValue, revision: "fixture")
        let key = try CapabilityKey(backend: backend, artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone",
            protocolKind: protocolKind, route: .remote, service: .init("fixture.misagent"), featureVariant: "fixture")
        capability = try .init(target: device, capability: .profileInstall, key: key, context: context)
        owner = try RemoteModeOwner(capability: capability, configuration: configurationID, host: address ?? "10.7.0.1",
                                    port: pairingPortOverride ?? 62078, clock: clock)
        lease = try Self.lease(capability, now: clock.now())
        command = .installProfile(target: device, profile: .init(digest: digest), expectedPriorState: .absent)
        effect = .init(operationID: context.operation.operationID, effectID: .init(rawValue: Self.id(5)),
            attemptID: context.operation.attemptID, planVersion: .init(revision: 1, digest: digest), kind: .profileMutation,
            scope: scope, generations: generations, subjectIDs: command.subjectIDs, desiredDigest: digest,
            deadline: .init(instant: .init(uptimeNanoseconds: 75)), requiresObservation: true)
    }

    func workflow(configuration override: (any ConfigurationPort)? = nil) -> RemoteServerMode {
        let configuration = override ?? self.configuration
        let readiness = DeviceReadiness(configuration: configuration, clock: clock, select: { _ in try await owner.selection() },
            probeRoute: { selected, _, _ in await owner.probe(selected) }, authenticate: { try await owner.authenticate($0) },
            qualify: { try await owner.qualify($0) }, probeService: { await owner.service($0, $1, $2) },
            checkPrerequisites: { _, selection in await owner.prerequisites(selection) })
        return RemoteServerMode(configuration: configuration, readiness: readiness, clock: clock,
                                select: { _ in try await owner.selection() })
    }

    func binding() async throws -> RemoteServerMode.Binding {
        guard case .remote(let binding) = try await workflow().review(request, expected: configurationID) else {
            throw RemoteModeOwner.failure(.invariantViolation)
        }
        return binding
    }

    func submission() async throws -> RemoteServerMode.Submission {
        try await workflow().bind(command, lease: lease, effect: effect, route: binding())
    }

    func submitted() throws -> OperationEffect {
        try OperationEffect(restoring: effect, status: .submitted, certainty: .unknown, receipt: nil, observation: nil)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 21, value))
    }

    func makeLease(capability: DeviceCapability) throws -> DeviceLease {
        try Self.lease(.init(target: request.expectedDevice, capability: capability, key: self.capability.key, context: context),
                       now: clock.now())
    }

    private static func lease(_ request: CapabilityRequest, now: MonotonicInstant) throws -> DeviceLease {
        let expires = MonotonicInstant(uptimeNanoseconds: 80)
        let verified = try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: id(6))), generations: request.context.generations, observedAt: now, expiresAt: expires)
        return try DeviceLease(id: id(7), request: request, capability: verified,
            serviceGeneration: .init(serviceID: request.key.service, generation: .init(rawValue: 3)), expiresAt: expires, now: now)
    }

    func observation(certainty: EffectCertainty, foreignService: Bool = false, wrongDigest: Bool = false) throws -> DeviceObservation {
        let service = foreignService
            ? ServiceGenerationReference(serviceID: lease.serviceGeneration.serviceID, generation: .init(rawValue: 2))
            : lease.serviceGeneration
        let evidence = RedactedEvidence(level: .independentlyObserved, expectedDigest: digest,
                                        actualDigest: wrongDigest ? nil : digest)
        let receipt = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, serviceGeneration: service, subjectIDs: effect.subjectIDs,
            recordedAt: Date(timeIntervalSince1970: 1_800_000_000), certainty: certainty, evidence: evidence)
        return try DeviceObservation(result: .effect(receipt), observedSubjects: effect.subjectIDs, backendCode: nil,
                                     evidence: certainty == .confirmed ? .readBackVerified : .serviceCompleted)
    }
}

private actor RemoteModeConfiguration: ConfigurationPort {
    private var current: ConfigSnapshot
    init(_ snapshot: ConfigSnapshot) { current = snapshot }

    func changeAddress(_ host: String) throws -> ConfigSnapshotID {
        let id = try SettingID(M10Settings.remoteServerAddressSettingID)
        let entry = ConfigurationSetting(identity: .init(id: id, scope: current.scope),
                                         value: try .init(string: host), businessOwner: .deviceConnectivity)
        let rows = current.settings.filter { $0.identity.id != id } + [entry]
        current = try .init(id: .init(scope: current.id.scope, schemaVersion: current.schemaVersion, revision: current.revision.successor()),
                            scope: current.scope, settings: rows)
        return current.id
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard current.scope == scope else { throw RemoteModeOwner.failure(.staleGeneration) }
        return current
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw RemoteModeOwner.failure(.invariantViolation) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw RemoteModeOwner.failure(.invariantViolation) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw RemoteModeOwner.failure(.invariantViolation) }
}

private actor RemoteModeOwner {
    enum Fault: Sendable { case peer, service, prerequisite }

    private let capability: CapabilityRequest
    private let clock: RemoteModeClock
    private let record: PairingRecordRef
    private var configuration: ConfigSnapshotID
    private var endpoint: DeviceEndpoint
    private var backend: DeviceBackendRevision
    private var generation: UInt64 = 1
    private var fault: Fault?
    private(set) var events: [String] = []

    init(capability: CapabilityRequest, configuration: ConfigSnapshotID, host: String, port: UInt16,
         clock: RemoteModeClock) throws {
        self.capability = capability
        self.configuration = configuration
        self.clock = clock
        endpoint = try .init(host: host, port: port)
        backend = capability.key.backend
        let context = capability.context
        let digest = capability.key.artifactDigest
        let peer = try PairingPeerBinding(deviceID: capability.target, protocolKind: capability.key.protocolKind,
            liveIdentifier: DevicePeerIdentifier("private-peer-0021"), publicKeyFingerprint: .init(digest: digest))
        let credential = SecretRef(id: RemoteModeFixture.id(8), owner: .pairing, purpose: .pairingCredential, scope: context.scope,
                                   generations: context.generations, protectionClass: .pairingCredential)
        record = try .init(identity: .init(recordID: .init(rawValue: RemoteModeFixture.id(9)), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: context.scope,
            generations: context.generations, status: .authenticated)
    }

    static func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .observing, retry: .never,
                                      effectCertainty: .unavailable, recoveryAction: .none))
    }

    func changeEndpoint(_ host: String, port: UInt16 = 62078, active: ConfigSnapshotID? = nil) throws {
        endpoint = try .init(host: host, port: port)
        if let active { configuration = active }
        generation += 1
    }

    func setBackend(_ preference: M10GatewayBackendPreference) throws {
        backend = try .init(identifier: preference.rawValue, revision: "fixture")
        generation += 1
    }

    func fail(_ fault: Fault) { self.fault = fault }

    func selection() throws -> DeviceReadinessSelection {
        let context = capability.context
        return .init(context: context, configuration: configuration, generation: .init(rawValue: generation),
            route: .remote, endpoint: endpoint, backend: backend, artifact: capability.key.artifactDigest,
            protocolKind: capability.key.protocolKind, pairingRecord: record, loadedPairing: record.identity, stackStarted: true,
            service: backend == capability.key.backend ? capability : nil)
    }

    func probe(_ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<DeviceReadinessRouteObservation> {
        events.append("remote-route")
        return sample(.init(vpnConfigured: .unknown, vpnConnected: .unknown, route: .observed(.init(level: .independentlyObserved))),
                      selection)
    }

    func authenticate(_ selection: DeviceReadinessSelection) throws -> DeviceReadinessObservation<DeviceReadinessSession> {
        events.append("peer")
        if fault == .peer { throw Self.failure(.integrityFailure) }
        let identity = try DeviceIdentitySnapshot(peer: record.peer, model: nil, productType: "fixture", operatingSystemBuild: "fixture",
                                                  evidence: .init(level: .cryptographicallyVerified))
        return sample(.init(id: RemoteModeFixture.id(10), pairing: record.identity, identity: identity, deviceFamily: "iPhone"), selection)
    }

    func qualify(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        events.append("qualification")
        return try .init(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: RemoteModeFixture.id(11))), generations: request.context.generations,
            observedAt: clock.now(), expiresAt: .init(uptimeNanoseconds: 80))
    }

    func service(_ request: CapabilityRequest, _ session: DeviceReadinessSession, _ selection: DeviceReadinessSelection)
        -> DeviceReadinessObservation<DeviceReadinessServiceObservation> {
        events.append("service")
        let state: ReadinessFactState = fault == .service ? .unavailable(.transportFailure) : .observed(.init(level: .independentlyObserved))
        return sample(.init(sessionID: session.id, generation: .init(serviceID: request.key.service, generation: .init(rawValue: 3)),
                            state: state), selection)
    }

    func prerequisites(_ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<ReadinessFactState> {
        events.append("prerequisites")
        return sample(fault == .prerequisite ? .unavailable(.unavailable) : .observed(.init(level: .independentlyObserved)), selection)
    }

    private func sample<T: Sendable>(_ value: T, _ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<T> {
        .init(selection: selection, value: value, observedAt: clock.now(), expiresAt: .init(uptimeNanoseconds: 80))
    }
}

private final class RemoteModeClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor RemoteModeGate {
    private var parked: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { pending in
            parked = pending
            waiting?.resume()
            waiting = nil
        }
    }

    func untilParked() async {
        if parked != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}
