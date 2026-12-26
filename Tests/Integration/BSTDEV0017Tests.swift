import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTDEV0017Tests: XCTestCase {
    func testProtectedRetainedIdentityIsAnOfflineHintAndSkipsTheDiscoveryPort() async throws {
        let f = try IdentityLookupFixture(started: false)
        let calls = IdentityLookupCalls()
        let lookup = f.lookup(retained: { _ in
            await calls.record("retained")
            return f.retained
        }, observe: { _, _ in
            await calls.record("live")
            throw f.error(.unavailable)
        })
        let result = try await lookup.lookup(f.context)
        XCTAssertEqual(result, .retained(f.record.peer.liveIdentifier))
        let seen = await calls.values
        XCTAssertEqual(seen, ["retained"])
        redacted(result, fixture: f)
        redacted(f.retained, fixture: f)
    }

    func testForceLiveBypassesCacheAndCacheMissQueriesOnlyTheSelectedLease() async throws {
        let f = try IdentityLookupFixture()
        let calls = IdentityLookupCalls()
        let expected = try f.reply()
        for mode in [DeviceIdentityLookup.Mode.requireLive, .preferRetained] {
            let lookup = f.lookup(retained: { _ in
                await calls.record("retained")
                return mode == .requireLive ? f.retained : nil
            }, observe: { query, lease in
                XCTAssertEqual(query, .deviceIdentity)
                XCTAssertEqual(lease, f.lease)
                await calls.record("live")
                return expected
            })
            let actual = try await lookup.lookup(f.context, mode: mode, lease: f.lease)
            guard case .query(let observation) = expected.result else { return XCTFail("Missing fixture query") }
            XCTAssertEqual(actual, .live(observation))
            redacted(actual, fixture: f)
        }
        let seen = await calls.values
        XCTAssertEqual(seen, ["live", "retained", "live"])
    }

    func testWrongLivePeerCannotUseOrReplaceTheRetainedIdentity() async throws {
        let f = try IdentityLookupFixture(backend: .libimobiledevice)
        let expected = f.record.peer
        let wrongIdentifier = try DevicePeerIdentifier("private-other-device-0017")
        let foreign = [
            PairingPeerBinding(deviceID: expected.deviceID, protocolKind: expected.protocolKind,
                liveIdentifier: wrongIdentifier, publicKeyFingerprint: expected.publicKeyFingerprint),
            PairingPeerBinding(deviceID: expected.deviceID, protocolKind: expected.protocolKind,
                liveIdentifier: expected.liveIdentifier, publicKeyFingerprint: .init(digest: try SHA256Digest(bytes: Data(repeating: 22, count: 32)))),
            PairingPeerBinding(deviceID: expected.deviceID, protocolKind: .remotePairing,
                liveIdentifier: expected.liveIdentifier, publicKeyFingerprint: expected.publicKeyFingerprint),
        ]
        for peer in foreign {
            let lookup = f.lookup(retained: { _ in f.retained }, observe: { _, _ in try f.reply(peer: peer) })
            await assertFailure(.integrityFailure, fixture: f) {
                try await lookup.lookup(f.context, mode: .requireLive, lease: f.lease)
            }
            let lastGood = try await lookup.lookup(f.context)
            XCTAssertEqual(lastGood, .retained(expected.liveIdentifier))
        }
    }

    func testOnlyExplicitAlternateMayReturnARecordClaimAfterUnavailableRead() async throws {
        for backend in [M10GatewayBackendPreference.idevice, .libimobiledevice] {
            let f = try IdentityLookupFixture(backend: backend)
            for typedReply in [false, true] {
                let lookup = f.lookup(observe: { _, _ in
                    let failure = f.error(.transportFailure)
                    if !typedReply { throw failure }
                    return try DeviceObservation(result: .unavailable(failure), observedSubjects: [], backendCode: nil, evidence: .unavailable)
                })
                if backend == .libimobiledevice {
                    let result = try await lookup.lookup(f.context, lease: f.lease)
                    XCTAssertEqual(result, .pairingRecordClaim(f.record.peer.liveIdentifier))
                    redacted(result, fixture: f)
                } else {
                    await assertFailure(.transportFailure, fixture: f) {
                        try await lookup.lookup(f.context, lease: f.lease)
                    }
                }
                await assertFailure(.transportFailure, fixture: f) {
                    try await lookup.lookup(f.context, mode: .requireLive, lease: f.lease)
                }
            }
        }
    }

    func testForeignRetainedRevisionAndStorageFailureDoNotStartLiveRead() async throws {
        let f = try IdentityLookupFixture()
        let calls = IdentityLookupCalls()
        let otherScope = try Scope(installationID: .init(rawValue: IdentityLookupFixture.id(14)), deviceID: f.device)
        let stale = ContextGenerations(device: .init(rawValue: 1), pairing: f.record.generations.pairing)
        for (scope, generations) in [(otherScope, f.record.generations), (f.record.scope, stale)] {
            let wrong = try f.storeRevision(scope: scope, generations: generations)
            let lookup = f.lookup(retained: { _ in .init(snapshot: f.retained.snapshot, revision: wrong) }, observe: { _, _ in
                await calls.record("live")
                return try f.reply()
            })
            await assertFailure(.staleGeneration, fixture: f) { try await lookup.lookup(f.context, lease: f.lease) }
        }
        let broken = f.lookup(retained: { _ in
            throw NSError(domain: f.record.peer.liveIdentifier.rawValue, code: 7)
        }, observe: { _, _ in
            await calls.record("live")
            return try f.reply()
        })
        await assertFailure(.persistenceFailure, fixture: f) { try await broken.lookup(f.context, lease: f.lease) }
        let seen = await calls.values
        XCTAssertEqual(seen, [])
    }

    func testLeaseAndCurrentSelectionFenceAdmissionAndSuspendedReads() async throws {
        let f = try IdentityLookupFixture()
        let calls = IdentityLookupCalls()
        let lease = try f.makeLease(capability: .profileList)
        let wrong = f.lookup(observe: { _, _ in
            await calls.record("live")
            return try f.reply()
        })
        await assertFailure(.staleGeneration, fixture: f) {
            try await wrong.lookup(f.context, mode: .requireLive, lease: lease)
        }
        let before = await calls.values
        XCTAssertEqual(before, [])

        for mode in [DeviceIdentityLookup.Mode.requireLive, .preferRetained] {
            let gate = IdentityLookupGate()
            let next = f.selection(revision: 2)
            let lookup = f.lookup(select: { _ in
                await gate.changed ? next : f.selection()
            }, retained: { _ in
                await gate.park()
                return f.retained
            }, observe: { _, _ in
                await gate.park()
                return try f.reply()
            })
            let attempt = Task { try await lookup.lookup(f.context, mode: mode, lease: f.lease) }
            await gate.untilParked()
            await gate.release()
            await assertFailure(.staleGeneration, fixture: f) { try await attempt.value }
        }
    }

    func testCancellationAndDeadlineBeforeAndAfterOwnerReadAreTerminal() async throws {
        let f = try IdentityLookupFixture()
        let calls = IdentityLookupCalls()
        let before = IdentityLookupGate()
        let lookup = f.lookup(select: { _ in
            await calls.record("select")
            return f.selection()
        })
        let cancelled = Task {
            await before.park()
            return try await lookup.lookup(f.context)
        }
        await before.untilParked()
        cancelled.cancel()
        await before.release()
        await assertFailure(.cancelled, fixture: f) { try await cancelled.value }
        let seen = await calls.values
        XCTAssertEqual(seen, [])

        for mode in [DeviceIdentityLookup.Mode.requireLive, .preferRetained] {
            for code in [FailureCode.cancelled, .deadlineExceeded] {
                f.clock.move(10)
                let gate = IdentityLookupGate()
                let suspended = f.lookup(retained: { _ in
                    await gate.park()
                    return f.retained
                }, observe: { _, _ in
                    await gate.park()
                    return try f.reply()
                })
                let attempt = Task { try await suspended.lookup(f.context, mode: mode, lease: f.lease) }
                await gate.untilParked()
                if code == .cancelled { attempt.cancel() } else { f.clock.move(100) }
                await gate.release()
                await assertFailure(code, fixture: f) { try await attempt.value }
            }
        }
        let expired = f.lookup()
        await assertFailure(.deadlineExceeded, fixture: f) { try await expired.lookup(f.context) }
    }

    func testReplayedOrMalformedReadbackAndUnknownOutcomeCannotBecomeIdentity() async throws {
        let f = try IdentityLookupFixture(backend: .libimobiledevice)
        let badDigest = RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: f.digest)
        for reply in [try f.reply(at: 9), try f.reply(evidence: badDigest),
                      try f.reply(subjects: [.device(f.device), .operation(f.context.operation.operationID)])] {
            let lookup = f.lookup(observe: { _, _ in reply })
            await assertFailure(.integrityFailure, fixture: f) { try await lookup.lookup(f.context, lease: f.lease) }
        }
        let outcome = f.error(.unknownOutcome, certainty: .unknown)
        let lookup = f.lookup(observe: { _, _ in
            try DeviceObservation(result: .unavailable(outcome), observedSubjects: [], backendCode: nil, evidence: .unavailable)
        })
        let failure = await assertFailure(.unknownOutcome, fixture: f) { try await lookup.lookup(f.context, lease: f.lease) }
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        XCTAssertEqual(failure?.recoveryAction, .reconcileEffect)
    }

    func testSelectedIDevicePairingOwnerSuppliesTheLiveQueryAndOwnsCleanup() async throws {
        let f = try IdentityLookupFixture()
        let platform = f.selection()
        let native = NativeSessionBinding(scope: f.context.scope, id: IdentityLookupFixture.id(20),
            configuration: platform.configuration, route: platform.route, endpoint: platform.endpoint,
            routeGeneration: platform.generation, providerGeneration: .init(rawValue: 1), backendArtifact: f.digest)
        let selection = try IDevicePairingSelection(request: f.context, record: f.record, session: native,
                                                     serviceGeneration: f.lease.serviceGeneration)
        let ownerContext = try NativeOwnerContext(deviceID: f.device, generations: f.context.generations,
            serviceGeneration: selection.serviceGeneration, session: native)
        let lane = try NativeBlockingExecutor(deviceID: f.device)
        let opened = await NativeHandleOwner<Int>.acquire(context: ownerContext, executor: lane, deadline: f.context.deadline,
            clock: f.clock, allocator: NativeHandleAllocator(allocate: { .success(1) }, release: { _ in nil }))
        guard case .acquired(let owner) = opened else { return XCTFail("Expected controlled native owner") }
        addTeardownBlock { _ = await owner.close() }
        let session = IDevicePairingSession(owner: owner, clock: f.clock,
            readSelection: { _ in selection }, acknowledge: { _, value in .success(value) },
            readIdentity: { _, value in
                .success(.init(selection: value, proof: .lockdownSignature(f.record.peer.publicKeyFingerprint),
                               identity: f.retained.snapshot))
            })
        let lookup = f.lookup(observe: { requested, lease in
            guard requested == .deviceIdentity, lease == f.lease else { throw f.error(.staleGeneration) }
            let identity = try await session.verifiedIdentity(for: selection)
            return try f.reply(identity: identity)
        })
        let result = try await lookup.lookup(f.context, mode: .requireLive, lease: f.lease)
        guard case .live(let observation) = result, case .identity(let identity) = observation.value else {
            return XCTFail("Expected authenticated identity")
        }
        XCTAssertEqual(identity, f.retained.snapshot)
        XCTAssertEqual(observation.operation, f.context.operation)
        let cleanup = await owner.close()
        XCTAssertTrue(cleanup.failures.isEmpty)
    }

    @discardableResult
    private func assertFailure(_ expected: FailureCode, fixture: IdentityLookupFixture,
                               file: StaticString = #filePath, line: UInt = #line,
                               _ work: () async throws -> DeviceIdentityLookup.LookupResult) async -> Failure? {
        do {
            _ = try await work()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, fixture.context.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.attemptID, fixture.context.operation.attemptID, file: file, line: line)
            redacted(failure, fixture: fixture, file: file, line: line)
            return failure
        } catch {
            XCTFail("Expected typed Failure", file: file, line: line)
        }
        return nil
    }

    private func redacted<T>(_ value: T, fixture: IdentityLookupFixture,
                             file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in [fixture.record.peer.liveIdentifier.rawValue, fixture.device.rawValue.uuidString,
                             fixture.record.credential.id.uuidString, "private-other-device-0017"] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private struct IdentityLookupFixture: Sendable {
    let clock = IdentityLookupClock()
    let device = DeviceID(rawValue: id(1))
    let context: DeviceRequestContext
    let record: PairingRecordRef
    let digest: SHA256Digest
    let retained: DeviceIdentityLookup.RetainedIdentity
    let backend: DeviceBackendRevision
    let service: CapabilityRequest
    let lease: DeviceLease
    let started: Bool

    init(backend: M10GatewayBackendPreference = .idevice, started: Bool = true) throws {
        self.started = started
        self.backend = try DeviceBackendRevision(identifier: backend.rawValue, revision: "fixture")
        digest = try SHA256Digest(bytes: Data(repeating: 17, count: 32))
        let install = InstallationID(rawValue: Self.id(2))
        let deviceScope = try Scope(installationID: install, deviceID: device)
        let deviceGenerations = ContextGenerations(device: .init(rawValue: 2), pairing: .init(rawValue: 3))
        let requestScope = try Scope(installationID: install, accountID: .init(rawValue: Self.id(3)), deviceID: device)
        let requestGenerations = ContextGenerations(account: .init(rawValue: 1), device: deviceGenerations.device,
                                                    pairing: deviceGenerations.pairing)
        context = DeviceRequestContext(operation: .init(operationID: .init(rawValue: Self.id(4)), attemptID: .init(rawValue: Self.id(5))),
            scope: requestScope, generations: requestGenerations, deadline: .init(instant: .init(uptimeNanoseconds: 100)))
        let peer = try PairingPeerBinding(deviceID: device, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-fixture-device-0017"), publicKeyFingerprint: .init(digest: digest))
        let credential = SecretRef(id: Self.id(6), owner: .pairing, purpose: .pairingCredential, scope: deviceScope,
                                   generations: deviceGenerations, protectionClass: .pairingCredential)
        record = try PairingRecordRef(identity: .init(recordID: .init(rawValue: Self.id(7)), contentDigest: .init(digest: digest)),
            peer: peer, revision: 1, formatVersion: 1, credential: credential, scope: deviceScope,
            generations: deviceGenerations, status: .authenticated)
        let snapshot = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: "fixture", operatingSystemBuild: "fixture",
                                                  evidence: .init(level: .cryptographicallyVerified))
        let revision = try StoreRevision(schemaID: .init(rawValue: Self.id(8)), schemaVersion: 17,
                                         scope: deviceScope, generations: deviceGenerations, value: 1)
        retained = .init(snapshot: snapshot, revision: revision)
        let key = try CapabilityKey(backend: self.backend, artifactDigest: digest, osBuild: "fixture", deviceFamily: "fixture",
            protocolKind: .lockdown, route: .usb, service: DeviceServiceID("fixture.discovery"), featureVariant: "fixture")
        service = try CapabilityRequest(target: device, capability: .discovery, key: key, context: context)
        lease = try Self.lease(service, at: clock.now())
    }

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 17, value))
    }

    func selection(revision: UInt64 = 1) -> DeviceReadinessSelection {
        .init(context: context, configuration: .init(scope: record.scope, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: revision)), generation: .init(rawValue: 1), route: .usb, endpoint: nil, backend: backend,
            artifact: digest, protocolKind: .lockdown, pairingRecord: record, loadedPairing: started ? record.identity : nil,
            stackStarted: started, service: service)
    }

    func storeRevision(scope: Scope, generations: ContextGenerations) throws -> StoreRevision {
        try .init(schemaID: retained.revision.schemaID, schemaVersion: retained.revision.schemaVersion,
                  scope: scope, generations: generations, value: 1)
    }

    func makeLease(capability: DeviceCapability) throws -> DeviceLease {
        try Self.lease(CapabilityRequest(target: device, capability: capability, key: service.key, context: context), at: clock.now())
    }

    private static func lease(_ request: CapabilityRequest, at now: MonotonicInstant) throws -> DeviceLease {
        let expires = MonotonicInstant(uptimeNanoseconds: 80)
        let capability = try CapabilitySnapshot(target: request.target, capability: request.capability, key: request.key,
            status: .qualified(.init(rawValue: id(9))), generations: request.context.generations, observedAt: now, expiresAt: expires)
        return try DeviceLease(id: id(10), request: request, capability: capability,
            serviceGeneration: .init(serviceID: request.key.service, generation: .init(rawValue: 2)), expiresAt: expires, now: now)
    }

    func lookup(select: DeviceIdentityLookup.Select? = nil, retained: @escaping DeviceIdentityLookup.ReadRetained = { _ in nil },
                observe: DeviceIdentityLookup.Observe? = nil) -> DeviceIdentityLookup {
        DeviceIdentityLookup(clock: clock, select: select ?? { _ in selection() }, readRetained: retained,
            observe: observe ?? { _, _ in throw error(.unavailable) })
    }

    func reply(peer: PairingPeerBinding? = nil, identity: DeviceIdentitySnapshot? = nil, at: UInt64? = nil,
               evidence: RedactedEvidence = .init(level: .cryptographicallyVerified), subjects: [EvidenceSubjectID]? = nil)
        throws -> DeviceObservation {
        let identity = try identity ?? DeviceIdentitySnapshot(peer: peer ?? record.peer, model: nil, productType: "fixture",
            operatingSystemBuild: "fixture", evidence: .init(level: .cryptographicallyVerified))
        let observation = try DeviceQueryObservation(id: .init(rawValue: Self.id(11)), operation: context.operation,
            scope: context.scope, generations: context.generations, observedAt: at.map(MonotonicInstant.init) ?? clock.now(),
            subjectIDs: subjects ?? [.device(device)], value: .identity(identity), evidence: evidence)
        return try DeviceObservation(result: .query(observation), observedSubjects: observation.subjectIDs, backendCode: nil,
                                     evidence: .readBackVerified)
    }

    func error(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        let unknown = certainty == .unknown
        return Failure(classification: .init(domain: .device, code: code, phase: .observing,
            retry: unknown ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: unknown ? .reconcileEffect : .none), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope)
    }
}

private final class IdentityLookupClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: time) } }
    func move(_ time: UInt64) { lock.withLock { self.time = time } }
}

private actor IdentityLookupCalls {
    private(set) var values: [String] = []
    func record(_ event: String) { values.append(event) }
}

private actor IdentityLookupGate {
    private(set) var changed = false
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
        changed = true
        parked?.resume()
        parked = nil
    }
}
