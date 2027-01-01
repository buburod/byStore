import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

private typealias Mounting = DeveloperImageMounting

final class BSTJIT0009Tests: XCTestCase {
    func testLegacySignatureAndPersonalizedManifestUseSelectedServiceOnlyOnMount() async throws {
        for legacy in [true, false] {
            let f = try await ImageFixture(legacy: legacy)
            let workflow = f.workflow()
            try await workflow.prepare()
            XCTAssertEqual(f.clock.events, legacy ? ["approve"] : ["approve", "personalize"])
            XCTAssertEqual(f.request.plan.personalization, legacy ? .notRequired : .required)
            XCTAssertEqual(f.request.signature != nil, legacy)
            XCTAssertEqual(f.request.nonceDigest == nil, legacy)
            XCTAssertEqual(f.request.plan.trustcache == nil, legacy)
            guard case .mounted(let value) = try await workflow.mount(f.submitted) else { return XCTFail() }
            guard case .effect(let receipt) = value.result else { return XCTFail() }
            XCTAssertEqual(receipt.evidence.actualDigest, f.request.plan.imageDigest.digest)
            XCTAssertEqual(receipt.serviceGeneration, f.request.lease.serviceGeneration)
            XCTAssertEqual(receipt.effectID, f.submitted.intent.effectID)
            XCTAssertEqual(f.clock.events.suffix(4), ["query", "mount", "query", "close"])
            await reject(.staleGeneration) { _ = try await workflow.mount(f.submitted) }
            XCTAssertEqual(f.clock.events.filter { $0 == "mount" }.count, 1)
        }
    }

    func testPreparationCannotBeSkippedOrReplayApprovalAcrossActors() async throws {
        let f = try await ImageFixture()
        let first = f.workflow()
        await reject(.staleGeneration) { _ = try await first.mount(f.submitted) }
        try await first.prepare()
        await reject(.staleGeneration) { try await first.prepare() }
        await reject(.userRejected) { try await f.workflow().prepare() }
        XCTAssertEqual(f.clock.events, ["approve", "personalize"])
    }

    func testUnapprovedOrMismatchedDecisionNeverReachesPersonalization() async throws {
        for mode in [ImageFixture.Mode.reject, .otherAttempt, .expiredConsent] {
            let f = try await ImageFixture(mode)
            await reject(mode == .expiredConsent ? .deadlineExceeded : .userRejected) { try await f.workflow().prepare() }
            XCTAssertTrue(f.clock.events.isEmpty)
        }
    }

    func testDeniedCorruptMismatchedAndUnverifiedPersonalizationCannotMount() async throws {
        for mode in [ImageFixture.Mode.denied, .corrupt, .unverified, .wrongTicket] {
            let f = try await ImageFixture(mode)
            let workflow = f.workflow()
            await reject(mode == .denied ? .userRejected : .integrityFailure) { try await workflow.prepare() }
            await reject(.staleGeneration) { _ = try await workflow.mount(f.submitted) }
            XCTAssertEqual(f.clock.events, ["approve", "personalize"])
        }
    }

