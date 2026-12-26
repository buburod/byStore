import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0019Tests: XCTestCase {
    func testInstalledCompanionRequiresExplicitConsentAndFreshReadinessAfterReturn() async throws {
        for signal in [ExternalLocaldevvpnSetup.ReturnSignal.foreground, .callback(try Self.returnURL())] {
            let f = try VPNSetupFixture()
            let setup = f.workflow()
            let optional = try await setup.review(.localDevVPN)
            XCTAssertEqual(optional.status, .canOpenLocalDevVPN)
            XCTAssertNil(optional.readiness)
            let accepted = try await setup.openLocalDevVPN(interaction: .foreground)
            XCTAssertEqual(accepted, .launchAccepted)
            let opens = await f.open.urls
            XCTAssertEqual(opens, ["localdevvpn://enable?scheme=bystore"])
            let early = await f.driver.events
            XCTAssertEqual(early, [])
            await f.driver.select(.localDevVPN)

            let verified = try await setup.observeReturn(signal, scene: .active)
            XCTAssertEqual(verified.status, .readinessObserved)
            XCTAssertEqual(verified.readiness?.satisfiesRequest(at: f.clock.now()), true)
            let checks = await f.driver.events
            XCTAssertEqual(checks, ["route", "peer", "qualification", "service"])
            await expect(.staleGeneration, fixture: f) { _ = try await setup.observeReturn(signal, scene: .active) }
            await expect(.staleGeneration, fixture: f) { _ = try await setup.openLocalDevVPN(interaction: .foreground) }
            let final = await f.open.urls
            XCTAssertEqual(final, opens)
        }
    }

    func testMissingCompanionOffersWireGuardAndRestoredInstallUsesItsOwnConsent() async throws {
        let f = try VPNSetupFixture(optIn: true, companion: .unavailable)
        let setup = f.workflow()
        let missing = try await setup.review(.localDevVPN)
        XCTAssertEqual(missing.status, .offerWireGuard)
        XCTAssertNil(missing.readiness)
        let manual = try await setup.review(.wireGuard)
        XCTAssertEqual(manual.status, .wireGuardManualSetup)

        await f.driver.select(.wireGuardWiFi)
        let wiFi = try await setup.review(.wireGuard)
        XCTAssertEqual(wiFi.observation.localDevVPN, .unavailable)
        XCTAssertEqual(wiFi.readiness?.satisfiesRequest(at: f.clock.now()), true)
        let none = await f.open.urls
        XCTAssertTrue(none.isEmpty)

        await f.driver.select(nil)
        await f.driver.setCompanion(.installed)
        let restored = try await setup.review(.localDevVPN)
        XCTAssertEqual(restored.status, .canOpenLocalDevVPN)
        let launch = try await setup.openLocalDevVPN(interaction: .foreground)
        XCTAssertEqual(launch, .launchAccepted)
        let opened = await f.open.urls
        XCTAssertEqual(opened.count, 1)
    }

    func testWireGuardRequiresExplicitOptInAndWiFiWhileRemoteModeHasNoLocalDependency() async throws {
        let off = try VPNSetupFixture(companion: .unavailable)
        let disabled = try await off.workflow().review(.wireGuard)
        XCTAssertEqual(disabled.status, .wireGuardRequiresOptIn)
        XCTAssertNil(disabled.readiness)

        let f = try VPNSetupFixture(optIn: true, companion: .unavailable)
        await f.driver.select(.wireGuardWiFi)
        await f.driver.setNetwork(.cellular)
        let blocked = try await f.workflow().review(.wireGuard)
        XCTAssertEqual(blocked.status, .wireGuardCellularUnsupported)
        XCTAssertNil(blocked.readiness)
        await f.driver.setNetwork(.otherOrUnobserved)
        let noWiFi = try await f.workflow().review(.wireGuard)
        XCTAssertEqual(noWiFi.status, .wireGuardRequiresWiFi)
        let checks = await f.driver.events
        XCTAssertTrue(checks.isEmpty)

        let remote = try VPNSetupFixture(optIn: true, local: false)
        let review = try await remote.workflow().review(.localDevVPN)
        XCTAssertEqual(review.status, .remoteRoute)
        await expect(.unavailable, fixture: remote) { _ = try await remote.workflow().openLocalDevVPN(interaction: .foreground) }
        let opens = await remote.open.urls
        XCTAssertTrue(opens.isEmpty)
    }

    func testCompetingTunnelAndDeclinedOrBackgroundDecisionNeverOpenACompanion() async throws {
        let f = try VPNSetupFixture()
        await f.driver.setCompeting(.detected)
        let setup = f.workflow()
        let blocked = try await setup.review(.localDevVPN)
        XCTAssertEqual(blocked.status, .competingTunnel)
        await expect(.unavailable, fixture: f) { _ = try await setup.openLocalDevVPN(interaction: .foreground) }
        let noConsent = await f.decisions.requested
        XCTAssertEqual(noConsent, 0)
        await f.driver.setCompeting(.unobserved)
        let unobserved = try await f.workflow().review(.localDevVPN)
        XCTAssertEqual(unobserved.status, .tunnelUnobserved)
        await f.driver.setCompeting(.noneObserved)

        let rejected = f.workflow(decisions: VPNSetupDecisions(choice: .reject))
        await expect(.userRejected, fixture: f) { _ = try await rejected.openLocalDevVPN(interaction: .foreground) }
        await expect(.userRejected, fixture: f) { _ = try await f.workflow().openLocalDevVPN(interaction: .backgroundReadOnly) }
        let opens = await f.open.urls
        XCTAssertTrue(opens.isEmpty)
    }

    func testChangedTunnelOrConfigurationAfterConsentCannotDispatch() async throws {
        for configurationChange in [false, true] {
            let f = try VPNSetupFixture()
            let gate = VPNSetupGate()
            let setup = f.workflow(decisions: VPNSetupDecisions(gate: gate))
            let attempt = Task { try await setup.openLocalDevVPN(interaction: .foreground) }
            await gate.untilParked()
            if configurationChange { try await f.configuration.advance() }
            else { await f.driver.setCompeting(.detected) }
            await gate.release()
            await expect(.staleGeneration, fixture: f) { _ = try await attempt.value }
            let opens = await f.open.urls
            XCTAssertTrue(opens.isEmpty)
        }
    }

    func testReturnRejectionIsReadOnlyAndCannotConsumeAnApprovedPendingLaunch() async throws {
        let f = try VPNSetupFixture()
        let setup = f.workflow()
        await expect(.staleGeneration, fixture: f) { _ = try await setup.observeReturn(.foreground, scene: .active) }
        _ = try await setup.openLocalDevVPN(interaction: .foreground)
        for raw in ["bystore://action?opaque=private-callback-0019", "bystore://?success=true", "https://example.invalid/bystore"] {
            let url = try XCTUnwrap(URL(string: raw))
            await expect(.invalidInput, fixture: f) { _ = try await setup.observeReturn(.callback(url), scene: .active) }
        }
        await expect(.unavailable, fixture: f) { _ = try await setup.observeReturn(.foreground, scene: .background) }
        let noClaims = try await setup.observeReturn(.callback(Self.returnURL()), scene: .active)
        XCTAssertNil(noClaims.readiness)
        let observed = await f.driver.events
        XCTAssertTrue(observed.isEmpty)

        let other = try VPNSetupFixture(launch: .rejected)
        let rejected = other.workflow()
        let status = try await rejected.openLocalDevVPN(interaction: .foreground)
        XCTAssertEqual(status, .rejected)
        await expect(.staleGeneration, fixture: other) { _ = try await rejected.observeReturn(.foreground, scene: .active) }
    }

    func testWrongPeerAndUnavailableServiceRemainSeparateFromAnObservedTunnel() async throws {
        let f = try VPNSetupFixture(optIn: true, companion: .unavailable)
        await f.driver.select(.wireGuardWiFi)
        await f.driver.setPeerMismatch(true)
        let wrong = try await f.workflow().review(.wireGuard)
        XCTAssertEqual(wrong.status, .readinessObserved)
        let wrongReport = try XCTUnwrap(wrong.readiness)
        XCTAssertEqual(wrongReport.snapshot.authenticatedProtocol.state, .unavailable(.integrityFailure))
        XCTAssertEqual(wrongReport.snapshot.requiredService.state, .unknown)
        XCTAssertFalse(wrongReport.satisfiesRequest(at: f.clock.now()))
        let checks = await f.driver.events
        XCTAssertEqual(checks, ["route", "peer"])

        await f.driver.setPeerMismatch(false)
        await f.driver.setServiceUnavailable(true)
        let incomplete = try await f.workflow().review(.wireGuard)
        let report = try XCTUnwrap(incomplete.readiness)
        XCTAssertEqual(report.snapshot.requiredService.state, .unavailable(.transportFailure))
        guard case .observed(let proof) = report.snapshot.authenticatedProtocol.state else { return XCTFail("Missing peer proof") }
        XCTAssertEqual(proof.level, .cryptographicallyVerified)
        XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))
    }

    func testUnknownExternalHandoffRetainsOriginalAttemptAndOnlyReobserves() async throws {
        for certainty in [EffectCertainty.partial, .unknown] {
            let f = try VPNSetupFixture(launch: .failed(certainty))
            let setup = f.workflow()
            let primary = await expect(.unknownOutcome, fixture: f) { _ = try await setup.openLocalDevVPN(interaction: .foreground) }
            XCTAssertEqual(primary?.effectCertainty, certainty)
            XCTAssertEqual(primary?.recoveryAction, .reconcileEffect)
            await expect(.staleGeneration, fixture: f) { _ = try await setup.openLocalDevVPN(interaction: .foreground) }
            await f.driver.select(.localDevVPN)
            let observed = try await setup.observeReturn(.foreground, scene: .active)
            XCTAssertEqual(observed.readiness?.satisfiesRequest(at: f.clock.now()), true)
            let opens = await f.open.urls
            XCTAssertEqual(opens.count, 1)
        }
    }

    func testCancellationAndExpiryBeforeDispatchAndCancellationAfterHandoff() async throws {
        for code in [FailureCode.cancelled, .deadlineExceeded] {
            let f = try VPNSetupFixture()
            let gate = VPNSetupGate()
            let setup = f.workflow(decisions: VPNSetupDecisions(gate: gate))
            let attempt = Task { try await setup.openLocalDevVPN(interaction: .foreground) }
            await gate.untilParked()
            if code == .cancelled { attempt.cancel() } else { f.clock.move(100) }
            await gate.release()
            await expect(code, fixture: f) { _ = try await attempt.value }
            let opens = await f.open.urls
            XCTAssertTrue(opens.isEmpty)
        }

        let f = try VPNSetupFixture()
        let gate = VPNSetupGate()
        let setup = f.workflow(launchGate: gate)
        let attempt = Task { try await setup.openLocalDevVPN(interaction: .foreground) }
        await gate.untilParked()
        attempt.cancel()
        await gate.release()
        let unconfirmed = await expect(.cancelled, fixture: f) { _ = try await attempt.value }
        XCTAssertEqual(unconfirmed?.effectCertainty, .unknown)
        XCTAssertEqual(unconfirmed?.recoveryAction, .reconcileEffect)
        await f.driver.select(.localDevVPN)
        let observation = try await setup.observeReturn(.foreground, scene: .active)
        XCTAssertEqual(observation.readiness?.satisfiesRequest(at: f.clock.now()), true)
        let opens = await f.open.urls
        XCTAssertEqual(opens.count, 1)
    }

    func testSavedVersusActiveStateAndStoreFailureRemainExplicitAndRedacted() async throws {
        let f = try VPNSetupFixture()
        await f.driver.setActivated(false)
        let waiting = try await f.workflow().review(.localDevVPN)
        XCTAssertEqual(waiting.status, .awaitingActivation)
        XCTAssertNil(waiting.readiness)
        await f.configuration.fail()
        let review = f.workflow()
        await expect(.persistenceFailure, fixture: f) { _ = try await review.review(.localDevVPN) }
        let seen = await f.open.urls
        XCTAssertTrue(seen.isEmpty)
        XCTAssertFalse(String(reflecting: waiting).contains(f.request.expectedDevice.rawValue.uuidString))
    }

    func testInvalidConfigurationProjectionKeepsTheOriginalAttemptAndPreventsHandoff() async throws {
        let f = try VPNSetupFixture(schemaVersion: SettingSchema.v1Version + 1)
        let setup = f.workflow()
        let failure = await expect(.staleGeneration, fixture: f) {
            _ = try await setup.openLocalDevVPN(interaction: .foreground)
        }
        XCTAssertEqual(failure?.domain, .configuration)
        let opened = await f.open.urls
        XCTAssertTrue(opened.isEmpty)
    }

    private static func returnURL() throws -> URL {
        try XCTUnwrap(URL(string: "bystore://"))
    }

    @discardableResult
    private func expect(_ expected: FailureCode, fixture: VPNSetupFixture,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ work: () async throws -> Void) async -> Failure? {
        do {
            try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.request.context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.request.context.operation.attemptID, file: file, line: line)
            for view in [String(describing: failure), String(reflecting: failure)] {
                for sentinel in ["private-callback-0019", "private-vpn-peer-0019", fixture.request.expectedDevice.rawValue.uuidString] {
                    XCTAssertFalse(view.contains(sentinel), file: file, line: line)
                }
            }
            return failure
        } catch {
            XCTFail("Expected scoped typed failure", file: file, line: line)
        }
        return nil
    }
}

