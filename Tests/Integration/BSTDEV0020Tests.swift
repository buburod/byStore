import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTDEV0020Tests: XCTestCase, @unchecked Sendable {
    func testAutomaticRouteRequiresASelectedExternallyObservedTunnel() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let saved = try await stack.snapshot()
        let initial = try await stack.workflow.review(f.context(), expected: saved.id)
        XCTAssertNil(initial.settings.tunnelOverridePeerAddress)
        XCTAssertEqual(initial.activeConfiguration, saved.id)
        let confirmed = try candidate(initial)
        XCTAssertEqual(confirmed.endpoint.host, "10.7.0.4")
        XCTAssertEqual(confirmed.endpoint.interface, f.tunnel.interface.value)
        XCTAssertFalse(String(reflecting: initial).contains("10.7.0.4"))
        try await stack.workflow.validate(confirmed, in: confirmed.request.owner.context)

        await f.owner.setTunnel(nil)
        let unavailable = try await stack.workflow.review(f.context(), expected: saved.id)
        XCTAssertEqual(unavailable.status, .unavailable)
        let probes = await f.owner.probes
        XCTAssertEqual(probes.count, 1)
    }

    func testAuthorizedOverrideUsesM02CASAndPreservesSavedVersusActiveStateAcrossReopen() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let original = try await stack.snapshot()
        let context = try f.frozen(original.id)
        let change = try f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.9/24"))
        let draft = try await stack.workflow.preview([change], expected: original.id, context: context)
        XCTAssertEqual(draft.validation.affectedOwners, [.deviceConnectivity])
        XCTAssertEqual(draft.validation.effects, [.ownerManaged])
        XCTAssertEqual(draft.validation.transitions, [.drain])
        XCTAssertTrue(draft.requiresExplicitAuthorization)
        await expect(.userRejected) { _ = try await stack.workflow.save(draft) }
        let untouched = try await stack.snapshot()
        XCTAssertEqual(untouched.id, original.id)

        let authorized = try f.authorize(draft)
        let result = try await stack.workflow.save(authorized)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, original.revision.rawValue + 1)
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision)
        let waiting = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(waiting.status, .awaitingActivation)
        XCTAssertEqual(waiting.activeConfiguration, original.id)
        XCTAssertEqual(waiting.settings.tunnelOverridePeerAddress?.value, "10.7.0.9/24")
        await expect(.staleGeneration) { _ = try await stack.workflow.save(authorized) }
        let transitions = await f.owner.events
        XCTAssertEqual(transitions, ["drain", "apply"])
        let probes = await f.owner.probes
        XCTAssertTrue(probes.isEmpty)

        try await stack.store.close()
        let reopened = try await open(f, active: original.id)
        let restored = try await reopened.workflow.review(f.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(restored.status, .awaitingActivation)
        await f.owner.activate(result.savedSnapshot.id, host: "10.7.0.9")
        let validated = try await reopened.workflow.review(f.context(), expected: result.savedSnapshot.id)
        let exact = try candidate(validated)
        XCTAssertEqual(exact.endpoint.host, "10.7.0.9")
        XCTAssertEqual(exact.request.overrideAddress?.cidrPrefixLength, 24)
        XCTAssertEqual(exact.request.tunnel, f.tunnel)
    }

    func testBlankOrRemovedOverrideUsesAutomaticRouteWithoutLosingOtherSettings() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let first = try await stack.snapshot()
        let initial: [SettingChange] = [
            try f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.9")),
            try f.change(M10Settings.remoteServerAddressSettingID, value: SettingValue(string: "192.0.2.19")),
            try f.change(M10Settings.wireGuardServerHostSettingID, value: SettingValue(string: "127.0.0.7")),
            try f.change(M10Settings.wireGuardServerPortSettingID, value: SettingValue(integer: 51_821)),
        ]
        let saved = try await save(initial, first, in: stack, fixture: f)
        let auto = try await save([f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: ""))],
                                  saved.savedSnapshot, in: stack, fixture: f)
        await f.owner.activate(auto.savedSnapshot.id, host: "10.7.0.4")
        let read = try await stack.workflow.review(f.context(), expected: auto.savedSnapshot.id)
        XCTAssertNil(read.settings.tunnelOverridePeerAddress)
        XCTAssertEqual(read.settings.remoteServerAddress?.value, "192.0.2.19")
        XCTAssertEqual(read.settings.effectiveWireGuardServerHost.value, "127.0.0.7")
        XCTAssertEqual(read.settings.effectiveWireGuardServerPort, 51_821)
        XCTAssertEqual(try candidate(read).endpoint.host, "10.7.0.4")
        let cleared = try await save([.reset(try f.identity(M10Settings.tunnelOverridePeerSettingID))],
                                     auto.savedSnapshot, in: stack, fixture: f)
        XCTAssertNil(try cleared.savedSnapshot.setting(SettingID(M10Settings.tunnelOverridePeerSettingID)))
    }

    func testUnchangedExplicitSaveDoesNotDrainOrRestartTheTunnel() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let before = try await stack.snapshot()
        let draft = try await stack.workflow.preview(
            [f.change(M10Settings.acceptIPv6ConnectionSettingID, value: SettingValue(boolean: false))],
            expected: before.id, context: f.frozen(before.id))
        XCTAssertTrue(draft.validation.effectiveChangeIDs.isEmpty)
        XCTAssertTrue(draft.validation.affectedOwners.isEmpty)
        XCTAssertTrue(draft.validation.effects.isEmpty)
        XCTAssertTrue(draft.validation.transitions.isEmpty)
        let result = try await stack.workflow.save(f.authorize(draft))
        XCTAssertEqual(result.status, .saved)
        let events = await f.owner.events
        XCTAssertTrue(events.isEmpty)
    }

    func testDeviceReadRejectsGenerationsFromAnUnrelatedScope() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let before = try await stack.snapshot()
        let request = f.context()
        let mixed = DeviceRequestContext(operation: request.operation, scope: request.scope,
            generations: .init(account: .init(rawValue: 1), team: .init(rawValue: 1),
                               device: request.generations.device, pairing: request.generations.pairing),
            deadline: request.deadline)
        await expect(.invalidInput) { _ = try await stack.workflow.review(mixed, expected: before.id) }
        let probes = await f.owner.probes
        XCTAssertTrue(probes.isEmpty)
    }

    func testWrongScopeMalformedLiteralsAndUnrelatedWritesFailBeforeEffects() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let before = try await stack.snapshot()
        let context = try f.frozen(before.id)
        let foreign = try SettingScope(identity: Scope(installationID: f.scope.installationID, deviceID: .init(rawValue: UUID())))
        try await assertRejected(stack, [f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.5"), scope: foreign)],
                                 expected: before.id, context: context)
        for (setting, host) in [(M10Settings.tunnelOverridePeerSettingID, "private-host-name.local"),
                                (M10Settings.tunnelOverridePeerSettingID, "10.7.0.4/33"),
                                (M10Settings.remoteServerAddressSettingID, "192.0.2.19/24"),
                                (M10Settings.wireGuardServerHostSettingID, "192.0.2.19")] {
            try await assertRejected(stack, [f.change(setting, value: SettingValue(string: host))], expected: before.id, context: context)
        }
        XCTAssertThrowsError(try SettingValue(string: "10.7.0.4\u{0}private-suffix"))
        try await assertRejected(stack, [f.change(M10Settings.useLocalVPNSettingID, value: SettingValue(boolean: false))],
                                 expected: before.id, context: context)
        let readback = try await stack.snapshot()
        XCTAssertEqual(readback.id, before.id)
        let transitions = await f.owner.events
        XCTAssertTrue(transitions.isEmpty)
    }

    func testIPv6RequiresBothM02AdmissionAndQualifiedTunnelInterface() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let before = try await stack.snapshot()
        let override = try f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "2001:DB8::9/64"))
        try await assertRejected(stack, [override], expected: before.id, context: f.frozen(before.id))
        let enabled = try f.change(M10Settings.acceptIPv6ConnectionSettingID, value: SettingValue(boolean: true))
        let outcome = try await save([enabled, override], before, in: stack, fixture: f)
        await f.owner.activate(outcome.savedSnapshot.id, host: "2001:db8::9")
        await expect(.unavailable) { _ = try await stack.workflow.review(f.context(), expected: outcome.savedSnapshot.id) }
        let probes = await f.owner.probes
        XCTAssertTrue(probes.isEmpty)
        let qualified = LocalRouteTunnel(id: f.tunnel.id, provider: .wireGuardWiFi, interface: f.tunnel.interface, ipv6Qualified: true)
        await f.owner.setTunnel(qualified)
        let view = try await stack.workflow.review(f.context(), expected: outcome.savedSnapshot.id)
        let ready = try candidate(view)
        XCTAssertEqual(ready.endpoint.host, "2001:db8::9")
        XCTAssertEqual(ready.endpoint.interface, "utun4")
        XCTAssertEqual(view.settings.tunnelOverridePeerAddress?.value, "2001:db8::9/64")
        let disabling = try f.change(M10Settings.acceptIPv6ConnectionSettingID, value: SettingValue(boolean: false))
        try await assertRejected(stack, [disabling], expected: outcome.savedSnapshot.id, context: f.frozen(outcome.savedSnapshot.id))
    }

    func testCompetingTunnelWrongAddressAndTCPOnlyEvidenceFailClosed() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let before = try await stack.snapshot()
        let result = try await save([f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.8"))],
                                    before, in: stack, fixture: f)
        await f.owner.activate(result.savedSnapshot.id, host: "10.7.0.8")
        await f.owner.setProbe(.unrelatedTunnel)
        await expect(.staleGeneration) { _ = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id) }
        await f.owner.setProbe(.wrongInterface)
        await expect(.staleGeneration) { _ = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id) }
        await f.owner.setProbe(.wrongHost)
        await expect(.staleGeneration) { _ = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id) }
        await f.owner.setProbe(.tcpOnly)
        await expect(.unavailable) { _ = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id) }
        await f.owner.setProbe(.mismatchedEvidence)
        await expect(.integrityFailure) { _ = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id) }
        await f.owner.setProbe(.confirmed)
        let verified = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(try candidate(verified).endpoint.host, "10.7.0.8")
    }

    func testNativeRouteFailuresKeepOriginalScopeAndRedactPrivateDetails() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let snapshot = try await stack.snapshot()
        let context = f.context()
        await f.owner.setProbe(.rawFailure)
        do {
            _ = try await stack.workflow.review(context, expected: snapshot.id)
            XCTFail("Expected typed route failure")
        } catch {
            let failure = try XCTUnwrap(error as? Failure)
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.scope, context.scope)
            XCTAssertEqual(failure.operationID, context.operation.operationID)
            XCTAssertEqual(failure.attemptID, context.operation.attemptID)
            XCTAssertFalse(String(describing: failure).contains("private-route-backend"))
            XCTAssertFalse(String(reflecting: failure).contains("private-route-backend"))
        }
        let installed = try await stack.snapshot()
        XCTAssertEqual(installed.id, snapshot.id)
    }

    func testObservationLifetimeCannotExtendTheRequestAndLongerNativeExpiryIsClamped() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let snapshot = try await stack.snapshot()
        await f.owner.setProbe(.longLifetime)
        let context = f.context(deadline: 80)
        let report = try await stack.workflow.review(context, expected: snapshot.id)
        let exact = try candidate(report)
        XCTAssertEqual(exact.expiresAt, context.deadline.instant)
        f.clock.move(80)
        await expect(.deadlineExceeded) { try await stack.workflow.validate(exact, in: context) }
    }

    func testSavedConfigurationChangingDuringOwnerReadRejectsLateCandidate() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let snapshot = try await stack.snapshot()
        let context = f.context()
        await f.owner.pauseOwnerRead(number: 2)
        let task = Task { try await stack.workflow.review(context, expected: snapshot.id) }
        await f.owner.waitForPause()
        let plan = try await stack.workflow.preview([f.change(M10Settings.tunnelOverridePeerSettingID,
            value: SettingValue(string: "10.7.0.8"))], expected: snapshot.id, context: f.frozen(snapshot.id))
        _ = try await stack.workflow.save(f.authorize(plan))
        await f.owner.resume()
        await expect(.staleGeneration) { _ = try await task.value }
    }

    func testChangingTunnelCancellationAndDeadlineDuringProbePreventDelivery() async throws {
        for failure in [FailureCode.staleGeneration, .cancelled, .deadlineExceeded] {
            let f = try fixture()
            let stack = try await open(f)
            let saved = try await stack.snapshot()
            let ctx = f.context()
            await f.owner.pauseProbe()
            let task = Task { try await stack.workflow.review(ctx, expected: saved.id) }
            await f.owner.waitForPause()
            switch failure {
            case .staleGeneration:
                await f.owner.setTunnel(LocalRouteTunnel(id: UUID(), provider: f.tunnel.provider,
                    interface: f.tunnel.interface, ipv6Qualified: true))
            case .cancelled: task.cancel()
            default: f.clock.move(ctx.deadline.instant.uptimeNanoseconds)
            }
            await f.owner.resume()
            await expect(failure) { _ = try await task.value }
        }
    }

    func testStorageFailureAndUnknownApplyPreserveLastGoodRoute() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let last = try await stack.snapshot()
        let change = try f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.9"))
        let plan = try await stack.workflow.preview([change], expected: last.id, context: f.frozen(last.id))
        let authorized = try f.authorize(plan)
        await stack.store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await stack.workflow.save(authorized)
            XCTFail("Expected failure before persistence")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let rolledBack = try await stack.snapshot()
        XCTAssertEqual(rolledBack.id, last.id)
        let before = await f.owner.events
        XCTAssertTrue(before.isEmpty)
        await f.owner.failApply()
        let result = try await stack.workflow.save(authorized)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertNil(result.activeRevision)
        let unknownRoute = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(unknownRoute.activeConfiguration, last.id)
        XCTAssertEqual(unknownRoute.status, .awaitingActivation)
        await expect(.staleGeneration) { _ = try await stack.workflow.save(authorized) }
        let events = await f.owner.events
        XCTAssertEqual(events, ["drain", "apply"])
    }

    func testSessionChoicesAreExplicitAndNeverWriteConfiguration() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let baseline = try await stack.snapshot()
        let ctx = f.context()
        let listener = try M10WirelessPairingSessionOptions(selectedServerInterfaceID: f.tunnel.interface,
                                                             activeServerInterfaceIDs: [f.tunnel.interface])
        let target = try await stack.workflow.pairingTarget(listener, context: ctx, expected: baseline.id)
        guard case .listener(let selected) = target else { return XCTFail("Expected exact listener path") }
        XCTAssertEqual(selected, f.tunnel.interface)
        let other = try M10ServerInterfaceID("utun9")
        let foreign = try M10WirelessPairingSessionOptions(selectedServerInterfaceID: other, activeServerInterfaceIDs: [other])
        await expect(.staleGeneration) { _ = try await stack.workflow.pairingTarget(foreign, context: ctx, expected: baseline.id) }

        let discovered = try M10WirelessPairingSessionOptions(dialogMode: .client, selectedEndpointOption: .discovered)
        await expect(.staleGeneration) { _ = try await stack.workflow.pairingTarget(discovered, context: ctx, expected: baseline.id) }
        let supplied = try DeviceCandidate(id: UUID(), displayName: "private-pairing-peer",
            endpoint: DeviceEndpoint(host: "10.7.0.5", port: 49_012, interface: f.tunnel.interface.value),
            route: .localNetwork, protocols: [.remotePairing])
        await f.owner.setDiscovery(supplied)
        let wireless = try await stack.workflow.pairingTarget(discovered, discovery: supplied, context: ctx, expected: baseline.id)
        guard case .client(let chosen, .discovered) = wireless else { return XCTFail("Expected exact discovered option") }
        XCTAssertEqual(chosen, supplied.endpoint)
        let fallback = try M10WirelessPairingSessionOptions(dialogMode: .client, selectedEndpointOption: .configuredFallback)
        let configured = try await stack.workflow.pairingTarget(fallback, discovery: supplied, context: ctx, expected: baseline.id)
        guard case .client(let endpoint, .configuredFallback) = configured else { return XCTFail("Expected configured local option") }
        XCTAssertEqual(endpoint.host, "10.7.0.4")
        XCTAssertEqual(endpoint.port, 49_152)
        let saved = try await stack.snapshot()
        XCTAssertEqual(saved.id, baseline.id)
        XCTAssertTrue(saved.settings.isEmpty)
        let effects = await f.owner.events
        XCTAssertTrue(effects.isEmpty)
    }

    func testRemoteModePreservesLocalOverrideAsSavedConfiguration() async throws {
        let f = try fixture()
        let stack = try await open(f)
        let baseline = try await stack.snapshot()
        let draft = try ConfigDraft(scope: f.settingScope, baseSnapshotID: baseline.id, context: f.frozen(baseline.id),
            changes: [f.change(M10Settings.useLocalVPNSettingID, value: SettingValue(boolean: false)),
                      f.change(M10Settings.tunnelOverridePeerSettingID, value: SettingValue(string: "10.7.0.9"))])
        let existingModeEditor = try await stack.configuration.preview(draft, expectedRevision: baseline.revision.rawValue)
        let result = try await stack.configuration.apply(f.authorize(existingModeEditor))
        await f.owner.activate(result.savedSnapshot.id, host: "10.7.0.4")
        let remote = try await stack.workflow.review(f.context(), expected: result.savedSnapshot.id)
        XCTAssertEqual(remote.status, .remoteMode)
        XCTAssertEqual(remote.settings.tunnelOverridePeerAddress?.value, "10.7.0.9")
        let probes = await f.owner.probes
        XCTAssertTrue(probes.isEmpty)
    }

    private func candidate(_ review: LocalRouteReview) throws -> LocalRouteCandidate {
        guard case .candidate(let candidate) = review.status else { throw LocalRouteTestError.fixture }
        return candidate
    }

    private func save(_ changes: [SettingChange], _ base: ConfigSnapshot, in stack: LocalRouteTestStack,
                      fixture: LocalRouteFixture) async throws -> ConfigurationPlanApplyResult {
        let plan = try await stack.workflow.preview(changes, expected: base.id, context: fixture.frozen(base.id))
        return try await stack.workflow.save(fixture.authorize(plan))
    }

    private func assertRejected(_ stack: LocalRouteTestStack, _ changes: [SettingChange],
                                expected: ConfigSnapshotID, context: FrozenContext) async throws {
        await expect(.invalidInput) { _ = try await stack.workflow.preview(changes, expected: expected, context: context) }
    }

    private func fixture() throws -> LocalRouteFixture {
        let value = try LocalRouteFixture()
        addTeardownBlock { try FileManager.default.removeItem(at: value.root) }
        return value
    }

    private func open(_ fixture: LocalRouteFixture, active: ConfigSnapshotID? = nil) async throws -> LocalRouteTestStack {
        let stack = try await fixture.open(active: active)
        addTeardownBlock { try await stack.store.close() }
        return stack
    }

    private func expect(_ expected: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected typed route failure", file: file, line: line)
        } catch let error as Failure {
            XCTAssertEqual(error.code, expected, file: file, line: line)
            for view in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(view.contains("private-"), file: file, line: line)
                XCTAssertFalse(view.contains("10.7.0."), file: file, line: line)
            }
        } catch {
            XCTFail("Expected redacted Failure", file: file, line: line)
        }
    }
}

