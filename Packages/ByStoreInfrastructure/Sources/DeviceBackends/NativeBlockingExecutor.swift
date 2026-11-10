import ByStoreDomain
import Dispatch
import Foundation

/// An effective result is deliberately stricter than the synchronous native return. None of
/// these cases confirms an external effect; confirmation must be supplied separately by the
/// owning workflow using a scope-matched EffectReceipt/Observation.
enum NativeEffectiveOutcome<Value: Sendable>: Sendable {
    case notInvoked(Failure)
    case returnedWithoutIndependentEffectConfirmation(Result<Value, Failure>)
    case requiresReconciliation(rawResult: Result<Value, Failure>, reason: Failure)
}

/// The caller declares whether a native call can mutate externally visible state. The default
/// is conservative so a successful native return cannot silently commit a mutation.
enum NativeCallSemantics: Equatable, Sendable {
    case readOnly
    case potentiallyMutating
}

/// The raw native return is evidence that the closure returned, not an independent device
/// observation or proof that a remote effect committed. `effectiveOutcome` forces callers to
/// distinguish ordinary return, pre-invocation rejection, and post-invocation uncertainty.
struct NativeExecutionReceipt<Value: Sendable>: Sendable {
    let rawResult: Result<Value, Failure>
    let wasInvoked: Bool
    let cancellationRequested: Bool
    let deadlineExpired: Bool
    let semantics: NativeCallSemantics
    let invalidationFailure: Failure?

    /// The exact closure result is deliberately named as raw evidence; consumers must inspect
    /// `effectiveOutcome` before deciding whether it is usable or requires reconciliation.

    var effectiveOutcome: NativeEffectiveOutcome<Value> {
        guard wasInvoked else {
            if case let .failure(failure) = rawResult { return .notInvoked(failure) }
            return .notInvoked(NativeFailureFactory.inconsistentReceipt())
        }

        if cancellationRequested {
            return .requiresReconciliation(
                rawResult: rawResult,
                reason: NativeFailureFactory.cancelledAfterInvocation()
            )
        }
        if deadlineExpired {
            return .requiresReconciliation(
                rawResult: rawResult,
                reason: NativeFailureFactory.deadlineAfterInvocation()
            )
        }
        if let invalidationFailure {
            return .requiresReconciliation(rawResult: rawResult, reason: invalidationFailure)
        }
        if semantics == .potentiallyMutating {
            switch rawResult {
            case .success:
                return .requiresReconciliation(
                    rawResult: rawResult,
                    reason: NativeFailureFactory.unconfirmedNativeEffect()
                )
            case let .failure(failure) where failure.effectCertainty == .unknown || failure.effectCertainty == .partial:
                return .requiresReconciliation(rawResult: rawResult, reason: failure)
            case let .failure(failure) where failure.effectCertainty == .unavailable:
                return .returnedWithoutIndependentEffectConfirmation(.failure(failure))
            case .failure(_):
                // `Failure.effectCertainty` alone is not the scoped independent evidence needed
                // to certify a possibly-mutating invocation. Preserve the raw failure and force
                // reconciliation rather than trusting a caller-supplied `.confirmed` label.
                return .requiresReconciliation(
                    rawResult: rawResult,
                    reason: NativeFailureFactory.unconfirmedNativeEffect()
                )
            }
        }
        if case let .failure(failure) = rawResult,
           failure.effectCertainty == .unknown || failure.effectCertainty == .partial {
            return .requiresReconciliation(rawResult: rawResult, reason: failure)
        }

        return .returnedWithoutIndependentEffectConfirmation(rawResult)
    }

    static func notInvoked(
        _ failure: Failure,
        cancellationRequested: Bool = false,
        deadlineExpired: Bool = false,
        semantics: NativeCallSemantics = .potentiallyMutating
    ) -> Self {
        Self(
            rawResult: .failure(failure),
            wasInvoked: false,
            cancellationRequested: cancellationRequested,
            deadlineExpired: deadlineExpired,
            semantics: semantics,
            invalidationFailure: nil
        )
    }

    func invalidatingSuccessfulResult(with failure: Failure) -> Self {
        guard case .success = rawResult else { return self }
        return Self(
            rawResult: rawResult,
            wasInvoked: wasInvoked,
            cancellationRequested: cancellationRequested,
            deadlineExpired: deadlineExpired,
            semantics: semantics,
            invalidationFailure: failure
        )
    }
}

enum NativeBlockingExecutorConfigurationError: Error, Equatable, Sendable {
    case invalidOutstandingJobLimit
}

