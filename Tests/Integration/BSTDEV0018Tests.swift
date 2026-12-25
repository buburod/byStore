import ByStoreDomain
import ByStoreWorkflows
import Darwin
import Foundation
import XCTest

final class BSTDEV0018Tests: XCTestCase, @unchecked Sendable {
    func testTCPOnlyAcceptorDoesNotAuthenticateOrReachTheService() async throws {
        let listener = try ReadinessTCPAcceptor()
        let f = try ReadinessFixture(route: .remote, endpoint: listener.endpoint, tcp: listener)
        await f.driver.setAuth(.tcpOnly)
        let report = try await f.workflow.inspect(f.request)
        XCTAssertEqual(listener.accepted, 1)
        XCTAssertTrue(isObserved(report.snapshot.deviceRoute))
        XCTAssertTrue(isObserved(report.snapshot.pairingRecord))
        XCTAssertEqual(report.snapshot.authenticatedProtocol.state, .unavailable(.transportFailure))
        XCTAssertEqual(report.snapshot.requiredService.state, .unknown)
        XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))
        let events = await f.driver.events
        XCTAssertEqual(events, ["route", "authenticate", "prerequisites"])
    }

    func testRemoteReadinessUsesQualifiedExactServiceAndExemptsVPN() async throws {
        let f = try ReadinessFixture(route: .remote, prefersLocalVPN: false, requireVPN: true)
        let report = try await f.workflow.inspect(f.request)
        XCTAssertEqual(report.selection.service?.key, f.selection.service?.key)
        XCTAssertTrue(report.satisfiesRequest(at: f.clock.now()))
        XCTAssertEqual(report.snapshot.vpnConfigured.state, .notApplicable(.remoteRoute))
        XCTAssertEqual(report.snapshot.vpnConnected.state, .notApplicable(.remoteRoute))
        XCTAssertEqual(report.snapshot.authenticatedProtocol.source, .authenticatedSession)
        XCTAssertEqual(report.snapshot.requiredService.source, .serviceProbe)
        let events = await f.driver.events
        XCTAssertEqual(events, ["route", "authenticate", "qualify", "service", "prerequisites"])
        let preferences = await f.driver.localPreferences
        XCTAssertEqual(preferences, [false])
        try await f.workflow.validate(report)
        XCTAssertFalse(String(describing: report).contains("private-"))
    }

    func testLocalRouteCannotInferTheVPNFromPreferenceOrTCP() async throws {
        let f = try ReadinessFixture(route: .localNetwork, prefersLocalVPN: true)
        await f.driver.setVPN(.observed(.init(level: .claim)), connected: .unknown)
        let report = try await f.workflow.inspect(f.request)
        XCTAssertTrue(isObserved(report.snapshot.deviceRoute))
        XCTAssertTrue(isObserved(report.snapshot.authenticatedProtocol))
        XCTAssertEqual(report.snapshot.vpnConnected.state, .unknown)
        XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))

        await f.driver.setVPN(.observed(.init(level: .independentlyObserved)),
                              connected: .observed(.init(level: .independentlyObserved)))
        let confirmed = try await f.workflow.inspect(f.request)
        XCTAssertTrue(confirmed.satisfiesRequest(at: f.clock.now()))
        let preferences = await f.driver.localPreferences
        XCTAssertEqual(preferences, [true, true])
    }

    func testLoadedRecordAndStartedStackAreIndependentRequirements() async throws {
        for (loaded, started) in [(false, true), (true, false)] {
            let f = try ReadinessFixture(route: .remote, loaded: loaded, started: started)
            let report = try await f.workflow.inspect(f.request)
            XCTAssertTrue(isObserved(report.snapshot.pairingRecord))
            XCTAssertTrue(isObserved(report.snapshot.deviceRoute))
            XCTAssertEqual(report.snapshot.authenticatedProtocol.state, .unknown)
            XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))
            let events = await f.driver.events
            XCTAssertFalse(events.contains("authenticate"))
        }
        let missing = try ReadinessFixture(route: .remote, hasRecord: false)
        let result = try await missing.workflow.inspect(missing.request)
        XCTAssertEqual(result.snapshot.pairingRecord.state, .unknown)
        XCTAssertEqual(result.snapshot.authenticatedProtocol.state, .unknown)
    }

    func testWrongPeerEvenWithIdenticalDeviceIDCannotQualifyService() async throws {
        let f = try ReadinessFixture(route: .remote)
        await f.driver.setAuth(.wrongPeer)
        let result = try await f.workflow.inspect(f.request)
        XCTAssertEqual(result.snapshot.authenticatedProtocol.state, .unavailable(.integrityFailure))
        XCTAssertEqual(result.snapshot.requiredService.state, .unknown)
        XCTAssertFalse(result.satisfiesRequest(at: f.clock.now()))
        let events = await f.driver.events
        XCTAssertFalse(events.contains("qualify"))
        XCTAssertFalse(events.contains("service"))
    }

    func testRemotePairingUsesTheSelectedInterfaceAndPortWithoutFallback() async throws {
        let endpoint = try DeviceEndpoint(host: "127.0.0.1", port: 49_012, interface: "en4")
        let f = try ReadinessFixture(route: .localNetwork, endpoint: endpoint, protocolKind: .remotePairing)
        await f.driver.setAuth(.tcpOnly)
        let first = try await f.workflow.inspect(f.request)
        XCTAssertEqual(first.selection.protocolKind, .remotePairing)
        XCTAssertEqual(first.selection.endpoint, endpoint)
        XCTAssertFalse(first.satisfiesRequest(at: f.clock.now()))
        let initialReads = await f.driver.events
        XCTAssertEqual(initialReads, ["route", "authenticate", "prerequisites"])

        await f.driver.setAuth(.observed)
        let recovered = try await f.workflow.inspect(f.request)
        XCTAssertEqual(recovered.selection.service?.key.protocolKind, .remotePairing)
        XCTAssertEqual(recovered.selection.endpoint, endpoint)
        XCTAssertTrue(recovered.satisfiesRequest(at: f.clock.now()))
    }

    func testPendingCapabilityAndMissingServiceKeepAuthenticationSeparate() async throws {
        let pending = try ReadinessFixture(route: .remote)
        await pending.driver.setQualification(.qualificationPending([.deviceRuntime]))
        let result = try await pending.workflow.inspect(pending.request)
        XCTAssertTrue(isObserved(result.snapshot.authenticatedProtocol))
        XCTAssertEqual(result.snapshot.requiredService.state, .unavailable(.unavailable))
        let events = await pending.driver.events
        XCTAssertFalse(events.contains("service"))
        XCTAssertFalse(result.satisfiesRequest(at: pending.clock.now()))

        let missing = try ReadinessFixture(route: .remote)
        await missing.driver.setService(.missing)
        let report = try await missing.workflow.inspect(missing.request)
        XCTAssertTrue(isObserved(report.snapshot.authenticatedProtocol))
        XCTAssertEqual(report.snapshot.requiredService.state, .unavailable(.unavailable))
        XCTAssertFalse(report.satisfiesRequest(at: missing.clock.now()))
    }

    func testAuthenticatedDeviceFamilyMustMatchTheQualifiedCapability() async throws {
        let f = try ReadinessFixture(route: .remote)
        await f.driver.setDeviceFamily("iPad")
        let wrong = try await f.workflow.inspect(f.request)
        XCTAssertTrue(isObserved(wrong.snapshot.authenticatedProtocol))
        XCTAssertEqual(wrong.snapshot.requiredService.state, .unavailable(.unavailable))
        let wrongEvents = await f.driver.events
        XCTAssertFalse(wrongEvents.contains("service"))

        await f.driver.setDeviceFamily("iPhone")
        let exact = try await f.workflow.inspect(f.request)
        XCTAssertTrue(isObserved(exact.snapshot.requiredService))
        XCTAssertTrue(exact.satisfiesRequest(at: f.clock.now()))
    }

    func testWrongServiceGenerationOrForeignSessionFailsClosed() async throws {
        for difference in [ReadinessDriver.Service.wrongService, .wrongSession] {
            let f = try ReadinessFixture(route: .remote)
            await f.driver.setService(difference)
            await expect(.staleGeneration, f) { _ = try await f.workflow.inspect(f.request) }
            let events = await f.driver.events
            XCTAssertEqual(events, ["route", "authenticate", "qualify", "service"])
        }
    }

    func testExactTimeoutOverrideAndShorterOperationBudget() async throws {
        let custom = try ReadinessFixture(route: .remote, timeout: 500)
        await custom.driver.routeTakes(600_000_000)
        let result = try await custom.workflow.inspect(custom.request)
        let expirations = await custom.driver.probeDeadlines
        XCTAssertEqual(expirations.map(\.instant.uptimeNanoseconds), [500_000_010])
        XCTAssertEqual(result.snapshot.deviceRoute.state, .unavailable(.deadlineExceeded))
        XCTAssertEqual(result.snapshot.authenticatedProtocol.state, .unknown)

        let limited = try ReadinessFixture(route: .remote, deadline: 50_000_010)
        _ = try await limited.workflow.inspect(limited.request)
        let shorter = await limited.driver.probeDeadlines
        XCTAssertEqual(shorter, [limited.request.context.deadline])
        let defaults = try ReadinessFixture(route: .remote)
        _ = try await defaults.workflow.inspect(defaults.request)
        let defaultDeadline = await defaults.driver.probeDeadlines
        XCTAssertEqual(defaultDeadline.map(\.instant.uptimeNanoseconds), [250_000_010])
    }

    func testStaleRouteSampleCannotBecomeFreshAtAggregation() async throws {
        let f = try ReadinessFixture(route: .remote)
        f.clock.move(6_000_000_000)
        await f.driver.setRouteObservedAt(10)
        let result = try await f.workflow.inspect(f.request)
        XCTAssertEqual(result.snapshot.deviceRoute.state, .unavailable(.deadlineExceeded))
        XCTAssertEqual(result.snapshot.authenticatedProtocol.state, .unknown)
        XCTAssertFalse(result.satisfiesRequest(at: f.clock.now()))
    }

    func testServiceEvidenceCannotOutliveItsAuthenticatedSession() async throws {
        let f = try ReadinessFixture(route: .remote)
        await f.driver.setSessionLifetime(20)
        await f.driver.prerequisitesTake(20)
        let report = try await f.workflow.inspect(f.request)
        XCTAssertEqual(report.snapshot.authenticatedProtocol.state, .unavailable(.deadlineExceeded))
        XCTAssertEqual(report.snapshot.requiredService.state, .unavailable(.deadlineExceeded))
        XCTAssertFalse(report.satisfiesRequest(at: f.clock.now()))
    }

    func testRouteAndConfigurationChangesInvalidatePendingAndRetainedReports() async throws {
        let f = try ReadinessFixture(route: .remote)
        let result = try await f.workflow.inspect(f.request)
        await f.driver.replaceRouteGeneration()
        await expect(.staleGeneration, f) { try await f.workflow.validate(result) }

        let interrupted = try ReadinessFixture(route: .remote)
        await interrupted.driver.pauseRoute()
        let task = Task { try await interrupted.workflow.inspect(interrupted.request) }
        await interrupted.driver.waitForRoute()
        await interrupted.driver.replaceRouteGeneration()
        await interrupted.driver.releaseRoute()
        await expect(.staleGeneration, interrupted) { _ = try await task.value }
        let events = await interrupted.driver.events
        XCTAssertEqual(events, ["route"])

        let staleSettings = try ReadinessFixture(route: .remote)
        let old = try await staleSettings.workflow.inspect(staleSettings.request)
        try await staleSettings.configuration.advance()
        await expect(.staleGeneration, staleSettings) { try await staleSettings.workflow.validate(old) }
    }

    func testCancellationAndExpiryAcrossRouteReadStopLaterProbes() async throws {
        for cancellation in [true, false] {
            let f = try ReadinessFixture(route: .remote)
            await f.driver.pauseRoute()
            let task = Task { try await f.workflow.inspect(f.request) }
            await f.driver.waitForRoute()
            if cancellation { task.cancel() } else { f.clock.move(f.request.context.deadline.instant.uptimeNanoseconds) }
            await f.driver.releaseRoute()
            await expect(cancellation ? .cancelled : .deadlineExceeded, f) { _ = try await task.value }
            let events = await f.driver.events
            XCTAssertEqual(events, ["route"])
        }
    }

    func testReadinessDoesNotUseUnavailableOrMismatchedOperationPrerequisites() async throws {
        let f = try ReadinessFixture(route: .remote)
        await f.driver.setPrerequisites(.unavailable(.persistenceFailure))
        let unavailable = try await f.workflow.inspect(f.request)
        XCTAssertTrue(isObserved(unavailable.snapshot.authenticatedProtocol))
        XCTAssertTrue(isObserved(unavailable.snapshot.requiredService))
        XCTAssertEqual(unavailable.snapshot.operationPrerequisites.state, .unavailable(.persistenceFailure))
        XCTAssertFalse(unavailable.satisfiesRequest(at: f.clock.now()))
    }

    func testIPv6PolicyAndBareUSBObservationsStayScoped() async throws {
        let endpoint = try DeviceEndpoint(host: "fe80::a", port: 62078, interface: "en4")
        let disabled = try ReadinessFixture(route: .localNetwork, endpoint: endpoint)
        let invalid = try await disabled.workflow.inspect(disabled.request)
        XCTAssertEqual(invalid.snapshot.deviceRoute.state, .unavailable(.invalidInput))
        let deniedEvents = await disabled.driver.events
        XCTAssertFalse(deniedEvents.contains("route"))

        let usb = try ReadinessFixture(route: .usb, requireVPN: true)
        let actual = try await usb.workflow.inspect(usb.request)
        XCTAssertEqual(actual.snapshot.vpnConfigured.state, .notApplicable(.featureNotRequired))
        XCTAssertEqual(actual.snapshot.vpnConnected.state, .notApplicable(.featureNotRequired))
        XCTAssertTrue(actual.satisfiesRequest(at: usb.clock.now()))
    }

    private func isObserved(_ fact: ReadinessFact) -> Bool {
        if case .observed = fact.state { return true }
        return false
    }

    private func expect(_ code: FailureCode, _ fixture: ReadinessFixture, file: StaticString = #filePath,
                        line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed readiness failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.request.context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.request.context.operation.attemptID, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-"), file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-"), file: file, line: line)
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

