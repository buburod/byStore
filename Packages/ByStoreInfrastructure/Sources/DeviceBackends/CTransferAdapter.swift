import ByStoreDomain
import Foundation

/// A single, already opened AFC file on an exclusive authenticated C service.
/// Use service_send/service_receive_with_timeout: the pinned afc_file_write can
/// discard a dispatch error and subtract an unsent header from an unsigned count.
/// The selected owner owns file close and service_client_free, in that order.
/// This borrow neither owns the service nor publishes installation authority.
actor CTransferAdapter {
    struct File: Sendable {
        let handle: UInt64
        let lastPacket: UInt64
        // Buffers and count are borrowed only during the synchronous C call.
        // Status is service_error_t. Success alone conveys no byte count.
        let send: @Sendable (UnsafeRawBufferPointer, inout UInt32) -> Int32
        let receive: @Sendable (UnsafeMutableRawBufferPointer, inout UInt32, UInt32) -> Int32
    }

    private let owner: NativeHandleOwner<File>
    private let binding: NativeOwnerContext
    private let operation: OperationIdentity
    private let deadline: MonotonicDeadline
    private let clock: any MonotonicClock
    private let byteLimit: UInt64
    private var packetOffset: UInt64 = 0
    private var acknowledged: UInt64 = 0
    private var activeWrite: Cancellation?
    private var stopped = false

    init(owner: NativeHandleOwner<File>, binding: NativeOwnerContext, request: DeviceRequestContext,
         command: DeviceCommand, effect: EffectIntent, lease: DeviceLease, clock: any MonotonicClock) throws {
        let now = clock.now()
        guard case let .transferArtifact(device, _, _, count) = command,
              let session = binding.session, binding.deviceID == device,
              binding.serviceGeneration == lease.serviceGeneration, lease.operation == request.operation,
              effect.deadline.instant <= request.deadline.instant else {
            throw NativeFailureFactory.invalidOwnerContext()
        }
        try request.validate(currentScope: session.scope, currentGenerations: binding.generations,
                             at: now, expectedDevice: device)
        try command.validate(lease: lease, effect: effect, currentScope: session.scope,
                             currentGenerations: binding.generations, at: now)
        self.owner = owner
        self.binding = binding
        self.operation = request.operation
        self.deadline = effect.deadline
        self.clock = clock
        self.byteLimit = count
    }

    /// The caller retains the original journal intent. Only the exact status
    /// acknowledges a frame. Complete staging still needs independent readback.
    func write(_ data: Data, at offset: UInt64, current: NativeOwnerContext) async throws -> Int {
        guard current == binding else { throw NativeFailureFactory.staleOwnerGeneration() }
        guard activeWrite == nil, !stopped else { throw NativeFailureFactory.ownerUnavailable() }
        guard offset == acknowledged, !data.isEmpty, data.count <= 1_048_576,
              UInt64(data.count) <= byteLimit - acknowledged else {
            throw NativeFailureFactory.invalidBuffer()
        }
        let cancellation = Cancellation()
        activeWrite = cancellation
        defer { activeWrite = nil }
        let sequence = packetOffset + 1
        let clock = self.clock
        let deadline = self.deadline
        let operation = self.operation
        let scope = binding.session?.scope
        let result: NativeExecutionReceipt<Int> = await withTaskCancellationHandler {
            await owner.withHandle(expectedContext: binding, deadline: deadline, clock: clock) { file in
                let (packet, overflow) = file.lastPacket.addingReportingOverflow(sequence)
                guard !overflow, file.handle != 0 else { return .failure(NativeFailureFactory.invalidBuffer()) }
                let failure: @Sendable (FailureCode, Int?) -> Failure = { code, status in
                    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .device,
                        code: code, phase: .transferring, retry: .afterReconciliation,
                        effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                        operationID: operation.operationID, attemptID: operation.attemptID,
                        scope: scope, backendCode: status)
                }
                // SRC-0181. A fixed header, the open file number, and exactly
                // one bounded range. Never replay a dispatched frame.
                var frame = Data("CFA6LPAA".utf8)
                for word in [UInt64(data.count + 48), 48, packet, 0x10, file.handle] {
                    withUnsafeBytes(of: word.littleEndian) { frame.append(contentsOf: $0) }
                }
                frame.append(data)
                var sent = 0
                while sent < frame.count {
                    if cancellation.requested { return .failure(failure(.cancelled, nil)) }
                    if deadline.isExpired(at: clock.now()) { return .failure(failure(.deadlineExceeded, nil)) }
                    var advanced: UInt32 = 0
                    let status = frame.withUnsafeBytes { bytes in
                        file.send(UnsafeRawBufferPointer(rebasing: bytes[sent...]), &advanced)
                    }
                    guard status == 0 else { return .failure(failure(.transportFailure, Int(status))) }
                    guard advanced > 0, Int(advanced) <= frame.count - sent else {
                        return .failure(failure(.partialEffect, nil))
                    }
                    sent += Int(advanced)
                }
                // AFC_OP_STATUS has exactly one UInt64 payload. Never allocate
                // from the peer's declared length or read past this reply.
                var reply = Data(count: 48)
                var received = 0
                while received < 48 {
                    if cancellation.requested { return .failure(failure(.cancelled, nil)) }
                    let now = clock.now()
                    guard !deadline.isExpired(at: now) else { return .failure(failure(.deadlineExceeded, nil)) }
                    let nanos = deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
                    let timeout = UInt32(clamping: 1 + (nanos - 1) / 1_000_000)
                    var advanced: UInt32 = 0
                    let status = reply.withUnsafeMutableBytes { bytes in
                        file.receive(UnsafeMutableRawBufferPointer(rebasing: bytes[received...]), &advanced, timeout)
                    }
                    guard status == 0 else { return .failure(failure(.transportFailure, Int(status))) }
                    guard advanced > 0, Int(advanced) <= 48 - received else {
                        return .failure(failure(.partialEffect, nil))
                    }
                    received += Int(advanced)
                }
                func word(_ offset: Int) -> UInt64 {
                    reply.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
                }
                guard reply.prefix(8) == Data("CFA6LPAA".utf8), word(8) == 48, word(16) == 48,
                      word(24) == packet, word(32) == 1, let status = Int(exactly: word(40)) else {
                    return .failure(failure(.integrityFailure, nil))
                }
                guard status == 0 else { return .failure(failure(.backendFailure, status)) }
                return .success(data.count)
            }
        } onCancel: { cancellation.cancel() }
        do {
            let count = try result.rawResult.get()
            guard !stopped else { throw NativeFailureFactory.staleCompletionAfterClose() }
            if let reason = result.invalidationFailure { throw reason }
            if result.cancellationRequested || Task.isCancelled { throw NativeFailureFactory.cancelledAfterInvocation() }
            if result.deadlineExpired || deadline.isExpired(at: clock.now()) { throw NativeFailureFactory.deadlineAfterInvocation() }
            packetOffset = sequence
            acknowledged += UInt64(count)
            return count
        } catch {
            stopped = true // the stream may be mid-frame, so recovery owns any next action
            throw error
        }
    }

    func close() async -> NativeCloseReceipt {
        stopped = true
        activeWrite?.cancel()
        return await owner.close()
    }

    /// The dispatch lane cannot observe task cancellation directly.
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var requested: Bool { lock.withLock { value } }
        func cancel() { lock.withLock { value = true } }
    }
}

