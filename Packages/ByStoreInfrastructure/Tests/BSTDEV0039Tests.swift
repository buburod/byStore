import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTDEV0039Tests: XCTestCase {
    func testExactLegacyAndPersonalizedImageObservations() async throws {
        for kind in [DeviceCapability.mountLegacyImage, .mountPersonalizedImage] {
            let f = try DeveloperFixture(kind)
            let result = try await f.submit(repeatAttempt: true)
            try verify(result, .confirmed, f)
            XCTAssertEqual(f.events, ["read", "submit", "read", "close"])
        }
    }

    func testStaleNonceOrManifestCannotReachSelectedHandle() async throws {
        let f = try DeveloperFixture(.mountPersonalizedImage)
        await fails(.staleGeneration) { try await f.submit(.changedNonce) }
        XCTAssertEqual(f.events, ["read", "close"])
        let wrong = try DeveloperFixture(.mountPersonalizedImage, invalid: true)
        await fails(.invalidInput) { try await wrong.submit() }
        XCTAssertEqual(wrong.events, ["close"])
    }

    func testUnexpectedPriorImagePreventsReplacement() async throws {
        let f = try DeveloperFixture(.mountLegacyImage)
        await fails(.staleGeneration) { try await f.submit(.alreadyMounted) }
        XCTAssertEqual(f.events, ["read", "close"])
    }

    func testImageSizeMalformedStatusAndDisconnectAreUncertain() async throws {
        for mode in [DeveloperFixture.Mode.size, .malformed, .lost] {
            let f = try DeveloperFixture(.mountPersonalizedImage)
            await fails(mode == .size ? .integrityFailure : .unknownOutcome, .unknown) { try await f.submit(mode) }
            XCTAssertEqual(f.events, ["read", "submit", "close"])
        }
    }

    func testMountAcknowledgementCannotOverrideDifferentOrStaleEvidence() async throws {
        for mode in [DeveloperFixture.Mode.wrongImage, .stale, .failed] {
            let f = try DeveloperFixture(.mountPersonalizedImage)
            try verify(try await f.submit(mode), mode == .wrongImage ? .partial : .unknown, f)
        }
    }

    func testDirectServiceTransitionsRequireIndependentSessionProof() async throws {
        for kind in [DeviceCapability.debugLaunch, .debugAttach, .detach] {
            let f = try DeveloperFixture(kind)
            try verify(try await f.submit(), .confirmed, f)
            for mode in [DeveloperFixture.Mode.noProof, .reusedPID, .claim] {
                let other = try DeveloperFixture(kind)
                try verify(try await other.submit(mode), .unknown, other)
            }
        }
    }

    func testChangedProcessOrWrongTargetDeniedBeforeSubmission() async throws {
        let f = try DeveloperFixture(.debugAttach)
        await fails(.staleGeneration) { try await f.submit(.otherProcess) }
        XCTAssertEqual(f.events, ["read", "close"])
        let wrong = try DeveloperFixture(.debugAttach, invalid: true)
        await fails(.invalidInput) { try await wrong.submit() }
        XCTAssertEqual(wrong.events, ["close"])
    }

    func testUnqualifiedServiceAndForeignScopeDenied() async throws {
        let f = try DeveloperFixture(.debugLaunch)
        await fails(.unavailable) { try await f.submit(.unsupported) }
        let other = try DeveloperFixture(.debugLaunch)
        await fails(.staleGeneration) { try await other.submit(replacement: f.binding) }
        XCTAssertEqual(f.events, ["close"])
        XCTAssertEqual(other.events, ["close"])
    }

    func testExpiryBeforeAndDuringBorrow() async throws {
        let early = try DeveloperFixture(.debugAttach)
        await fails(.deadlineExceeded) { try await early.submit(.expired) }
        XCTAssertEqual(early.events, ["close"])
        let late = try DeveloperFixture(.debugAttach)
        await fails(.unknownOutcome, .unknown) { try await late.submit(.expireDuring) }
        XCTAssertEqual(late.events, ["read", "submit", "close"])
    }

    func testCancelledBorrowDrainsAndDoesNotReplay() async throws {
        for kind in [DeviceCapability.mountLegacyImage, .debugAttach] {
            let f = try DeveloperFixture(kind)
            let work = Task { try await f.submit(.pause) }
            await f.started.wait()
            work.cancel()
            XCTAssertEqual(f.events, ["read", "submit"])
            f.finish.signal()
            await fails(.unknownOutcome, .unknown) { try await work.value }
            XCTAssertEqual(f.events.last, "close")
        }
    }

    func testServiceRejectionIsAttributedWithoutSensitiveData() async throws {
        let f = try DeveloperFixture(.debugAttach)
        let result = try await f.submit(.rejected)
        try verify(result, .unknown, f)
        XCTAssertEqual(result.backendCode, -8)
        XCTAssertEqual(f.events, ["read", "submit", "close"])
    }

    private func verify(_ result: DeviceObservation, _ expected: EffectCertainty, _ f: DeveloperFixture) throws {
        let intent = f.binding.intent
        try result.validate(for: intent, currentScope: intent.scope, currentGenerations: intent.generations)
        guard case .effect(let receipt) = result.result else { return XCTFail() }
        XCTAssertEqual(receipt.certainty, expected)
        XCTAssertEqual(receipt.serviceGeneration, f.binding.lease.serviceGeneration)
        XCTAssertEqual(result.evidence, expected == .confirmed ? .readBackVerified : .serviceCompleted)
        let text = "\(result) \(String(reflecting: result)) \(String(reflecting: f.admission))"
        XCTAssertFalse(text.contains("private.fixture"))
        XCTAssertFalse(text.contains(f.binding.lease.target.rawValue.uuidString))
    }

    private func fails<T>(_ code: FailureCode, _ certainty: EffectCertainty = .unavailable,
                          _ body: () async throws -> T) async {
        do { _ = try await body(); XCTFail("Unverified effect accepted") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertEqual(failure.effectCertainty, certainty)
            XCTAssertFalse("\(failure) \(String(reflecting: failure))".contains("private.fixture"))
        } catch { XCTFail("Missing typed failure") }
    }
}

