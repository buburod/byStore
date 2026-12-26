import ByStoreDomain
import Darwin
import Foundation

struct EMProxyKeyBinding: Hashable, Sendable, CustomDebugStringConvertible {
    let installation: InstallationID
    let generation: ScopeGeneration
    let reference: UUID

    var debugDescription: String { "EMProxyKeyBinding(<redacted>)" }
}

struct EMProxyEndpoint: Hashable, Sendable, CustomDebugStringConvertible {
    let address: M10IPAddress
    let port: UInt16

    init(address: M10IPAddress, port: UInt16) throws {
        guard address.isLoopback, !address.isIPv6, address.cidrPrefixLength == nil, port > 0 else {
            throw EMProxyFailure.make(.invalidInput)
        }
        self.address = address
        self.port = port
    }

    var debugDescription: String { "EMProxyEndpoint(<redacted>)" }
}

struct EMProxySelection: Hashable, Sendable, CustomDebugStringConvertible {
    let request: DeviceRequestContext
    let settings: M10DeviceConnectivityConfiguration
    let keys: EMProxyKeyBinding

    var debugDescription: String { "EMProxySelection(<redacted>)" }
}

/// Only the selected, separately admitted WireGuard implementation can construct these
/// authenticated output cases. The adapter does not implement a WireGuard cipher or handshake.
enum EMProxyEngineReply: Sendable, CustomDebugStringConvertible {
    case drop
    case datagram(Data)
    case ipv4(Data)
    case ipv6

    var debugDescription: String { "EMProxyEngineReply(<redacted>)" }
}

struct EMProxyEngineHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

struct EMProxyEngine: Sendable {
    let create: @Sendable (UnsafeRawBufferPointer, UnsafeRawBufferPointer) -> Result<EMProxyEngineHandle, Failure>
    let decode: @Sendable (EMProxyEngineHandle, Data, UInt32) -> EMProxyEngineReply
    let encode: @Sendable (EMProxyEngineHandle, Data) -> Data?
    let release: @Sendable (EMProxyEngineHandle) -> Failure?
}

/// The protected owner borrows the installation private key and the configured peer public key
/// synchronously. The consumer may retain only the native engine, never either borrowed pointer.
protocol EMProxyKeyAccess: Sendable {
    func withKeys(
        for expected: EMProxyKeyBinding,
        request: DeviceRequestContext,
        using body: (EMProxyKeyBinding, UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void
    ) throws
}

struct EMProxySession: Hashable, Sendable, CustomDebugStringConvertible {
    fileprivate let id: UUID
    let selection: EMProxySelection
    let endpoint: EMProxyEndpoint