private struct VPNSetupFixture: Sendable {
    let clock = VPNSetupClock()
    let decisions = VPNSetupDecisions()
    let configuration: VPNSetupConfiguration
    let driver: VPNSetupDriver
    let open: VPNSetupOpener
    let request: ReadinessRequest
    let configurationID: ConfigSnapshotID

    init(optIn: Bool = false, local: Bool = true, companion: ExternalLocaldevvpnSetup.Companion = .installed,
         launch: VPNSetupOpener.Outcome = .accepted, schemaVersion: UInt32 = SettingSchema.v1Version) throws {
        let device = DeviceID(rawValue: Self.id(1))
        let scope = try Scope(installationID: .init(rawValue: Self.id(2)), deviceID: device)
        let settingScope = try SettingScope(identity: scope)
        let gens = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 2))
        let context = DeviceRequestContext(operation: .init(operationID: .init(rawValue: Self.id(3)), attemptID: .init(rawValue: Self.id(4))),
            scope: scope, generations: gens, deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        request = try ReadinessRequest(expectedDevice: device, context: context, requiredFacts: [.requiredService])
        configurationID = .init(scope: scope, schemaVersion: schemaVersion, revision: .init(rawValue: 1))
        let values = try [(M10Settings.empEnabledSettingID, optIn), (M10Settings.useLocalVPNSettingID, local)].map { key, value in
            ConfigurationSetting(identity: .init(id: try SettingID(key), scope: settingScope),
                                 value: SettingValue(boolean: value), businessOwner: .deviceConnectivity)
        }
        configuration = VPNSetupConfiguration(try ConfigSnapshot(id: configurationID, scope: settingScope, settings: values))
        driver = try VPNSetupDriver(context: context, configuration: configurationID, companion: companion, clock: clock)
        open = VPNSetupOpener(outcome: launch)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 19, value))
    }

    func workflow(decisions: VPNSetupDecisions? = nil, launchGate: VPNSetupGate? = nil) -> ExternalLocaldevvpnSetup {
        let readiness = DeviceReadiness(configuration: configuration, clock: clock, select: { _ in try await driver.selection() },
            probeRoute: { selected, _, _ in await driver.route(selected) },
            authenticate: { selected in try await driver.authenticate(selected) },
            qualify: { capability in try await driver.qualify(capability) },
            probeService: { capability, session, selection in await driver.service(capability, session, selection) },
            checkPrerequisites: { _, selection in await driver.sample(.unknown, selection: selection) })
        return ExternalLocaldevvpnSetup(request: request, expectedConfiguration: configurationID, configuration: configuration,
            readiness: readiness, decisions: decisions ?? self.decisions, clock: clock,
            observeOwner: { _ in try await driver.observation() },
            openCompanion: { url, selection in
                guard try await driver.observation() == selection else { throw VPNSetupFixture.error(.staleGeneration) }
                let accepted = try await open.open(url)
                if let launchGate { await launchGate.park() }
                return accepted
            })
    }

    static func error(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: .observing, retry: .never,
                                      effectCertainty: certainty, recoveryAction: .none))
    }
}