private struct LocalRouteTestStack: Sendable {
    let store: PrivateStore
    let configuration: ConfigurationService
    let workflow: LocalRouteOverride
    let scope: SettingScope
    func snapshot() async throws -> ConfigSnapshot { try await configuration.snapshot(scope) }
}

private struct LocalRouteFixture: Sendable {
    let root: URL
    let scope: Scope
    let settingScope: SettingScope
    let schema: StoreSchema
    let clock = LocalRouteTestClock()
    let wall = LocalRouteTestWall()
    let generations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 1))
    let owner: LocalRouteTestOwner
    let tunnel: LocalRouteTunnel

    init() throws {
        let temp = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = temp.appendingPathComponent("BSTDEV0020-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: .init(rawValue: UUID()))
        settingScope = try SettingScope(identity: scope)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.deviceLifecycleWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        tunnel = try LocalRouteTunnel(id: UUID(), provider: .localDevVPN, interface: M10ServerInterfaceID("utun4"), ipv6Qualified: false)
        owner = LocalRouteTestOwner(clock: clock, tunnel: tunnel)
    }

    func open(active: ConfigSnapshotID?) async throws -> LocalRouteTestStack {
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw LocalRouteTestError.fixture }
        let settingSchema = try M10Settings.configurationSchema()
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: clock)
        let repository = ConfigurationRepository(store: store, schema: schema, settingSchema: settingSchema,
            currentGenerations: { _ in generations }, clock: clock, generationFence: fence)
        let configuration = try ConfigurationService(repository: repository, schema: settingSchema,
            ownerPorts: [.init(owner: .deviceConnectivity, port: owner)], clock: wall)
        let current = try await configuration.snapshot(settingScope)
        await owner.activate(active ?? current.id, host: "10.7.0.4")
        let owner = self.owner
        let workflow = LocalRouteOverride(configuration: configuration, clock: clock, wall: wall,
            readOwner: { await owner.current($0) }, probe: { try await owner.probe($0) },
            validateDiscovery: { try await owner.validate($0, context: $1) })
        return LocalRouteTestStack(store: store, configuration: configuration, workflow: workflow, scope: settingScope)
    }

    func context(deadline: UInt64 = 100) -> DeviceRequestContext {
        .init(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
              scope: scope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: deadline)))
    }

    func identity(_ raw: String, scope: SettingScope? = nil) throws -> SettingIdentity {
        .init(id: try SettingID(raw), scope: scope ?? settingScope)
    }

    func change(_ raw: String, value: SettingValue, scope: SettingScope? = nil) throws -> SettingChange {
        .set(value, for: try identity(raw, scope: scope))
    }

    func frozen(_ expected: ConfigSnapshotID) throws -> FrozenContext {
        try FrozenContext(operationID: .init(rawValue: UUID()), scope: scope, configurationRevision: expected.revision,
            generations: generations, deadline: .init(instant: wall.now().addingTimeInterval(30)), interactionPolicy: .foreground)
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let context = plan.validation.context
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: context.operationID,
            attemptID: .init(rawValue: UUID()), generations: context.generations, deadline: .init(instant: .init(uptimeNanoseconds: 100)),
            choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: decision.operationID, attemptID: decision.attemptID,
                                    generations: decision.generations, choice: .approve)
        let current = DecisionValidationContext(operationID: decision.operationID, attemptID: decision.attemptID,
                                                generations: decision.generations)
        let auth = try ConfigurationChangeAuthorization(plan: plan, request: decision, answer: answer,
            validationContext: current, at: clock.now(), expiresAt: wall.now().addingTimeInterval(20))
        return try plan.authorizing(auth, at: wall.now())
    }
}