    var debugDescription: String { "EMProxySession(<redacted>)" }
}

enum EMProxyCycle: Equatable, Sendable {
    case idle
    case dropped
    case submittedReply
}

/// This optional M10 transport owns one loopback-bound worker. It takes its WireGuard engine
/// by injection and publishes no device, pairing, VPN or service readiness.
actor EMProxyAdapter {
    typealias Current = @Sendable (DeviceRequestContext) async throws -> EMProxySelection

    private struct Active: Sendable {
        let session: EMProxySession
        let context: NativeOwnerContext
        let worker: NativeHandleOwner<EMProxyWorker>
    }

    private enum State {
        case idle
        case starting
        case active(Active)
        case draining
        case unverifiedCleanup
    }

    private let engine: EMProxyEngine?
    private let keys: any EMProxyKeyAccess
    private let clock: any MonotonicClock
    private let current: Current
    private var state: State = .idle
    private var cycling = false

    init(engine: EMProxyEngine?, keys: any EMProxyKeyAccess, clock: any MonotonicClock, current: @escaping Current) {
        self.engine = engine
        self.keys = keys
        self.clock = clock
        self.current = current
    }

    func start(_ selection: EMProxySelection) async throws -> EMProxySession {
        let request = selection.request
        guard case .idle = state, !cycling else { throw EMProxyFailure.make(.unavailable, request) }
        guard selection.settings.isEMPForWireGuardEnabled else { throw EMProxyFailure.make(.unavailable, request) }
        guard let engine else { throw EMProxyFailure.make(.unavailable, request) }
        guard let device = request.scope.deviceID, request.generations.device != nil,
              selection.settings.scope.identity.deviceID == device,
              selection.settings.scope.identity.installationID == request.scope.installationID,
              selection.keys.installation == request.scope.installationID, selection.keys.generation.rawValue > 0 else {
            throw EMProxyFailure.make(.staleGeneration, request)
        }
        let endpoint: EMProxyEndpoint
        do {
            endpoint = try EMProxyEndpoint(address: selection.settings.effectiveWireGuardServerHost,
                                           port: selection.settings.effectiveWireGuardServerPort)
        } catch {
            throw EMProxyFailure.make(.invalidInput, request)
        }
        state = .starting
        defer { if case .starting = state { state = .idle } }
        try await checkCurrent(selection)

        let executor = try NativeBlockingExecutor(deviceID: device, maximumOutstandingJobs: 1)
        let context = try NativeOwnerContext(deviceID: device, generations: request.generations)
        let keys = self.keys
        let acquired = await NativeHandleOwner.acquire(context: context, executor: executor,
            deadline: request.deadline, clock: clock, allocator: NativeHandleAllocator<EMProxyWorker>(
                allocate: { EMProxyWorker.open(endpoint: endpoint, engine: engine, keys: keys, selection: selection) },
                validate: { $0.admissionFailure },
                release: { $0.close() }
            ))
        switch acquired {
        case .failed(let primary, let cleanup):
            if cleanup != nil { state = .unverifiedCleanup }
            throw EMProxyFailure.attribute(primary, request)
        case .acquired(let worker):
            do {
                try await checkCurrent(selection)
            } catch {
                let cleanup = await worker.close()
                if !cleanup.failures.isEmpty { state = .unverifiedCleanup }
                throw error
            }
            let session = EMProxySession(id: UUID(), selection: selection, endpoint: endpoint)
            state = .active(.init(session: session, context: context, worker: worker))
            return session
        }
    }

    /// The M10 owner can repeatedly drive this bounded poll. Each reply is scoped to the
    /// exact session and peer of its read. The lease is checked again before the send.
    func processNextPacket(_ session: EMProxySession) async throws -> EMProxyCycle {
        let request = session.selection.request
        guard case .active(let active) = state, active.session == session else {
            throw EMProxyFailure.make(.staleGeneration, request)
        }
        guard !cycling else { throw EMProxyFailure.make(.unavailable, request) }
        cycling = true
        defer { cycling = false }
        try await checkCurrent(session.selection)
        let received = await active.worker.withHandle(expectedContext: active.context,
            deadline: request.deadline, clock: clock, semantics: .readOnly) { $0.prepareReply() }
        let prepared = try read(received, request: request)
        try await checkCurrent(session.selection)
        guard case .active(let current) = state, current.session == session else {
            throw EMProxyFailure.make(.staleGeneration, request)
        }
        switch prepared {
        case .idle: return .idle
        case .dropped: return .dropped
        case .reply(let data, let peer):
            let sent = await active.worker.withHandle(expectedContext: active.context,
                deadline: request.deadline, clock: clock, semantics: .potentiallyMutating) { $0.send(data, to: peer) }
            // A successful sendto result is local submission evidence only. A retired or
            // cancelled dispatch cannot publish that result or schedule another send.
            let result: EMProxyCycle
            if case .requiresReconciliation(.success(let local), _) = sent.effectiveOutcome,
               !sent.cancellationRequested, !sent.deadlineExpired, sent.invalidationFailure == nil {
                result = local
            } else {
                result = try read(sent, request: request)
            }
            do {
                try await checkCurrent(session.selection)
                guard case .active(let current) = state, current.session == session else {
                    throw EMProxyFailure.make(.staleGeneration, request)
                }
                return result
            } catch let failure as Failure where result == .submittedReply {
                throw EMProxyFailure.afterSubmission(failure, request)
            }
        }
    }

    /// Closing is a local ownership operation, including after deadline or cancellation.
    /// The native owner refuses new borrows and drains the bounded receive before release.
    func stop(_ session: EMProxySession) async throws {
        let request = session.selection.request
        guard case .active(let active) = state, active.session == session else {
            throw EMProxyFailure.make(.staleGeneration, request)
        }
        state = .draining
        let cleanup = await active.worker.close()
        if let failure = cleanup.failures.first {
            state = .unverifiedCleanup
            throw EMProxyFailure.attribute(failure, request)
        }
        state = .idle
    }

    private func checkCurrent(_ selection: EMProxySelection) async throws {
        let request = selection.request
        try request.validate(currentScope: request.scope, currentGenerations: request.generations, at: clock.now())
        let observed: EMProxySelection
        do {
            observed = try await current(request)
        } catch let failure as Failure {
            throw EMProxyFailure.attribute(failure, request)
        } catch {
            throw EMProxyFailure.make(error is CancellationError ? .cancelled : .unavailable, request)
        }
        try request.validate(currentScope: observed.request.scope, currentGenerations: observed.request.generations, at: clock.now())
        guard observed == selection else { throw EMProxyFailure.make(.staleGeneration, request) }
    }

    private func read<Value: Sendable>(_ receipt: NativeExecutionReceipt<Value>, request: DeviceRequestContext) throws -> Value {
        switch receipt.effectiveOutcome {
        case .notInvoked(let failure), .requiresReconciliation(_, let failure),
             .returnedWithoutIndependentEffectConfirmation(.failure(let failure)):
            throw EMProxyFailure.attribute(failure, request)
        case .returnedWithoutIndependentEffectConfirmation(.success(let result)):
            return result
        }
    }
}

enum EMProxyIPv4 {
    static let maximumDatagramBytes = 2_048