    func testLegacyAndPersonalizedChallengesCannotBeInterchanged() async throws {
        for legacy in [true, false] {
            let f = try await ImageFixture(legacy: legacy)
            XCTAssertThrowsError(try f.changingNonce(legacy ? ImageFixture.digest(111) : nil)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
    }

    func testWrongBuildArchitectureAndUnsupportedCellHaveNoAuthority() async throws {
        let f = try await ImageFixture(.unsupported)
        let s = f.selection
        for (major, build, architecture) in [(16, s.operatingSystemBuild, "arm64"), (17, "other", "arm64"),
                                             (17, s.operatingSystemBuild, "other")] {
            XCTAssertThrowsError(try DdiAcquisition.Selection(target: s.target, operatingSystemMajor: major,
                operatingSystemBuild: build, architecture: .init(architecture), inputs: s.inputs)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        await reject(.unavailable) { try await f.workflow().prepare() }
        XCTAssertTrue(f.clock.events.isEmpty)
    }

    func testReplacedNonceOrGenerationAndUnsubmittedEffectPreventDispatch() async throws {
        for mode in [ImageFixture.Mode.changedNonce, .changedDevice, .normal] {
            let f = try await ImageFixture(mode)
            let workflow = f.workflow()
            try await workflow.prepare()
            let effect = mode == .normal ? OperationEffect(intent: f.submitted.intent) : f.submitted
            await reject(mode == .normal ? .invalidInput : .staleGeneration) { _ = try await workflow.mount(effect) }
            XCTAssertFalse(f.clock.events.contains("mount"))
        }
    }

    func testExpiredOrCancelledPersonalizationStopsBeforeMount() async throws {
        for mode in [ImageFixture.Mode.expirePreparation, .cancelPreparation] {
            let f = try await ImageFixture(mode)
            let workflow = f.workflow()
            let task = Task { try await workflow.prepare() }
            await reject(mode == .expirePreparation ? .deadlineExceeded : .cancelled) { try await task.value }
            XCTAssertFalse(f.clock.events.contains("mount"))
        }
    }

    func testMissingReplyAndImageMismatchRemainRecoverableWithoutRetry() async throws {
        for mode in [ImageFixture.Mode.disconnect, .wrongImage] {
            let f = try await ImageFixture(mode)
            let workflow = f.workflow()
            try await workflow.prepare()
            guard case .reconciliationRequired(let effect, let observation, let failure) =
                try await workflow.mount(f.submitted) else { return XCTFail() }
            XCTAssertEqual(effect, f.submitted.intent)
            XCTAssertEqual(failure.code, mode == .disconnect ? .unknownOutcome : .partialEffect)
            XCTAssertEqual(observation?.evidence, mode == .disconnect ? nil : .serviceCompleted)
            XCTAssertEqual(f.clock.events.last, "close")
            await reject(.staleGeneration) { _ = try await workflow.mount(f.submitted) }
        }
    }

    func testCancellationAndExpiryPreserveValidatedReadbackWithoutGrant() async throws {
        for mode in [ImageFixture.Mode.cancelAfterRead, .expireAfterRead, .shortEffect, .expireDuringCheck] {
            let f = try await ImageFixture(mode)
            let workflow = f.workflow()
            try await workflow.prepare()
            let result = try await Task { try await workflow.mount(f.submitted) }.value
            guard case .reconciliationRequired(let effect, let observation, let failure) = result else {
                XCTFail("Accepted invalidated mount for \(mode)")
                continue
            }
            XCTAssertEqual(effect, f.submitted.intent)
            XCTAssertEqual(observation?.evidence, .readBackVerified)
            XCTAssertEqual(failure.code, mode == .cancelAfterRead ? .cancelled : .deadlineExceeded)
            XCTAssertEqual(failure.attemptID, effect.attemptID)
            XCTAssertEqual(f.clock.events.last, "close")
            for value: Any in [f.request, result, failure] {
                let text = String(describing: value) + String(reflecting: value)
                for secret in ["private-image", effect.attemptID.rawValue.uuidString, f.request.lease.target.rawValue.uuidString] {
                    XCTAssertFalse(text.contains(secret))
                }
            }
        }
    }

    private func reject(_ expected: FailureCode, _ run: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await run(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-image"))
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private final class ImageClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10
    private var entries: [String] = []
    private var approvals: Set<DecisionID> = []
    var events: [String] { lock.withLock { entries } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func set(_ n: UInt64) { lock.withLock { time = n } }
    func record(_ item: String) { lock.withLock { entries.append(item) } }
    func consume(_ id: DecisionID) -> Bool { lock.withLock { approvals.insert(id).inserted } }
}

private struct ImageFixture: Sendable {
    enum Mode: Sendable {
        case normal, reject, otherAttempt, expiredConsent, denied, corrupt, unverified, wrongTicket, unsupported
        case changedNonce, changedDevice, expirePreparation, cancelPreparation, disconnect, wrongImage
        case cancelAfterRead, expireAfterRead, shortEffect, expireDuringCheck
    }
    let clock = ImageClock()
    let mode: Mode
    let selection: DdiAcquisition.Selection
    let stage: DdiAcquisition.Staged
    let request: Mounting.Request
    let submitted: OperationEffect
    let binding: IDeviceCommandBinding
    let lookup: IDeviceQuerySelection

    static func digest(_ n: UInt8) throws -> SHA256Digest { try SHA256Digest(bytes: Data(repeating: n, count: 32)) }

    init(_ mode: Mode = .normal, legacy: Bool = false) async throws {
        self.mode = mode
        let device = DeviceID(UUID())
        let scope = try Scope(installationID: .init(UUID()), deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
        let op = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let context = DeviceRequestContext(operation: op, scope: scope, generations: generations,
                                           deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let hash = try Self.digest(4)
        let session = NativeSessionBinding(scope: scope, id: UUID(), configuration: .init(
            scope: try .init(installationID: scope.installationID, deviceID: device), schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: hash)
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: hash,
            osBuild: legacy ? "20A001" : "23A100", deviceFamily: "phone", protocolKind: legacy ? .lockdown : .remotePairing,
            route: .usb, service: .init("image"), featureVariant: "fixture")
        func issue(_ cap: DeviceCapability) throws -> (CapabilityRequest, DeviceLease) {
            let request = try CapabilityRequest(target: device, capability: cap, key: key, context: context)
            let now = MonotonicInstant(uptimeNanoseconds: 1)
            let snapshot = try CapabilitySnapshot(target: device, capability: cap, key: key,
                status: .qualified(.init(UUID())), generations: generations, observedAt: now, expiresAt: context.deadline.instant)
            return try (request, DeviceLease(id: UUID(), request: request, capability: snapshot,
                serviceGeneration: .init(serviceID: key.service, generation: .init(rawValue: 7)),
                expiresAt: context.deadline.instant, now: now))
        }
        let query = try issue(.developerImageQuery)
        lookup = .init(request: context, lease: query.1, session: session)
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: key.protocolKind,
            liveIdentifier: .init("private-image-peer"), publicKeyFingerprint: .init(digest: hash))
        let identity = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: nil,
            operatingSystemBuild: key.osBuild, evidence: .init(level: .cryptographicallyVerified))
        let target = try DeveloperTarget(identity: identity, architecture: .init("arm64"),
            personalization: legacy ? .notRequired : .required, capabilityRequest: query.0)
        func asset(_ n: UInt8) throws -> DdiAcquisition.Asset {
            let digest = ArtifactContentDigest(digest: try Self.digest(n))
            let spec = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest.digest)),
                operation: op, scope: scope, generations: generations,
                source: .remote(XCTUnwrap(URL(string: "https://private-image.example/\(n)"))),
                expectedDigest: digest, expectedByteCount: 128, deadline: context.deadline)
            return try .init(input: spec, origin: DeveloperImageOrigin(source: spec.source, evidence: .init(level: .cryptographicallyVerified,
                expectedDigest: digest.digest, actualDigest: digest.digest), expectedDigest: digest))
        }
        let assets: DdiAcquisition.Inputs = try legacy ? .legacy(image: asset(11), signature: asset(12)) :
            .personalized(image: asset(11), trustcache: asset(13), manifest: asset(14))
        selection = try DdiAcquisition.Selection(target: target, operatingSystemMajor: legacy ? 16 : 17,
            operatingSystemBuild: key.osBuild, architecture: target.architecture, inputs: assets)
        let acquisition = DdiAcquisition(readAuthority: { s in
            .approved(selection: s, currentTarget: s.target, operatingSystemMajor: s.operatingSystemMajor)
        }, acquire: { input, _ in
            let ref = try ArtifactRef(id: .init(digest: XCTUnwrap(input.expectedDigest), kind: .init("fixture")),
                                      byteCount: 128, storageReferenceID: UUID())
            return try ArtifactLease(id: UUID(), artifact: ref, operation: op, scope: scope, generations: generations,
                                     deadline: context.deadline, issuedAt: .init(uptimeNanoseconds: 1))
        }, verify: { lease, _ in
            let all = VerificationDimension.allCases
            return try VerificationReport(artifact: lease.artifact, policy: .init(revision: 1, requiredDimensions: Set(all)),
                findings: all.map { try .init(dimension: $0, status: .passed, evidence: .init(level: .cryptographicallyVerified)) })
        }, release: { _ in }, clock: clock)
        stage = try await acquisition.stage(selection, policy: .init())
        let decision = try DecisionRequest(id: .init(UUID()), operationID: op.operationID, attemptID: op.attemptID,
            generations: generations, deadline: mode == .expiredConsent ? .init(instant: .init(uptimeNanoseconds: 10)) : context.deadline,
            choices: [.approve, .reject])
        let answer = DecisionAnswer(requestID: decision.id, operationID: op.operationID,
            attemptID: mode == .otherAttempt ? .init(UUID()) : op.attemptID, generations: generations,
            choice: mode == .reject ? .reject : .approve)
        let service = try issue(legacy ? .mountLegacyImage : .mountPersonalizedImage)
        request = try Mounting.Request(stage: stage, nonceDigest: legacy ? nil : Self.digest(15), prior: .absent,
                                       lease: service.1, decision: decision, answer: answer)
        let intent = EffectIntent(operationID: op.operationID, effectID: .init(UUID()), attemptID: op.attemptID,
            planVersion: .init(revision: 1, digest: hash), kind: .other, scope: scope, generations: generations,
            subjectIDs: request.command.subjectIDs, desiredDigest: request.command.desiredDigest,
            deadline: mode == .shortEffect || mode == .expireDuringCheck ? .init(instant: .init(uptimeNanoseconds: 50)) : context.deadline, requiresObservation: true)
        submitted = try .init(restoring: intent, status: .submitted, certainty: .unknown, receipt: nil, observation: nil)
        binding = .init(request: service.0, lease: service.1, session: session, command: request.command, submitted: submitted)
    }

    func changingNonce(_ nonce: SHA256Digest?) throws -> Mounting.Request {
        try .init(stage: stage, nonceDigest: nonce, prior: .absent, lease: request.lease,
                  decision: request.decision, answer: request.answer)
    }

    func workflow() -> Mounting {
        Mounting(request: request, clock: clock, authorize: { candidate, check in
            XCTAssertEqual(candidate, request)
            switch check {
            case .consumeApproval:
                if mode == .unsupported { throw binding.failure(.unavailable) }
                guard clock.consume(candidate.decision.id) else { throw binding.failure(.userRejected) }
                clock.record("approve")
            case .submitted(let effect):
                XCTAssertEqual(effect, submitted)
                if mode == .changedNonce { return try changingNonce(Self.digest(18)) }
                if mode == .changedDevice { throw binding.failure(.staleGeneration) }
            case .readback(let intent):
                XCTAssertEqual(intent, submitted.intent)
                if mode == .expireDuringCheck { clock.set(50) }
            case .revalidate: break
            }
            return request
        }, personalize: { input in
            clock.record("personalize")
            if mode == .denied { throw binding.failure(.userRejected) }
            if mode == .cancelPreparation { withUnsafeCurrentTask { $0?.cancel() } }
            if mode == .expirePreparation { clock.set(100) }
            let ref = try Self.digest(19)
            return try .init(request: mode == .wrongTicket ? changingNonce(Self.digest(20)) : input,
                evidence: .init(level: mode == .unverified ? .claim : .cryptographicallyVerified,
                                expectedDigest: ref, actualDigest: mode == .corrupt ? nil : ref))
        }, mount: { input, proof, operation in
            XCTAssertEqual(input, request)
            XCTAssertEqual(operation, submitted)
            XCTAssertEqual(proof?.request, input.plan.personalization == .required ? input : nil)
            let result = try await selected()
            if mode == .cancelAfterRead { withUnsafeCurrentTask { $0?.cancel() } }
            if mode == .expireAfterRead { clock.set(100) }
            if mode == .shortEffect { clock.set(50) }
            return result
        })
    }

    private func selected() async throws -> DeviceObservation {
        typealias Adapter = IDeviceDeveloperServices
        let lease = binding.lease
        let native = try NativeOwnerContext(deviceID: lease.target, generations: lease.generations,
            serviceGeneration: lease.serviceGeneration, session: binding.session)
        let service = Adapter.Service { command, _, _ in
            XCTAssertEqual(command, request.command)
            clock.record("mount")
            return mode == .disconnect ? .disconnected : .acknowledged(imageBytes: 128)
        }
        let result = await NativeHandleOwner.acquire(context: native, executor: try NativeBlockingExecutor(deviceID: lease.target),
            deadline: submitted.intent.deadline, clock: clock,
            allocator: .init(allocate: { .success(service) }, release: { _ in clock.record("close"); return nil }))
        guard case .acquired(let handle) = result else { throw binding.failure(.unavailable) }
        let admission = Adapter.Admission.image(request.plan, legacySignature: request.signature, nonceDigest: request.nonceDigest)
        let adapter = Adapter(binding: binding, admission: admission, service: handle, current: { (binding, admission) },
            read: { query in
                XCTAssertEqual(query, .developerImage)
                let after = clock.events.contains("mount")
                clock.record("query")
                clock.set(after ? 14 : 12)
                let hash = request.plan.imageDigest.digest
                let mounted: DeveloperImageState = request.plan.personalization == .required ? .personalizedMounted(hash) : .legacyMounted(hash)
                let evidence = RedactedEvidence(level: .independentlyObserved)
                let snapshot = DeveloperImageSnapshot(state: after && mode != .wrongImage ? mounted : .notMounted, evidence: evidence)
                let subjects: [EvidenceSubjectID] = [.device(lease.target)]
                let value = try DeviceQueryObservation(id: .init(UUID()), operation: lease.operation, scope: lease.scope,
                    generations: lease.generations, observedAt: clock.now(), subjectIDs: subjects,
                    value: .developerImage(snapshot), evidence: evidence)
                return try .init(selection: lookup, value: .init(result: .query(value), observedSubjects: subjects,
                                                                backendCode: nil, evidence: .readBackVerified), debug: nil)
            }, clock: clock, date: Date.init)
        do {
            let value = try await adapter.perform()
            _ = await handle.close()
            return value
        } catch { _ = await handle.close(); throw error }
    }
}
