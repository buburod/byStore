import ByStoreDomain
@testable import ByStoreInfrastructure
import Dispatch
import Foundation
import XCTest

final class BSTDEV0033Tests: XCTestCase {
    func testPartialSendsAndFragmentedStatusAdvanceOnlyExactBytes() async throws {
        let wire = Wire()
        let f = try await Fixture(wire)
        let first = try await f.adapter.write(Data([11, 12, 13]), at: 0, current: f.context)
        let second = try await f.adapter.write(Data([14]), at: 3, current: f.context)
        XCTAssertEqual(first, 3)
        XCTAssertEqual(second, 1)
        XCTAssertEqual(wire.output, Self.packet(1, [11, 12, 13]) + Self.packet(2, [14]))
        let closed = await f.adapter.close()
        XCTAssertTrue(closed.failures.isEmpty)
        XCTAssertEqual(wire.releases, 1)
    }

    func testStatusTakesPriorityOverInvalidCountAndNoFailureCanReplay() async throws {
        for error in [Int32(-13), 5] {
            let wire = Wire(sendError: error)
            let f = try await Fixture(wire)
            let failure = try await f.reject(.transportFailure)
            XCTAssertEqual(failure.backendCode, Int(error))
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
            XCTAssertEqual(failure.operationID, f.effect.operationID)
            XCTAssertEqual(failure.attemptID, f.effect.attemptID)
            XCTAssertFalse(String(reflecting: failure).contains(f.effect.operationID.rawValue.uuidString))
            try await f.reject(.unavailable)
            XCTAssertEqual(wire.calls, 1)
            _ = await f.adapter.close()
        }
    }

    func testZeroAndOversizedNativeCountsNeverProduceAnAcknowledgement() async throws {
        for count in [UInt32(0), .max] {
            for receive in [true, false] {
                let wire = Wire(badCount: count, inReply: receive)
                let f = try await Fixture(wire)
                try await f.reject(.partialEffect)
                try await f.reject(.unavailable)
                _ = await f.adapter.close()
            }
        }
    }

    func testStatusMustHaveExactLengthsMagicOperationAndPacketNumber() async throws {
        for offset in [0, 8, 15, 16, 24, 32, 47] {
            var frame = Self.status(1)
            frame[offset] ^= 0x80
            let f = try await Fixture(Wire(reply: frame))
            try await f.reject(.integrityFailure)
            _ = await f.adapter.close()
        }
        let denied = try await Fixture(Wire(reply: Self.status(1, code: 10)))
        let failure = try await denied.reject(.backendFailure)
        XCTAssertEqual(failure.backendCode, 10)
        _ = await denied.adapter.close()
    }

    func testWrongScopeOrGenerationAndInvalidRangesDoNotWrite() async throws {
        let wire = Wire()
        let f = try await Fixture(wire)
        let other = try NativeOwnerContext(deviceID: f.context.deviceID,
            generations: .init(device: .init(rawValue: 23)))
        try await f.reject(.staleGeneration, context: other)
        try await f.reject(.invalidInput, bytes: Data())
        try await f.reject(.invalidInput, bytes: Data(count: 5))
        try await f.reject(.invalidInput, offset: UInt64.max)
        XCTAssertEqual(wire.calls, 0)
        let count = try await f.adapter.write(Data(count: 4), at: 0, current: f.context)
        XCTAssertEqual(count, 4)
        try await f.reject(.invalidInput, offset: 4)
        _ = await f.adapter.close()
    }

