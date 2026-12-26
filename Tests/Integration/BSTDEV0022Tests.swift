import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDEV0022Tests: XCTestCase {
    func testExplicitPortPrecedesRetainedAndStandardAcrossCanonicalBoundaries() async throws {
        for explicit: UInt16 in [1, 49_152, 65_535] {
            let f = try RPPortFixture(explicit: Int64(explicit))
            let workflow = f.workflow(hint: try f.hint(port: 51_111))
            let result = try await workflow.negotiate()
            XCTAssertEqual(result.attempt.endpoint.port, explicit)
            XCTAssertEqual(result.attempt.source, .explicit)
            let events = await f.trace.values
            XCTAssertEqual(events, ["connect:\(explicit)"])
            XCTAssertFalse(String(reflecting: result).contains(f.record.peer.liveIdentifier.rawValue))
        }

        let auto = try RPPortFixture(explicit: 0, autoRetry: false)
        let retained = try await auto.workflow(hint: auto.hint(port: 51_111)).negotiate()
        XCTAssertEqual(retained.attempt.source, .retainedHint)
        XCTAssertEqual(retained.attempt.endpoint.port, 51_111)
        let events = await auto.trace.values
        XCTAssertEqual(events, ["hint", "connect:51111"])
    }

    func testForeignAndStaleRetainedHintsOnlyAllowTheStandardCandidate() async throws {
        for mismatch in ["scope", "generation", "pairing", "host"] {
            let f = try RPPortFixture()
            let hint = try f.hint(port: 51_111, mismatch: mismatch)
            let result = try await f.workflow(hint: hint).negotiate()
            XCTAssertEqual(result.attempt.source, .standard)
            XCTAssertEqual(result.attempt.endpoint.port, 49_152)
        }
        let malformed = try RPPortFixture(explicit: 65_536)
        await expect(.invalidInput, fixture: malformed) { _ = try await malformed.workflow().negotiate() }
        let none = await malformed.trace.values
        XCTAssertTrue(none.isEmpty)
    }

    func testExactBonjourDaemonSupportsOneIndependentPreEffectRetryAndCleanup() async throws {
        let f = try RPPortFixture()
        let bonjour = try RPPortBonjour(fixture: f, port: 51_111)
        let workflow = f.workflow(connect: { attempt in
            if attempt.source != .discovery { return f.unreachable(attempt) }
            return f.authenticated(attempt)
        }, bonjour: bonjour)
        let result = try await workflow.negotiate()
        XCTAssertEqual(result.attempt.source, .discovery)
        XCTAssertEqual(result.attempt.endpoint.port, 51_111)
        XCTAssertEqual(result.identity.peer, f.record.peer)
        let events = await f.trace.values
        XCTAssertEqual(events, ["hint", "connect:49152", "discover", "drain", "verify-discovery", "connect:51111"])
        await expect(.staleGeneration, fixture: f) { _ = try await workflow.negotiate() }

        let recurring = try RPPortFixture()
        let failure = recurring.workflow(connect: { recurring.unreachable($0) },
                                         bonjour: try RPPortBonjour(fixture: recurring, port: 51_111))
        await expect(.transportFailure, fixture: recurring) { _ = try await failure.negotiate() }
        let attempts = await recurring.trace.values.filter { $0.hasPrefix("connect:") }
        XCTAssertEqual(attempts, ["connect:49152", "connect:51111"])
    }

    func testPreEffectNoDeviceAndMissingIdentifierCanOnlyRetryTheSamePeer() async throws {
        for reason in [RpPortOverrideAndRetry.PreEffectFailure.noDevice, .identifierUnavailable] {
            let f = try RPPortFixture()
            let workflow = f.workflow(connect: { attempt in
                if attempt.source != .discovery {
                    return .init(attempt: attempt, result: .failedBeforeEffect(reason, f.failure(.unavailable, retry: .safeRead)))
                }
                return f.authenticated(attempt)
            }, bonjour: try RPPortBonjour(fixture: f, port: 51_111))
            let result = try await workflow.negotiate()
            XCTAssertEqual(result.attempt.source, .discovery)
            XCTAssertEqual(result.identity.peer, f.record.peer)
        }
    }

    func testUnchangedWrongHostWrongInterfaceAndUnrelatedServiceNeverReceiveRetry() async throws {
        for variant in ["port", "host", "interface", "service"] {
            let f = try RPPortFixture()
            let bonjour = try RPPortBonjour(fixture: f, port: variant == "port" ? 49_152 : 51_111,
                host: variant == "host" ? "192.0.2.29" : "192.0.2.28", interface: variant == "interface" ? "en8" : nil,
                service: variant == "service" ? "_remotepairing-pairable-host._tcp" : RpPortOverrideAndRetry.daemonServiceType)
            let workflow = f.workflow(connect: { f.unreachable($0) }, bonjour: bonjour)
            await expect(.transportFailure, fixture: f) { _ = try await workflow.negotiate() }
            let attempts = await f.trace.values.filter { $0.hasPrefix("connect:") }
            XCTAssertEqual(attempts, ["connect:49152"])
        }
    }

    func testDisabledRetryExplicitOverrideAndTerminalBrokenPipeNeverBrowse() async throws {
        let disabled = try RPPortFixture(autoRetry: false)
        await expect(.transportFailure, fixture: disabled) {
            _ = try await disabled.workflow(connect: { disabled.unreachable($0) }).negotiate()
        }
        let manual = try RPPortFixture(explicit: 51_111)
        await expect(.transportFailure, fixture: manual) {
            _ = try await manual.workflow(connect: { manual.unreachable($0) }).negotiate()
        }
        let terminal = try RPPortFixture()
        let brokenPipe = terminal.failure(.transportFailure, retry: .safeRead)
        await expect(.transportFailure, fixture: terminal) {
            _ = try await terminal.workflow(connect: { .init(attempt: $0, result: .terminalFailure(brokenPipe)) }).negotiate()
        }
        for f in [disabled, manual, terminal] {
            let values = await f.trace.values
            XCTAssertFalse(values.contains("discover"))
        }
        let invalid = try RPPortFixture(status: .invalid)
        await expect(.unavailable, fixture: invalid) { _ = try await invalid.workflow().negotiate() }
        let calls = await invalid.trace.values
        XCTAssertTrue(calls.isEmpty)
    }

    func testUnknownAndPartialOutcomesKeepTheOriginalAttemptEvenAfterRouteChange() async throws {
        for certainty in [EffectCertainty.partial, .unknown] {
            let f = try RPPortFixture()
            let raw = f.failure(.unknownOutcome, certainty: certainty, retry: .afterReconciliation)
            let workflow = f.workflow(connect: { _ in
                await f.owner.advance()
                throw raw
            })
            let actual = await expect(.unknownOutcome, fixture: f) { _ = try await workflow.negotiate() }
            XCTAssertEqual(actual?.effectCertainty, certainty)
            XCTAssertEqual(actual?.recoveryAction, .reconcileEffect)
            let events = await f.trace.values
            XCTAssertEqual(events, ["hint", "connect:49152"])
        }

        let f = try RPPortFixture()
        let raw = f.failure(.transportFailure, certainty: .unknown, retry: .safeRead)
        let unconfirmed = f.workflow(connect: { .init(attempt: $0, result: .failedBeforeEffect(.notReachable, raw)) })
        let actual = await expect(.transportFailure, fixture: f) { _ = try await unconfirmed.negotiate() }
        XCTAssertEqual(actual?.effectCertainty, .unknown)
        let events = await f.trace.values
        XCTAssertEqual(events, ["hint", "connect:49152"])
    }

    func testSubmittedPhaseCannotMasqueradeAsAPreEffectFailure() async throws {
        let f = try RPPortFixture()
        let submitted = f.failure(.transportFailure, phase: .submitted, retry: .safeRead)
        let workflow = f.workflow(connect: { .init(attempt: $0, result: .failedBeforeEffect(.notReachable, submitted)) },
                                  bonjour: try RPPortBonjour(fixture: f, port: 51_111))
        let actual = await expect(.transportFailure, fixture: f) { _ = try await workflow.negotiate() }
        XCTAssertEqual(actual?.effectCertainty, .unknown)
        XCTAssertEqual(actual?.recoveryAction, .reconcileEffect)
        let events = await f.trace.values
        XCTAssertEqual(events, ["hint", "connect:49152"])
    }

    func testConflictingRoutePreferenceCannotBeginPeerVerification() async throws {
        let f = try RPPortFixture(route: .remote)
        await expect(.staleGeneration, fixture: f) { _ = try await f.workflow().negotiate() }
        let events = await f.trace.values
        XCTAssertTrue(events.isEmpty)
    }

    func testDiscoveryExpiringDuringRetryPreflightCannotStartAnExpiredConnection() async throws {
        let f = try RPPortFixture(expireOnRead: 4)
        let workflow = f.workflow(connect: { attempt in
            attempt.source == .discovery ? f.authenticated(attempt) : f.unreachable(attempt)
        }, bonjour: try RPPortBonjour(fixture: f, port: 51_111, expires: 20))
        await expect(.transportFailure, fixture: f) { _ = try await workflow.negotiate() }
        let attempts = await f.trace.values.filter { $0.hasPrefix("connect:") }
        XCTAssertEqual(attempts, ["connect:49152"])
    }

    func testDiscoveryUsesTheSmallerOfTheParentDeadlineAndPinnedBrowseBudget() async throws {
        for (parent, expected) in [(UInt64(100), UInt64(100)), (8_000_000_000, 2_000_000_010)] {
            let f = try RPPortFixture(deadline: parent)
            let workflow = f.workflow(connect: { attempt in
                attempt.source == .discovery ? f.authenticated(attempt) : f.unreachable(attempt)
            }, bonjour: try RPPortBonjour(fixture: f, port: 51_111))
            _ = try await workflow.negotiate()
            let observed = await f.trace.discoveryContexts
            XCTAssertEqual(observed.map(\.deadline.instant.uptimeNanoseconds), [expected])
            XCTAssertEqual(observed.first?.operation, f.context.operation)
        }
    }

    func testCancellationDeadlineAndStaleSelectionPreventRetryAfterDiscoverySuspends() async throws {
        for code in [FailureCode.cancelled, .deadlineExceeded, .staleGeneration] {
            let f = try RPPortFixture()
            let gate = RPPortGate()
            let workflow = f.workflow(connect: { f.unreachable($0) }, discoveryGate: gate)
            let attempt = Task { try await workflow.negotiate() }
            await gate.untilParked()
            switch code {
            case .cancelled: attempt.cancel()
            case .deadlineExceeded: f.clock.move(100)
            default: await f.owner.advance()
            }
            await gate.release()
            await expect(code, fixture: f) { _ = try await attempt.value }
            let calls = await f.trace.values
            XCTAssertEqual(calls, ["hint", "connect:49152", "discover"])
        }
    }

    func testDiscoveryCleanupAndStorageFailuresPreserveTypedRedactedOutcomes() async throws {
        let f = try RPPortFixture()
        let bonjour = try RPPortBonjour(fixture: f, port: 51_111, cleanupFails: true)
        let workflow = f.workflow(connect: { f.unreachable($0) }, bonjour: bonjour)
        let primary = await expect(.transportFailure, fixture: f) { _ = try await workflow.negotiate() }
        XCTAssertEqual(primary?.retry, .safeRead)
        let calls = await f.trace.values
        XCTAssertEqual(calls, ["hint", "connect:49152", "discover", "drain"])

        let failedStore = try RPPortFixture()
        let storage = failedStore.workflow(hintFails: true)
        await expect(.persistenceFailure, fixture: failedStore) { _ = try await storage.negotiate() }
        let storeCalls = await failedStore.trace.values
        XCTAssertEqual(storeCalls, ["hint"])
    }

    func testAReachablePortCannotAuthenticateTheWrongPeer() async throws {
        let f = try RPPortFixture()
        let expected = f.record.peer
        let wrong = try PairingPeerBinding(deviceID: expected.deviceID, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-other-peer-0022"), publicKeyFingerprint: expected.publicKeyFingerprint)
        let snapshot = try DeviceIdentitySnapshot(peer: wrong, model: nil, productType: "fixture", operatingSystemBuild: "fixture",
                                                  evidence: .init(level: .cryptographicallyVerified))
        let workflow = f.workflow(connect: {
            .init(attempt: $0, result: .authenticated(snapshot, observedAt: f.clock.now()))
        })
        await expect(.integrityFailure, fixture: f) { _ = try await workflow.negotiate() }
        let calls = await f.trace.values
        XCTAssertEqual(calls, ["hint", "connect:49152"])
    }

    @discardableResult
    private func expect(_ expected: FailureCode, fixture: RPPortFixture, file: StaticString = #filePath, line: UInt = #line,
                        _ work: () async throws -> Void) async -> Failure? {
        do {
            try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.context.operation.attemptID, file: file, line: line)
            for view in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(view.contains("private-peer-0022"), file: file, line: line)
                XCTAssertFalse(view.contains("192.0.2.28"), file: file, line: line)
            }
            return failure
        } catch {
            XCTFail("Expected typed Failure", file: file, line: line)
        }
        return nil
    }
}

