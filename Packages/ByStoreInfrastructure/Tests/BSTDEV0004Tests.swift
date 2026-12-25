import ByStoreDomain
import Foundation
@testable import ByStoreInfrastructure
import XCTest

final class BSTDEV0004Tests: XCTestCase {
    func testNativeBorrowSeparatesAccountsWithEqualGenerationNumbers() async throws {
        let f = try PairingSessionFixture()
        let otherScope = try Scope(installationID: f.selection.request.scope.installationID,
                                   accountID: .init(rawValue: UUID()), deviceID: f.device)
        let other = try f.changed(scope: otherScope)
        let initialOwner = try f.context(for: f.selection)
        let otherAccount = try f.context(for: other)
        XCTAssertNotEqual(initialOwner, otherAccount)
        XCTAssertEqual(initialOwner.generations, otherAccount.generations)

        let owner = try await open(f)
        let calls = PairingReadCounter()
        let service = workflow(f, owner, readSelection: { _ in other }, calls: calls)
        await expect(.staleGeneration, from: other) { try await service.verifiedIdentity(for: other) }
        XCTAssertEqual(calls.values, [])
    }

    func testBothProtocolsRequireMatchingAcknowledgementAndIndependentPeerReadback() async throws {
        for kind in [PairingProtocol.lockdown, .remotePairing] {
            let f = try PairingSessionFixture(kind: kind)
            let owner = try await open(f)
            let calls = PairingReadCounter()
            let service = workflow(f, owner, readSelection: { _ in f.selection }, calls: calls)
            let identity = try await service.verifiedIdentity(for: f.selection)
            XCTAssertEqual(identity.peer, f.selection.record.peer)
            XCTAssertEqual(identity.evidence.level, .cryptographicallyVerified)
            XCTAssertEqual(calls.values, ["acknowledge", "observe"])
            XCTAssertEqual(f.selection.record.status, .unverified)
        }
    }

    func testStaleRouteProviderAndConfigurationRevisionsStopFurtherNativeWork() async throws {
        for changedField in ["route", "provider", "configuration"] {
            let f = try PairingSessionFixture()
            let changed = try f.changed(routeGeneration: changedField == "route" ? 2 : 1,
                providerGeneration: changedField == "provider" ? 2 : 1, revision: changedField == "configuration" ? 2 : 1)
            let state = SelectionFeed(f.selection, alternate: changed, afterReads: 1)
            let owner = try await open(f)
            let calls = PairingReadCounter()
            let service = workflow(f, owner, readSelection: { _ in await state.read() }, calls: calls)
            await expect(.staleGeneration, from: f.selection) { try await service.verifiedIdentity(for: f.selection) }
            XCTAssertEqual(calls.values, ["acknowledge"])
        }
    }

    func testStaleOrUnrelatedAcknowledgementCannotStartIndependentReadback() async throws {
        let f = try PairingSessionFixture()
        let owner = try await open(f)
        let calls = PairingReadCounter()
        let otherAttempt = try f.changed(operation: OperationIdentity(
            operationID: f.selection.request.operation.operationID, attemptID: .init(rawValue: UUID())))
        let service = workflow(f, owner, readSelection: { _ in f.selection }, calls: calls,
                               acknowledgement: .success(otherAttempt))
        await expect(.staleGeneration, from: f.selection) { try await service.verifiedIdentity(for: f.selection) }
        XCTAssertEqual(calls.values, ["acknowledge"])
    }

    func testWrongProofKeyOrLiveIdentifierCannotPromoteTheOriginalRecord() async throws {
        let f = try PairingSessionFixture()
        let owner = try await open(f)
        let foreignFingerprint = try PublicKeyFingerprint(digest: SHA256Digest(bytes: Data(repeating: 9, count: 32)))
        let expected = f.selection.record.peer
        let wrongIdentifier = try DeviceIdentitySnapshot(
            peer: PairingPeerBinding(deviceID: expected.deviceID, protocolKind: expected.protocolKind,
                liveIdentifier: DevicePeerIdentifier("private-unrelated-live-device"),
                publicKeyFingerprint: expected.publicKeyFingerprint),
            model: nil, productType: nil, operatingSystemBuild: "fixture-build",
            evidence: .init(level: .cryptographicallyVerified))
        let mismatchedEvidence = try DeviceIdentitySnapshot(peer: expected, model: nil, productType: nil,
            operatingSystemBuild: "fixture-build", evidence: .init(level: .cryptographicallyVerified,
                expectedDigest: f.selection.record.identity.contentDigest.digest, actualDigest: foreignFingerprint.digest))
        let incorrect: [(IDevicePeerProof, DeviceIdentitySnapshot)] = [
            (.lockdownSignature(expected.publicKeyFingerprint), f.identity),
            (.remotePairingTranscript(foreignFingerprint), f.identity),
            (f.proof, wrongIdentifier),
            (f.proof, mismatchedEvidence),
        ]
        for (proof, identity) in incorrect {
            let calls = PairingReadCounter()
            let service = workflow(f, owner, readSelection: { _ in f.selection }, calls: calls,
                readback: IDevicePairingIdentityReadback(selection: f.selection, proof: proof, identity: identity))
            await expect(.integrityFailure, from: f.selection) { try await service.verifiedIdentity(for: f.selection) }
            XCTAssertEqual(calls.values, ["acknowledge", "observe"])
            XCTAssertEqual(f.selection.record.status, .unverified)
        }
    }

