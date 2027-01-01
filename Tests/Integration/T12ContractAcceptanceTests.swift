@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

/// Independent response and persistence oracles for the combined T12 lane.
/// All peers and response bytes are controlled. No device or server is contacted.
final class T12ContractAcceptanceTests: XCTestCase {
    func testExactServerTextRemainsPartialAcrossReplayAndRestart() async throws {
        try await withT12Fixture { f, store in
            let wire = T12Response()
            let client = f.client(store, wire)
            guard case .acknowledged(let reply) = try await f.submit(client) else { return XCTFail("No acknowledgement") }
            XCTAssertEqual(reply.evidence.level, .serviceAcknowledged)
            XCTAssertEqual(reply.snapshot.effectCertainty, .partial)
            XCTAssertNotEqual(reply.snapshot.state, .succeeded)
            let repeated = try await f.submit(client)
            guard case .existing(let existing) = repeated else { return XCTFail("Repeated request was dispatched") }
            XCTAssertEqual(existing, reply.snapshot)
            let calls = await wire.count()
            XCTAssertEqual(calls, 1)
            try await store.close()
            let reopened = try await f.storage.open()
            let read = try await f.read(reopened)
            XCTAssertEqual(read, reply.snapshot)
            try await reopened.close()
        }
    }

    func testHTMLBinaryErrorsAndMismatchedTextRemainUnknown() async throws {
        let cases: [Data] = [
            Data("<html><p>Enabled JIT for example.synthetic.editor</p></html>".utf8),
            Data("Error: Enabled JIT for example.synthetic.editor".utf8),
            Data("Enabled JIT for ".utf8), Data("enabled jit for application".utf8),
            Data("Enabled JIT for app\u{0000}private".utf8), Data([255, 254])
        ]
        for body in cases {
            try await withT12Fixture { f, store in
                let wire = T12Response(body: body)
                let client = f.client(store, wire)
                guard case .reconciliationRequired(let original, let failure, _) = try await f.submit(client) else {
                    return XCTFail("Untrusted text was accepted")
                }
                XCTAssertEqual(original, f.request.context)
                XCTAssertEqual(failure.effectCertainty, .unknown)
                let durable = try await f.read(store)
                XCTAssertEqual(durable.state, .recoveryRequired)
                XCTAssertTrue(durable.hasUnresolvedEffects)
                _ = try await f.submit(client)
                let calls = await wire.count()
            XCTAssertEqual(calls, 1)
            }
        }
    }

    func testWrongHTTPStatusAndTLSDowngradeNeverBecomeAcknowledged() async throws {
        for status in [199, 300, 302, 401, 503] {
            try await withT12Fixture { f, store in
                let wire = T12Response(status: status)
                guard case .reconciliationRequired = try await f.submit(f.client(store, wire)) else {
                    return XCTFail("HTTP status upgraded into a grant")
                }
                let calls = await wire.count()
            XCTAssertEqual(calls, 1)
            }
        }
        try await withT12Fixture { f, store in
            let wire = T12Response(downgrade: true)
            guard case .reconciliationRequired = try await f.submit(f.client(store, wire)) else {
                return XCTFail("Downgrade accepted")
            }
            let calls = await wire.count()
            XCTAssertEqual(calls, 1)
        }
    }

    func testExactResponseBudgetAndOneByteExcess() async throws {
        let marker = Data("Enabled JIT for example.synthetic.editor".utf8)
        for size in [4_096, 4_097] {
            try await withT12Fixture { f, store in
                let data = marker + Data(repeating: 32, count: size - marker.count)
                let wire = T12Response(body: data)
                let result = try await f.submit(f.client(store, wire))
                if size == 4_096 {
                    guard case .acknowledged(let value) = result else { return XCTFail("Exact budget rejected") }
                    XCTAssertEqual(value.snapshot.effectCertainty, .partial)
                } else {
                    guard case .reconciliationRequired = result else { return XCTFail("Over budget accepted") }
                }
            }
        }
    }

