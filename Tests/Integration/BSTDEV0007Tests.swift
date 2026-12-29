import ByStoreDomain
import Foundation
@testable import ByStoreInfrastructure
import XCTest

final class BSTDEV0007Tests: XCTestCase {
    func testRemotePairingUsesBoundTranscriptBeforeFirstLiveIdentifierAndNeverPromotesRecord() async throws {
        let f = try Selection()
        let b = try await f.bootstrap()
        XCTAssertEqual(b.identity.peer, f.selected.record.peer)
        XCTAssertEqual(f.state.events, ["open", "authenticate", "live", "release"])
        XCTAssertEqual(b.request.key.protocolKind, .remotePairing)
        XCTAssertFalse(String(reflecting: b).contains("private-"))
        XCTAssertFalse(String(describing: f.channel).contains("private-"))
        XCTAssertEqual(f.selected.record.revision, 1)
    }

    func testLockdownVerifiesExactTLSLeafKeyAndRejectsWrongOrUnavailableCertificateBeforeQuery() async throws {
        let good = try Selection(kind: .lockdown)
        let identity = try await good.bootstrap().identity
        XCTAssertEqual(identity.peer.protocolKind, .lockdown)
        for der in [try Selection.fixture("../BSTIDN0009/wrong-issuer.der"), Data(), Data(repeating: 1, count: 65537),
                    try Selection.fixture("synthetic-cert.der") + Data([0])] {
            let f = try Selection(kind: .lockdown)
            await reject(.integrityFailure) { try await f.bootstrap(channel: .lockdownTLS(leafDER: der)) }
            XCTAssertEqual(f.state.events, ["open", "authenticate", "release"])
        }
    }