    static func reflect(_ input: Data) -> Data? {
        guard (20...maximumDatagramBytes).contains(input.count) else { return nil }
        var packet = Data(input)
        let version = packet[0] >> 4
        let headerSize = Int(packet[0] & 15) * 4
        let totalSize = Int(packet[2]) * 256 + Int(packet[3])
        guard version == 4, headerSize >= 20, headerSize <= totalSize, totalSize == packet.count else {
            return nil
        }
        packet.withUnsafeMutableBytes { bytes in
            for index in 12..<16 {
                let addressByte = bytes[index]
                bytes[index] = bytes[index + 4]
                bytes[index + 4] = addressByte
            }
        }
        return packet
    }
}

private struct EMProxyPeer: Sendable {
    let address: UInt32
    let port: UInt16

    var socketAddress: sockaddr_in {
        var sock = sockaddr_in()
        sock.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sock.sin_family = sa_family_t(AF_INET)
        sock.sin_port = port
        sock.sin_addr = in_addr(s_addr: address)
        return sock
    }

    init(_ address: sockaddr_in) {
        self.address = address.sin_addr.s_addr
        port = address.sin_port
    }
}

private enum EMProxyPrepared: Sendable {
    case idle
    case dropped
    case reply(Data, EMProxyPeer)
}

/// The engine and socket are used only inside NativeHandleOwner's serialized device lane.
/// A borrowed receive polls for at most 20 ms, and all socket calls use nonblocking I/O.
private struct EMProxyWorker: Sendable {
    let socket: Int32
    let native: EMProxyEngineHandle?
    let engine: EMProxyEngine
    let admissionFailure: Failure?

    static func open(endpoint: EMProxyEndpoint, engine: EMProxyEngine, keys: any EMProxyKeyAccess,
                     selection: EMProxySelection) -> Result<Self, Failure> {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
        let host = endpoint.address.value.withCString { inet_pton(AF_INET, $0, &address.sin_addr) }
        guard host == 1, UInt32(bigEndian: address.sin_addr.s_addr) >> 24 == 127 else {
            return .failure(EMProxyFailure.make(.invalidInput))
        }

        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socket >= 0 else { return .failure(EMProxyFailure.make(.transportFailure)) }
        let flags = fcntl(socket, F_GETFL)
        guard flags >= 0, fcntl(socket, F_SETFL, flags | O_NONBLOCK) == 0 else {
            return .success(Self(socket: socket, native: nil, engine: engine, admissionFailure: EMProxyFailure.make(.transportFailure)))
        }
        let bound = withUnsafePointer(to: address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var actual = sockaddr_in()
        var actualSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let observed = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socket, $0, &actualSize)
            }
        }
        guard bound == 0, observed == 0, actualSize == MemoryLayout<sockaddr_in>.size, actual.sin_family == AF_INET,
              actual.sin_addr.s_addr == address.sin_addr.s_addr, actual.sin_port == address.sin_port else {
            return .success(Self(socket: socket, native: nil, engine: engine, admissionFailure: EMProxyFailure.make(.transportFailure)))
        }

