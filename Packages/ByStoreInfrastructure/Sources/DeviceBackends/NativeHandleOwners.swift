import ByStoreDomain
import Foundation

/// Immutable device/session/service binding for one internal native resource. A device
/// generation is mandatory; service resources additionally bind their service generation.
struct NativeOwnerContext: Equatable, Sendable, CustomDebugStringConvertible {
    let deviceID: DeviceID
    let generations: ContextGenerations
    let serviceGeneration: ServiceGenerationReference?
    let session: NativeSessionBinding?

    init(
        deviceID: DeviceID,
        generations: ContextGenerations,
        serviceGeneration: ServiceGenerationReference? = nil,
        session: NativeSessionBinding? = nil
    ) throws(NativeOwnerContextError) {
        guard generations.device != nil else { throw .missingDeviceGeneration }
        guard session.map({ $0.scope.deviceID == deviceID }) ?? true else { throw .invalidSessionDevice }
        self.deviceID = deviceID
        self.generations = generations
        self.serviceGeneration = serviceGeneration
        self.session = session
    }

    var debugDescription: String { "NativeOwnerContext(<redacted>)" }
}

enum NativeOwnerContextError: Error, Equatable, Sendable {
    case missingDeviceGeneration
    case invalidSessionDevice
}

enum NativeResourceScopeConfigurationError: Error, Equatable, Sendable {
    case invalidResourceLimit
}

enum NativeHandleLifecycle: Equatable, Sendable {
    case open
    case closing
    case closed
}

/// Redacted cleanup evidence. IDevice's selected `*_free` exports are void and cannot report
/// allocator errors; adapters for a fallible release retain its stable Failure here.
struct NativeCloseReceipt: Equatable, Sendable {
    let failures: [Failure]
}

enum NativeHandleAcquisition<Handle: Sendable>: Sendable {
    case acquired(NativeHandleOwner<Handle>)
    case failed(primary: Failure, cleanup: Failure?)
}

/// Constructor, validator and matching allocator-specific release stay together so an adapter
/// cannot select a resource constructor independently from its release function at acquisition.
/// The constructor must consume/free any native error object before returning a redacted Failure.
struct NativeHandleAllocator<Handle: Sendable>: Sendable {
    let allocate: @Sendable () -> Result<Handle, Failure>
    let validate: @Sendable (Handle) -> Failure?
    let release: @Sendable (Handle) -> Failure?

    init(
        allocate: @escaping @Sendable () -> Result<Handle, Failure>,
        validate: @escaping @Sendable (Handle) -> Failure? = { _ in nil },
        release: @escaping @Sendable (Handle) -> Failure?
    ) {
        self.allocate = allocate
        self.validate = validate
        self.release = release
    }
}

enum NativeResourceAdoption: Sendable {
    case adopted
    case rejected(failure: NativeResourceAdoptionFailure, cleanup: NativeCloseReceipt?)
}

enum NativeResourceAdoptionFailure: Error, Equatable, Sendable {
    case duplicateOwner
    case scopeNotOpen
    case capacityExceeded
    case differentSerialLane
}

private protocol NativeClosableResource: AnyObject, Sendable {
    var nativeLaneIdentity: UUID { get }
    func close() async -> NativeCloseReceipt
}