    func testWrongAttemptAndNonTransferCommandsCannotAcquireUploadAuthority() async throws {
        let wire = Wire()
        let f = try await Fixture(wire)
        let context = DeviceRequestContext(operation: .init(operationID: f.effect.operationID,
            attemptID: .init(rawValue: Fixture.id(91)), parentOperationID: nil, requestID: .init(rawValue: Fixture.id(92))),
            scope: f.effect.scope, generations: f.effect.generations, deadline: f.effect.deadline)
        XCTAssertThrowsError(try f.make(request: context)) { XCTAssertEqual(($0 as? Failure)?.code, .invalidInput) }
        XCTAssertThrowsError(try f.make(command: .installProfile(target: f.context.deviceID,
            profile: .init(digest: f.digest), expectedPriorState: .absent))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertEqual(wire.calls, 0)
        _ = await f.adapter.close()
    }

    func testTimeoutBetweenFragmentsAndFailureDuringDrainRemainIndependent() async throws {
        let wire = Wire(expire: true, failClose: true)
        let f = try await Fixture(wire)
        try await f.reject(.deadlineExceeded)
        XCTAssertEqual(wire.calls, 1)
        let closed = await f.adapter.close()
        XCTAssertEqual(closed.failures.first?.code, .backendFailure)
        let repeated = await f.adapter.close()
        XCTAssertEqual(repeated, closed)
        XCTAssertEqual(wire.releases, 1)
    }

    func testCancellationDuringBorrowStopsBeforeSecondFragmentAndDrainsExactlyOnce() async throws {
        let wire = Wire(pause: true)
        let f = try await Fixture(wire)
        let work = Task { try await f.adapter.write(Data([1]), at: 0, current: f.context) }
        for await _ in wire.started { break }
        try await f.reject(.unavailable)
        work.cancel()
        async let first = f.adapter.close()
        async let other = f.adapter.close()
        XCTAssertEqual(wire.releases, 0)
        wire.resume.signal()
        do { _ = try await work.value; XCTFail("Cancelled write returned a count") }
        catch { XCTAssertEqual((error as? Failure)?.code, .cancelled) }
        let closed = await [first, other]
        XCTAssertTrue(closed.allSatisfy { $0.failures.isEmpty })
        XCTAssertEqual(wire.calls, 1)
        XCTAssertEqual(wire.releases, 1)
    }

    func testCloseWithoutTaskCancellationDrainsButStartsNoFurtherSend() async throws {
        let wire = Wire(pause: true)
        let f = try await Fixture(wire)
        let work = Task { try await f.adapter.write(Data([1]), at: 0, current: f.context) }
        for await _ in wire.started { break }
        let close = Task { await f.adapter.close() }
        while await f.owner.lifecycleSnapshot() == .open { await Task.yield() }
        XCTAssertEqual(wire.releases, 0)
        wire.resume.signal()
        do { _ = try await work.value; XCTFail("Close raced a valid write") }
        catch let failure as Failure { XCTAssertEqual(failure.effectCertainty, .unknown) }
        _ = await close.value
        XCTAssertEqual(wire.calls, 1)
        XCTAssertEqual(wire.releases, 1)
    }

    func testExclusiveLoopbackClientAndStaleStopCannotAffectNewGeneration() async throws {
        let proxy = CMetadataProxy()
        for pair in [("0.0.0.0", "127.0.0.1"), ("127.0.0.1", "192.0.2.1")] {
            do { _ = try await proxy.start(local: pair.0, remote: pair.1); XCTFail() }
            catch { XCTAssertEqual((error as? Failure)?.code, .invalidInput) }
        }
        async let one = try? proxy.start(local: "127.0.0.1", remote: "127.0.0.1")
        async let two = try? proxy.start(local: "127.0.0.1", remote: "127.0.0.1")
        let tokens = await [one, two].compactMap { $0 }
        XCTAssertEqual(tokens.count, 1)
        let old = try XCTUnwrap(tokens.first)
        await proxy.stop(old)
        let current = try await proxy.start(local: "127.0.0.1", remote: "127.0.0.1")
        await proxy.stop(old)
        let frame = try Self.frame("ListDevices")
        do { _ = try await proxy.admit(frame, client: old); XCTFail() }
        catch { XCTAssertEqual((error as? Failure)?.code, .invalidInput) }
        let admitted = try await proxy.admit(frame, client: current)
        XCTAssertEqual(admitted.request, .listDevices)
        XCTAssertEqual(admitted.tag, 73)
        await proxy.stop(current)
    }

    func testProxySizeGateRejectsMalformedRequestsAndNeverReturnsPairRecord() async throws {
        let proxy = CMetadataProxy()
        let token = try await proxy.start(local: "127.0.0.1", remote: "127.0.0.1")
        let remaining = try await proxy.remaining(after: Data([255, 15, 0, 0]), client: token)
        XCTAssertEqual(remaining, 4091)
        var wrongVersion = try Self.frame("Listen")
        wrongVersion[4] = 2
        var wrongKind = try Self.frame("ReadBUID")
        wrongKind[8] = 7
        for frame in try [Data(), Data([16, 0, 0, 0]), Data([0, 16, 0, 0]), Data(repeating: 255, count: 4),
                          wrongVersion, wrongKind, Self.frame("Listen") + Data([0]),
                          Self.frame("ReadPairRecord"), Self.frame("SavePairRecord"), Self.frame("Connect")] {
            do { _ = try await proxy.admit(frame, client: token); XCTFail("Unexpected metadata request") }
            catch {
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains("private-record"))
            }
        }
        await proxy.stop(token)
    }