private struct RPPortFixture: Sendable {
    let clock = RPPortClock()
    let trace = RPPortTrace()
    let context: DeviceRequestContext
    let record: PairingRecordRef
    let identity: DeviceIdentitySnapshot
    let configuration: RPPortConfiguration
    let owner: RPPortOwner

    init(explicit: Int64? = nil, autoRetry: Bool = true, status: PairingRecordStatus = .authenticated,
         expireOnRead: Int? = nil, route: DeviceRouteKind = .localNetwork, deadline: UInt64 = 100) throws {
        let device = DeviceID(rawValue: Self.id(1))
        let installation = InstallationID(rawValue: Self.id(2))
        let scope = try Scope(installationID: installation, deviceID: device)
        let requestScope = try Scope(installationID: installation, accountID: .init(rawValue: Self.id(3)), deviceID: device)
        let deviceGenerations = ContextGenerations(device: .init(rawValue: 1), pairing: .init(rawValue: 2))
        let generations = ContextGenerations(account: .init(rawValue: 1), device: deviceGenerations.device,
                                             pairing: deviceGenerations.pairing)
        context = .init(operation: .init(operationID: .init(rawValue: Self.id(4)), attemptID: .init(rawValue: Self.id(5))),
            scope: requestScope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: deadline)))
        let digest = try SHA256Digest(bytes: Data(repeating: 22, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("private-peer-0022"), publicKeyFingerprint: .init(digest: digest))
        let credential = SecretRef(id: Self.id(6), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: deviceGenerations, protectionClass: .pairingCredential)
        record = try .init(identity: .init(recordID: .init(rawValue: Self.id(7)), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: scope, generations: deviceGenerations, status: status)
        identity = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: "fixture", operatingSystemBuild: "fixture",
                                              evidence: .init(level: .cryptographicallyVerified))
        let configID = ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 1))
        let settingScope = try SettingScope(identity: scope)
        var values: [(String, SettingValue)] = [(M10Settings.remotePairingRetryEnabledSettingID, .init(boolean: autoRetry))]
        if let explicit { values.append((M10Settings.remotePairingPortOverrideSettingID, .init(integer: explicit))) }
        let rows = try values.map { id, value in
            ConfigurationSetting(identity: .init(id: try SettingID(id), scope: settingScope), value: value, businessOwner: .deviceConnectivity)
        }
        configuration = RPPortConfiguration(snapshot: try .init(id: configID, scope: settingScope, settings: rows),
                                            clock: clock, expireOnRead: expireOnRead)
        let selection = try DeviceReadinessSelection(context: context, configuration: configID, generation: .init(rawValue: 1),
            route: route, endpoint: DeviceEndpoint(host: "192.0.2.28", port: 49_152),
            backend: .init(identifier: M10GatewayBackendPreference.idevice.rawValue, revision: "fixture"), artifact: digest,
            protocolKind: .remotePairing, pairingRecord: record, loadedPairing: record.identity, stackStarted: true, service: nil)
        owner = RPPortOwner(selection)
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 22, value))
    }

    func hint(port: UInt16, mismatch: String? = nil) throws -> RpPortOverrideAndRetry.RetainedHint {
        let scope = try mismatch == "scope"
            ? Scope(installationID: .init(rawValue: Self.id(8)), deviceID: record.peer.deviceID) : record.scope
        let generations = mismatch == "generation" ? ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 2)) : record.generations
        let revision = try StoreRevision(schemaID: .init(rawValue: Self.id(9)), schemaVersion: 17, scope: scope,
                                         generations: generations, value: 1)
        let pairing = mismatch == "pairing"
            ? PairingRecordIdentity(recordID: .init(rawValue: Self.id(10)), contentDigest: record.identity.contentDigest) : record.identity
        return try .init(revision: revision, pairing: pairing, endpoint: DeviceEndpoint(host: mismatch == "host" ? "192.0.2.29" : "192.0.2.28", port: port))
    }

    func workflow(hint: RpPortOverrideAndRetry.RetainedHint? = nil, hintFails: Bool = false,
                  connect: RpPortOverrideAndRetry.Connect? = nil, bonjour: RPPortBonjour? = nil,
                  discoveryGate: RPPortGate? = nil) -> RpPortOverrideAndRetry {
        RpPortOverrideAndRetry(context: context, configuration: configuration, clock: clock, select: { _ in await owner.current() },
            readHint: { _ in
                await trace.record("hint")
                if hintFails { throw NSError(domain: "private-peer-0022", code: 4) }
                return hint
            }, discover: { discoveryContext in
                await trace.recordDiscovery(discoveryContext)
                XCTAssertEqual(discoveryContext.scope, record.scope)
                XCTAssertEqual(discoveryContext.generations, record.generations)
                XCTAssertEqual(discoveryContext.operation, context.operation)
                if let discoveryGate { await discoveryGate.park() }
                return try await bonjour?.resolve(discoveryContext)
            }, validateDiscovery: { service, discoveryContext in
                await trace.record("verify-discovery")
                try await bonjour?.browser.validate(service, in: discoveryContext)
            }, connect: { attempt in
                await trace.record("connect:\(attempt.endpoint.port)")
                if let connect { return try await connect(attempt) }
                return authenticated(attempt)
            })
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable, phase: FailurePhase = .acquiring,
                 retry: RetryDisposition = .never) -> Failure {
        Failure(classification: .init(domain: .device, code: code, phase: phase, retry: retry,
            effectCertainty: certainty, recoveryAction: retry == .afterReconciliation ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }

    func unreachable(_ attempt: RpPortOverrideAndRetry.Attempt) -> RpPortOverrideAndRetry.Reply {
        .init(attempt: attempt, result: .failedBeforeEffect(.notReachable, failure(.transportFailure, retry: .safeRead)))
    }

    func authenticated(_ attempt: RpPortOverrideAndRetry.Attempt) -> RpPortOverrideAndRetry.Reply {
        .init(attempt: attempt, result: .authenticated(identity, observedAt: clock.now()))
    }
}

private struct RPPortBonjour: Sendable {
    let browser: BonjourServiceDiscovery
    let type: BonjourServiceType

    init(fixture: RPPortFixture, port: UInt16, host: String = "192.0.2.28", interface: String? = nil,
         service: String = RpPortOverrideAndRetry.daemonServiceType, expires: UInt64 = 70, cleanupFails: Bool = false) throws {
        let type = try BonjourServiceType(service)
        self.type = type
        let interface = try interface.map(M10ServerInterfaceID.init)
        browser = try BonjourServiceDiscovery(declared: [type], clock: fixture.clock, admission: { context in
            .init(scope: context.scope, generations: context.generations, access: .available)
        }, start: { scope in
            let observed = BonjourResolvedService(instance: "private-peer-0022", type: type, domain: "local", address: host,
                port: port, interface: interface, observedAt: fixture.clock.now(), expiresAt: .init(uptimeNanoseconds: expires))
            return AsyncThrowingStream { stream in
                stream.yield(.init(scope: scope, sequence: 1, services: [observed]))
                stream.finish()
            }
        }, stopAndDrain: { _ in
            await fixture.trace.record("drain")
            if cleanupFails { throw fixture.failure(.transportFailure) }
        })
    }

    func resolve(_ context: DeviceRequestContext) async throws -> BonjourServiceObservation? {
        let stream = try await browser.browse(.services([type]), context: context)
        var service: BonjourServiceObservation?
        for try await sample in stream {
            service = sample.services.first
        }
        return service
    }
}

private actor RPPortConfiguration: ConfigurationPort {
    private let value: ConfigSnapshot
    private let clock: RPPortClock
    private let expireOnRead: Int?
    private var reads = 0

    init(snapshot: ConfigSnapshot, clock: RPPortClock, expireOnRead: Int?) {
        value = snapshot
        self.clock = clock
        self.expireOnRead = expireOnRead
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard scope == value.scope else { throw Self.unsupported }
        reads += 1
        if reads == expireOnRead { clock.move(20) }
        return value
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw Self.unsupported }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw Self.unsupported }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw Self.unsupported }

    private static var unsupported: Failure {
        .init(classification: .init(domain: .device, code: .invariantViolation, phase: .validating, retry: .never,
                                    effectCertainty: .unavailable, recoveryAction: .none))
    }
}

private actor RPPortOwner {
    private let base: DeviceReadinessSelection
    private var generation: UInt64 = 1

    init(_ selection: DeviceReadinessSelection) { base = selection }

    func advance() { generation += 1 }

    func current() -> DeviceReadinessSelection {
        .init(context: base.context, configuration: base.configuration, generation: .init(rawValue: generation),
            route: base.route, endpoint: base.endpoint, backend: base.backend, artifact: base.artifact,
            protocolKind: base.protocolKind, pairingRecord: base.pairingRecord, loadedPairing: base.loadedPairing,
            stackStarted: base.stackStarted, service: base.service)
    }
}

private actor RPPortTrace {
    private(set) var values: [String] = []
    private(set) var discoveryContexts: [DeviceRequestContext] = []

    func record(_ event: String) { values.append(event) }
    func recordDiscovery(_ context: DeviceRequestContext) {
        values.append("discover")
        discoveryContexts.append(context)
    }
}

private final class RPPortClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor RPPortGate {
    private var parked: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { pending in
            parked = pending
            waiter?.resume()
            waiter = nil
        }
    }

    func untilParked() async {
        if parked != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        parked?.resume()
        parked = nil
    }
}