private enum LocalRouteTestError: Error { case fixture }

private struct LocalRouteTestWall: ConfigurationWorkflowClock {
    func now() -> Date { Date(timeIntervalSince1970: 1_800_000_000) }
}

private final class LocalRouteTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor LocalRouteTestOwner: ConfigurationOwnerTransitionPort {
    enum Probe { case confirmed, unrelatedTunnel, wrongInterface, tcpOnly, wrongHost, mismatchedEvidence, longLifetime, rawFailure }
    private let clock: LocalRouteTestClock
    private var active: ConfigSnapshotID?
    private var tunnel: LocalRouteTunnel?
    private var routeGeneration: UInt64 = 1
    private var host = "10.7.0.4"
    private var mode: Probe = .confirmed
    private var discovery: DeviceCandidate?
    private var applyFault = false
    private var holdProbe = false
    private var holdRead: Int?
    private var reads = 0
    private var reached: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?
    private(set) var probes: [LocalRouteProbeRequest] = []
    private(set) var events: [String] = []

    init(clock: LocalRouteTestClock, tunnel: LocalRouteTunnel) {
        self.clock = clock
        self.tunnel = tunnel
    }

    func activate(_ id: ConfigSnapshotID, host: String) {
        active = id
        self.host = host
        routeGeneration += 1
    }