/// One local metadata client per service generation. The network owner verifies
/// both socket endpoints and hands the client capability directly to the admitted
/// connection. Neither a client-supplied label nor loopback proves ownership.
actor CMetadataProxy {
    static let address = "127.0.0.1"
    static let maximumLength = 4095
    struct Client: Equatable, Sendable, CustomDebugStringConvertible {
        fileprivate let id = UUID()
        fileprivate init() {}
        var debugDescription: String { "CMetadataProxy.Client(<redacted>)" }
    }
    enum Request: String, Sendable {
        case listDevices = "ListDevices"
        case listen = "Listen"
        case readBUID = "ReadBUID"
    }
    private var active: Client?

    func start(local: String, remote: String) throws -> Client {
        guard local == Self.address, remote == Self.address, active == nil else {
            throw NativeFailureFactory.invalidOwnerContext()
        }
        let client = Client()
        active = client
        return client
    }

    func stop(_ client: Client) {
        if active == client { active = nil }
    }

    /// Read four bytes first. Only the returned bounded remainder may be requested.
    func remaining(after prefix: Data, client: Client) throws -> Int {
        guard active == client, prefix.count == 4 else { throw NativeFailureFactory.invalidBuffer() }
        let length = prefix.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        guard length > 16, length <= Self.maximumLength else { throw NativeFailureFactory.invalidBuffer() }
        return Int(length) - 4
    }

    func admit(_ packet: Data, client: Client) throws -> (request: Request, tag: UInt32) {
        guard try remaining(after: packet.prefix(4), client: client) == packet.count - 4 else {
            throw NativeFailureFactory.invalidBuffer()
        }
        func word(_ offset: Int) -> UInt32 {
            packet.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        guard word(4) == 1, word(8) == 8,
              let plist = try? PropertyListSerialization.propertyList(from: packet.dropFirst(16), format: nil),
              let fields = plist as? [String: Any], let name = fields["MessageType"] as? String,
              let request = Request(rawValue: name) else {
            // No ReadPairRecord response, forwarding path, or access to the private vault.
            throw NativeFailureFactory.invalidBuffer()
        }
        return (request, word(12))
    }
}