    func testWrongProtocolPeerAndFailedHandshakeCannotStartLiveRead() async throws {
        let wrong = PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 7, count: 32)))
        for ch in [LibIMobileDeviceBackend.Channel.remotePairingTLSPSK(.remotePairingTranscript(wrong)),
                   .remotePairingTLSPSK(.lockdownSignature(wrong)),
                   .lockdownTLS(leafDER: try Selection.fixture("synthetic-cert.der"))] {
            let f = try Selection()
            await reject(.integrityFailure) { try await f.bootstrap(channel: ch) }
            XCTAssertEqual(f.state.events, ["open", "authenticate", "release"])
        }
        let f = try Selection()
        await reject(.unavailable) { try await f.bootstrap(fault: .authentication) }
        XCTAssertFalse(f.state.events.contains("live"))
    }

    func testDefaultBackendWrongServiceProtocolOrArtifactCannotEnterCPath() async throws {
        for fault in [ProbeFault.defaultBackend, .wrongArtifact, .wrongService, .wrongProtocol, .otherBackend] {
            let f = try Selection()
            await reject(.invalidInput) { try await f.bootstrap(fault: fault) }
            XCTAssertEqual(f.state.events, ["open", "release"])
        }
    }

    func testStaleSessionOrChangedCapabilityCannotAuthorizeIdentity() async throws {
        for fault in [ProbeFault.wrongSession, .changedKey] {
            let f = try Selection()
            await reject(.staleGeneration) { try await f.bootstrap(fault: fault) }
            XCTAssertFalse(f.state.events.contains("live"))
        }
        let f = try Selection()
        await reject(.staleGeneration) { try await f.bootstrap(fault: .changedAfterRead) }
        XCTAssertTrue(f.state.events.contains("live"))
    }

    func testMissingOrMismatchedLiveIdentityNeverUsesCachedPeer() async throws {
        for (fault, code) in [(ProbeFault.liveFailure, FailureCode.unavailable),
                              (.wrongUDID, .integrityFailure), (.wrongOS, .staleGeneration)] {
            let f = try Selection(kind: .lockdown)
            await reject(code) { try await f.bootstrap(fault: fault) }
            XCTAssertEqual(f.state.events, ["open", "authenticate", "live", "release"])
        }
    }

    func testCancellationDeadlineAndStorageFailureStopBeforeLiveRead() async throws {
        for (fault, code) in [(ProbeFault.cancel, FailureCode.cancelled), (.expire, .deadlineExceeded),
                              (.storage, .persistenceFailure)] {
            let f = try Selection()
            let job = Task { try await f.bootstrap(fault: fault) }
            await reject(code) { try await job.value }
            XCTAssertFalse(f.state.events.contains("live"))
            XCTAssertEqual(f.state.events.last, "release")
        }
    }

    func testCloseFailureRetainsPrimaryErrorAndDoesNotDoubleFree() async throws {
        let f = try Selection()
        await reject(.integrityFailure) { try await f.bootstrap(channel: .lockdownTLS(leafDER: Data()), fault: .cleanup) }
        XCTAssertEqual(f.state.events.filter { $0 == "release" }.count, 1)
    }

    func testMCInstallRequiresExactlyIntegerSuccessAndStillNeedsReadback() async throws {
        for capability in [DeviceCapability.profileInstall, .profileRemove] {
            let f = try Selection(capability: capability)
            let b = try await f.bootstrap()
            let reply = try b.mcInstallAcknowledgement(["Status": 0], current: f.selected)
            XCTAssertEqual(reply.level, .serviceAcknowledged)
            let malformed: [[String: Any]] = [[:], ["Status": "0"], ["Status": false], ["Status": 0.0],
                ["Status": -1], ["Status": Data()], ["Status": ["private-value"]], ["status": 0],
                ["Status": 0, "ErrorChain": ["private-error"]], ["Status": 0, "Error": "private-error"]]
            for body in malformed {
                XCTAssertThrowsError(try b.mcInstallAcknowledgement(body, current: f.selected)) {
                    self.checkSubmitted($0, .integrityFailure, f)
                }
            }
            XCTAssertThrowsError(try b.mcInstallAcknowledgement(["Status": 3], current: f.selected)) {
                self.checkSubmitted($0, .backendFailure, f)
            }
        }
    }

    func testProfileReplyRejectsMisagentDifferentSessionExpiredAndCancelled() async throws {
        let other = try Selection(service: "com.apple.misagent")
        let m = try await other.bootstrap()
        XCTAssertThrowsError(try m.mcInstallAcknowledgement(["Status": 0], current: other.selected))
        let f = try Selection()
        let b = try await f.bootstrap()
        XCTAssertThrowsError(try b.mcInstallAcknowledgement(["Status": 0], current: other.selected)) {
            self.checkSubmitted($0, .staleGeneration, f)
        }
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try b.mcInstallAcknowledgement(["Status": 0], current: f.selected)
        }
        do { _ = try await job.value; XCTFail("Cancelled acknowledgement") }
        catch { checkSubmitted(error, .cancelled, f) }
        f.state.expire()
        XCTAssertThrowsError(try b.mcInstallAcknowledgement(["Status": 0], current: f.selected)) {
            self.checkSubmitted($0, .deadlineExceeded, f)
        }
    }

    func testAFCRequiresExactQualificationAndShortWriteCannotBecomeInstallation() async throws {
        let f = try Selection(capability: .artifactTransfer, service: "com.apple.afc")
        let b = try await f.bootstrap()
        let file = CTransferAdapter.File(handle: 7, lastPacket: 0, send: { _, count in
            count = f.state.count("send") == 1 ? 1 : 0
            return 0
        }, receive: { _, _, _ in f.state.record("unexpected response"); return -1 })
        let owner = try await f.open(file)
        let q = try f.snapshot(.qualified(.init(rawValue: Selection.id(15))))
        let lease = try DeviceLease(id: Selection.id(16), request: b.request, capability: q,
            serviceGeneration: XCTUnwrap(f.selected.serviceGeneration), expiresAt: b.request.context.deadline.instant,
            now: f.state.now())
        let artifact = ArtifactID(digest: .init(digest: b.request.key.artifactDigest), kind: ArtifactKindID("fixture-ipa"))
        let cmd = DeviceCommand.transferArtifact(target: b.request.target, artifact: artifact,
            remoteStagingName: try DeviceStagingName("fixture.ipa"), expectedByteCount: 1)
        let ctx = b.request.context
        let effect = OperationEffectIntent(operationID: ctx.operation.operationID, effectID: .init(rawValue: Selection.id(17)),
            attemptID: ctx.operation.attemptID, planVersion: .init(revision: 1, digest: b.request.key.artifactDigest),
            kind: .artifactWrite, scope: ctx.scope, generations: ctx.generations,
            subjectIDs: [.device(b.request.target), .artifact(artifact)], desiredDigest: b.request.key.artifactDigest,
            deadline: ctx.deadline, requiresObservation: true)
        for unqualified in [try f.snapshot(.sourceAvailable), try f.snapshot(.qualificationPending([.deviceRuntime])),
                            try f.snapshot(q.status, key: f.capability(.otherBackend).key)] {
            XCTAssertThrowsError(try b.transfer(owner: owner, current: f.selected, qualification: unqualified,
                                                lease: lease, command: cmd, effect: effect))
        }
        let adapter = try b.transfer(owner: owner, current: f.selected, qualification: q,
                                     lease: lease, command: cmd, effect: effect)
        do {
            _ = try await adapter.write(Data([1]), at: 0, current: f.context)
            XCTFail("Short write cannot complete")
        } catch let error as Failure { checkSubmitted(error, .partialEffect, f) }
        _ = await adapter.close()
        XCTAssertEqual(f.state.events.suffix(4), ["open", "send", "send", "release"])
        XCTAssertFalse(f.state.events.contains("unexpected response"))
    }

    func testExplicitSelectionDoesNotPermitProxyPairingRecordDisclosure() async throws {
        let f = try Selection()
        _ = try await f.bootstrap()
        let proxy = CMetadataProxy()
        let client = try await proxy.start(local: CMetadataProxy.address, remote: CMetadataProxy.address)
        let payload = try PropertyListSerialization.data(fromPropertyList:
            ["MessageType": "ReadPairRecord", "PairRecordID": "private-id"], format: .xml, options: 0)
        var frame = Data()
        for v in [UInt32(16 + payload.count), 1, 8, 77] {
            withUnsafeBytes(of: v.littleEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        do { _ = try await proxy.admit(frame, client: client); XCTFail("Unexpected disclosure") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertFalse(String(reflecting: failure).contains("private-"))
        }
        await proxy.stop(client)
    }

    private func checkSubmitted(_ error: Error, _ code: FailureCode, _ f: Selection) {
        let failure = error as? Failure
        XCTAssertEqual(failure?.code, code)
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        XCTAssertEqual(failure?.recoveryAction, .reconcileEffect)
        XCTAssertEqual(failure?.operationID, f.selected.request.operation.operationID)
        XCTAssertEqual(failure?.attemptID, f.selected.request.operation.attemptID)
        XCTAssertFalse(String(reflecting: error).contains("private-"))
    }

    private func reject(_ code: FailureCode, _ body: () async throws -> LibIMobileDeviceBackend) async {
        do { _ = try await body(); XCTFail("Unexpected verified peer") }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code)
            XCTAssertFalse(String(describing: failure).contains("private-"))
            XCTAssertFalse(String(reflecting: failure).contains("private-"))
        } catch { XCTFail("Expected typed failure") }
    }
}