/// One instance is injected for one selected device session. Its private serial DispatchQueue
/// runs blocking C ABI calls away from cooperative and MainActor executors. The actor bounds
/// all submitted plus currently executing work; normal work is rejected when that bound is full.
actor NativeBlockingExecutor {
    nonisolated let laneIdentity: UUID
    nonisolated let deviceID: DeviceID

    private let queue: DispatchQueue
    private let maximumOutstandingJobs: Int
    private var outstandingJobs = 0
    private var cleanupWaiters: [CheckedContinuation<Void, Never>] = []

    var outstandingJobCount: Int { outstandingJobs }

    init(
        deviceID: DeviceID,
        maximumOutstandingJobs: Int = 8
    ) throws(NativeBlockingExecutorConfigurationError) {
        guard (1...32).contains(maximumOutstandingJobs) else {
            throw .invalidOutstandingJobLimit
        }

        self.laneIdentity = UUID()
        self.deviceID = deviceID
        self.maximumOutstandingJobs = maximumOutstandingJobs
        self.queue = DispatchQueue(label: "com.bystore.infrastructure.native-blocking")
    }

    func execute<Value: Sendable>(
        deadline: MonotonicDeadline,
        clock: any MonotonicClock,
        semantics: NativeCallSemantics = .potentiallyMutating,
        operation: @escaping @Sendable () -> Result<Value, Failure>
    ) async -> NativeExecutionReceipt<Value> {
        guard outstandingJobs < maximumOutstandingJobs else {
            return .notInvoked(NativeFailureFactory.queueSaturated(), semantics: semantics)
        }

        outstandingJobs += 1
        defer { releaseOutstandingSlot() }

        let job = NativeBlockingJob<Value>()
        let queue = self.queue
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.install(continuation)
                queue.async(execute: DispatchWorkItem {
                    job.run(deadline: deadline, clock: clock, semantics: semantics, operation: operation)
                })
            }
        } onCancel: {
            job.requestCancellation()
        }
    }

    /// Cleanup is not cancellable and cannot be rejected because the normal queue is full.
    /// It waits asynchronously for a bounded lane slot, then releases on the same serial queue.
    func executeCleanup(_ release: @escaping @Sendable () -> Failure?) async -> NativeCloseReceipt {
        await reserveCleanupSlot()
        defer { releaseOutstandingSlot() }

        let gate = NativeCompletionGate<NativeCloseReceipt>()
        let queue = self.queue
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
            queue.async {
                _ = gate.complete(NativeCloseReceipt(failures: release().map { [$0] } ?? []))
            }
        }
    }

    private func reserveCleanupSlot() async {
        if outstandingJobs < maximumOutstandingJobs {
            outstandingJobs += 1
            return
        }

        await withCheckedContinuation { continuation in
            cleanupWaiters.append(continuation)
        }
        // `releaseOutstandingSlot` transfers the occupied slot to this waiter.
    }

    private func releaseOutstandingSlot() {
        if !cleanupWaiters.isEmpty {
            cleanupWaiters.removeFirst().resume()
        } else {
            outstandingJobs -= 1
        }
    }
}

/// Checked continuations cross the queue boundary only through this one-shot gate. Its lock
/// protects both fields; the continuation is removed before resuming, and `Value` is Sendable.
/// It stores no handle, pointer, callback context or diagnostic payload.
final class NativeCompletionGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var completed = false

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        guard self.continuation == nil, !completed else {
            lock.unlock()
            preconditionFailure("Native completion continuation installed more than once")
        }
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult
    func complete(_ value: Value) -> Bool {
        lock.lock()
        guard !completed, let continuation else {
            lock.unlock()
            return false
        }
        completed = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(returning: value)
        return true
    }
}

/// Lock-protected cancellation state for one queued job. Cancellation never interrupts an
/// already-running native call; the job retains its handle until the call returns.
private final class NativeBlockingJob<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let completion = NativeCompletionGate<NativeExecutionReceipt<Value>>()
    private var cancellationRequested = false

    func install(_ continuation: CheckedContinuation<NativeExecutionReceipt<Value>, Never>) {
        completion.install(continuation)
    }

    func requestCancellation() {
        lock.lock()
        cancellationRequested = true
        lock.unlock()
    }

    func run(
        deadline: MonotonicDeadline,
        clock: any MonotonicClock,
        semantics: NativeCallSemantics,
        operation: @escaping @Sendable () -> Result<Value, Failure>
    ) {
        let start = clock.now()
        lock.lock()
        let cancelledBeforeStart = cancellationRequested
        if cancelledBeforeStart || deadline.isExpired(at: start) {
            lock.unlock()
            let expired = deadline.isExpired(at: start)
            let failure = cancelledBeforeStart
                ? NativeFailureFactory.cancelledBeforeInvocation()
                : NativeFailureFactory.deadlineBeforeInvocation()
            _ = completion.complete(.notInvoked(
                failure,
                cancellationRequested: cancelledBeforeStart,
                deadlineExpired: expired,
                semantics: semantics
            ))
            return
        }
        // From this point a concurrent cancellation is conservatively considered in-flight.
        // The underlying native function may begin before the cancel callback can be observed.
        lock.unlock()

        let result = operation()
        let completedAt = clock.now()
        lock.lock()
        let cancellationWasRequested = cancellationRequested
        lock.unlock()

        _ = completion.complete(NativeExecutionReceipt(
            rawResult: result,
            wasInvoked: true,
            cancellationRequested: cancellationWasRequested,
            deadlineExpired: deadline.isExpired(at: completedAt),
            semantics: semantics,
            invalidationFailure: nil
        ))
    }
}
