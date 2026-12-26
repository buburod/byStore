import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0024Tests: XCTestCase {
    func testGuidedSetupSuppliesLocalPeerFieldsAndBindsTheSelectedPublicKeys() async throws {
        let fixture = try WireGuardFixture(host: "127.0.0.2", port: 61973)
        let proxy = try fixture.proxyIdentity()
        let clientKey = Self.publicKey(19)
        let workflow = fixture.makeWorkflow(start: { admission in
            XCTAssertEqual(admission.guidedPeer?.wireGuardPublicKey.base64, clientKey)
            XCTAssertEqual(admission.guidedPeer?.proxy, proxy)
            await fixture.trace.add(.start)
            return WireGuardFixture.id(18)
        }, readProxyIdentity: { _ in proxy })
        let guide = try await workflow.prepareGuidedSetup(wireGuardPublicKey: clientKey, in: fixture.context,
                                                         expected: fixture.snapshot.id)
        XCTAssertEqual(guide.proxyPublicKey, proxy.publicKey)
        XCTAssertEqual(guide.endpoint, try DeviceEndpoint(host: "127.0.0.2", port: 61973))
        XCTAssertEqual(guide.interfaceAddress, "10.7.0.10/24")
        XCTAssertEqual(guide.allowedIP, "10.7.0.1/32")
        for value in [clientKey, proxy.publicKey.base64, "127.0.0.2"] {
            XCTAssertFalse(String(reflecting: guide).contains(value))
        }
        let beforeStart = await fixture.trace.events
        XCTAssertEqual(beforeStart, [])
        guard case .listening(let activation) = try await workflow.start(guide) else {
            return XCTFail("Expected locally bound reflector")
        }
        try await workflow.stop(activation)
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [.start, .stop])
    }

    func testGuidedSetupRejectsConfigFilesAndInvalidPublicKeyInput() async throws {
        let fixture = try WireGuardFixture()
        let proxy = try fixture.proxyIdentity()
        let workflow = fixture.makeWorkflow(readProxyIdentity: { _ in proxy })
        for invalid in ["", Self.publicKey(0), Self.publicKey(5) + "\n", String(repeating: "A", count: 8_192),
                        "[Interface]\nPrivateKey = \(WireGuardFixture.privateSentinel)", proxy.publicKey.base64] {
            await expect(.invalidInput, fixture) {
                try await workflow.prepareGuidedSetup(wireGuardPublicKey: invalid, in: fixture.context,
                                                      expected: fixture.snapshot.id)
            }
        }
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [])
    }

    func testGuidedSetupRequiresCurrentLocalWiFiAndInstallationKey() async throws {
        let cellular = try WireGuardFixture(network: .cellular)
        let proxy = try cellular.proxyIdentity()
        await expect(.unavailable, cellular) {
            try await cellular.makeWorkflow(readProxyIdentity: { _ in proxy })
                .prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: cellular.context, expected: cellular.snapshot.id)
        }
        let fixture = try WireGuardFixture()
        let foreign = try fixture.proxyIdentity(installation: .init(rawValue: WireGuardFixture.id(44)))
        await expect(.staleGeneration, fixture) {
            try await fixture.makeWorkflow(readProxyIdentity: { _ in foreign })
                .prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: fixture.context, expected: fixture.snapshot.id)
        }
        await expect(.unavailable, fixture) {
            try await fixture.workflow.prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: fixture.context,
                                                         expected: fixture.snapshot.id)
        }
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [])
    }

    func testGuidedSetupCannotAuthorizeAForeignWorkflowOrRotatedKey() async throws {
        let fixture = try WireGuardFixture()
        let credentials = WireGuardIdentityTestStore(try fixture.proxyIdentity())
        let workflow = fixture.makeWorkflow(readProxyIdentity: { _ in await credentials.current })
        let guide = try await workflow.prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: fixture.context,
                                                         expected: fixture.snapshot.id)
        let other = fixture.makeWorkflow(readProxyIdentity: { _ in await credentials.current })
        await expect(.staleGeneration, fixture) { try await other.start(guide) }
        await credentials.update(try fixture.proxyIdentity(generation: 2))
        await expect(.staleGeneration, fixture) { try await workflow.start(guide) }
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [])
    }

    func testGuidedSetupKeyReplacementDuringBindDrainsExactWorker() async throws {
        let fixture = try WireGuardFixture()
        let credentials = WireGuardIdentityTestStore(try fixture.proxyIdentity())
        let replacement = try fixture.proxyIdentity(generation: 2)
        let workflow = fixture.makeWorkflow(start: { _ in
            await fixture.trace.add(.start)
            await credentials.update(replacement)
            return WireGuardFixture.id(18)
        }, readProxyIdentity: { _ in await credentials.current })
        let guide = try await workflow.prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: fixture.context,
                                                         expected: fixture.snapshot.id)
        await expect(.staleGeneration, fixture) { try await workflow.start(guide) }
        let calls = await fixture.trace.events
        let stopped = await fixture.trace.stopped
        XCTAssertEqual(calls, [.start, .stop])
        XCTAssertEqual(stopped, [WireGuardFixture.id(18)])
    }

    func testCancelledPublicIdentityReadCannotDeliverSetup() async throws {
        let fixture = try WireGuardFixture()
        let proxy = try fixture.proxyIdentity()
        let gate = WireGuardTestGate()
        let workflow = fixture.makeWorkflow(readProxyIdentity: { _ in
            await gate.park()
            return proxy
        })
        let task = Task {
            try await workflow.prepareGuidedSetup(wireGuardPublicKey: Self.publicKey(19), in: fixture.context,
                                                  expected: fixture.snapshot.id)
        }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled, fixture) { try await task.value }
    }

    func testDefaultOffAndPresentationVisibilityCannotStartAWorker() async throws {
        for visible in [false, true] {
            let fixture = try WireGuardFixture(enabled: nil, visible: visible)
            await expect(.unavailable, fixture) { try await fixture.start() }
            let calls = await fixture.trace.events
            XCTAssertEqual(calls, [])
        }
    }

    func testSelectedRevisionUsesCanonicalDefaultAndExplicitLoopbackEndpoint() async throws {
        for override in [false, true] {
            let fixture = try WireGuardFixture(host: override ? "127.0.0.2" : nil, port: override ? 61973 : nil)
            let workflow = fixture.workflow
            let result = try await workflow.start(in: fixture.context, expected: fixture.snapshot.id)
            guard case .listening(let activation) = result else { return XCTFail("Expected bounded local listener") }
            XCTAssertEqual(activation.admission.context, fixture.context)
            XCTAssertEqual(activation.admission.route, fixture.observation.route)
            XCTAssertEqual(activation.admission.settings.revision, fixture.snapshot.revision)
            XCTAssertEqual(activation.admission.settings.effectiveWireGuardServerHost.value,
                           override ? "127.0.0.2" : "127.0.0.1")
            XCTAssertEqual(activation.admission.settings.effectiveWireGuardServerPort, override ? 61973 : 51820)
            XCTAssertFalse(String(reflecting: activation).contains(fixture.context.scope.installationID.rawValue.uuidString))

            try await workflow.stop(activation)
            let calls = await fixture.trace.events
            XCTAssertEqual(calls, [.start, .stop])
        }
    }

    func testIPv6AndNonLoopbackStayUnsupportedEvenWhenOptedIn() async throws {
        for host in ["::1", "192.0.2.31"] {
            let fixture = try WireGuardFixture(host: host)
            await expect(.invalidInput, fixture) { try await fixture.start() }
            let calls = await fixture.trace.events
            XCTAssertEqual(calls, [])
        }
    }

    func testRemoteCellularAndCompetingTunnelCannotBorrowAWorker() async throws {
        let routes: [(Bool, ExternalLocaldevvpnSetup.Network, ExternalLocaldevvpnSetup.CompetingTunnel, LocalRouteTunnel.Provider?)] = [
            (false, .wiFi, .noneObserved, nil),
            (true, .cellular, .noneObserved, nil),
            (true, .otherOrUnobserved, .noneObserved, nil),
            (true, .wiFi, .detected, .wireGuardWiFi),
            (true, .wiFi, .unobserved, nil),
            (true, .wiFi, .noneObserved, .localDevVPN)
        ]
        for (local, network, competing, tunnel) in routes {
            let fixture = try WireGuardFixture(local: local, network: network, competing: competing, tunnel: tunnel)
            await expect(.unavailable, fixture) { try await fixture.start() }
            let calls = await fixture.trace.events
            XCTAssertEqual(calls, [])
        }

        let fixture = try WireGuardFixture(competing: .unobserved, tunnel: .wireGuardWiFi)
        let workflow = fixture.workflow
        guard case .listening(let activation) = try await workflow.start(in: fixture.context, expected: fixture.snapshot.id)
        else { return XCTFail("The exact authorized WireGuard route should remain eligible") }
        try await workflow.stop(activation)
    }

    func testStaleRevisionForeignScopeAndUnactivatedSavedRevisionCannotBind() async throws {
        let fixture = try WireGuardFixture()
        let stale = ConfigSnapshotID(scope: fixture.snapshot.id.scope, schemaVersion: fixture.snapshot.schemaVersion,
                                     revision: .init(rawValue: 1))
        let foreign = try Scope(installationID: .init(rawValue: WireGuardFixture.id(15)), deviceID: fixture.context.scope.deviceID)
        let wrong = ConfigSnapshotID(scope: foreign, schemaVersion: fixture.snapshot.schemaVersion,
                                     revision: fixture.snapshot.revision)
        await expect(.staleGeneration, fixture) { try await fixture.start(expected: stale) }
        await expect(.staleGeneration, fixture) { try await fixture.start(expected: wrong) }
        await fixture.trace.replace(fixture.observe(active: stale))
        await expect(.staleGeneration, fixture) { try await fixture.start() }
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [])
    }

    func testChangedGenerationsAfterBindDrainOriginalWorker() async throws {
        let fixture = try WireGuardFixture()
        let moved = fixture.observe(context: DeviceRequestContext(operation: fixture.context.operation,
            scope: fixture.context.scope, generations: .init(device: .init(rawValue: 2), pairing: .init(rawValue: 1)),
            deadline: fixture.context.deadline), generation: 2)
        let workflow = fixture.makeWorkflow(start: { _ in
            await fixture.trace.add(.start)
            await fixture.trace.replace(moved)
            return WireGuardFixture.id(16)
        })
        await expect(.staleGeneration, fixture) {
            try await workflow.start(in: fixture.context, expected: fixture.snapshot.id)
        }
        let calls = await fixture.trace.events
        let stopped = await fixture.trace.stopped
        XCTAssertEqual(calls, [.start, .stop])
        XCTAssertEqual(stopped, [WireGuardFixture.id(16)])
    }

    func testForeignWorkerCannotStopAndOriginalStillDrainsAfterExpiry() async throws {
        let fixture = try WireGuardFixture()
        let workflow = fixture.workflow
        let result = try await workflow.start(in: fixture.context, expected: fixture.snapshot.id)
        guard case .listening(let activation) = result else { return XCTFail("Expected a listening session") }
        let other = fixture.workflow
        do {
            try await other.stop(activation)
            XCTFail("A different owner stopped the worker")
        } catch {
            assertFailure(error, code: .staleGeneration, fixture: fixture)
        }
        fixture.clock.set(100)
        try await workflow.stop(activation)
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [.start, .stop])
    }

    func testCancellationAfterBindAndBeforeDeliveryDrainsWorker() async throws {
        let fixture = try WireGuardFixture()
        let gate = WireGuardTestGate()
        let workflow = fixture.makeWorkflow(start: { _ in
            await fixture.trace.add(.start)
            await gate.park()
            return WireGuardFixture.id(17)
        })
        let task = Task { try await workflow.start(in: fixture.context, expected: fixture.snapshot.id) }
        await gate.wait()
        task.cancel()
        await gate.release()
        await expect(.cancelled, fixture) { try await task.value }
        let calls = await fixture.trace.events
        let stopped = await fixture.trace.stopped
        XCTAssertEqual(calls, [.start, .stop])
        XCTAssertEqual(stopped, [WireGuardFixture.id(17)])
    }

    func testExpiredAndStorageRejectedReadsCannotScheduleNewWork() async throws {
        let expired = try WireGuardFixture()
        expired.clock.set(100)
        await expect(.deadlineExceeded, expired) { try await expired.start() }

        let unavailable = try WireGuardFixture(readFails: true)
        await expect(.persistenceFailure, unavailable) { try await unavailable.start() }
        let expiredCalls = await expired.trace.events
        let unavailableCalls = await unavailable.trace.events
        XCTAssertEqual(expiredCalls, [])
        XCTAssertEqual(unavailableCalls, [])
    }

    func testDeviceScopedStorageFailureSurvivesAccountBoundRequest() async throws {
        let fixture = try WireGuardFixture(readFails: true, accountBound: true)
        await expect(.persistenceFailure, fixture) { try await fixture.start() }
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [])
    }

    func testUnverifiedCleanupPreservesBothErrorsAndOriginalOperation() async throws {
        let fixture = try WireGuardFixture()
        let workflow = fixture.makeWorkflow(start: { _ in
            await fixture.trace.add(.start)
            fixture.clock.set(100)
            return WireGuardFixture.id(17)
        }, stop: { _ in
            await fixture.trace.add(.stop)
            throw NSError(domain: WireGuardFixture.privateSentinel, code: 9)
        })
        let result = try await workflow.start(in: fixture.context, expected: fixture.snapshot.id)
        guard case .cleanupUnverified(let work, let primary, let cleanup) = result else {
            return XCTFail("Cleanup failure requires original scope for reconciliation")
        }
        XCTAssertEqual(work.admission.context, fixture.context)
        assertFailure(primary, code: .deadlineExceeded, fixture: fixture)
        assertFailure(cleanup, code: .unavailable, fixture: fixture)
        XCTAssertFalse(String(reflecting: result).contains(WireGuardFixture.privateSentinel))
        let calls = await fixture.trace.events
        XCTAssertEqual(calls, [.start, .stop])
    }

    private static func publicKey(_ value: UInt8) -> String {
        Data(repeating: value, count: 32).base64EncodedString()
    }

    private func expect<Value>(_ code: FailureCode, _ fixture: WireGuardFixture,
                               _ body: () async throws -> Value) async {
        do {
            _ = try await body()
            XCTFail("Expected \(code)")
        } catch {
            assertFailure(error, code: code, fixture: fixture)
        }
    }

    private func assertFailure(_ value: any Error, code: FailureCode, fixture: WireGuardFixture) {
        let failure = value as? Failure
        XCTAssertEqual(failure?.code, code)
        XCTAssertEqual(failure?.operationID, fixture.context.operation.operationID)
        XCTAssertEqual(failure?.attemptID, fixture.context.operation.attemptID)
        XCTAssertEqual(failure?.scope, fixture.context.scope)
        for diagnostic in [String(describing: value), String(reflecting: value)] {
            XCTAssertFalse(diagnostic.contains(WireGuardFixture.privateSentinel))
            XCTAssertFalse(diagnostic.contains(fixture.context.scope.installationID.rawValue.uuidString))
        }
    }
}