/// An actor is the sole owner of an acquired opaque handle. Borrow closures are synchronous,
/// execute only on the injected device lane, and must not retain the borrowed handle or a native
/// buffer after returning. The release closure is paired with that resource's allocator.
actor NativeHandleOwner<Handle: Sendable>: NativeClosableResource {
    nonisolated let nativeLaneIdentity: UUID

    private var handle: Handle?
    private var release: (@Sendable (Handle) -> Failure?)?
    private let context: NativeOwnerContext
    private let executor: NativeBlockingExecutor

    private var lifecycle: NativeHandleLifecycle = .open
    private var activeBorrowers = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeWaiters: [CheckedContinuation<NativeCloseReceipt, Never>] = []
    private var closeReceipt: NativeCloseReceipt?

    private init(
        handle: Handle,
        context: NativeOwnerContext,
        executor: NativeBlockingExecutor,
        release: @escaping @Sendable (Handle) -> Failure?
    ) {
        self.handle = handle
        self.context = context
        self.executor = executor
        self.release = release
        self.nativeLaneIdentity = executor.laneIdentity
    }

    /// Constructor and validator run inside the device lane. If validation fails after
    /// allocation, the matching release closure runs before the primary failure is returned.
    /// Native constructors that allocate an error object must copy only bounded stable metadata
    /// and release it with that ABI's matching error-free function before returning Failure.
    static func acquire(
        context: NativeOwnerContext,
        executor: NativeBlockingExecutor,
        deadline: MonotonicDeadline,
        clock: any MonotonicClock,
        allocator: NativeHandleAllocator<Handle>
    ) async -> NativeHandleAcquisition<Handle> {
        guard context.deviceID == executor.deviceID else {
            return .failed(primary: NativeFailureFactory.invalidOwnerContext(), cleanup: nil)
        }

        let receipt = await executor.execute(deadline: deadline, clock: clock, semantics: .readOnly) {
            let attempt: NativeHandleAcquisition<Handle>
            switch allocator.allocate() {
            case let .failure(primary):
                attempt = .failed(primary: primary, cleanup: nil)
            case let .success(handle):
                if let primary = allocator.validate(handle) {
                    attempt = .failed(primary: primary, cleanup: allocator.release(handle))
                } else {
                    attempt = .acquired(Self(
                        handle: handle,
                        context: context,
                        executor: executor,
                        release: allocator.release
                    ))
                }
            }
            return .success(attempt)
        }

        switch receipt.rawResult {
        case let .failure(primary):
            return .failed(primary: primary, cleanup: nil)
        case let .success(.failed(primary, cleanup)):
            return .failed(primary: primary, cleanup: cleanup)
        case let .success(.acquired(owner)):
            guard receipt.cancellationRequested || receipt.deadlineExpired else {
                return .acquired(owner)
            }
            let cleanup = await owner.close()
            let primary = receipt.cancellationRequested
                ? NativeFailureFactory.cancelledAfterInvocation()
                : NativeFailureFactory.deadlineAfterInvocation()
            return .failed(primary: primary, cleanup: cleanup.failures.first)
        }
    }

    /// The expected immutable context must match before work enters the native lane. A result
    /// that returns after closing began is not published as a valid generation-bound result.
    func withHandle<Value: Sendable>(
        expectedContext: NativeOwnerContext,
        deadline: MonotonicDeadline,
        clock: any MonotonicClock,
        semantics: NativeCallSemantics = .potentiallyMutating,
        operation: @escaping @Sendable (Handle) -> Result<Value, Failure>
    ) async -> NativeExecutionReceipt<Value> {
        guard lifecycle == .open, let handle else {
            return .notInvoked(NativeFailureFactory.ownerUnavailable())
        }
        guard expectedContext == context else {
            return .notInvoked(NativeFailureFactory.staleOwnerGeneration())
        }

        activeBorrowers += 1
        let receipt = await executor.execute(deadline: deadline, clock: clock, semantics: semantics) {
            operation(handle)
        }

        activeBorrowers -= 1
        if activeBorrowers == 0 {
            let waiters = drainWaiters
            drainWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        guard lifecycle == .open else {
            if receipt.wasInvoked {
                return receipt.invalidatingSuccessfulResult(
                    with: NativeFailureFactory.staleCompletionAfterClose()
                )
            }
            return receipt
        }
        return receipt
    }

    func close() async -> NativeCloseReceipt {
        switch lifecycle {
        case .closed:
            return closeReceipt ?? NativeCloseReceipt(failures: [])
        case .closing:
            return await withCheckedContinuation { closeWaiters.append($0) }
        case .open:
            lifecycle = .closing
        }

        if activeBorrowers > 0 {
            await withCheckedContinuation { drainWaiters.append($0) }
        }

        guard let handle, let release else {
            let receipt = NativeCloseReceipt(failures: [])
            finishClose(receipt)
            return receipt
        }

        let receipt = await executor.executeCleanup { release(handle) }
        self.handle = nil
        self.release = nil
        finishClose(receipt)
        return receipt
    }

    func lifecycleSnapshot() -> NativeHandleLifecycle { lifecycle }

    private func finishClose(_ receipt: NativeCloseReceipt) {
        closeReceipt = receipt
        lifecycle = .closed
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0.resume(returning: receipt) }
    }

}

