@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTJIT0004Tests: XCTestCase {
    func testExactSelectedHTTPSAndDurablePartialAcknowledgementAcrossReopen() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open()
        let server = Server()
        let subject = fixture.client(store: store, server: server)
        let outcome = try await fixture.submit(subject)
        guard case .acknowledged(let acknowledgement) = outcome else { return XCTFail("Expected acknowledged effect") }
        XCTAssertEqual(acknowledgement.evidence.level, .serviceAcknowledged)
        let effect = try XCTUnwrap(acknowledgement.snapshot.effects.first)
        XCTAssertEqual(effect.intent.kind, .jitMutation)
        XCTAssertEqual(effect.status, .acknowledged)
        XCTAssertEqual(effect.certainty, .partial)
        XCTAssertNil(effect.observation)
        for text in [String(describing: acknowledgement), String(reflecting: acknowledgement)] {
            XCTAssertFalse(text.contains(fixture.peer.liveIdentifier.rawValue))
            XCTAssertFalse(text.contains(Fixture.host))
        }
        let calls = await server.calls
        XCTAssertEqual(calls, [fixture.expectedURL])
        try await store.close()

        let reopened = try await f.open()
        let recovered = fixture.client(store: reopened, server: server)
        guard case .existing(let live) = try await fixture.submit(recovered) else {
            return XCTFail("Restart must read the exact pre-existing attempt")
        }
        XCTAssertEqual(live, acknowledgement.snapshot)
        let finalCount = await server.calls.count
        XCTAssertEqual(finalCount, 1)
        try await reopened.close()
    }

    func testAcknowledgementStillNeedsIndependentAndCurrentProcessObservation() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open()
        let subject = fixture.client(store: store, server: Server())
        guard case .acknowledged(let ack) = try await fixture.submit(subject) else {
            return XCTFail("Expected initial acknowledgement")
        }
        let serviceEvidence = try fixture.observation(level: .serviceAcknowledged)
        let oldEvidence = try fixture.observation(level: .independentlyObserved, observedAt: 9)
        let independentlyVerified = try fixture.observation(level: .independentlyObserved)
        let falseGrant = try await subject.corroborate(ack) { _ in serviceEvidence }
        let oldGrant = try await subject.corroborate(ack) { _ in oldEvidence }
        let confirmed = try await subject.corroborate(ack) { _ in independentlyVerified }
        XCTAssertNil(falseGrant)
        XCTAssertNil(oldGrant)
        XCTAssertEqual(confirmed, independentlyVerified)
        XCTAssertEqual(confirmed?.effectCertainty, .confirmed)
        try await store.close()
    }

    func testHTTPErrorFalsePositiveAndRedirectRemainUnknownWithoutReplay() async throws {
        for mode in [Server.Mode.httpError, .falsePositive, .redirect, .overLimit, .badEncoding, .timeout] {
            let f = try ArtifactRepositoryFixture()
            defer { f.cleanup() }
            let fixture = try Fixture(f)
            let store = try await f.open()
            let server = Server(mode: mode)
            let client = fixture.client(store: store, server: server)
            let outcome = try await fixture.submit(client)
            guard case .reconciliationRequired(let context, let failure, let journalFailure) = outcome else {
                return XCTFail("Invalid responses must preserve the admitted attempt")
            }
            XCTAssertEqual(context, fixture.request.context)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
            XCTAssertNil(journalFailure)
            let expected: FailureCode = mode == .httpError || mode == .redirect || mode == .timeout
                ? .transportFailure : .unknownOutcome
            XCTAssertEqual(failure.code, expected)
            XCTAssertFalse(String(describing: failure).contains(Fixture.host))
            XCTAssertFalse(String(reflecting: failure).contains(fixture.peer.liveIdentifier.rawValue))
            guard case .existing(let snapshot) = try await fixture.submit(client) else {
                return XCTFail("Ambiguous dispatch must not be repeated")
            }
            XCTAssertEqual(snapshot.state, .recoveryRequired)
            XCTAssertEqual(snapshot.effectCertainty, .unknown)
            let calls = await server.calls
            XCTAssertEqual(calls, [fixture.expectedURL])
            try await store.close()
        }
    }

    func testWrongIdentityUnsupportedOSAndWrongRequestFailBeforeDispatch() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open()
        let server = Server()
        let initial = try await f.revision(store)
        await expect(.staleGeneration) {
            _ = try await fixture.submit(fixture.client(store: store, server: server, wrongPeer: true))
        }
        await expect(.unavailable) {
            _ = try await fixture.submit(fixture.client(store: store, server: server, osMajor: 16))
        }
        await expect(.invalidInput) {
            _ = try await fixture.submit(fixture.client(store: store, server: server), key: .init(UUID()))
        }
        let count = await server.calls.count
        XCTAssertEqual(count, 0)
        let after = try await f.revision(store)
        XCTAssertEqual(after, initial)
        try await store.close()
    }

    func testLegacyHTTPConsentIsExplicitOriginBoundAndSingleUse() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f, legacy: true)
        let store = try await f.open()
        let server = Server()
        await expect(.userRejected) {
            _ = try await fixture.submit(fixture.client(store: store, server: server))
        }
        let before = await server.calls.count
        XCTAssertEqual(before, 0)
        let authority = ConsentOwner(expected: try XCTUnwrap(fixture.request.consent), scope: fixture.request.context.scope)
        let accepted = fixture.client(store: store, server: server, consume: { try await authority.consume($0, $1) })
        guard case .acknowledged = try await fixture.submit(accepted),
              case .existing = try await fixture.submit(accepted) else { return XCTFail("Expected one admitted HTTP request") }
        let calls = await server.calls
        let consumed = await authority.consumptions
        XCTAssertEqual(calls, [fixture.expectedURL])
        XCTAssertEqual(consumed, 1)
        try await store.close()

        let otherStore = try ArtifactRepositoryFixture()
        defer { otherStore.cleanup() }
        let altered = try Fixture(otherStore, legacy: true, host: "other.example.test")
        let reopened = try await otherStore.open()
        let refusing = altered.client(store: reopened, server: server, consume: { try await authority.consume($0, $1) })
        await expect(.userRejected) { _ = try await altered.submit(refusing) }
        let after = await server.calls
        XCTAssertEqual(after, calls)
        let journal = OperationJournalStore(store: reopened, schema: otherStore.schema)
        let refused = try await journal.journal(
            .read(altered.initial.operationID, scope: altered.initial.scope, generations: altered.initial.generations,
                  after: .init(rawValue: 0)), owner: .developerTools
        )
        guard case .snapshot(let rejected) = refused.outcome else { return XCTFail("Missing refusal record") }
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertEqual(rejected.failure?.code, .userRejected)
        XCTAssertTrue(rejected.effects.isEmpty)
        try await reopened.close()
    }

    func testDeviceChangeAfterHTTPReplyCannotDeliverAcknowledgement() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open()
        let server = Server()
        let subject = fixture.client(store: store, server: server, moveAfterReply: true)
        guard case .reconciliationRequired(let context, let failure, nil) = try await fixture.submit(subject) else {
            return XCTFail("Changed peer must leave the original attempt to reconcile")
        }
        XCTAssertEqual(context.operation, fixture.request.context.operation)
        XCTAssertEqual(failure.code, .staleGeneration)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        let actual = await server.calls
        XCTAssertEqual(actual, [fixture.expectedURL])
        try await store.close()
    }

    func testCancellationDeadlineAndStorageFailureDoNotStartRequest() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open(fault: .saveFailedBeforeCommit)
        let server = Server()
        let client = fixture.client(store: store, server: server)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.submit(client)
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        await expect(.deadlineExceeded) {
            _ = try await fixture.submit(fixture.client(store: store, server: server, clock: ExpiredSideJITClock()))
        }
        await expect(.persistenceFailure) { _ = try await fixture.submit(client) }
        let actual = await server.calls
        XCTAssertTrue(actual.isEmpty)
        try await store.close()
    }

    func testUnknownAdmissionAcknowledgementKeepsOriginalWithoutHTTP() async throws {
        let f = try ArtifactRepositoryFixture()
        defer { f.cleanup() }
        let fixture = try Fixture(f)
        let store = try await f.open(fault: .unknownAfterSave)
        let server = Server()
        let client = fixture.client(store: store, server: server)
        guard case .reconciliationRequired(_, let primary, nil) = try await fixture.submit(client) else {
            return XCTFail("Uncertain local admission must prevent HTTP dispatch")
        }
        XCTAssertEqual(primary.effectCertainty, .unknown)
        try await store.close()
        let reopened = try await f.open()
        guard case .existing(let snapshot) = try await fixture.submit(fixture.client(store: reopened, server: server)) else {
            return XCTFail("Reopen must rediscover the original admission")
        }
        XCTAssertEqual(snapshot, fixture.initial)
        let actual = await server.calls
        XCTAssertTrue(actual.isEmpty)
        try await reopened.close()
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("Expected typed rejection") }
        catch let failure as Failure { XCTAssertEqual(failure.code, code) }
        catch { XCTFail("Unexpected error type: \(type(of: error))") }
    }
}