    func testCorroborationNeedsIndependentCurrentSessionAndProcess() async throws {
        try await withT12Fixture { f, store in
            let wire = T12Response()
            let client = f.client(store, wire)
            guard case .acknowledged(let acknowledgement) = try await f.submit(client) else { return XCTFail("Missing reply") }
            let partial = try await client.corroborate(acknowledgement) { request in
                try .init(sessionID: .init(UUID()), sessionGeneration: .init(rawValue: 1), request: request,
                    serviceGenerations: [], state: .serverAcknowledged(.init(level: .serviceAcknowledged)),
                    observedAt: .init(uptimeNanoseconds: 10), expiresAt: .init(uptimeNanoseconds: 80))
            }
            XCTAssertNil(partial)
            let proof = try await client.corroborate(acknowledgement) { request in
                try .init(sessionID: .init(UUID()), sessionGeneration: .init(rawValue: 1), request: request,
                    serviceGenerations: [], state: .independentlyVerified(.init(level: .independentlyObserved)),
                    observedAt: .init(uptimeNanoseconds: 10), expiresAt: .init(uptimeNanoseconds: 80))
            }
            XCTAssertEqual(proof?.effectCertainty, .confirmed)
            let original = try await f.read(store)
            XCTAssertEqual(original.effectCertainty, .partial)
            do {
                _ = try await client.corroborate(acknowledgement) { request in
                    try .init(sessionID: .init(UUID()), sessionGeneration: .init(rawValue: 2), request: request,
                        serviceGenerations: [], state: .independentlyVerified(.init(level: .independentlyObserved)),
                        observedAt: .init(uptimeNanoseconds: 10), expiresAt: .init(uptimeNanoseconds: 80))
                }
                XCTFail("Replaced session accepted")
            } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        }
    }
}

func withT12Fixture(_ run: (T12Fixture, PrivateStore) async throws -> Void) async throws {
    let files = try ArtifactRepositoryFixture()
    let store = try await files.open()
    do {
        try await run(T12Fixture(files), store)
        try await store.close()
        files.cleanup()
    } catch {
        try? await store.close()
        files.cleanup()
        throw error
    }
}

actor T12Response {
    private let body: Data
    private let status: Int
    private let downgrade: Bool
    private var calls = 0
    init(body: Data = Data("Enabled JIT for example.synthetic.editor".utf8), status: Int = 200, downgrade: Bool = false) {
        self.body = body
        self.status = status
        self.downgrade = downgrade
    }
    func count() -> Int { calls }
    func send(_ input: URL, deadline: MonotonicDeadline) throws -> SideJITServerIntegration.Response {
        calls += 1
        let actual = downgrade ? URL(string: input.absoluteString.replacingOccurrences(of: "https://", with: "http://"))! : input
        return .init(url: actual, statusCode: status, body: body)
    }
}
struct T12Fixture: Sendable {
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


    func submit(_ client: SideJITServerIntegration) async throws -> SideJITServerIntegration.Result {
        try await client.submit(request, selectedPeer: peer, prerequisites: prerequisites, initial: initial,
                                idempotencyKey: initial.plan.requestID)
    }

    func client(_ store: PrivateStore, _ wire: T12Response,
                current: (@Sendable () throws -> SideJITServerIntegration.LiveTarget)? = nil) -> SideJITServerIntegration {
        let journal = OperationJournalStore(store: store, schema: storage.schema)
        return SideJITServerIntegration(journal: journal.journal, current: { _ in
            if let current { return try current() }
            return self.live()
        }, transport: { url, deadline in try await wire.send(url, deadline: deadline) }, clock: storage.clock)
    }

    func live() -> SideJITServerIntegration.LiveTarget {
        .init(identity: identity, scope: initial.scope, generations: initial.generations,
            configurationRevision: initial.plan.context.configurationRevision, osMajorVersion: 17,
            process: request.process, services: [], sessionGeneration: .init(rawValue: 1))
    }

    func read(_ store: PrivateStore) async throws -> OperationSnapshot {
        let reply = try await OperationJournalStore(store: store, schema: storage.schema).journal(
            .read(initial.operationID, scope: initial.scope, generations: initial.generations, after: .init(rawValue: 0)),
            owner: .developerTools)
        guard case .snapshot(let value) = reply.outcome else { throw CocoaError(.fileReadUnknown) }
        return value
    }
}