    func testReadbackCannotCrossSessionOrSurviveAnOwnerChangeAfterNativeReturn() async throws {
        let f = try PairingSessionFixture()
        let owner = try await open(f)
        let changed = try f.changed(sessionID: UUID())
        let oldIdentity = IDevicePairingIdentityReadback(selection: changed, proof: f.proof, identity: f.identity)
        let first = workflow(f, owner, readSelection: { _ in f.selection }, calls: PairingReadCounter(), readback: oldIdentity)
        await expect(.staleGeneration, from: f.selection) { try await first.verifiedIdentity(for: f.selection) }
        let feed = SelectionFeed(f.selection, alternate: changed, afterReads: 2)
        let second = workflow(f, owner, readSelection: { _ in await feed.read() }, calls: PairingReadCounter())
        await expect(.staleGeneration, from: f.selection) { try await second.verifiedIdentity(for: f.selection) }
    }

    func testCancellationAndDeadlineDuringOwnerReadPreventNativeDispatch() async throws {
        for failure in [FailureCode.cancelled, .deadlineExceeded] {
            let f = try PairingSessionFixture()
            let owner = try await open(f)
            let pause = PairingSelectionPause(f.selection)
            let calls = PairingReadCounter()
            let service = workflow(f, owner, readSelection: { _ in await pause.read() }, calls: calls)
            let task = Task { try await service.verifiedIdentity(for: f.selection) }
            await pause.waitUntilRead()
            if failure == .cancelled {
                task.cancel()
            } else {
                f.clock.move(100)
            }
            await pause.resume()
            await expect(failure, from: f.selection) { try await task.value }
            XCTAssertEqual(calls.values, [])
        }
    }