private struct WireGuardFixture: Sendable {
    static let privateSentinel = "private-WireGuard-synthetic-fixture"

    let context: DeviceRequestContext
    let snapshot: ConfigSnapshot
    let observation: ExternalLocaldevvpnSetup.OwnerObservation
    let clock = WireGuardTestClock()
    let trace: WireGuardTrace
    let readFails: Bool

    init(enabled: Bool? = true, visible: Bool = false, host: String? = nil, port: UInt16? = nil, local: Bool = true,
         network: ExternalLocaldevvpnSetup.Network = .wiFi,
         competing: ExternalLocaldevvpnSetup.CompetingTunnel = .noneObserved,
         tunnel: LocalRouteTunnel.Provider? = nil, readFails: Bool = false, accountBound: Bool = false) throws {
        let scope = try Scope(installationID: .init(rawValue: Self.id(1)), deviceID: .init(rawValue: Self.id(2)))
        let settingScope = try SettingScope(identity: scope)
        let operation = OperationIdentity(operationID: .init(rawValue: Self.id(3)), attemptID: .init(rawValue: Self.id(4)))
        let operationalScope = accountBound
            ? try Scope(installationID: scope.installationID, accountID: .init(rawValue: Self.id(7)), deviceID: scope.deviceID)
            : scope
        context = DeviceRequestContext(operation: operation, scope: operationalScope,
            generations: .init(device: .init(rawValue: 1), pairing: .init(rawValue: 1)),
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))