private actor VPNSetupConfiguration: ConfigurationPort {
    private var current: ConfigSnapshot
    private var unavailable = false

    init(_ snapshot: ConfigSnapshot) { current = snapshot }
    func fail() { unavailable = true }
    func advance() throws {
        current = try ConfigSnapshot(id: .init(scope: current.id.scope, schemaVersion: current.id.schemaVersion,
                                               revision: current.revision.successor()), scope: current.scope, settings: current.settings)
    }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard current.scope == scope, !unavailable else {
            throw NSError(domain: "private-vpn-peer-0019", code: 19)
        }
        return current
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw VPNSetupFixture.error(.invariantViolation) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw VPNSetupFixture.error(.invariantViolation) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw VPNSetupFixture.error(.invariantViolation) }
}

private actor VPNSetupDriver {
    private let context: DeviceRequestContext
    private let configuration: ConfigSnapshotID
    private let clock: VPNSetupClock
    private let record: PairingRecordRef
    private let digest: SHA256Digest
    private let capability: CapabilityRequest
    private var companion: ExternalLocaldevvpnSetup.Companion
    private var network = ExternalLocaldevvpnSetup.Network.wiFi
    private var competing = ExternalLocaldevvpnSetup.CompetingTunnel.noneObserved
    private var activated = true
    private var provider: LocalRouteTunnel.Provider?
    private var generation: UInt64 = 1
    private var peerMismatch = false
    private var serviceUnavailable = false
    private(set) var events: [String] = []

    init(context: DeviceRequestContext, configuration: ConfigSnapshotID, companion: ExternalLocaldevvpnSetup.Companion,
         clock: VPNSetupClock) throws {
        self.context = context
        self.configuration = configuration
        self.companion = companion
        self.clock = clock
        let device = try XCTUnwrap(context.scope.deviceID)
        digest = try SHA256Digest(bytes: Data(repeating: 19, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-vpn-peer-0019"), publicKeyFingerprint: .init(digest: digest))
        let credential = SecretRef(id: VPNSetupFixture.id(5), owner: .pairing, purpose: .pairingCredential, scope: context.scope,
                                   generations: context.generations, protectionClass: .pairingCredential)
        record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: VPNSetupFixture.id(6)), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: context.scope,
            generations: context.generations, status: .authenticated)
        let key = try CapabilityKey(backend: .init(identifier: M10GatewayBackendPreference.idevice.rawValue, revision: "fixture"),
            artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone", protocolKind: .lockdown, route: .localNetwork,
            service: DeviceServiceID("fixture.misagent"), featureVariant: "fixture")
        capability = try CapabilityRequest(target: device, capability: .profileList, key: key, context: context)
    }

    func select(_ provider: LocalRouteTunnel.Provider?) { self.provider = provider; generation += 1 }
    func setCompanion(_ companion: ExternalLocaldevvpnSetup.Companion) { self.companion = companion }
    func setNetwork(_ network: ExternalLocaldevvpnSetup.Network) { self.network = network }
    func setCompeting(_ competing: ExternalLocaldevvpnSetup.CompetingTunnel) { self.competing = competing; generation += 1 }
    func setPeerMismatch(_ value: Bool) { peerMismatch = value }
    func setServiceUnavailable(_ value: Bool) { serviceUnavailable = value }
    func setActivated(_ value: Bool) { activated = value }

    func observation() throws -> ExternalLocaldevvpnSetup.OwnerObservation {
        let tunnel = try provider.map { try LocalRouteTunnel(id: VPNSetupFixture.id(7), provider: $0,
            interface: M10ServerInterfaceID("utun7"), ipv6Qualified: false) }
        return .init(route: LocalRouteOwnerView(context: context, activeConfiguration: activated ? configuration : nil,
            routeGeneration: .init(rawValue: generation), tunnel: tunnel), localDevVPN: companion, network: network,
            competingTunnel: competing)
    }

    func selection() throws -> DeviceReadinessSelection {
        let endpoint = try DeviceEndpoint(host: "192.0.2.19", port: 62078, interface: "utun7")
        return DeviceReadinessSelection(context: context, configuration: configuration, generation: .init(rawValue: generation),
            route: .localNetwork, endpoint: endpoint, backend: capability.key.backend, artifact: digest, protocolKind: .lockdown,
            pairingRecord: record, loadedPairing: record.identity, stackStarted: true, service: capability)
    }

    func route(_ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<DeviceReadinessRouteObservation> {
        events.append("route")
        let observation = ReadinessFactState.observed(.init(level: .independentlyObserved))
        return sample(.init(vpnConfigured: observation, vpnConnected: observation, route: observation), selection: selection)
    }

    func authenticate(_ selection: DeviceReadinessSelection) throws -> DeviceReadinessObservation<DeviceReadinessSession> {
        events.append("peer")
        let expected = record.peer
        let peer = try peerMismatch ? PairingPeerBinding(deviceID: expected.deviceID, protocolKind: expected.protocolKind,
            liveIdentifier: DevicePeerIdentifier("private-other-peer-0019"), publicKeyFingerprint: expected.publicKeyFingerprint) : expected
        let snapshot = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: "fixture", operatingSystemBuild: "fixture",
            evidence: .init(level: .cryptographicallyVerified))
        return sample(.init(id: VPNSetupFixture.id(8), pairing: record.identity, identity: snapshot, deviceFamily: "iPhone"),
                      selection: selection)
    }

    func qualify(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        events.append("qualification")
        return try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: VPNSetupFixture.id(9))), generations: request.context.generations, observedAt: clock.now(),
            expiresAt: .init(uptimeNanoseconds: 80))
    }

    func service(_ request: CapabilityRequest, _ session: DeviceReadinessSession,
                 _ selection: DeviceReadinessSelection) -> DeviceReadinessObservation<DeviceReadinessServiceObservation> {
        events.append("service")
        let state: ReadinessFactState = serviceUnavailable ? .unavailable(.transportFailure) : .observed(.init(level: .independentlyObserved))
        return sample(.init(sessionID: session.id, generation: .init(serviceID: request.key.service, generation: .init(rawValue: 1)),
                            state: state), selection: selection)
    }

    func sample<Value: Sendable>(_ value: Value, selection: DeviceReadinessSelection) -> DeviceReadinessObservation<Value> {
        .init(selection: selection, value: value, observedAt: clock.now(), expiresAt: .init(uptimeNanoseconds: 80))
    }
}

private actor VPNSetupDecisions: DecisionPort {
    private let choice: DecisionChoice
    private let gate: VPNSetupGate?
    private(set) var requested = 0

    init(choice: DecisionChoice = .approve, gate: VPNSetupGate? = nil) {
        self.choice = choice
        self.gate = gate
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        requested += 1
        if let gate { await gate.park() }
        return .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                     generations: request.generations, choice: choice)
    }
}

private actor VPNSetupOpener {
    enum Outcome: Sendable {
        case accepted, rejected, failed(EffectCertainty)
    }

    private let outcome: Outcome
    private(set) var urls: [String] = []

    init(outcome: Outcome) { self.outcome = outcome }
    func open(_ url: URL) throws -> Bool {
        urls.append(url.absoluteString)
        switch outcome {
        case .accepted: return true
        case .rejected: return false
        case .failed(let certainty): throw VPNSetupFixture.error(.unknownOutcome, certainty: certainty)
        }
    }
}

private final class VPNSetupClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor VPNSetupGate {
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
