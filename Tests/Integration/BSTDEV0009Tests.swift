import ByStoreDomain
import Darwin
import Foundation
import XCTest
@testable import ByStoreInfrastructure

@MainActor
final class BSTDEV0009Tests: XCTestCase {
    func testDefaultsKeepDisabledAndUnlinkedDistinctFromAdmission() async throws {
        let fixture = try ProxyFixture()
        let engine = ProxyEngineFixture()
        let disabled = try fixture.selection(enabled: false)
        XCTAssertFalse(disabled.settings.isEMPForWireGuardEnabled)
        let disabledAdapter = fixture.adapter(engine: engine.engine, selection: disabled)
        await expect(.unavailable, disabled) { try await disabledAdapter.start(disabled) }

        let enabled = try fixture.selection()
        let unlinked = fixture.adapter(engine: nil, selection: enabled)
        await expect(.unavailable, enabled) { try await unlinked.start(enabled) }
        XCTAssertEqual(engine.events, [])

        XCTAssertThrowsError(try EMProxyEndpoint(address: M10IPAddress("192.0.2.1"), port: fixture.port)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let ipv6 = try fixture.selection(address: "::1")
        await expect(.invalidInput, ipv6) {
            try await fixture.adapter(engine: engine.engine, selection: ipv6).start(ipv6)
        }
        XCTAssertThrowsError(try EMProxyEndpoint(address: M10IPAddress("127.0.0.1"), port: 0))
        XCTAssertEqual(engine.events, [])
    }

    func testReflectsOnlyCompleteBoundedIPv4Packets() {
        let original = Self.packet()
        var expected = original
        expected.replaceSubrange(12..<20, with: [10, 0, 0, 9, 10, 0, 0, 7])
        XCTAssertEqual(EMProxyIPv4.reflect(original), expected)
        XCTAssertEqual(EMProxyIPv4.reflect(Self.packet(count: 2_048))?.count, 2_048)
        XCTAssertEqual(EMProxyIPv4.reflect(Self.packet(headerSize: 24))?.count, 28)
        XCTAssertNil(EMProxyIPv4.reflect(Self.packet(count: 2_049)))
        XCTAssertNil(EMProxyIPv4.reflect(Data(repeating: 0, count: 19)))
        for firstByte: UInt8 in [0x60, 0x44, 0x4f] {
            var invalid = original
            invalid[0] = firstByte
            XCTAssertNil(EMProxyIPv4.reflect(invalid))
        }
        var invalid = original
        invalid[3] = 27
        XCTAssertNil(EMProxyIPv4.reflect(invalid))
        invalid[3] = 29
        XCTAssertNil(EMProxyIPv4.reflect(invalid))
    }

    func testRealLoopbackBindsExactEndpointAndRepliesOnlyToObservedPeer() async throws {
        let fixture = try ProxyFixture()
        let selection = try fixture.selection()
        let engine = ProxyEngineFixture()
        let adapter = fixture.adapter(engine: engine.engine, selection: selection)
        let session = try await adapter.start(selection)
        XCTAssertEqual(session.endpoint.port, fixture.port)
        XCTAssertEqual(session.endpoint.address.value, "127.0.0.1")
        XCTAssertFalse(String(reflecting: session).contains(selection.keys.reference.uuidString))

        let peer = try ProxySocketFixture()
        let otherPeer = try ProxySocketFixture()
        try peer.send(Data([1]) + Self.packet(), to: session.endpoint.port)
        let reflected = try await adapter.processNextPacket(session)
        XCTAssertEqual(reflected, .submittedReply)
        let response = try XCTUnwrap(try peer.receive())
        XCTAssertEqual(response[12..<20], Data([10, 0, 0, 9, 10, 0, 0, 7]))
        XCTAssertNil(try otherPeer.receive(timeout: 40))
        try peer.send(Data([5]), to: session.endpoint.port)
        let handshake = try await adapter.processNextPacket(session)
        XCTAssertEqual(handshake, .submittedReply)
        XCTAssertEqual(try peer.receive(), Data([0x61]))
        try await adapter.stop(session)
        XCTAssertEqual(engine.events, ["create", "decode", "encode", "decode", "release"])
    }

    func testWrongPeerMalformedIPv6AndOversizedDatagramsDoNotReply() async throws {
        let fixture = try ProxyFixture()
        let selection = try fixture.selection()
        let engine = ProxyEngineFixture()
        let adapter = fixture.adapter(engine: engine.engine, selection: selection)
        let session = try await adapter.start(selection)
        let peer = try ProxySocketFixture()
        for packet in [Data([2]), Data([3]), Data([1]) + Data(repeating: 0, count: 15),
                       Data([4]), Data(repeating: 1, count: 2_049)] {
            try peer.send(packet, to: session.endpoint.port)
            let result = try await adapter.processNextPacket(session)
            XCTAssertEqual(result, .dropped)
        }
        XCTAssertNil(try peer.receive(timeout: 40))
        try await adapter.stop(session)
        XCTAssertEqual(engine.events, ["create", "decode", "decode", "decode", "decode", "release"])
    }

    func testPerInstallationKeysOldSessionsAndRepeatedStartStop() async throws {
        let engine = ProxyEngineFixture()
        let first = try ProxyFixture(installationNumber: 1)
        let firstSelection = try first.selection()
        let firstAdapter = first.adapter(engine: engine.engine, selection: firstSelection)
        let old = try await firstAdapter.start(firstSelection)
        await expect(.unavailable, firstSelection) { try await firstAdapter.start(firstSelection) }
        try await firstAdapter.stop(old)
        let restarted = try await firstAdapter.start(firstSelection)
        XCTAssertNotEqual(old, restarted)
        await expect(.staleGeneration, firstSelection) { try await firstAdapter.stop(old) }
        try await firstAdapter.stop(restarted)

        let later = try ProxyFixture(installationNumber: 2)
        let laterSelection = try later.selection()
        let laterAdapter = later.adapter(engine: engine.engine, selection: laterSelection)
        let independent = try await laterAdapter.start(laterSelection)
        try await laterAdapter.stop(independent)
        XCTAssertEqual(engine.keyLabels, [1, 1, 2])
        XCTAssertEqual(engine.events, ["create", "release", "create", "release", "create", "release"])
    }

    func testStorageAndCleanupFailurePreservePrimaryAndReleaseTheExactEngine() async throws {
        let engine = ProxyEngineFixture(releaseFails: true)
        let fixture = try ProxyFixture()
        let selection = try fixture.selection()
        let keys = ProxyKeys(expected: selection.keys, behavior: .failAfterBorrow)
        let adapter = fixture.adapter(engine: engine.engine, selection: selection, keys: keys)
        await expect(.persistenceFailure, selection) { try await adapter.start(selection) }
        await expect(.unavailable, selection) { try await adapter.start(selection) }
        XCTAssertEqual(engine.events, ["create", "release"])
        let reclaim = try ProxySocketFixture(port: fixture.port)
        XCTAssertEqual(reclaim.port, fixture.port)
    }

    func testForeignAndDuplicateCredentialBorrowsFailClosedAndPermitVerifiedCleanup() async throws {
        let fixture = try ProxyFixture()
        let selection = try fixture.selection()
        for mode in [ProxyKeys.Behavior.wrongInstallation, .duplicate, .emptyPrivateKey] {
            let engine = ProxyEngineFixture()
            let adapter = fixture.adapter(engine: engine.engine, selection: selection,
                                          keys: ProxyKeys(expected: selection.keys, behavior: mode))
            await expect(mode == .emptyPrivateKey ? .invalidInput : .staleGeneration, selection) {
                try await adapter.start(selection)
            }
            XCTAssertEqual(engine.events, mode == .duplicate ? ["create", "release"] : [])
            let reclaim = try ProxySocketFixture(port: fixture.port)
            XCTAssertEqual(reclaim.port, fixture.port)
        }
    }

    func testStaleOrCancelledPostReceiveFenceCannotEmitReply() async throws {
        for failure: FailureCode in [.staleGeneration, .cancelled, .deadlineExceeded] {
            let engine = ProxyEngineFixture()
            let fixture = try ProxyFixture()
            let selection = try fixture.selection()
            let changed = try fixture.selection(revision: 2)
            let fence = ProxySelectionFence(selection)
            let adapter = fixture.adapter(engine: engine.engine, selection: selection, current: { _ in await fence.read() })
            let session = try await adapter.start(selection)
            let peer = try ProxySocketFixture()
            try peer.send(Data([1]) + Self.packet(), to: fixture.port)

            let cycle = Task { try await adapter.processNextPacket(session) }
            await fence.waitUntilPaused()
            switch failure {
            case .staleGeneration: await fence.release(with: changed)
            case .cancelled:
                cycle.cancel()
                await fence.release(with: selection)
            default:
                fixture.clock.move(selection.request.deadline.instant.uptimeNanoseconds)
                await fence.release(with: selection)
            }
            await expect(failure, selection) { try await cycle.value }
            XCTAssertNil(try peer.receive(timeout: 30))
            try await adapter.stop(session)
            XCTAssertEqual(engine.events, ["create", "decode", "encode", "release"])
        }
    }

    func testIdleSocketReceiveReturnsWithinBoundAndReleasesOnStop() async throws {
        let fixture = try ProxyFixture()
        let selection = try fixture.selection()
        let engine = ProxyEngineFixture()
        let adapter = fixture.adapter(engine: engine.engine, selection: selection)
        let session = try await adapter.start(selection)
        let clock = ContinuousClock()
        let began = clock.now
        let cycle = try await adapter.processNextPacket(session)
        XCTAssertEqual(cycle, .idle)
        try await adapter.stop(session)
        XCTAssertLessThan(began.duration(to: clock.now), .seconds(2))
        XCTAssertEqual(engine.events, ["create", "release"])
    }

    private func expect<T>(_ code: FailureCode, _ selection: EMProxySelection,
                           file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, selection.request.operation.operationID, file: file, line: line)
            for view in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(view.contains(selection.keys.reference.uuidString), file: file, line: line)
                XCTAssertFalse(view.contains("127.0.0.1"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected a scoped redacted failure", file: file, line: line)
        }
    }

    private static func packet(count: Int = 28, headerSize: Int = 20) -> Data {
        var bytes = Data(repeating: 0x55, count: count)
        bytes[0] = 0x40 | UInt8(headerSize / 4)
        bytes[2] = UInt8(count >> 8)
        bytes[3] = UInt8(truncatingIfNeeded: count)
        bytes.replaceSubrange(12..<20, with: [10, 0, 0, 7, 10, 0, 0, 9])
        return bytes
    }
}

private struct ProxyFixture {
    let port: UInt16
    let installation: InstallationID
    let clock = ProxyClock()