        var inputs: [(String, SettingValue, ConfigurationModule)] = [
            ("SET-089", SettingValue(boolean: visible), .application),
            (M10Settings.useLocalVPNSettingID, SettingValue(boolean: local), .deviceConnectivity)
        ]
        if let enabled {
            inputs.append((M10Settings.empEnabledSettingID, SettingValue(boolean: enabled), .deviceConnectivity))
        }
        if let host {
            inputs.append((M10Settings.wireGuardServerHostSettingID, try SettingValue(string: host), .deviceConnectivity))
            inputs.append((M10Settings.acceptIPv6ConnectionSettingID, SettingValue(boolean: host.contains(":")), .deviceConnectivity))
        }
        if let port {
            inputs.append((M10Settings.wireGuardServerPortSettingID, SettingValue(integer: Int64(port)), .deviceConnectivity))
        }
        let settings = try inputs.map { id, value, owner in
            ConfigurationSetting(identity: .init(id: try SettingID(id), scope: settingScope), value: value, businessOwner: owner)
        }
        let identity = ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 2))
        snapshot = try ConfigSnapshot(id: identity, scope: settingScope, settings: settings)
        let path = try tunnel.map { LocalRouteTunnel(id: Self.id(5), provider: $0,
                                                     interface: try M10ServerInterfaceID("utun21"), ipv6Qualified: false) }
        observation = .init(route: LocalRouteOwnerView(context: context, activeConfiguration: snapshot.id,
                                                      routeGeneration: .init(rawValue: 1), tunnel: path),
                            localDevVPN: .unavailable, network: network, competingTunnel: competing)
        trace = WireGuardTrace(observation)
        self.readFails = readFails
    }

    var workflow: EmproxyWireguardCompatibility<UUID> { makeWorkflow() }

    func start(expected: ConfigSnapshotID? = nil) async throws -> EmproxyWireguardCompatibility<UUID>.StartOutcome {
        try await workflow.start(in: context, expected: expected ?? snapshot.id)
    }

    func proxyIdentity(installation: InstallationID? = nil, generation: UInt64 = 1) throws
        -> EmproxyWireguardCompatibility<UUID>.ProxyIdentity {
        let publicKey = try XCTUnwrap(EmproxyWireguardCompatibility<UUID>.PublicKey(
            Data(repeating: UInt8(generation), count: 32).base64EncodedString()))
        return .init(installation: installation ?? context.scope.installationID,
                     generation: .init(rawValue: generation), reference: Self.id(41), publicKey: publicKey)
    }

    func makeWorkflow(start: EmproxyWireguardCompatibility<UUID>.Start? = nil,
                      stop: EmproxyWireguardCompatibility<UUID>.Stop? = nil,
                      readProxyIdentity: EmproxyWireguardCompatibility<UUID>.ReadProxyIdentity? = nil)
        -> EmproxyWireguardCompatibility<UUID> {
        .init(configuration: WireGuardReadOnlyConfiguration(snapshot: snapshot, fails: readFails), clock: clock,
              observe: { _ in await trace.observation },
              readProxyIdentity: readProxyIdentity,
              start: start ?? { _ in
                  await trace.add(.start)
                  return Self.id(18)
              }, stop: stop ?? { handle in
                  await trace.stop(handle)
              })
    }

    func observe(context: DeviceRequestContext? = nil, active: ConfigSnapshotID? = nil,
                 generation: UInt64 = 1) -> ExternalLocaldevvpnSetup.OwnerObservation {
        .init(route: LocalRouteOwnerView(context: context ?? self.context, activeConfiguration: active ?? snapshot.id,
                                       routeGeneration: .init(rawValue: generation), tunnel: observation.route.tunnel),
              localDevVPN: observation.localDevVPN, network: observation.network, competingTunnel: observation.competingTunnel)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 24, value))
    }
}