private struct ReadinessFixture: Sendable {
    let request: ReadinessRequest
    let selection: DeviceReadinessSelection
    let configuration: ReadinessSettings
    let driver: ReadinessDriver
    let clock = ReadinessClock()
    let workflow: DeviceReadiness

    init(route: DeviceRouteKind, endpoint: DeviceEndpoint? = nil, prefersLocalVPN: Bool? = nil,
         timeout: Int64? = nil, requireVPN: Bool = false, hasRecord: Bool = true, loaded: Bool = true,
         started: Bool = true, tcp: ReadinessTCPAcceptor? = nil, deadline: UInt64 = 30_000_000_000,
         protocolKind: PairingProtocol = .lockdown) throws {
        let device = DeviceID(rawValue: UUID())
        let scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device)
        let settingsScope = try SettingScope(identity: scope)
        let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
        let context = DeviceRequestContext(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
            scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: deadline)))
        var required: Set<ReadinessFactName> = [.requiredService, .operationPrerequisites]
        if requireVPN { required.formUnion([.vpnConfigured, .vpnConnected]) }
        request = try ReadinessRequest(expectedDevice: device, context: context, requiredFacts: required)
        let backend = try DeviceBackendRevision(identifier: M10GatewayBackendPreference.idevice.rawValue, revision: "fixture-0018")
        let digest = try SHA256Digest(bytes: Data(repeating: 18, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: protocolKind,
            liveIdentifier: DevicePeerIdentifier("private-peer-0018"), publicKeyFingerprint: .init(digest: digest))
        let record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential,
               scope: scope, generations: generations, protectionClass: .pairingCredential),
            scope: scope, generations: generations, status: .authenticated)
        let service = DeviceServiceID("com.apple.misagent")
        let key = try CapabilityKey(backend: backend, artifactDigest: digest, osBuild: "fixture-build", deviceFamily: "iPhone",
                                    protocolKind: protocolKind, route: route, service: service, featureVariant: "fixture-profiles")
        let capability = try CapabilityRequest(target: device, capability: .profileList, key: key, context: context)
        var settings: [ConfigurationSetting] = []
        if let timeout {
            settings.append(ConfigurationSetting(identity: .init(id: try SettingID(M10Settings.deviceProbeTimeoutSettingID), scope: settingsScope),
                value: SettingValue(integer: timeout), businessOwner: .deviceConnectivity))
        }
        if let prefersLocalVPN {
            settings.append(ConfigurationSetting(identity: .init(id: try SettingID(M10Settings.useLocalVPNSettingID), scope: settingsScope),
                value: SettingValue(boolean: prefersLocalVPN), businessOwner: .deviceConnectivity))
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 1)),
                                          scope: settingsScope, settings: settings)
        configuration = ReadinessSettings(snapshot)
        let target = try route == .usb ? nil : (endpoint ?? DeviceEndpoint(host: "127.0.0.1", port: 62078, interface: "en4"))
        selection = DeviceReadinessSelection(context: context, configuration: snapshot.id, generation: .init(rawValue: 1),
            route: route, endpoint: target, backend: backend, artifact: digest, protocolKind: protocolKind,
            pairingRecord: hasRecord ? record : nil, loadedPairing: hasRecord && loaded ? record.identity : nil,
            stackStarted: started, service: capability)
        driver = ReadinessDriver(selection: selection, clock: clock, tcp: tcp)
        let driver = self.driver
        workflow = DeviceReadiness(configuration: configuration, clock: clock,
            select: { _ in await driver.current() },
            probeRoute: { try await driver.route($0, $1, $2) },
            authenticate: { try await driver.authenticate($0) },
            qualify: { try await driver.qualify($0) },
            probeService: { try await driver.service($0, $1, $2) },
            checkPrerequisites: { try await driver.prerequisites($0, $1) })
    }
}