/// Owns one device session's resources and closes them in reverse acquisition order. Register
/// session, then stream, then service to guarantee service → stream → session teardown. The
/// resource bound keeps a session from accumulating an unbounded native handle graph.
actor NativeResourceScope {
    private let executor: NativeBlockingExecutor
    private let maximumResources: Int
    private var resources: [any NativeClosableResource] = []
    private var lifecycle: NativeHandleLifecycle = .open
    private var closeWaiters: [CheckedContinuation<NativeCloseReceipt, Never>] = []
    private var closeReceipt: NativeCloseReceipt?

    var resourceCount: Int { resources.count }

    init(
        executor: NativeBlockingExecutor,
        maximumResources: Int = 32
    ) throws(NativeResourceScopeConfigurationError) {
        guard (1...64).contains(maximumResources) else { throw .invalidResourceLimit }
        self.executor = executor
        self.maximumResources = maximumResources
    }

    func adopt<Handle: Sendable>(_ owner: NativeHandleOwner<Handle>) async -> NativeResourceAdoption {
        if resources.contains(where: { $0 === owner }) {
            return .rejected(failure: .duplicateOwner, cleanup: nil)
        }

        guard lifecycle == .open else {
            return .rejected(failure: .scopeNotOpen, cleanup: await owner.close())
        }
        guard resources.count < maximumResources else {
            return .rejected(failure: .capacityExceeded, cleanup: await owner.close())
        }
        guard owner.nativeLaneIdentity == executor.laneIdentity else {
            return .rejected(failure: .differentSerialLane, cleanup: await owner.close())
        }

        resources.append(owner)
        return .adopted
    }

    func close() async -> NativeCloseReceipt {
        switch lifecycle {
        case .closed:
            return closeReceipt ?? NativeCloseReceipt(failures: [])
        case .closing:
            return await withCheckedContinuation { closeWaiters.append($0) }
        case .open:
            lifecycle = .closing
        }

        let ownedResources = resources
        var failures: [Failure] = []
        for resource in ownedResources.reversed() {
            failures.append(contentsOf: await resource.close().failures)
        }

        resources.removeAll()
        let receipt = NativeCloseReceipt(failures: failures)
        closeReceipt = receipt
        lifecycle = .closed
        let waiters = closeWaiters
        closeWaiters.removeAll()
        waiters.forEach { $0.resume(returning: receipt) }
        return receipt
    }

    func lifecycleSnapshot() -> NativeHandleLifecycle { lifecycle }
}

/// Copies a borrowed native pointer/length pair while it is still valid. The pointer never
/// escapes this synchronous call. A zero-length buffer may be null; nonempty buffers may not.
enum NativeBufferCopy {
    static func copy(
        baseAddress: UnsafeRawPointer?,
        length: Int,
        maximumLength: Int
    ) -> Result<Data, Failure> {
        guard maximumLength >= 0, length >= 0, length <= maximumLength else {
            return .failure(NativeFailureFactory.invalidBuffer())
        }
        if length == 0 { return .success(Data()) }
        guard let baseAddress else { return .failure(NativeFailureFactory.invalidBuffer()) }
        return .success(Data(bytes: baseAddress, count: length))
    }
}