private actor WireGuardIdentityTestStore {
    private(set) var current: EmproxyWireguardCompatibility<UUID>.ProxyIdentity

    init(_ identity: EmproxyWireguardCompatibility<UUID>.ProxyIdentity) { current = identity }
    func update(_ identity: EmproxyWireguardCompatibility<UUID>.ProxyIdentity) { current = identity }
}

private struct WireGuardReadOnlyConfiguration: ConfigurationPort {
    let snapshot: ConfigSnapshot
    let fails: Bool

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard scope == snapshot.scope else { throw rejected }
        if fails {
            throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .observing,
                          retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope.identity)
        }
        return snapshot
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw rejected }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw rejected }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw rejected }

    private var rejected: NSError { NSError(domain: WireGuardFixture.privateSentinel, code: 1) }
}

private actor WireGuardTrace {
    enum Event: Sendable { case start, stop }
    private(set) var observation: ExternalLocaldevvpnSetup.OwnerObservation
    private(set) var events: [Event] = []
    private(set) var stopped: [UUID] = []

    init(_ observation: ExternalLocaldevvpnSetup.OwnerObservation) { self.observation = observation }
    func replace(_ observation: ExternalLocaldevvpnSetup.OwnerObservation) { self.observation = observation }
    func add(_ event: Event) { events.append(event) }
    func stop(_ handle: UUID) {
        events.append(.stop)
        stopped.append(handle)
    }
}

private final class WireGuardTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func set(_ value: UInt64) { lock.withLock { ticks = value } }
}

private actor WireGuardTestGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var parked: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { continuation in
            parked = continuation
            waiting?.resume()
            waiting = nil
        }
    }

    func wait() async {
        if parked != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}