    func testUnknownNativeResultKeepsOriginalAttemptAndCannotTriggerAnotherRead() async throws {
        let f = try PairingSessionFixture()
        let owner = try await open(f)
        let calls = PairingReadCounter()
        let unknown = Failure(classification: .init(domain: .device, code: .unknownOutcome, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
        let service = workflow(f, owner, readSelection: { _ in f.selection }, calls: calls, acknowledgement: .failure(unknown))
        let failure = await expect(.unknownOutcome, from: f.selection) { try await service.verifiedIdentity(for: f.selection) }
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        XCTAssertEqual(failure?.retry, .afterReconciliation)
        XCTAssertEqual(calls.values, ["acknowledge"])
    }

    func testNativeFailureFromDifferentAttemptCannotCertifyThisAttempt() async throws {
        let f = try PairingSessionFixture()
        let owner = try await open(f)
        let foreign = Failure(classification: .init(domain: .device, code: .unknownOutcome, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            operationID: f.selection.request.operation.operationID, attemptID: .init(rawValue: UUID()),
            scope: f.selection.request.scope)
        let calls = PairingReadCounter()
        let service = workflow(f, owner, readSelection: { _ in f.selection }, calls: calls, acknowledgement: .failure(foreign))
        await expect(.staleGeneration, from: f.selection) { try await service.verifiedIdentity(for: f.selection) }
        XCTAssertEqual(calls.values, ["acknowledge"])
    }

    private func open(_ fixture: PairingSessionFixture) async throws -> NativeHandleOwner<Int> {
        let executor = try NativeBlockingExecutor(deviceID: fixture.device)
        let native = try fixture.context(for: fixture.selection)
        let result = await NativeHandleOwner<Int>.acquire(context: native, executor: executor,
            deadline: fixture.selection.request.deadline, clock: fixture.clock,
            allocator: NativeHandleAllocator(allocate: { .success(1) }, release: { _ in nil }))
        guard case .acquired(let owner) = result else { throw PairingFixtureError.noOwner }
        addTeardownBlock { _ = await owner.close() }
        return owner
    }

    private func workflow(_ f: PairingSessionFixture, _ owner: NativeHandleOwner<Int>,
                          readSelection: @escaping IDevicePairingSession<Int>.ReadSelection, calls: PairingReadCounter,
                          acknowledgement: Result<IDevicePairingSelection, Failure>? = nil,
                          readback: IDevicePairingIdentityReadback? = nil) -> IDevicePairingSession<Int> {
        IDevicePairingSession(owner: owner, clock: f.clock, readSelection: readSelection,
            acknowledge: { _, selection in calls.record("acknowledge"); return acknowledgement ?? .success(selection) },
            readIdentity: { _, selection in
                calls.record("observe")
                return .success(readback ?? .init(selection: selection, proof: f.proof, identity: f.identity))
            })
    }

    @discardableResult
    private func expect(_ code: FailureCode, from selection: IDevicePairingSelection,
                        file: StaticString = #filePath, line: UInt = #line,
                        _ attempt: () async throws -> DeviceIdentitySnapshot) async -> Failure? {
        do {
            _ = try await attempt()
            XCTFail("Expected typed identity rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.scope, selection.request.scope, file: file, line: line)
            XCTAssertEqual(failure.operationID, selection.request.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, selection.request.operation.attemptID, file: file, line: line)
            for view in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(view.contains("private-"), file: file, line: line)
            }
            return failure
        } catch {
            XCTFail("Expected a redacted Failure", file: file, line: line)
        }
        return nil
    }
}

private enum PairingFixtureError: Error { case noOwner }

private struct PairingSessionFixture: Sendable {
    let device: DeviceID
    let clock = PairingTestClock()
    let selection: IDevicePairingSelection
    let identity: DeviceIdentitySnapshot
    let proof: IDevicePeerProof

    init(kind: PairingProtocol = .remotePairing) throws {
        let installation = InstallationID(rawValue: UUID())
        let device = DeviceID(rawValue: UUID())
        self.device = device
        let scope = try Scope(installationID: installation, deviceID: device)
        let requestScope = try Scope(installationID: installation, accountID: .init(rawValue: UUID()), deviceID: device)
        let recordGenerations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let generations = ContextGenerations(account: .init(rawValue: 1), session: .init(rawValue: 1),
            device: recordGenerations.device, pairing: recordGenerations.pairing)
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: kind,
            liveIdentifier: DevicePeerIdentifier("private-current-device"), publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
            generations: recordGenerations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: UUID()), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: scope,
            generations: recordGenerations, status: .unverified)
        let request = DeviceRequestContext(operation: .init(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID())),
            scope: requestScope, generations: generations, deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let session = try NativeSessionBinding(scope: requestScope, id: UUID(),
            configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .localNetwork, endpoint: DeviceEndpoint(host: "192.0.2.7", port: 49_152, interface: "en0"),
            routeGeneration: .init(rawValue: 1), providerGeneration: .init(rawValue: 1), backendArtifact: digest)
        selection = try IDevicePairingSelection(request: request, record: record, session: session)
        identity = try DeviceIdentitySnapshot(peer: peer, model: "fixture-model", productType: nil,
            operatingSystemBuild: "fixture-build", evidence: .init(level: .cryptographicallyVerified))
        proof = kind == .lockdown ? .lockdownSignature(peer.publicKeyFingerprint) : .remotePairingTranscript(peer.publicKeyFingerprint)
    }

    func changed(scope: Scope? = nil, operation: OperationIdentity? = nil, sessionID: UUID? = nil, routeGeneration: UInt64 = 1,
                 providerGeneration: UInt64 = 1, revision: UInt64 = 1) throws -> IDevicePairingSelection {
        let original = selection
        let currentScope = scope ?? original.request.scope
        let request = DeviceRequestContext(operation: operation ?? original.request.operation,
            scope: currentScope, generations: original.request.generations, deadline: original.request.deadline)
        let session = NativeSessionBinding(scope: currentScope, id: sessionID ?? original.session.id,
            configuration: .init(scope: original.record.scope, schemaVersion: 1, revision: .init(rawValue: revision)),
            route: original.session.route, endpoint: original.session.endpoint, routeGeneration: .init(rawValue: routeGeneration),
            providerGeneration: .init(rawValue: providerGeneration), backendArtifact: original.session.backendArtifact)
        return try IDevicePairingSelection(request: request, record: original.record, session: session)
    }

    func context(for selected: IDevicePairingSelection) throws -> NativeOwnerContext {
        try NativeOwnerContext(deviceID: device, generations: selected.request.generations,
            serviceGeneration: selected.serviceGeneration, session: selected.session)
    }
}

private actor SelectionFeed {
    private let original: IDevicePairingSelection
    private let alternate: IDevicePairingSelection
    private let afterReads: Int
    private var reads = 0

    init(_ original: IDevicePairingSelection, alternate: IDevicePairingSelection, afterReads: Int) {
        self.original = original
        self.alternate = alternate
        self.afterReads = afterReads
    }

    func read() -> IDevicePairingSelection {
        reads += 1
        return reads > afterReads ? alternate : original
    }
}

private actor PairingSelectionPause {
    private let selection: IDevicePairingSelection
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    init(_ selection: IDevicePairingSelection) { self.selection = selection }

    func read() async -> IDevicePairingSelection {
        await withCheckedContinuation {
            paused = $0
            waiting?.resume()
            waiting = nil
        }
        return selection
    }

    func waitUntilRead() async {
        if paused == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func resume() {
        paused?.resume()
        paused = nil
    }
}

private final class PairingReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    var values: [String] { lock.withLock { calls } }
    func record(_ event: String) { lock.withLock { calls.append(event) } }
}

private final class PairingTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func move(_ time: UInt64) { lock.withLock { ticks = time } }
}