private final class ReadinessClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor ReadinessSettings: ConfigurationPort {
    private var committed: ConfigSnapshot
    init(_ snapshot: ConfigSnapshot) { committed = snapshot }
    func advance() throws {
        committed = try ConfigSnapshot(id: .init(scope: committed.id.scope, schemaVersion: committed.schemaVersion,
                                                 revision: committed.revision.successor()),
                                       scope: committed.scope, settings: committed.settings)
    }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard committed.scope == scope else { throw ReadinessFixtureError.fixture }
        return committed
    }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw ReadinessFixtureError.fixture }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw ReadinessFixtureError.fixture }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw ReadinessFixtureError.fixture }
}

private enum ReadinessFixtureError: Error { case fixture }

private actor ReadinessDriver {
    enum Auth { case observed, tcpOnly, wrongPeer }
    enum Service { case available, missing, wrongService, wrongSession }
    private var selection: DeviceReadinessSelection
    private let clock: ReadinessClock
    private let tcp: ReadinessTCPAcceptor?
    private var auth: Auth = .observed
    private var qualification: CapabilityStatus = .qualified(.init(rawValue: UUID()))
    private var serviceState: Service = .available
    private var configured: ReadinessFactState = .observed(.init(level: .independentlyObserved))
    private var connected: ReadinessFactState = .observed(.init(level: .independentlyObserved))
    private var planState: ReadinessFactState = .observed(.init(level: .independentlyObserved))
    private var routeDuration: UInt64 = 0
    private var routeObservedAt: UInt64?
    private var sessionLifetime: UInt64 = 1_000_000_000
    private var deviceFamily = "iPhone"
    private var plannerDuration: UInt64 = 0
    private var hold = false
    private var entry: CheckedContinuation<Void, Never>?
    private var resumeRoute: CheckedContinuation<Void, Never>?
    private(set) var probeDeadlines: [MonotonicDeadline] = []
    private(set) var localPreferences: [Bool] = []
    private(set) var events: [String] = []

    init(selection: DeviceReadinessSelection, clock: ReadinessClock, tcp: ReadinessTCPAcceptor?) {
        self.selection = selection
        self.clock = clock
        self.tcp = tcp
    }

    func current() -> DeviceReadinessSelection { selection }
    func setAuth(_ auth: Auth) { self.auth = auth }
    func setQualification(_ qualification: CapabilityStatus) { self.qualification = qualification }
    func setService(_ service: Service) { serviceState = service }
    func setVPN(_ configured: ReadinessFactState, connected: ReadinessFactState) {
        self.configured = configured
        self.connected = connected
    }
    func routeTakes(_ duration: UInt64) { routeDuration = duration }
    func setRouteObservedAt(_ observedAt: UInt64) { routeObservedAt = observedAt }
    func setSessionLifetime(_ lifetime: UInt64) { sessionLifetime = lifetime }
    func setDeviceFamily(_ family: String) { deviceFamily = family }
    func prerequisitesTake(_ duration: UInt64) { plannerDuration = duration }
    func setPrerequisites(_ state: ReadinessFactState) { planState = state }
    func pauseRoute() { hold = true }

    func waitForRoute() async {
        guard events.isEmpty else { return }
        await withCheckedContinuation { entry = $0 }
    }

    func releaseRoute() {
        resumeRoute?.resume()
        resumeRoute = nil
    }

    func replaceRouteGeneration() {
        let old = selection
        selection = DeviceReadinessSelection(context: old.context, configuration: old.configuration,
            generation: .init(rawValue: old.generation.rawValue + 1), route: old.route, endpoint: old.endpoint,
            backend: old.backend, artifact: old.artifact, protocolKind: old.protocolKind, pairingRecord: old.pairingRecord,
            loadedPairing: old.loadedPairing, stackStarted: old.stackStarted, service: old.service)
    }

    func route(_ selection: DeviceReadinessSelection, _ prefersVPN: Bool, _ deadline: MonotonicDeadline) async throws
        -> DeviceReadinessObservation<DeviceReadinessRouteObservation> {
        events.append("route")
        probeDeadlines.append(deadline)
        localPreferences.append(prefersVPN)
        let observedAt = routeObservedAt.map(MonotonicInstant.init(uptimeNanoseconds:)) ?? clock.now()
        if hold {
            hold = false
            await withCheckedContinuation {
                resumeRoute = $0
                entry?.resume()
                entry = nil
            }
        }
        if let tcp {
            guard selection.endpoint == tcp.endpoint else { throw ReadinessFixtureError.fixture }
            try tcp.connectAndAccept()
        }
        clock.move(clock.now().uptimeNanoseconds + routeDuration)
        return DeviceReadinessObservation(selection: selection, value: DeviceReadinessRouteObservation(
            vpnConfigured: configured, vpnConnected: connected, route: .observed(.init(level: .serviceAcknowledged))),
            observedAt: observedAt, expiresAt: .init(uptimeNanoseconds: 20_000_000_000))
    }

    func authenticate(_ selection: DeviceReadinessSelection) throws -> DeviceReadinessObservation<DeviceReadinessSession> {
        events.append("authenticate")
        guard auth != .tcpOnly else {
            let context = selection.context
            throw Failure(classification: .init(domain: .transport, code: .transportFailure, phase: .acquiring,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        let record = try XCTUnwrap(selection.pairingRecord)
        let peer = if auth == .wrongPeer {
            try PairingPeerBinding(deviceID: record.peer.deviceID, protocolKind: record.peer.protocolKind,
                liveIdentifier: record.peer.liveIdentifier, publicKeyFingerprint: .init(digest: SHA256Digest(bytes: Data(repeating: 19, count: 32))))
        } else {
            record.peer
        }
        let identity = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: "iPhone16,1",
            operatingSystemBuild: "fixture-build", evidence: .init(level: .cryptographicallyVerified))
        return try sample(DeviceReadinessSession(id: UUID(), pairing: record.identity, identity: identity, deviceFamily: deviceFamily),
                          selection: selection, lifetime: sessionLifetime)
    }

    func qualify(_ request: CapabilityRequest) throws -> CapabilitySnapshot {
        events.append("qualify")
        let now = clock.now()
        return try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key, status: qualification,
            generations: request.context.generations, observedAt: now, expiresAt: now.advanced(byNanoseconds: 1_000_000_000))
    }

    func service(_ request: CapabilityRequest, _ session: DeviceReadinessSession, _ selection: DeviceReadinessSelection) throws
        -> DeviceReadinessObservation<DeviceReadinessServiceObservation> {
        events.append("service")
        let service = serviceState == .wrongService ? DeviceServiceID("com.apple.afc") : request.key.service
        let observation = DeviceReadinessServiceObservation(sessionID: serviceState == .wrongSession ? UUID() : session.id,
            generation: .init(serviceID: service, generation: .init(rawValue: 1)),
            state: serviceState == .missing ? .unavailable(.unavailable) : .observed(.init(level: .independentlyObserved)))
        return try sample(observation, selection: selection)
    }

    func prerequisites(_ request: ReadinessRequest, _ selection: DeviceReadinessSelection) throws
        -> DeviceReadinessObservation<ReadinessFactState> {
        events.append("prerequisites")
        guard request.context == selection.context else { throw ReadinessFixtureError.fixture }
        clock.move(clock.now().uptimeNanoseconds + plannerDuration)
        return try sample(planState, selection: selection)
    }

    private func sample<T: Sendable>(_ value: T, selection: DeviceReadinessSelection, lifetime: UInt64 = 1_000_000_000)
        throws -> DeviceReadinessObservation<T> {
        let observed = clock.now()
        return .init(selection: selection, value: value, observedAt: observed, expiresAt: try observed.advanced(byNanoseconds: lifetime))
    }
}

/// A real loopback TCP accept with no pairing credentials or authentication service.
private final class ReadinessTCPAcceptor: @unchecked Sendable {
    let endpoint: DeviceEndpoint
    private let listener: Int32
    private var address: sockaddr_in
    private let lock = NSLock()
    private var accepts = 0
    var accepted: Int { lock.withLock { accepts } }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ReadinessFixtureError.fixture }
        do {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, size) }
            }
            guard bound == 0, listen(fd, 1) == 0 else { throw ReadinessFixtureError.fixture }
            let resolved = withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }
            guard resolved == 0 else { throw ReadinessFixtureError.fixture }
            address = local
            endpoint = try DeviceEndpoint(host: "127.0.0.1", port: UInt16(bigEndian: local.sin_port))
            listener = fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    deinit { Darwin.close(listener) }

    func connectAndAccept() throws {
        try lock.withLock {
            let client = socket(AF_INET, SOCK_STREAM, 0)
            guard client >= 0 else { throw ReadinessFixtureError.fixture }
            defer { Darwin.close(client) }
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw ReadinessFixtureError.fixture }
            let accepted = Darwin.accept(listener, nil, nil)
            guard accepted >= 0 else { throw ReadinessFixtureError.fixture }
            Darwin.close(accepted)
            accepts += 1
        }
    }
}