    fileprivate static func status(_ index: UInt64, code: UInt64 = 0) -> Data {
        var bytes = Data("CFA6LPAA".utf8)
        for word in [48, 48, index, 1, code] {
            withUnsafeBytes(of: word.littleEndian) { bytes.append(contentsOf: $0) }
        }
        return bytes
    }

    private static func packet(_ index: UInt8, _ body: [UInt8]) -> Data {
        var result = Data("CFA6LPAA".utf8)
        for value in [UInt8(48 + body.count), 48, index, 16, 27] {
            result.append(value)
            result.append(Data(count: 7))
        }
        result.append(contentsOf: body)
        return result
    }

    private static func frame(_ message: String) throws -> Data {
        let body = try PropertyListSerialization.data(fromPropertyList: ["MessageType": message, "PairRecordID": "private-record"],
                                                      format: .xml, options: 0)
        var frame = Data()
        for value in [UInt32(body.count + 16), 1, 8, 73] {
            withUnsafeBytes(of: value.littleEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(body)
        return frame
    }
}

private struct Fixture: Sendable {
    let owner: NativeHandleOwner<CTransferAdapter.File>
    let adapter: CTransferAdapter
    let context: NativeOwnerContext
    let effect: EffectIntent
    let digest: SHA256Digest
    let request: DeviceRequestContext
    let command: DeviceCommand
    let lease: DeviceLease
    let wire: Wire

    static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 33, value))
    }

    init(_ wire: Wire) async throws {
        self.wire = wire
        let device = DeviceID(rawValue: Self.id(1))
        let scope = try Scope(installationID: .init(rawValue: Self.id(2)), deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 3), pairing: .init(rawValue: 4))
        let op = OperationIdentity(operationID: .init(rawValue: Self.id(5)), attemptID: .init(rawValue: Self.id(6)),
                                   parentOperationID: nil, requestID: .init(rawValue: Self.id(7)))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 50_000_000))
        request = DeviceRequestContext(operation: op, scope: scope, generations: generations, deadline: deadline)
        digest = try SHA256Digest(bytes: Data(repeating: 8, count: 32))
        let artifact = ArtifactID(digest: .init(digest: digest), kind: ArtifactKindID("fixture-ipa"))
        let key = try CapabilityKey(backend: .init(identifier: "fixture-c", revision: "contract"),
            artifactDigest: digest, osBuild: "fixture", deviceFamily: "iPhone", protocolKind: .lockdown,
            route: .usb, service: .init("com.apple.afc"), featureVariant: "fixture")
        let capability = try CapabilityRequest(target: device, capability: .artifactTransfer, key: key, context: request)
        let qualified = try CapabilitySnapshot(target: device, capability: .artifactTransfer, key: key,
            status: .qualified(.init(rawValue: Self.id(8))), generations: generations,
            observedAt: wire.now(), expiresAt: deadline.instant)
        lease = try DeviceLease(id: Self.id(9), request: capability, capability: qualified,
            serviceGeneration: .init(serviceID: key.service, generation: .init(rawValue: 10)),
            expiresAt: deadline.instant, now: wire.now())
        let session = NativeSessionBinding(scope: scope, id: Self.id(11),
            configuration: .init(scope: scope, schemaVersion: 1, revision: .init(rawValue: 1)),
            route: .usb, endpoint: nil, routeGeneration: .init(rawValue: 1),
            providerGeneration: .init(rawValue: 2), backendArtifact: digest)
        context = try NativeOwnerContext(deviceID: device, generations: generations,
                                        serviceGeneration: lease.serviceGeneration, session: session)
        effect = OperationEffectIntent(operationID: op.operationID, effectID: .init(rawValue: Self.id(12)),
            attemptID: op.attemptID, planVersion: .init(revision: 1, digest: digest), kind: .artifactWrite,
            scope: scope, generations: generations, subjectIDs: [.device(device), .artifact(artifact)],
            desiredDigest: digest, deadline: deadline, requiresObservation: true)
        command = .transferArtifact(target: device, artifact: artifact,
                                    remoteStagingName: try DeviceStagingName("fixture.ipa"), expectedByteCount: 4)
        let acquired = await NativeHandleOwner<CTransferAdapter.File>.acquire(context: context,
            executor: try NativeBlockingExecutor(deviceID: device), deadline: deadline, clock: wire,
            allocator: .init(allocate: { .success(.init(handle: 27, lastPacket: 0, send: wire.send, receive: wire.receive)) },
                             release: { _ in wire.release() }))
        guard case .acquired(let handle) = acquired else { throw NativeFailureFactory.ownerUnavailable() }
        owner = handle
        adapter = try CTransferAdapter(owner: handle, binding: context, request: request,
                                       command: command, effect: effect, lease: lease, clock: wire)
    }

    func make(request: DeviceRequestContext? = nil, command: DeviceCommand? = nil) throws -> CTransferAdapter {
        try CTransferAdapter(owner: owner, binding: context, request: request ?? self.request,
                             command: command ?? self.command, effect: effect, lease: lease, clock: wire)
    }

    @discardableResult
    func reject(_ expected: FailureCode, context: NativeOwnerContext? = nil, bytes: Data = Data([1]),
                offset: UInt64 = 0) async throws -> Failure {
        do { _ = try await adapter.write(bytes, at: offset, current: context ?? self.context); XCTFail("Unexpected write") }
        catch let failure as Failure { XCTAssertEqual(failure.code, expected); return failure }
        throw NativeFailureFactory.inconsistentReceipt()
    }
}

