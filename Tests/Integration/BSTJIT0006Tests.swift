import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTJIT0006Tests: XCTestCase {
    func testAuthorizedReadbackKeepsIndependentFactsAndClampsTheirLifetime() async throws {
        for protocolKind in [PairingProtocol.lockdown, .remotePairing] {
            let fixture = try PermissionFixture(protocolKind: protocolKind)
            let sample = try fixture.readback()
            let prerequisites = try await fixture.owner(sample).prerequisites(fixture.request)
            XCTAssertTrue(prerequisites.isReadyForSubmission(at: fixture.clock.now()))
            XCTAssertEqual(prerequisites.facts.count, 8)
            XCTAssertEqual(prerequisites.facts.first(where: { $0.kind == .applicationRunning })?.process, fixture.request.process)
            XCTAssertTrue(prerequisites.facts.allSatisfy { $0.expiresAt == sample.permission.expiresAt })
            XCTAssertTrue(prerequisites.isReadyForSubmission(at: .init(uptimeNanoseconds: 59)))
            XCTAssertFalse(prerequisites.isReadyForSubmission(at: .init(uptimeNanoseconds: 60)))
            XCTAssertFalse(String(reflecting: prerequisites).contains("private-developer-fixture"))
            XCTAssertFalse(String(reflecting: sample).contains("private-developer-fixture"))
        }
    }

    func testLockedDeviceAndDisabledDeveloperModeAreIndependent() async throws {
        let fixture = try PermissionFixture()
        for kind in [DeveloperPrerequisiteKind.deviceUnlocked, .developerModeEnabled] {
            let sample = try fixture.readback(blockedFact: kind)
            let result = try await fixture.owner(sample).prerequisites(fixture.request)
            XCTAssertFalse(result.isReadyForSubmission(at: fixture.clock.now()))
            XCTAssertEqual(result.facts.filter { $0.state == .notSatisfied }.map(\.kind), [kind])
            XCTAssertEqual(result.facts.first(where: { $0.kind == .applicationRunning })?.state, .satisfied)
        }
    }

    func testDeniedUnknownAndClaimOnlyPermissionDoNotBecomeReadiness() async throws {
        let fixture = try PermissionFixture()
        let cases: [(DeveloperPrerequisiteState, EvidenceLevel, FailureCode)] = [
            (.notSatisfied, .independentlyObserved, .userRejected),
            (.unknown, .claim, .unavailable),
            (.satisfied, .serviceAcknowledged, .integrityFailure)
        ]
        for (state, level, code) in cases {
            let sample = try fixture.readback(permission: fixture.permission(state, evidence: level))
            await expect(code) { _ = try await fixture.owner(sample).prerequisites(fixture.request) }
        }
    }

    func testPermissionCannotMoveToAnotherApplicationRevision() async throws {
        let fixture = try PermissionFixture()
        let otherRevision = try fixture.replacingApplicationRevision(2)
        let sample = try fixture.readback(permission: fixture.permission(.satisfied, for: otherRevision))
        await expect(.staleGeneration) { _ = try await fixture.owner(sample).prerequisites(fixture.request) }
    }

    func testUnqualifiedChannelNeverBecomesReady() async throws {
        let fixture = try PermissionFixture()
        let sample = try fixture.readback(capabilityStatus: .qualificationPending([.deviceRuntime]))
        let result = try await fixture.owner(sample).prerequisites(fixture.request)
        XCTAssertFalse(result.isReadyForSubmission(at: fixture.clock.now()))
        XCTAssertTrue(result.facts.allSatisfy { $0.state == .satisfied })
    }

    func testProcessAbsenceIsDistinctFromUnavailableService() async throws {
        let fixture = try PermissionFixture()
        let absent = try fixture.readback(process: .absent)
        let result = try await fixture.owner(absent).prerequisites(fixture.request)
        XCTAssertEqual(result.facts.first(where: { $0.kind == .applicationRunning })?.state, .notSatisfied)
        XCTAssertFalse(result.isReadyForSubmission(at: fixture.clock.now()))

        let unavailable = try fixture.readback(process: .unavailable)
        await expect(.unavailable) { _ = try await fixture.owner(unavailable).prerequisites(fixture.request) }
    }

    func testDifferentProcessAndHeartbeatAreRejectedAsProcessAuthorization() async throws {
        let fixture = try PermissionFixture()
        let otherPID = try fixture.readback(process: .otherPID)
        await expect(.staleGeneration) { _ = try await fixture.owner(otherPID).prerequisites(fixture.request) }
        let heartbeat = try fixture.readback(process: .heartbeat)
        await expect(.invalidInput) { _ = try await fixture.owner(heartbeat).prerequisites(fixture.request) }
        let wrongSubject = try fixture.readback(process: .missingAppSubject)
        await expect(.integrityFailure) { _ = try await fixture.owner(wrongSubject).prerequisites(fixture.request) }
    }

    func testWrongProcessLeaseGenerationCannotValidateTheOriginalReadback() async throws {
        let fixture = try PermissionFixture()
        let stale = try fixture.readback(process: .wrongService)
        await expect(.staleGeneration) { _ = try await fixture.owner(stale).prerequisites(fixture.request) }
    }

    func testFutureAndExpiredPermissionCannotBeReused() async throws {
        let fixture = try PermissionFixture()
        let future = try fixture.readback(permission: fixture.permission(.satisfied, observed: 11))
        await expect(.staleGeneration) { _ = try await fixture.owner(future).prerequisites(fixture.request) }

        let sample = try fixture.readback()
        let owner = fixture.owner(sample)
        _ = try await owner.prerequisites(fixture.request)
        fixture.clock.set(60)
        await expect(.deadlineExceeded) { _ = try await owner.prerequisites(fixture.request) }
    }

    func testExpiryAtFinalObservationBoundaryReturnsTypedDeadline() async throws {
        let fixture = try PermissionFixture()
        let sample = try fixture.readback()
        fixture.clock.advanceOnRead(6, to: 60)
        await expect(.deadlineExceeded) { _ = try await fixture.owner(sample).prerequisites(fixture.request) }
    }

    func testCancelledAndReplacedSelectionsAreFencedAcrossRead() async throws {
        let fixture = try PermissionFixture()
        let sample = try fixture.readback()
        let authority = PermissionSelection(fixture.request)
        let replacement = try fixture.replacingApplicationRevision(2)
        let gate = PermissionGate()
        let owner = DeveloperModeAndPermissions(clock: fixture.clock, read: { _ in
            await gate.pause()
            return sample
        }, current: { _ in await authority.current() })

        let pending = Task { try await owner.prerequisites(fixture.request) }
        await gate.wait()
        await authority.replace(with: replacement)
        await gate.resume()
        await expect(.staleGeneration) { _ = try await pending.value }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.owner(sample).prerequisites(fixture.request)
        }
        await expect(.cancelled) { _ = try await cancelled.value }
    }

    func testCancellationAfterReadDiscardsOtherwiseReadySample() async throws {
        let fixture = try PermissionFixture()
        let sample = try fixture.readback()
        let gate = PermissionGate()
        let owner = DeveloperModeAndPermissions(clock: fixture.clock, read: { _ in
            await gate.pause()
            return sample
        }, current: { _ in fixture.request })
        let pending = Task { try await owner.prerequisites(fixture.request) }
        await gate.wait()
        pending.cancel()
        await gate.resume()
        await expect(.cancelled) { _ = try await pending.value }
    }

    func testDuplicateOrFuturePreconditionsAreRejected() async throws {
        let fixture = try PermissionFixture()
        let exact = try fixture.readback()
        let duplicate = DeveloperModeAndPermissions.Readback(capability: exact.capability, facts: exact.facts + [exact.facts[0]],
            permission: exact.permission, processLease: exact.processLease, processObservation: exact.processObservation)
        await expect(.invalidInput) { _ = try await fixture.owner(duplicate).prerequisites(fixture.request) }
        let future = try fixture.readback(factObservedAt: 11)
        await expect(.staleGeneration) { _ = try await fixture.owner(future).prerequisites(fixture.request) }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-developer-fixture"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed Failure", file: file, line: line)
        }
    }
}