private struct Fixture: Sendable {
    static let host = "private-jit.example.test"
    let storage: ArtifactRepositoryFixture
    let peer: PairingPeerBinding
    let request: JITRequest
    let prerequisites: DeveloperPrerequisites
    let initial: OperationSnapshot
    let expectedURL: URL
    let identity: DeviceIdentitySnapshot

    init(_ storage: ArtifactRepositoryFixture, legacy: Bool = false, host: String = Self.host) throws {
        self.storage = storage
        let device = DeviceID(UUID())
        let app = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.synthetic.editor"))
        let bound = InstalledApplicationRevisionBinding(installedApplicationID: .init(UUID()), key: app,
            revision: try .init(rawValue: 1))
        let operation = storage.newOperation()
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 5))
        let scope = try Scope(installationID: storage.installation, deviceID: device, appID: .installed(app))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: storage.deadline)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 38, count: 32))
        let independent = RedactedEvidence(level: .independentlyObserved)
        let image = RedactedEvidence(level: .cryptographicallyVerified)
        peer = PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: try .init("SYNTHETIC-PRIVATE-PEER"), publicKeyFingerprint: .init(digest: digest))
        identity = try DeviceIdentitySnapshot(peer: peer, model: "Fixture phone", productType: "Fixture1,1",
            operatingSystemBuild: "23B321", evidence: image)
        let process = try JITProcessIdentity(deviceID: device, application: bound,
            snapshot: ProcessSnapshot(bundleID: app.effectiveBundleID, processID: 47, generation: .init(rawValue: 3),
                                      evidence: independent),
            processStartObservationID: .init(UUID()), processGeneration: .init(rawValue: 1))
        let origin = try JITServerOrigin(URL(string: "\(legacy ? "http" : "https")://\(host):8443")!)
        let consent: JITServerConsent?
        if legacy {
            let offer = try DecisionRequest(id: .init(UUID()), operationID: operation.operationID,
                attemptID: operation.attemptID, generations: generations, deadline: context.deadline, choices: [.approve, .reject])
            let answer = DecisionAnswer(requestID: offer.id, operationID: operation.operationID, attemptID: operation.attemptID,
                generations: generations, choice: .approve)
            consent = try JITServerConsent(origin: origin, request: offer, answer: answer)
        } else {
            consent = nil
        }
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "fixture", revision: "1"),
            artifactDigest: digest, osBuild: identity.operatingSystemBuild, deviceFamily: "Fixture", protocolKind: .remotePairing,
            route: .localNetwork, service: .init("process-query"), featureVariant: "fixture")
        let capability = try CapabilityRequest(target: device, capability: .processQuery, key: key, context: context)
        request = try JITRequest(context: context, application: bound, process: process, protocolKind: .remotePairing,
            executionPath: .server(origin), consent: consent, interactionPolicy: .foreground, capabilityRequest: capability,
            requiredServices: [])
        let expires = MonotonicInstant(uptimeNanoseconds: 80)
        let capabilityState = try CapabilitySnapshot(target: device, capability: .processQuery, key: key,
            status: .qualified(.init(UUID())), generations: generations, observedAt: .init(uptimeNanoseconds: 5), expiresAt: expires)
        let kinds: [DeveloperPrerequisiteKind] = [.deviceUnlocked, .developerModeEnabled, .applicationRunning,
            .compatibleDeveloperImage, .trustcacheAvailable, .manifestAvailable]
        let facts = try kinds.map { kind in
            try DeveloperPrerequisiteFact(kind: kind, state: .satisfied, observationID: .init(UUID()), evidence: independent,
                generations: generations, process: kind == .applicationRunning ? process : nil,
                observedAt: .init(uptimeNanoseconds: 5), expiresAt: expires)
        }
        prerequisites = try DeveloperPrerequisites(request: request, capability: capabilityState, facts: facts)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: generations, deadline: .init(instant: Date(timeIntervalSince1970: 1_900_000_000)),
            interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: context.deadline)
        initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        expectedURL = origin.url.appendingPathComponent(peer.liveIdentifier.rawValue).appendingPathComponent(app.effectiveBundleID.rawValue)
    }

    func submit(_ client: SideJITServerIntegration, key: RequestID? = nil) async throws -> SideJITServerIntegration.Result {
        try await client.submit(request, selectedPeer: peer, prerequisites: prerequisites, initial: initial,
                                idempotencyKey: key ?? initial.plan.requestID)
    }

    func client(
        store: PrivateStore, server: Server, wrongPeer: Bool = false, osMajor: Int = 17, moveAfterReply: Bool = false,
        consume: SideJITServerIntegration.ConsumeLegacyConsent? = nil, clock: (any MonotonicClock)? = nil
    ) -> SideJITServerIntegration {
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        return SideJITServerIntegration(journal: journal.journal, current: { _ in
            let currentPeer: DeviceIdentitySnapshot
            let called = await server.calls.count
            if wrongPeer || (moveAfterReply && called > 0) {
                let different = PairingPeerBinding(deviceID: self.peer.deviceID, protocolKind: self.peer.protocolKind,
                    liveIdentifier: try .init("WRONG-PAIRED-DEVICE"), publicKeyFingerprint: self.peer.publicKeyFingerprint)
                currentPeer = try DeviceIdentitySnapshot(peer: different, model: nil, productType: nil,
                    operatingSystemBuild: self.identity.operatingSystemBuild, evidence: self.identity.evidence)
            } else {
                currentPeer = self.identity
            }
            return SideJITServerIntegration.LiveTarget(identity: currentPeer, scope: self.initial.scope,
                generations: self.initial.generations, configurationRevision: self.initial.plan.context.configurationRevision,
                osMajorVersion: osMajor, process: self.request.process, services: [], sessionGeneration: .init(rawValue: 1))
        }, consumeLegacyConsent: consume, transport: { try await server.send($0, deadline: $1) }, clock: clock ?? storage.clock)
    }

    func observation(level: EvidenceLevel, observedAt: UInt64 = 10) throws -> JITObservation {
        let evidence = RedactedEvidence(level: level)
        let state: JITObservationState = level == .serviceAcknowledged ? .serverAcknowledged(evidence) : .independentlyVerified(evidence)
        return try JITObservation(sessionID: .init(UUID()), sessionGeneration: .init(rawValue: 1), request: request,
            serviceGenerations: [], state: state, observedAt: .init(uptimeNanoseconds: observedAt), expiresAt: .init(uptimeNanoseconds: 30))
    }
}