private enum ProbeFault: Sendable {
    case none, defaultBackend, otherBackend, wrongArtifact, wrongService, wrongProtocol, wrongSession,
         authentication, changedKey, changedAfterRead, liveFailure, wrongUDID, wrongOS, cancel, storage, expire, cleanup
}

private struct Selection: Sendable {
    let selected: IDevicePairingSelection
    let context: NativeOwnerContext
    let channel: LibIMobileDeviceBackend.Channel
    let feature: DeviceCapability
    let state = ProbeClock()

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    static func fixture(_ name: String) throws -> Data {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Packages/ByStoreInfrastructure/Tests/Resources/BSTIDN0002")
        let root = ProcessInfo.processInfo.environment["BYSTORE_PAIRING_TEST_RSA_FIXTURES"].map { URL(fileURLWithPath: $0) } ?? source
        return try Data(contentsOf: root.appendingPathComponent(name))
    }

    init(kind: PairingProtocol = .remotePairing, capability: DeviceCapability = .profileInstall,
         service: String = "com.apple.mobile.MCInstall.shim.remote") throws {
        feature = capability
        let d = DeviceID(rawValue: Self.id(1))
        let scope = try Scope(installationID: .init(rawValue: Self.id(2)), deviceID: d)
        let g = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        // Independent SHA-256 of synthetic-cert.der's PKCS#1 public key.
        let pin = try PublicKeyFingerprint(digest: .init(hex: "83efc9d56a39449fe9d2e96b8f92c91dea42d5d3f8d598bc4c5b3b2f97d91147"))
        let peer = try PairingPeerBinding(deviceID: d, protocolKind: kind,
            liveIdentifier: DevicePeerIdentifier("private-live-id"), publicKeyFingerprint: pin)
        channel = kind == .lockdown ? .lockdownTLS(leafDER: try Self.fixture("synthetic-cert.der"))
                                    : .remotePairingTLSPSK(.remotePairingTranscript(pin))
        let credential = SecretRef(id: Self.id(5), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: g, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: Self.id(6)), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: scope,
            generations: g, status: .authenticated)
        let op = OperationIdentity(operationID: .init(rawValue: Self.id(7)), attemptID: .init(rawValue: Self.id(8)))
        let req = DeviceRequestContext(operation: op, scope: scope, generations: g,
                                      deadline: .init(instant: .init(uptimeNanoseconds: 100_000_000)))
        let binding = try NativeSessionBinding(scope: scope, id: Self.id(9),
            configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .localNetwork, endpoint: DeviceEndpoint(host: "192.0.2.7", port: 49_152, interface: "en0"),
            routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: digest)
        let generation = ServiceGenerationReference(serviceID: .init(service), generation: .init(rawValue: 1))
        selected = try IDevicePairingSelection(request: req, record: record, session: binding, serviceGeneration: generation)
        context = try NativeOwnerContext(deviceID: d, generations: g, serviceGeneration: generation, session: binding)
    }

    func capability(_ fault: ProbeFault = .none) throws -> CapabilityRequest {
        let key = try CapabilityKey(backend: .init(identifier: fault == .otherBackend ? "idevice" : "libimobiledevice",
            revision: "0f88f7bbd1aa9713d8c8c2255df31f2b25ff9d8a"),
            artifactDigest: fault == .wrongArtifact ? SHA256Digest(bytes: Data(repeating: 2, count: 32)) : selected.session.backendArtifact,
            osBuild: "fixture-build", deviceFamily: "iPhone", protocolKind: fault == .wrongProtocol ? .lockdown : selected.record.peer.protocolKind,
            route: selected.session.route, service: fault == .wrongService ? .init("unexpected") : XCTUnwrap(selected.serviceGeneration).serviceID,
            featureVariant: "fixture")
        return try CapabilityRequest(target: selected.record.peer.deviceID, capability: feature, key: key, context: selected.request)
    }

    func snapshot(_ status: CapabilityStatus, key: CapabilityKey? = nil) throws -> CapabilitySnapshot {
        try CapabilitySnapshot(target: selected.record.peer.deviceID, capability: feature, key: key ?? capability().key,
            status: status, generations: selected.request.generations, observedAt: state.now(), expiresAt: selected.request.deadline.instant)
    }

    func open<H: Sendable>(_ handle: H, cleanupFailure: Bool = false) async throws -> NativeHandleOwner<H> {
        let acquired = await NativeHandleOwner<H>.acquire(context: context, executor: try NativeBlockingExecutor(deviceID: selected.record.peer.deviceID),
            deadline: selected.request.deadline, clock: state,
            allocator: .init(allocate: { state.record("open"); return .success(handle) },
                             release: { _ in state.record("release"); return cleanupFailure ? NativeFailureFactory.ownerUnavailable() : nil }))
        guard case .acquired(let owner) = acquired else { throw NativeFailureFactory.ownerUnavailable() }
        return owner
    }

    func bootstrap(channel override: LibIMobileDeviceBackend.Channel? = nil, fault: ProbeFault = .none) async throws -> LibIMobileDeviceBackend {
        let owner = try await open(7, cleanupFailure: fault == .cleanup)
        let peer = selected.record.peer
        let proof: IDevicePeerProof = peer.protocolKind == .lockdown ? .lockdownSignature(peer.publicKeyFingerprint)
            : .remotePairingTranscript(peer.publicKeyFingerprint)
        let readPeer = try PairingPeerBinding(deviceID: peer.deviceID, protocolKind: peer.protocolKind,
            liveIdentifier: fault == .wrongUDID ? DevicePeerIdentifier("private-other") : peer.liveIdentifier,
            publicKeyFingerprint: peer.publicKeyFingerprint)
        let read = try DeviceIdentitySnapshot(peer: readPeer, model: nil, productType: "iPhone",
            operatingSystemBuild: fault == .wrongOS ? "different" : "fixture-build", evidence: .init(level: .cryptographicallyVerified))
        let s = selected.session
        let binding = NativeSessionBinding(scope: s.scope, id: fault == .wrongSession ? Self.id(77) : s.id,
            configuration: s.configuration, route: s.route, endpoint: s.endpoint, routeGeneration: s.routeGeneration,
            providerGeneration: s.providerGeneration, backendArtifact: s.backendArtifact)
        let expected = try capability(fault)
        let result: Result<LibIMobileDeviceBackend, Error>
        do {
            result = .success(try await LibIMobileDeviceBackend.bootstrap(
                preference: fault == .defaultBackend ? .idevice : .libimobiledevice,
                request: expected, selection: selected, owner: owner, clock: state, current: { _ in
                    if fault == .storage {
                        throw NativeFailureFactory.make(domain: .device, code: .persistenceFailure, phase: .observing,
                            retry: .never, certainty: .unavailable, recovery: .none)
                    }
                    if fault == .cancel { withUnsafeCurrentTask { $0?.cancel() } }
                    let events = state.events
                    if (fault == .changedKey && events.contains("authenticate")) || (fault == .changedAfterRead && events.contains("live")) {
                        return (try capability(.otherBackend), selected)
                    }
                    return (expected, selected)
                }, authenticate: { _ in
                    state.record("authenticate")
                    if fault == .expire { state.expire() }
                    if fault == .authentication { return .failure(NativeFailureFactory.ownerUnavailable()) }
                    return .success((binding, override ?? channel))
                }, readLive: { _, _ in
                    state.record("live")
                    if fault == .liveFailure { return .failure(NativeFailureFactory.ownerUnavailable()) }
                    return .success(.init(selection: selected, proof: proof, identity: read))
                }))
        } catch { result = .failure(error) }
        let closed = await owner.close()
        XCTAssertEqual(closed.failures.count, fault == .cleanup ? 1 : 0)
        _ = await owner.close()
        return try result.get()
    }
}

private final class ProbeClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var log = [String]()
    private var ticks: UInt64 = 10
    var events: [String] { lock.withLock { log } }
    func record(_ event: String) { lock.withLock { log.append(event) } }
    func count(_ event: String) -> Int {
        lock.withLock { log.append(event); return log.filter { $0 == event }.count }
    }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 100_000_000 } }
}