/// Native send and receive run only on the serial device lane. State inspected
/// by the test and the synthetic clock is synchronized separately.
private final class Wire: MonotonicClock, @unchecked Sendable {
    let started: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var bytes = Data()
    private var attempts = 0
    private var closed = 0
    private var ticks: UInt64 = 10
    private var pending: Data
    private let sendError: Int32
    private let badCount: UInt32?
    private let inReply: Bool
    private let expire: Bool
    private let failClose: Bool
    private let pause: Bool
    var calls: Int { lock.withLock { attempts } }
    var releases: Int { lock.withLock { closed } }
    var output: Data { lock.withLock { bytes } }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }

    init(sendError: Int32 = 0, badCount: UInt32? = nil, inReply: Bool = false,
         reply: Data? = nil, expire: Bool = false, failClose: Bool = false, pause: Bool = false) {
        (started, signal) = AsyncStream.makeStream(of: Void.self)
        self.sendError = sendError
        self.badCount = badCount
        self.inReply = inReply
        pending = reply ?? (BSTDEV0033Tests.status(1) + BSTDEV0033Tests.status(2))
        self.expire = expire
        self.failClose = failClose
        self.pause = pause
    }

    func send(_ buffer: UnsafeRawBufferPointer, _ count: inout UInt32) -> Int32 {
        lock.withLock { attempts += 1 }
        if pause && calls == 1 { signal.yield(); resume.wait() }
        if sendError != 0 { count = .max; return sendError }
        if !inReply, let badCount { count = badCount; return 0 }
        count = UInt32(min(buffer.count, 3))
        lock.withLock {
            bytes.append(contentsOf: buffer.prefix(Int(count)))
            if expire { ticks = 50_000_000 }
        }
        return 0
    }

    func receive(_ buffer: UnsafeMutableRawBufferPointer, _ count: inout UInt32, _ timeout: UInt32) -> Int32 {
        guard timeout > 0 else { return -1 }
        if inReply, let badCount { count = badCount; return 0 }
        let n = min(pending.count, buffer.count, 7)
        buffer.copyBytes(from: pending.prefix(n))
        pending.removeFirst(n)
        count = UInt32(n)
        return 0
    }

    func release() -> Failure? {
        lock.withLock { closed += 1 }
        return failClose ? NativeFailureFactory.make(domain: .device, code: .backendFailure, phase: .cleaning,
            retry: .never, certainty: .unavailable, recovery: .none) : nil
    }
}