private final class DeveloperFixture: MonotonicClock, @unchecked Sendable {
    typealias Adapter = IDeviceDeveloperServices
    enum Mode {
        case exact, changedNonce, alreadyMounted, size, malformed, lost, wrongImage, stale, failed, noProof
        case reusedPID, claim, otherProcess, unsupported, expired, expireDuring, pause, rejected
    }

    let binding: IDeviceCommandBinding
    let admission: Adapter.Admission
    let selection: IDeviceQuerySelection
    let started = DeveloperSignal()
    let finish = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var time: UInt64 = 10
    private var log: [String] = []
    var events: [String] { lock.withLock { log } }
    func record(_ event: String) { lock.withLock { log.append(event) } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func tick(_ value: UInt64) { lock.withLock { time += value } }

    init(_ kind: DeviceCapability, invalid: Bool = false) throws {
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("private.fixture"))
        let scope = try Scope(installationID: .init(UUID()), deviceID: device, appID: .installed(app))
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
        let op = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let hash = try Self.digest(4)
        let native = NativeSessionBinding(scope: scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: scope.installationID, deviceID: device), schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: hash)
        let image = kind == .mountLegacyImage || kind == .mountPersonalizedImage
        let legacy = kind == .mountLegacyImage || kind == .debugLaunch
        let service = DeviceServiceID(image ? "image" : "debug")
        let generation = ServiceGenerationReference(serviceID: service, generation: .init(rawValue: 2))
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: "23A100", deviceFamily: "phone", protocolKind: legacy ? .lockdown : .remotePairing,
            route: .usb, service: service, featureVariant: "fixture")
        let issued = MonotonicInstant(uptimeNanoseconds: 1)
        func issue(_ capability: DeviceCapability) throws -> (CapabilityRequest, CapabilitySnapshot, DeviceLease) {
            let request = try CapabilityRequest(target: device, capability: capability, key: key, context: context)
            let snapshot = try CapabilitySnapshot(target: device, capability: capability, key: key,
                status: .qualified(.init(rawValue: UUID())), generations: generations, observedAt: issued, expiresAt: context.deadline.instant)
            return try (request, snapshot, DeviceLease(id: UUID(), request: request, capability: snapshot,
                serviceGeneration: generation, expiresAt: context.deadline.instant, now: issued))
        }
        let query = try issue(image ? .developerImageQuery : .processQuery)
        selection = .init(request: context, lease: query.2, session: native)
        let command: DeviceCommand
        if image {
            let plan = try Self.image(query.0, legacy: legacy)
            admission = .image(plan, legacySignature: legacy ? try Self.artifact(14) : nil, nonceDigest: legacy ? nil : hash)
            command = legacy ? .mountLegacyDeveloperImage(target: device, artifact: plan.image.reference.id, expectedPriorState: .absent)
                : .mountPersonalizedDeveloperImage(target: device, artifact: plan.image.reference.id, expectedPriorState: .absent,
                                                  manifestDigest: invalid ? hash : try XCTUnwrap(plan.manifestDigest).digest)
        } else {
            let application = try InstalledApplicationRevisionBinding(installedApplicationID: .init(UUID()), key: app,
                                                                       revision: .init(rawValue: 1))
            let current = try XCTUnwrap(generations.device)
            let pid: UInt32 = invalid ? 42 : 41
            let process = try JITProcessIdentity(deviceID: device, application: application,
                snapshot: .init(bundleID: app.effectiveBundleID, processID: 41, generation: current,
                                evidence: .init(level: .independentlyObserved)),
                processStartObservationID: .init(UUID()), processGeneration: .init(rawValue: 7))
            let auth = try issue(legacy ? .debugLaunch : .debugAttach)
            let request = try JITRequest(context: context, application: application, process: process,
                protocolKind: key.protocolKind, executionPath: .direct, interactionPolicy: .foreground,
                capabilityRequest: auth.0, requiredServices: [generation])
            let kinds: [DeveloperPrerequisiteKind] = [.deviceUnlocked, .developerModeEnabled, .applicationRunning,
                .compatibleDeveloperImage, .trustcacheAvailable, .manifestAvailable, .requiredService(service)]
            let facts = try kinds.map {
                try DeveloperPrerequisiteFact(kind: $0, state: .satisfied, observationID: .init(UUID()),
                    evidence: .init(level: .independentlyObserved), generations: generations,
                    process: $0 == .applicationRunning ? process : nil, service: $0 == .requiredService(service) ? generation : nil,
                    observedAt: issued, expiresAt: context.deadline.instant)
            }
            admission = .debug(try DeveloperPrerequisites(request: request, capability: auth.1, facts: facts))
            switch kind {
            case .debugLaunch: command = .launchDebug(application: app, processGeneration: current)
            case .debugAttach: command = .attachDebug(application: app, processID: pid, processGeneration: current)
            default: command = .detachDebug(application: app, processID: pid, processGeneration: current)
            }
        }
        let selected = try issue(kind)
        let intent = OperationEffectIntent(operationID: op.operationID, effectID: .init(UUID()), attemptID: op.attemptID,
            planVersion: .init(revision: 1, digest: hash), kind: .other, scope: scope, generations: generations,
            subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest, priorDigest: command.expectedPriorDigest,
            deadline: context.deadline, requiresObservation: true)
        binding = .init(request: selected.0, lease: selected.2, session: native, command: command,
            submitted: try .init(restoring: intent, status: .submitted, certainty: .unknown, receipt: nil, observation: nil))
    }

    static func digest(_ n: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: Data(repeating: n, count: 32)) }

    static func artifact(_ n: UInt8) throws -> DeveloperImageArtifact {
        let ref = try ArtifactRef(id: .init(digest: .init(digest: digest(n)), kind: .init("fixture-\(n)")),
                                  byteCount: 128, storageReferenceID: UUID())
        let dimensions = VerificationDimension.allCases
        let report = try VerificationReport(artifact: ref, policy: .init(revision: 1, requiredDimensions: Set(dimensions)),
            findings: dimensions.map { try .init(dimension: $0, status: .passed, evidence: .init(level: .cryptographicallyVerified)) })
        return try DeveloperImageArtifact(reference: ref, verification: report)
    }

    static func image(_ request: CapabilityRequest, legacy: Bool) throws -> DeveloperImagePlan {
        let peer = try PairingPeerBinding(deviceID: request.target, protocolKind: request.key.protocolKind,
            liveIdentifier: .init("private-fixture"), publicKeyFingerprint: .init(digest: digest(2)))
        let identity = try DeviceIdentitySnapshot(peer: peer, model: "phone", productType: "test",
            operatingSystemBuild: request.key.osBuild, evidence: .init(level: .cryptographicallyVerified))
        let target = try DeveloperTarget(identity: identity, architecture: .init("arm64"),
            personalization: legacy ? .notRequired : .required, capabilityRequest: request)
        let artifact = try Self.artifact(11)
        let hash = artifact.digest
        let source = AcquisitionSource.remote(try XCTUnwrap(URL(string: "https://private.fixture/image")))
        let ctx = request.context
        let spec = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest(5))),
            operation: ctx.operation, scope: ctx.scope, generations: ctx.generations, source: source,
            expectedDigest: hash, expectedByteCount: artifact.reference.byteCount, deadline: ctx.deadline)
        let origin = try DeveloperImageOrigin(source: source, evidence: .init(level: .cryptographicallyVerified,
            expectedDigest: hash.digest, actualDigest: hash.digest), expectedDigest: hash)
        return try DeveloperImagePlan(target: target, acquisition: spec, origin: origin, image: artifact,
            trustcache: legacy ? nil : Self.artifact(12), manifest: legacy ? nil : Self.artifact(13),
            operatingSystemBuild: request.key.osBuild, architecture: target.architecture, personalization: target.personalization)
    }

    func submit(_ mode: Mode = .exact, repeatAttempt: Bool = false,
                replacement: IDeviceCommandBinding? = nil) async throws -> DeviceObservation {
        let lease = binding.lease
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: binding.session)
        let service = Adapter.Service { command, authorization, deadline in
            XCTAssertEqual(command, self.binding.command)
            XCTAssertEqual(authorization, self.admission)
            XCTAssertEqual(deadline, self.binding.intent.deadline)
            self.record("submit")
            switch mode {
            case .malformed: return .malformed
            case .lost: return .disconnected
            case .rejected: return .rejected(-8)
            case .size: return .acknowledged(imageBytes: 127)
            case .pause: self.started.signal(); self.finish.wait()
            case .expireDuring: self.tick(100)
            default: break
            }
            return .acknowledged(imageBytes: command.desiredDigest == nil ? nil : 128)
        }
        let result = await NativeHandleOwner.acquire(context: native, executor: try NativeBlockingExecutor(deviceID: lease.target),
            deadline: binding.intent.deadline, clock: self,
            allocator: .init(allocate: { .success(service) }, release: { _ in self.record("close"); return nil }))
        guard case .acquired(let owner) = result else { throw binding.failure(.unavailable) }
        let adapter = Adapter(binding: binding, admission: admission, service: owner, current: {
            if mode == .unsupported { throw self.binding.failure(.unavailable) }
            if mode == .changedNonce, self.events.contains("read"), case .image(let plan, _, _) = self.admission {
                return (self.binding, .image(plan, legacySignature: nil, nonceDigest: try Self.digest(23)))
            }
            return (replacement ?? self.binding, self.admission)
        }, read: { _ in try self.sample(mode) }, clock: self, date: Date.init)
        if mode == .expired { tick(100) }
        do {
            let result = try await adapter.perform()
            if repeatAttempt {
                do { _ = try await adapter.perform(); XCTFail("Duplicate submission") }
                catch let failure as Failure { XCTAssertEqual(failure.code, .unavailable) }
            }
            _ = await owner.close()
            return result
        } catch { _ = await owner.close(); throw error }
    }

    private func sample(_ mode: Mode) throws -> Adapter.Readback {
        let after = events.contains("submit")
        record("read")
        if after && mode == .failed { throw binding.failure(.transportFailure) }
        if mode != .stale { tick(1) }
        let value: DeviceObservedValue
        let subjects: [EvidenceSubjectID]
        var proof: Adapter.DebugConfirmation?
        let evidence = RedactedEvidence(level: .independentlyObserved)
        switch admission {
        case .image(let plan, _, _):
            let hash = plan.imageDigest.digest
            let mounted: DeveloperImageState = plan.personalization == .required ? .personalizedMounted(hash) : .legacyMounted(hash)
            let exact = after ? mode != .wrongImage : mode == .alreadyMounted
            value = .developerImage(.init(state: exact ? mounted : .notMounted, evidence: evidence))
            subjects = [.device(binding.lease.target)]
        case .debug(let facts):
            let process = facts.request.process
            value = .process(mode == .otherProcess ? nil : process.snapshot)
            subjects = binding.command.subjectIDs
            if after && mode != .noProof {
                let live = try JITProcessIdentity(deviceID: process.deviceID, application: process.application,
                    snapshot: process.snapshot, processStartObservationID: mode == .reusedPID ? .init(UUID()) : process.processStartObservationID,
                    processGeneration: process.processGeneration)
                proof = .init(process: live, effect: binding.intent, command: binding.command,
                    service: binding.lease.serviceGeneration, checkedAt: now(),
                    evidence: .init(level: mode == .claim ? .serviceAcknowledged : .independentlyObserved))
            }
        }
        let observation = try DeviceQueryObservation(id: .init(UUID()), operation: binding.lease.operation, scope: binding.lease.scope,
            generations: binding.lease.generations, observedAt: now(), subjectIDs: subjects, value: value, evidence: evidence)
        return try .init(selection: selection, value: .init(result: .query(observation), observedSubjects: subjects,
                                                            backendCode: nil, evidence: .readBackVerified), debug: proof)
    }
}

private final class DeveloperSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    private var continuation: CheckedContinuation<Void, Never>?
    func signal() {
        lock.withLock {
            ready = true
            continuation?.resume()
            continuation = nil
        }
    }
    func wait() async {
        await withCheckedContinuation { wait in
            lock.withLock {
                if ready { wait.resume() } else { continuation = wait }
            }
        }
    }
}
