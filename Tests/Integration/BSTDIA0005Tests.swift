import ByStoreDomain
@testable import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTDIA0005Tests: XCTestCase {
    func testEveryRequestedProbePreservesItsOwnEvidenceAndOutcome() async throws {
        let f = try HealthFixture()
        let scope = try f.request(HealthProbe.allCases)
        let result = try await f.workflow(device: f.device()) { probe, request, revision in
            if probe == .account { return .init(request: request, revision: revision, evidence: .cached) }
            if probe == .storage { throw HealthFixtureError.storage }
            return try f.observed(probe, request, revision, condition: probe == .certificate ? .unsatisfied : .satisfied)
        }.health(scope)
        XCTAssertEqual(result.revision, f.state.revision)
        XCTAssertEqual(result.observations.map(\.probe), scope.probes)
        guard case .stale(nil, let cached) = result.observations[0].outcome else { return XCTFail("Cache cannot confirm health") }
        XCTAssertEqual(cached.code, .staleGeneration)
        guard case .confirmed(.unsatisfied, let certificate, _) = result.observations[1].outcome else { return XCTFail("Lost certificate status") }
        XCTAssertEqual(certificate.evidence.level, .independentlyObserved)
        guard case .confirmed(.satisfied, let device, _) = result.observations[2].outcome else { return XCTFail("Lost authenticated evidence") }
        XCTAssertEqual(device.evidence.level, .cryptographicallyVerified)
        guard case .confirmed(.satisfied, let backend, _) = result.observations[4].outcome else { return XCTFail("Lost qualified service") }
        XCTAssertEqual(backend.evidence.level, .independentlyObserved)
        guard case .unavailable(let storage) = result.observations[5].outcome else { return XCTFail("Lost storage failure") }
        XCTAssertEqual(storage.code, .unavailable)
        XCTAssertFalse(String(reflecting: result).contains("HLTHPRV238"))
        XCTAssertFalse(String(reflecting: result).contains(scope.operation.operationID.rawValue.uuidString))
    }

    func testReachabilityNeverConfirmsDeviceOrBackendWithoutLiveAuthentication() async throws {
        let f = try HealthFixture()
        let request = try f.request([.route, .device, .backend])
        let report = try await f.workflow(device: f.device(authenticated: false)) { probe, request, revision in
            try f.observed(probe, request, revision)
        }.health(request)
        guard case .confirmed(.satisfied, _, _) = report.observations[0].outcome else { return XCTFail("Lost route observation") }
        for item in report.observations.dropFirst() {
            guard case .unavailable = item.outcome else { return XCTFail("Unverified peer reported ready") }
        }
        let missingPrerequisite = try await f.workflow(device: f.device(prerequisites: false)) { probe, request, revision in
            try f.observed(probe, request, revision)
        }.health(request)
        guard case .unavailable = missingPrerequisite.observations.last?.outcome else { return XCTFail("Backend prerequisites were ignored") }
    }

    func testBackendEvidenceExpiresWithItsEarliestCurrentPrerequisite() async throws {
        let f = try HealthFixture()
        let result = try await f.workflow(device: f.device()) { probe, request, revision in
            try f.observed(probe, request, revision)
        }.health(f.request([.backend]))
        guard case .confirmed(_, _, let limit) = result.observations[0].outcome else { return XCTFail("No backend evidence") }
        XCTAssertEqual(limit, f.wall.addingTimeInterval(0.5))
    }

    func testOlderOrForeignReadbackCannotBeUsedAsCurrentHealth() async throws {
        let f = try HealthFixture()
        let request = try f.request([.account])
        let expired = try await f.workflow { probe, request, revision in
            try f.observed(probe, request, revision, expiresAt: f.wall)
        }.health(request)
        guard case .stale(let prior?, _) = expired.observations[0].outcome else { return XCTFail("Expired evidence looked current") }
        XCTAssertEqual(prior.evidence.level, .independentlyObserved)
        let foreign = try f.request([.account])
        await expect(.staleGeneration) {
            _ = try await f.workflow { probe, _, revision in
                try f.observed(probe, foreign, revision)
            }.health(request)
        }
    }

    func testGenerationChangeDuringAwaitStopsRemainingProbes() async throws {
        let f = try HealthFixture()
        let calls = HealthFixtureCalls()
        let request = try f.request([.account, .configuration])
        let drift = HealthDiagnostics.Authority(scope: f.state.scope,
            generations: .init(account: .init(rawValue: 9), team: .init(rawValue: 1), device: .init(rawValue: 1)),
            configurationRevision: f.state.configurationRevision, revision: f.state.revision)
        let workflow = HealthDiagnostics(current: { _ in await calls.count == 0 ? f.state : drift },
            observe: { probe, request, revision in
                await calls.record()
                return try f.observed(probe, request, revision)
            }, clock: f.clock, wallClock: { f.wall })
        await expect(.staleGeneration) { _ = try await workflow.health(request) }
        let inspected = await calls.count
        XCTAssertEqual(inspected, 1)
    }

    func testCancellationAndExpiryNeverPublishAPartialReport() async throws {
        let f = try HealthFixture()
        let request = try f.request([.account, .certificate])
        let probes = f.workflow { probe, request, revision in
            withUnsafeCurrentTask { $0?.cancel() }
            return try f.observed(probe, request, revision)
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task { try await probes.health(request) }.value
        }
        let expiring = f.workflow { probe, request, revision in
            f.clock.set(request.deadline.instant.uptimeNanoseconds)
            return try f.observed(probe, request, revision)
        }
        await expect(.deadlineExceeded) { _ = try await expiring.health(request) }
    }

    func testPartialAndUnknownFailuresRemainDistinctAndRedacted() async throws {
        let f = try HealthFixture()
        let request = try f.request([.account, .storage])
        let report = try await f.workflow { probe, request, _ in
            let partial = probe == .storage
            throw Failure(classification: .init(domain: .persistence, code: partial ? .partialEffect : .unknownOutcome,
                phase: .observing, retry: .afterReconciliation, effectCertainty: partial ? .partial : .unknown,
                recoveryAction: .reconcileEffect), operationID: request.operation.operationID, attemptID: request.operation.attemptID,
                scope: request.context.scope, backendCode: 892103)
        }.health(request)
        guard case .unknown(let account) = report.observations[0].outcome,
              case .partial(let storage) = report.observations[1].outcome else { return XCTFail("Lost outcome classification") }
        for failure in [account, storage] {
            XCTAssertNil(failure.backendCode)
            XCTAssertFalse(String(reflecting: failure).contains("892103"))
        }
    }

    func testWrongDiagnosticRevisionDoesNotStartAnOwnerProbe() async throws {
        let f = try HealthFixture()
        let calls = HealthFixtureCalls()
        let request = try f.request([.configuration], revision: .init(rawValue: 99))
        await expect(.staleGeneration) {
            _ = try await f.workflow { probe, request, revision in
                await calls.record()
                return try f.observed(probe, request, revision)
            }.health(request)
        }
        let count = await calls.count
        XCTAssertEqual(count, 0)
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed health failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.effectCertainty, certainty)
        } catch {
            XCTFail("Unexpected health failure type")
        }
    }
}