    init(installationNumber: UInt8 = 1) throws {
        let reservation = try ProxySocketFixture()
        port = reservation.port
        installation = .init(rawValue: UUID(uuid: (installationNumber, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)))
    }

    func selection(enabled: Bool = true, address: String = "127.0.0.1", revision: UInt64 = 1) throws -> EMProxySelection {
        let device = DeviceID(rawValue: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2)))
        let scope = try Scope(installationID: installation, deviceID: device)
        let settingScope = try SettingScope(identity: scope)
        let values = [
            (M10Settings.empEnabledSettingID, SettingValue(boolean: enabled)),
            (M10Settings.wireGuardServerHostSettingID, try SettingValue(string: address)),
            (M10Settings.wireGuardServerPortSettingID, SettingValue(integer: Int64(port))),
            (M10Settings.acceptIPv6ConnectionSettingID, SettingValue(boolean: address.contains(":")))
        ]
        let settings = try values.map { pair in
            ConfigurationSetting(identity: .init(id: try SettingID(pair.0), scope: settingScope),
                                 value: pair.1, businessOwner: .deviceConnectivity)
        }
        let snapshot = try ConfigSnapshot(id: .init(scope: scope, schemaVersion: SettingSchema.v1Version,
            revision: .init(rawValue: revision)), scope: settingScope, settings: settings)
        let config = try M10DeviceConnectivityConfiguration(snapshot: snapshot, expectedScope: settingScope)
        let request = DeviceRequestContext(operation: .init(operationID: .init(rawValue: UUID()),
            attemptID: .init(rawValue: UUID())), scope: scope,
            generations: .init(device: .init(rawValue: 1), pairing: .init(rawValue: 1)),
            deadline: .init(instant: .init(uptimeNanoseconds: 50_000_000_000)))
        return .init(request: request, settings: config,
            keys: .init(installation: installation, generation: .init(rawValue: 1), reference: UUID()))
    }

    func adapter(engine: EMProxyEngine?, selection: EMProxySelection, keys: ProxyKeys? = nil,
                 current: EMProxyAdapter.Current? = nil) -> EMProxyAdapter {
        .init(engine: engine, keys: keys ?? ProxyKeys(expected: selection.keys), clock: clock,
              current: current ?? { _ in selection })
    }
}