// Pinned IDevice source trace (SideStore/idevice revision
// 3e55c8486b2057e40c1f74aaaa1155c82341cf76; `ffi/src/lib.rs` and `ffi/src/errors.rs`):
// - `IdeviceHandle`: `idevice_new_tcp_socket` allocates `Box<IdeviceHandle>`;
//   `idevice_free` drops it. `idevice_to_stream` consumes it with `Box::from_raw` for valid
//   non-null arguments, including its no-socket error branch; null-argument rejection happens
//   first. Never call `idevice_free` after ownership transfer to `idevice_to_stream`.
// - `ReadWriteOpaque`: `idevice_to_stream` allocates `Box<ReadWriteOpaque>`; release only with
//   `idevice_stream_free`.
// - `IdeviceFfiError`: `ffi_err!` transfers a `CString` with `CString::into_raw` and allocates
//   `Box<IdeviceFfiError>`; `idevice_error_free` pairs `CString::from_raw` and `Box::from_raw`.
//   Copy only stable numeric codes, or bound any optional C-string read, before this release.
//   Never call libc `free` or Swift `deallocate` for these allocations.
// - `idevice_new` leaves a null-argument input socket untouched, but after its non-null checks
//   it consumes the socket before UTF-8 label conversion; an error after that point does not
//   permit the caller to free/reuse the socket. No exported socket-handle allocator is present
//   in the pinned generated header, so this task does not create or adopt that handle.
// `idevice_from_fd` is deliberately not selected: this pinned source passes `dup(fd)` directly
// to `from_raw_fd` without checking for -1, so it must remain unavailable until repaired and
// validated. These are source-level facts, not source-to-binary/thread-safety/runtime
// qualification. The selected exports are synchronous and declare no callbacks; other APIs
// require their own map.

enum NativeFailureFactory {
    static func make(
        domain: FailureDomain,
        code: FailureCode,
        phase: FailurePhase,
        retry: RetryDisposition,
        certainty: EffectCertainty,
        recovery: RecoveryAction
    ) -> Failure {
        Failure(classification: FailureClassification(
            domain: domain,
            code: code,
            phase: phase,
            retry: retry,
            effectCertainty: certainty,
            recoveryAction: recovery
        ))
    }

    static func queueSaturated() -> Failure {
        make(domain: .system, code: .unavailable, phase: .acquiring, retry: .newAttempt,
             certainty: .unavailable, recovery: .startNewAttempt)
    }

    static func cancelledBeforeInvocation() -> Failure {
        make(domain: .cancellation, code: .cancelled, phase: .acquiring, retry: .newAttempt,
             certainty: .unavailable, recovery: .startNewAttempt)
    }

    static func deadlineBeforeInvocation() -> Failure {
        make(domain: .system, code: .deadlineExceeded, phase: .acquiring, retry: .newAttempt,
             certainty: .unavailable, recovery: .startNewAttempt)
    }

    static func cancelledAfterInvocation() -> Failure {
        make(domain: .cancellation, code: .cancelled, phase: .acquiring, retry: .afterReconciliation,
             certainty: .unknown, recovery: .reconcileEffect)
    }

    static func deadlineAfterInvocation() -> Failure {
        make(domain: .system, code: .deadlineExceeded, phase: .acquiring, retry: .afterReconciliation,
             certainty: .unknown, recovery: .reconcileEffect)
    }

    static func unconfirmedNativeEffect() -> Failure {
        make(domain: .device, code: .unknownOutcome, phase: .observing, retry: .afterReconciliation,
             certainty: .unknown, recovery: .reconcileEffect)
    }

    static func invalidOwnerContext() -> Failure {
        make(domain: .device, code: .invalidInput, phase: .validating, retry: .never,
             certainty: .unavailable, recovery: .none)
    }

    static func staleOwnerGeneration() -> Failure {
        make(domain: .device, code: .staleGeneration, phase: .validating, retry: .newAttempt,
             certainty: .unavailable, recovery: .restoreConnectivity)
    }

    static func staleCompletionAfterClose() -> Failure {
        make(domain: .device, code: .staleGeneration, phase: .observing, retry: .afterReconciliation,
             certainty: .unknown, recovery: .reconcileEffect)
    }

    static func ownerUnavailable() -> Failure {
        make(domain: .device, code: .unavailable, phase: .acquiring, retry: .newAttempt,
             certainty: .unavailable, recovery: .restoreConnectivity)
    }

    static func invalidBuffer() -> Failure {
        make(domain: .security, code: .invalidInput, phase: .validating, retry: .never,
             certainty: .unavailable, recovery: .none)
    }

    static func inconsistentReceipt() -> Failure {
        make(domain: .system, code: .invariantViolation, phase: .observing, retry: .never,
             certainty: .unavailable, recovery: .contactSupport)
    }
}