private enum FixtureProcess {
    case present, absent, otherPID, heartbeat, unavailable, missingAppSubject, wrongService
}

private struct PermissionFixture: Sendable {
    let clock = PermissionClock()
    let request: JITRequest
    let discoveryService: ServiceGenerationReference
    let effectService: ServiceGenerationReference
    let artifact: SHA256Digest

    init(protocolKind: PairingProtocol = .lockdown) throws {
        let device = DeviceID(rawValue: UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init(rawValue: "example.private-developer-fixture"))
        let application = try InstalledApplicationRevisionBinding(installedApplicationID: .init(rawValue: UUID()),
            key: app, revision: .init(rawValue: 1))
        let scope = try Scope(installationID: .init(rawValue: UUID()), deviceID: device, appID: .installed(app))
        let context = DeviceRequestContext(
            operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()),
                             requestID: .init(rawValue: UUID())),
            scope: scope, generations: .init(device: .init(rawValue: 2), pairing: .init(rawValue: 5)),
            deadline: .init(instant: .init(uptimeNanoseconds: 100))
        )
        artifact = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        discoveryService = ServiceGenerationReference(serviceID: .init(rawValue: "fixture.scopedProcess"), generation: .init(rawValue: 7))
        effectService = ServiceGenerationReference(serviceID: .init(rawValue: "fixture.scopedDebug"), generation: .init(rawValue: 8))
        let key = try Self.key(artifact: artifact, protocolKind: protocolKind, service: effectService.serviceID)
        let cap = try CapabilityRequest(target: device, capability: protocolKind == .lockdown ? .debugLaunch : .debugAttach,
                                        key: key, context: context)
        let snapshot = try ProcessSnapshot(bundleID: app.effectiveBundleID, processID: 31, generation: .init(rawValue: 2),
                                           evidence: .init(level: .independentlyObserved))
        let process = try JITProcessIdentity(deviceID: device, application: application,
            snapshot: snapshot, processStartObservationID: .init(rawValue: UUID()), processGeneration: .init(rawValue: 6))
        request = try JITRequest(context: context, application: application, process: process, protocolKind: protocolKind,
            executionPath: .direct, interactionPolicy: .foreground, capabilityRequest: cap,
            requiredServices: [effectService, discoveryService])
    }

    func replacingApplicationRevision(_ revision: UInt64) throws -> JITRequest {
        let before = request.application
        let changed = try InstalledApplicationRevisionBinding(installedApplicationID: before.installedApplicationID,
            key: before.key, revision: .init(rawValue: revision))
        let process = try JITProcessIdentity(deviceID: request.deviceID, application: changed,
            snapshot: request.process.snapshot, processStartObservationID: request.process.processStartObservationID,
            processGeneration: request.process.processGeneration)
        return try JITRequest(context: request.context, application: changed, process: process,
            protocolKind: request.protocolKind, executionPath: request.executionPath, interactionPolicy: .foreground,
            capabilityRequest: request.capabilityRequest, requiredServices: request.requiredServices)
    }

    func permission(
        _ state: DeveloperPrerequisiteState, evidence: EvidenceLevel = .independentlyObserved,
        for subject: JITRequest? = nil, observed: UInt64 = 4
    ) -> DeveloperModeAndPermissions.AppPermission {
        .init(request: subject ?? request, state: state, evidence: .init(level: evidence),
              observedAt: .init(uptimeNanoseconds: observed), expiresAt: .init(uptimeNanoseconds: 60))
    }

    private static func key(
        artifact: SHA256Digest, protocolKind: PairingProtocol, service: DeviceServiceID
    ) throws -> CapabilityKey {
        try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: artifact,
            osBuild: "fixture-build", deviceFamily: "fixture-device", protocolKind: protocolKind, route: .usb,
            service: service, featureVariant: "expected-permissions")
    }

    private func capability(
        for request: CapabilityRequest, status: CapabilityStatus? = nil
    ) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: status ?? .qualified(.init(rawValue: UUID())), generations: request.context.generations,
            observedAt: .init(uptimeNanoseconds: 2), expiresAt: .init(uptimeNanoseconds: 90))
    }

    func readback(
        blockedFact: DeveloperPrerequisiteKind? = nil, permission: DeveloperModeAndPermissions.AppPermission? = nil,
        process: FixtureProcess = .present, capabilityStatus: CapabilityStatus? = nil, factObservedAt: UInt64 = 5
    ) throws -> DeveloperModeAndPermissions.Readback {
        let context = request.context
        let proof = RedactedEvidence(level: .independentlyObserved)
        var facts: [DeveloperPrerequisiteFact] = []
        for kind in [DeveloperPrerequisiteKind.deviceUnlocked, .developerModeEnabled, .compatibleDeveloperImage,
                     .trustcacheAvailable, .manifestAvailable] {
            facts.append(try DeveloperPrerequisiteFact(kind: kind, state: kind == blockedFact ? .notSatisfied : .satisfied,
                observationID: .init(rawValue: UUID()), evidence: proof, generations: context.generations,
                observedAt: .init(uptimeNanoseconds: factObservedAt), expiresAt: .init(uptimeNanoseconds: 80)))
        }
        for service in request.requiredServices {
            facts.append(try DeveloperPrerequisiteFact(kind: .requiredService(service.serviceID), state: .satisfied,
                observationID: .init(rawValue: UUID()), evidence: proof, generations: context.generations, service: service,
                observedAt: .init(uptimeNanoseconds: 5), expiresAt: .init(uptimeNanoseconds: 80)))
        }

        let processCap = try CapabilityRequest(target: request.deviceID, capability: .processQuery,
            key: Self.key(artifact: artifact, protocolKind: request.protocolKind, service: discoveryService.serviceID), context: context)
        let generation = process == .wrongService
            ? ServiceGenerationReference(serviceID: discoveryService.serviceID, generation: .init(rawValue: 9))
            : discoveryService
        let lease = try DeviceLease(id: UUID(), request: processCap, capability: capability(for: processCap),
            serviceGeneration: generation, expiresAt: .init(uptimeNanoseconds: 80), now: .init(uptimeNanoseconds: 10))
        let subjects: [EvidenceSubjectID] = process == .missingAppSubject ? [.device(request.deviceID)]
            : [.device(request.deviceID), .installedApplication(request.application.key)]
        let observedAt = MonotonicInstant(uptimeNanoseconds: 5)
        let result: DeviceObservationResult
        let evidence: DeviceObservationEvidence
        if process == .unavailable {
            let issue = Failure(classification: .init(domain: .device, code: .unavailable, phase: .observing,
                                                       retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .none))
            result = .unavailable(issue)
            evidence = .unavailable
        } else {
            let value: DeviceObservedValue = switch process {
            case .absent: .process(nil)
            case .otherPID: .process(try ProcessSnapshot(bundleID: request.application.key.effectiveBundleID, processID: 54,
                                                        generation: request.process.deviceGeneration, evidence: proof))
            case .heartbeat: .heartbeat(try DeviceHeartbeatSnapshot(checkedAt: observedAt,
                intervalNanoseconds: 100_000_000, reachable: true, evidence: proof))
            default: .process(request.process.snapshot)
            }
            result = .query(try DeviceQueryObservation(id: .init(rawValue: UUID()), operation: context.operation,
                scope: context.scope, generations: context.generations, observedAt: observedAt,
                subjectIDs: subjects, value: value, evidence: proof))
            evidence = .readBackVerified
        }
        let observation = try DeviceObservation(result: result, observedSubjects: subjects, backendCode: nil, evidence: evidence)
        return .init(capability: try capability(for: request.capabilityRequest, status: capabilityStatus), facts: facts,
            permission: permission ?? self.permission(.satisfied), processLease: lease, processObservation: observation)
    }

    func owner(_ sample: DeveloperModeAndPermissions.Readback) -> DeveloperModeAndPermissions {
        DeveloperModeAndPermissions(clock: clock, read: { _ in sample }, current: { _ in request })
    }
}

private final class PermissionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10
    private var reads = 0
    private var advance: (Int, UInt64)?

    func set(_ value: UInt64) { lock.withLock { tick = value } }

    func advanceOnRead(_ count: Int, to value: UInt64) {
        lock.withLock { advance = (count, value) }
    }

    func now() -> MonotonicInstant {
        lock.withLock {
            reads += 1
            if let advance, advance.0 == reads { tick = advance.1 }
            return .init(uptimeNanoseconds: tick)
        }
    }
}

private actor PermissionSelection {
    var request: JITRequest

    init(_ request: JITRequest) { self.request = request }
    func replace(with value: JITRequest) { request = value }
    func current() -> JITRequest { request }
}

private actor PermissionGate {
    private var held: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            held = $0
            waiting?.resume()
            waiting = nil
        }
    }

    func wait() async {
        if held == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func resume() {
        held?.resume()
        held = nil
    }
}