    func setTunnel(_ tunnel: LocalRouteTunnel?) {
        self.tunnel = tunnel
        routeGeneration += 1
    }

    func setProbe(_ mode: Probe) { self.mode = mode }
    func setDiscovery(_ candidate: DeviceCandidate) { discovery = candidate }
    func failApply() { applyFault = true }
    func pauseProbe() { holdProbe = true }
    func pauseOwnerRead(number: Int) { holdRead = number }
    func waitForPause() async {
        guard paused == nil else { return }
        await withCheckedContinuation { reached = $0 }
    }
    func resume() {
        paused?.resume()
        paused = nil
    }
    private func gate() async {
        await withCheckedContinuation {
            paused = $0
            reached?.resume()
            reached = nil
        }
    }

    func current(_ context: DeviceRequestContext) async -> LocalRouteOwnerView {
        reads += 1
        if reads == holdRead { await gate() }
        return .init(context: context, activeConfiguration: active, routeGeneration: .init(rawValue: routeGeneration), tunnel: tunnel)
    }

    func probe(_ request: LocalRouteProbeRequest) async throws -> LocalRouteProbeObservation {
        probes.append(request)
        if holdProbe {
            holdProbe = false
            await gate()
        }
        if mode == .rawFailure { throw NSError(domain: "private-route-backend", code: 4) }
        let selected = request.tunnel
        let observed = mode == .unrelatedTunnel
            ? LocalRouteTunnel(id: UUID(), provider: selected.provider, interface: selected.interface, ipv6Qualified: selected.ipv6Qualified)
            : selected
        let port: UInt16 = request.purpose == .wirelessPairing ? 49_152 : 62_078
        let endpoint = try DeviceEndpoint(host: mode == .wrongHost ? "10.7.0.2" : host, port: port,
                                          interface: mode == .wrongInterface ? "utun8" : selected.interface.value)
        let proof: RedactedEvidence
        if mode == .mismatchedEvidence {
            proof = try .init(level: .independentlyObserved, expectedDigest: SHA256Digest(bytes: Data(repeating: 1, count: 32)),
                              actualDigest: SHA256Digest(bytes: Data(repeating: 2, count: 32)))
        } else {
            proof = .init(level: mode == .tcpOnly ? .serviceAcknowledged : .independentlyObserved)
        }
        return .init(request: request, observedTunnel: observed, endpoint: endpoint, evidence: proof, observedAt: clock.now(),
                     expiresAt: .init(uptimeNanoseconds: mode == .longLifetime ? 180 : 90))
    }

    func validate(_ candidate: DeviceCandidate, context: DeviceRequestContext) throws {
        guard discovery == candidate else {
            throw Failure(classification: .init(domain: .device, code: .staleGeneration, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
    }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { events.append("drain") }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        events.append("apply")
        if applyFault { throw NSError(domain: "private-unknown-apply", code: 4) }
    }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { events.append("restart") }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        events.append("reprobe")
        throw LocalRouteTestError.fixture
    }
}