private actor Server {
    enum Mode: Sendable { case success, httpError, falsePositive, redirect, overLimit, badEncoding, timeout }
    let mode: Mode
    private(set) var calls: [URL] = []

    init(mode: Mode = .success) { self.mode = mode }

    func send(_ url: URL, deadline: MonotonicDeadline) throws -> SideJITServerIntegration.Response {
        calls.append(url)
        let success = Data("\"Enabled JIT for example.synthetic.editor\"\n".utf8)
        switch mode {
        case .success: return .init(url: url, statusCode: 200, body: success)
        case .httpError: return .init(url: url, statusCode: 503, body: success)
        case .falsePositive:
            return .init(url: url, statusCode: 200, body: Data("Error: Enabled JIT for sensitive fixture".utf8))
        case .redirect:
            return .init(url: URL(string: "http://different.example.test/")!, statusCode: 302, body: success)
        case .overLimit: return .init(url: url, statusCode: 200, body: success + Data(repeating: 65, count: 4_096))
        case .badEncoding: return .init(url: url, statusCode: 200, body: Data([255, 254]))
        case .timeout: throw URLError(.timedOut)
        }
    }
}

private actor ConsentOwner {
    let expected: JITServerConsent
    let scope: Scope
    private(set) var consumptions = 0

    init(expected: JITServerConsent, scope: Scope) {
        self.expected = expected
        self.scope = scope
    }

    func consume(_ consent: JITServerConsent, _ context: DeviceRequestContext) throws {
        guard consumptions == 0, expected == consent, scope == context.scope else {
            throw Failure(classification: FailureClassification(domain: .authorization, code: .userRejected,
                phase: .awaitingDecision, retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        consumptions += 1
    }
}

private struct ExpiredSideJITClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10_000_000_000) }
}