        var native: EMProxyEngineHandle?
        var enteredKeyBorrow = false
        let admissionFailure: Failure?
        do {
            try keys.withKeys(for: selection.keys, request: selection.request) { observed, secret, peer in
                guard !enteredKeyBorrow, observed == selection.keys else {
                    throw EMProxyFailure.make(.staleGeneration)
                }
                enteredKeyBorrow = true
                guard secret.count == 32, peer.count == 32, secret.contains(where: { $0 != 0 }),
                      peer.contains(where: { $0 != 0 }) else {
                    throw EMProxyFailure.make(.invalidInput)
                }
                native = try engine.create(secret, peer).get()
            }
            admissionFailure = native == nil ? EMProxyFailure.make(.integrityFailure) : nil
        } catch let failure as Failure {
            admissionFailure = failure
        } catch {
            admissionFailure = EMProxyFailure.make(.persistenceFailure)
        }
        return .success(Self(socket: socket, native: native, engine: engine, admissionFailure: admissionFailure))
    }

    func prepareReply() -> Result<EMProxyPrepared, Failure> {
        guard let native else { return .failure(EMProxyFailure.make(.invariantViolation)) }
        var descriptor = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        let status = Darwin.poll(&descriptor, 1, 20)
        if status == 0 || (status < 0 && errno == EINTR) { return .success(.idle) }
        guard status > 0, descriptor.revents & Int16(POLLIN) != 0 else {
            return .failure(EMProxyFailure.make(.transportFailure))
        }
        var incoming = Data(count: EMProxyIPv4.maximumDatagramBytes + 1)
        var source = sockaddr_in()
        var sourceSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let received = incoming.withUnsafeMutableBytes { bytes in
            withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(socket, bytes.baseAddress, bytes.count, 0, $0, &sourceSize)
                }
            }
        }
        if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return .success(.idle) }
        guard received >= 0 else { return .failure(EMProxyFailure.make(.transportFailure)) }
        guard (1...EMProxyIPv4.maximumDatagramBytes).contains(received),
              sourceSize == MemoryLayout<sockaddr_in>.size, source.sin_family == AF_INET,
              UInt32(bigEndian: source.sin_addr.s_addr) >> 24 == 127, source.sin_port != 0 else {
            return .success(.dropped)
        }

        let peer = EMProxyPeer(source)
        let reply: Data?
        switch engine.decode(native, incoming.prefix(received), UInt32(bigEndian: peer.address)) {
        case .drop, .ipv6:
            return .success(.dropped)
        case .datagram(let bytes):
            reply = bytes
        case .ipv4(let packet):
            reply = EMProxyIPv4.reflect(packet).flatMap { engine.encode(native, $0) }
        }
        guard let reply, (1...EMProxyIPv4.maximumDatagramBytes).contains(reply.count) else {
            return .success(.dropped)
        }
        return .success(.reply(reply, peer))
    }

    func send(_ bytes: Data, to peer: EMProxyPeer) -> Result<EMProxyCycle, Failure> {
        let destination = peer.socketAddress
        let count = bytes.withUnsafeBytes { bytes in
            withUnsafePointer(to: destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.sendto(socket, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if count == bytes.count { return .success(.submittedReply) }
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { return .success(.dropped) }
        return .failure(EMProxyFailure.make(.transportFailure))
    }

    func close() -> Failure? {
        let socketFailure = Darwin.close(socket) == 0 ? nil : EMProxyFailure.make(.transportFailure)
        let engineFailure = native.flatMap(engine.release)
        return socketFailure ?? engineFailure
    }
}

private enum EMProxyFailure {
    static func make(_ code: FailureCode, _ request: DeviceRequestContext? = nil) -> Failure {
        let terminal = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: terminal ? .cancellation : .device, code: code, phase: .observing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            operationID: request?.operation.operationID, attemptID: request?.operation.attemptID, scope: request?.scope)
    }

    static func afterSubmission(_ failure: Failure, _ request: DeviceRequestContext) -> Failure {
        Failure(classification: .init(domain: failure.domain, code: failure.code, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.scope)
    }

    static func attribute(_ failure: Failure, _ request: DeviceRequestContext) -> Failure {
        guard failure.operationID.map({ $0 == request.operation.operationID }) ?? true,
              failure.attemptID.map({ $0 == request.operation.attemptID }) ?? true,
              failure.scope.map({ $0 == request.scope }) ?? true else { return make(.staleGeneration, request) }
        return Failure(classification: failure.classification, operationID: request.operation.operationID,
                       attemptID: request.operation.attemptID, scope: request.scope)
    }
}