private final class ProxyClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func move(_ time: UInt64) { lock.withLock { ticks = time } }
}

private actor ProxySelectionFence {
    private var selection: EMProxySelection
    private var reads = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?
    init(_ selection: EMProxySelection) { self.selection = selection }

    func read() async -> EMProxySelection {
        reads += 1
        if reads == 4 {
            await withCheckedContinuation { continuation in
                paused = continuation
                waiting?.resume()
                waiting = nil
            }
        }
        return selection
    }

    func waitUntilPaused() async {
        if paused != nil { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release(with newValue: EMProxySelection) {
        selection = newValue
        paused?.resume()
        paused = nil
    }
}

private struct ProxyKeys: EMProxyKeyAccess {
    enum Behavior: Equatable, Sendable { case valid, wrongInstallation, duplicate, emptyPrivateKey, failAfterBorrow }
    let expected: EMProxyKeyBinding
    var behavior: Behavior = .valid

    func withKeys(for key: EMProxyKeyBinding, request: DeviceRequestContext,
        using body: (EMProxyKeyBinding, UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void) throws {
        guard key == expected, request.scope.installationID == expected.installation else { throw ProxyFixtureError.scope }
        let bound = behavior == .wrongInstallation
            ? EMProxyKeyBinding(installation: .init(rawValue: UUID()), generation: key.generation, reference: key.reference)
            : expected
        var secret = Data(repeating: behavior == .emptyPrivateKey ? 0 : key.installation.rawValue.uuid.0, count: 32)
        defer { secret.resetBytes(in: 0..<secret.count) }
        let peer = Data(repeating: 7, count: 32)
        try secret.withUnsafeBytes { privateKey in
            try peer.withUnsafeBytes { peerKey in
                try body(bound, privateKey, peerKey)
                if behavior == .duplicate { try body(bound, privateKey, peerKey) }
            }
        }
        if behavior == .failAfterBorrow {
            throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .acquiring,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        }
    }
}

private final class ProxyEngineFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []
    private var labels: [UInt8] = []
    private let releaseFails: Bool
    init(releaseFails: Bool = false) { self.releaseFails = releaseFails }

    var events: [String] { lock.withLock { calls } }
    var keyLabels: [UInt8] { lock.withLock { labels } }

    private func record(_ event: String) { lock.withLock { calls.append(event) } }

    var engine: EMProxyEngine {
        .init(create: { secret, _ in
            self.lock.withLock {
                self.calls.append("create")
                self.labels.append(secret[0])
            }
            return .success(.init(pointer: OpaquePointer(Unmanaged.passRetained(self).toOpaque())))
        }, decode: { handle, bytes, address in
            let fixture = Unmanaged<ProxyEngineFixture>.fromOpaque(UnsafeRawPointer(handle.pointer)).takeUnretainedValue()
            fixture.record("decode")
            guard address == 0x7f000001 else { return .drop }
            switch bytes.first {
            case 1: return .ipv4(Data(bytes.dropFirst()))
            case 2: return .ipv6
            case 4: return .datagram(Data(repeating: 1, count: 2_049))
            case 5: return .datagram(Data([0x61]))
            default: return .drop
            }
        }, encode: { handle, bytes in
            let fixture = Unmanaged<ProxyEngineFixture>.fromOpaque(UnsafeRawPointer(handle.pointer)).takeUnretainedValue()
            fixture.record("encode")
            return bytes
        }, release: { handle in
            let fixture = Unmanaged<ProxyEngineFixture>.fromOpaque(UnsafeRawPointer(handle.pointer)).takeRetainedValue()
            fixture.record("release")
            guard fixture.releaseFails else { return nil }
            return Failure(classification: .init(domain: .device, code: .backendFailure, phase: .cleaning,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        })
    }
}

private enum ProxyFixtureError: Error { case scope, socket }

private final class ProxySocketFixture {
    let socket: Int32
    let port: UInt16

    init(port: UInt16 = 0) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { throw ProxyFixtureError.socket }
        var completed = false
        defer { if !completed { _ = Darwin.close(socket) } }
        let address = Self.loopback(port: port)
        let success = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var observed = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let found = withUnsafeMutablePointer(to: &observed) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &size) }
        }
        guard success == 0, found == 0 else { throw ProxyFixtureError.socket }
        self.socket = socket
        self.port = UInt16(bigEndian: observed.sin_port)
        completed = true
    }

    deinit { _ = Darwin.close(socket) }

    func send(_ payload: Data, to port: UInt16) throws {
        let address = Self.loopback(port: port)
        let written = payload.withUnsafeBytes { bytes in
            withUnsafePointer(to: address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(socket, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard written == payload.count else { throw ProxyFixtureError.socket }
    }

    func receive(timeout: Int32 = 300) throws -> Data? {
        var poller = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&poller, 1, timeout)
        if ready == 0 { return nil }
        guard ready > 0 else { throw ProxyFixtureError.socket }
        var packet = Data(count: 2_049)
        let received = packet.withUnsafeMutableBytes { Darwin.recv(socket, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard received >= 0 else { throw ProxyFixtureError.socket }
        return packet.prefix(received)
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        return address
    }
}