private enum HealthFixtureError: Error { case storage }

private actor HealthFixtureCalls {
    private(set) var count = 0
    func record() { count += 1 }
}

private final class HealthFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: nanos) } }
    func set(_ value: UInt64) { lock.withLock { nanos = value } }
}

private struct HealthFixture: Sendable {
    let state: HealthDiagnostics.Authority
    let clock = HealthFixtureClock()
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        let scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()), teamID: .init("HLTHPRV238"),
            deviceID: .init(UUID()))
        state = .init(scope: scope, generations: .init(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1)),
            configurationRevision: .init(rawValue: 2), revision: .init(rawValue: 4))
    }

    func request(_ probes: [HealthProbe], revision: DiagnosticRevision? = nil) throws -> HealthScope {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let frozen = try FrozenContext(operationID: operation.operationID, scope: state.scope, configurationRevision: state.configurationRevision,
            generations: state.generations, deadline: .init(instant: wall.addingTimeInterval(10)), interactionPolicy: .backgroundReadOnly)
        return try .init(operation: operation, context: frozen, probes: probes, expectedRevision: revision ?? state.revision,
            deadline: .init(instant: .init(uptimeNanoseconds: 4_000_000_000)))
    }

    func workflow(device: HealthDiagnostics.DeviceEvidence? = nil, observe: @escaping HealthDiagnostics.Observe) -> HealthDiagnostics {
        .init(current: { _ in state }, observe: observe, deviceEvidence: device, clock: clock, wallClock: { wall })
    }

    func observed(_ probe: HealthProbe, _ request: HealthScope, _ revision: DiagnosticRevision,
                  condition: HealthCondition = .satisfied, expiresAt: Date? = nil) throws -> HealthDiagnostics.OwnerReading {
        let event = Observation(id: .init(UUID()), operationID: request.operation.operationID, scope: request.context.scope,
            generations: request.context.generations, subjectIDs: [], observedAt: wall.addingTimeInterval(-1),
            evidence: .init(level: .independentlyObserved))
        return .init(request: request, revision: revision, evidence: .live(try .init(probe: probe,
            outcome: .confirmed(condition, observation: event, validUntil: expiresAt ?? wall.addingTimeInterval(1)))))
    }

    func device(authenticated: Bool = true, prerequisites: Bool = true) -> HealthDiagnostics.DeviceEvidence {
        .init(read: { request in
            let generation = request.context.generations
            let observed = MonotonicInstant(uptimeNanoseconds: 500_000_000)
            let expiry = MonotonicInstant(uptimeNanoseconds: 2_000_000_000)
            func fact(_ source: ReadinessFactSource, _ level: EvidenceLevel?, expires: MonotonicInstant = expiry) throws -> ReadinessFact {
                guard let level else { return try .unknown(source: source, generations: generation) }
                return try .init(state: .observed(.init(level: level)), source: source, generations: generation,
                    observedAt: observed, expiresAt: expires)
            }
            let snapshot = try ReadinessSnapshot(expectedDevice: request.expectedDevice, generations: generation,
                observedAt: clock.now(), expiresAt: expiry, vpnConfigured: fact(.systemObservation, nil),
                vpnConnected: fact(.systemObservation, nil), deviceRoute: fact(.routeProbe, .independentlyObserved),
                pairingRecord: fact(.pairingOwner, .independentlyObserved),
                authenticatedProtocol: fact(.authenticatedSession, authenticated ? .cryptographicallyVerified : nil),
                requiredService: fact(.serviceProbe, .independentlyObserved),
                operationPrerequisites: fact(.operationPlanner, prerequisites ? .independentlyObserved : nil,
                    expires: .init(uptimeNanoseconds: 1_500_000_000)))
            let backend = try DeviceBackendRevision(identifier: "fixture", revision: "0018")
            let digest = try SHA256Digest(bytes: Data(repeating: 2, count: 32))
            let key = try CapabilityKey(backend: backend, artifactDigest: digest, osBuild: "fixture-build",
                deviceFamily: "iPhone", protocolKind: .lockdown, route: .usb, service: .init("fixture.service"),
                featureVariant: "fixture-health")
            let service = try CapabilityRequest(target: request.expectedDevice, capability: .diagnostics,
                key: key, context: request.context)
            let selection = DeviceReadinessSelection(context: request.context,
                configuration: .init(scope: request.context.scope, schemaVersion: 1, revision: .init(rawValue: 2)),
                generation: .init(rawValue: 1), route: .usb, endpoint: nil, backend: backend,
                artifact: digest, protocolKind: .lockdown, pairingRecord: nil, loadedPairing: nil, stackStarted: true, service: service)
            return .init(request: request, selection: selection, snapshot: snapshot)
        }, validate: { report in
            try report.snapshot.validate(for: report.request, currentScope: state.scope, currentGenerations: state.generations, at: clock.now())
        })
    }
}
