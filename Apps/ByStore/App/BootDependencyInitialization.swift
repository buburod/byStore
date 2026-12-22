import Foundation
import ByStoreDomain

/// Startup evidence belongs to the installation. It does not confer live owner authority.
enum BootDependencyResult: Sendable, CustomStringConvertible {
    case storageBlocked(StoreReadiness)
    case observed(store: StoreRevision, lifecycle: AppShellLifecycleSnapshot)

    var launchSnapshot: LaunchSnapshot {
        switch self {
        case .storageBlocked:
            return LaunchSnapshot(schemaReadiness: .notReady, configurationReadiness: .notReady,
                                  interruptedOperationIDs: [], onboardingSteps: [])
        case .observed(_, let lifecycle):
            let restorationAvailable: Bool
            switch lifecycle.restoration {
            case .available, .none: restorationAvailable = true
            case .stale, .unavailable: restorationAvailable = false
            }
            let ready = lifecycle.recovery == .complete && !lifecycle.recoveryReport.isPendingRecovery
                && restorationAvailable
            // A preservation report is not an authoritative list of interrupted business jobs.
            return LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: ready ? .ready : .notReady,
                                  interruptedOperationIDs: [], onboardingSteps: lifecycle.onboardingSteps)
        }
    }

    var description: String { "BootDependencyResult(<redacted>)" }
}

/// M01 owns one startup attempt per installation composition. All dependency calls are ordered.
/// The attempt remains retained until a cancelled or timed-out dependency actually returns.
/// Composition supplies only M17's open operation, with no mutation or cleanup capability.
actor BootDependencyInitialization {
    private struct Observer {
        let id: UUID
        let continuation: CheckedContinuation<BootDependencyResult, any Error>
    }

    private struct Attempt {
        let id: UUID
        let launch: LaunchInput
        let deadline: MonotonicDeadline
        var observer: Observer?
        var worker: Task<Void, Never>?
        var timer: Task<Void, Never>?
    }

    private let openStore: @Sendable (StoreSchema) async throws -> StoreReadiness
    private let schema: StoreSchema
    private let lifecycle: AppShellLifecycle
    private let scope: Scope
    private let clock: any MonotonicClock
    private let timeoutNanoseconds: UInt64
    private let waitForDeadline: @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void
    private var active: Attempt?
    private var latestObserverID: UUID?

    init(
        openStore: @escaping @Sendable (StoreSchema) async throws -> StoreReadiness,
        schema: StoreSchema,
        lifecycle: AppShellLifecycle,
        timeoutNanoseconds: UInt64 = 30_000_000_000,
        waitForDeadline: @escaping @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void = { deadline, clock in
            let now = clock.now().uptimeNanoseconds
            let limit = deadline.instant.uptimeNanoseconds
            if now < limit { try await Task.sleep(nanoseconds: limit - now) }
        }
    ) throws {
        scope = try Scope(installationID: lifecycle.installationID)
        guard timeoutNanoseconds > 0 else { throw Self.failure(.invalidInput, scope: scope) }
        self.openStore = openStore
        self.schema = schema
        self.lifecycle = lifecycle
        clock = lifecycle.clock
        self.timeoutNanoseconds = timeoutNanoseconds
        self.waitForDeadline = waitForDeadline
    }

    /// Duplicate observations of the same input share the attempt. Only the newest callback
    /// can receive its result. A different input waits for an explicit retry after the attempt.
    func bootstrap(_ launch: LaunchInput) async throws -> BootDependencyResult {
        let observerID = UUID()
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                admit(launch, observer: Observer(id: observerID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(observerID: observerID) }
        }
        guard !Task.isCancelled else { throw Self.failure(.cancelled, scope: scope) }
        guard latestObserverID == observerID else { throw Self.failure(.staleGeneration, scope: scope) }
        return result
    }

    private func admit(_ launch: LaunchInput, observer: Observer) {
        guard !Task.isCancelled else {
            observer.continuation.resume(throwing: Self.failure(.cancelled, scope: scope))
            return
        }
        if let active {
            guard active.launch == launch, let replaced = active.observer else {
                observer.continuation.resume(throwing: Self.failure(.unavailable, scope: scope))
                return
            }
            if active.deadline.isExpired(at: clock.now()) {
                let expired = Self.failure(.deadlineExceeded, scope: scope)
                retire(active.id, failure: expired)
                observer.continuation.resume(throwing: expired)
                return
            }
            self.active?.observer = observer
            latestObserverID = observer.id
            replaced.continuation.resume(throwing: Self.failure(.staleGeneration, scope: scope))
            return
        }

        guard let deadline = try? MonotonicDeadline.after(nanoseconds: timeoutNanoseconds, using: clock) else {
            observer.continuation.resume(throwing: Self.failure(.invalidInput, scope: scope))
            return
        }
        let attemptID = UUID()
        latestObserverID = observer.id
        active = Attempt(id: attemptID, launch: launch, deadline: deadline, observer: observer)
        active?.worker = Task {
            let result: Result<BootDependencyResult, any Error>
            do {
                result = .success(try await run(launch, before: deadline))
            } catch {
                let code: FailureCode = error is CancellationError ? .cancelled : .unavailable
                result = .failure((error as? Failure) ?? Self.failure(code, scope: scope))
            }
            finish(attemptID, result: result)
        }
        active?.timer = Task {
            do {
                try await waitForDeadline(deadline, clock)
                guard !Task.isCancelled else { return }
                let code: FailureCode = deadline.isExpired(at: clock.now()) ? .deadlineExceeded : .unavailable
                retire(attemptID, failure: Self.failure(code, scope: scope))
            } catch {
                guard !Task.isCancelled else { return }
                retire(attemptID, failure: Self.failure(.unavailable, scope: scope))
            }
        }
    }

    private func run(_ launch: LaunchInput, before deadline: MonotonicDeadline) async throws -> BootDependencyResult {
        try check(deadline)
        let readiness = try await openStore(schema)
        try check(deadline)
        guard case .ready(let revision) = readiness else { return .storageBlocked(readiness) }
        try revision.validate(schema: schema, scope: scope, generations: ContextGenerations())
        let observed = try await lifecycle.bootstrap(launch, before: deadline)
        try check(deadline)
        return .observed(store: revision, lifecycle: observed)
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        guard !Task.isCancelled else { throw Self.failure(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, scope: scope) }
    }

    private func cancel(observerID: UUID) {
        guard let active, active.observer?.id == observerID else { return }
        retire(active.id, failure: Self.failure(.cancelled, scope: scope))
    }

    private func retire(_ attemptID: UUID, failure: Failure) {
        guard let active, active.id == attemptID, let observer = active.observer else { return }
        self.active?.observer = nil
        active.timer?.cancel()
        active.worker?.cancel()
        observer.continuation.resume(throwing: failure)
    }

    private func finish(_ attemptID: UUID, result: Result<BootDependencyResult, any Error>) {
        guard let active, active.id == attemptID else { return }
        self.active = nil
        active.timer?.cancel()
        guard let observer = active.observer else { return }
        if case .success = result, active.deadline.isExpired(at: clock.now()) {
            observer.continuation.resume(throwing: Self.failure(.deadlineExceeded, scope: scope))
        } else {
            observer.continuation.resume(with: result)
        }
    }

    #if DEBUG
    func waitForDrainForTesting() async {
        await active?.worker?.value
    }
    #endif

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .application,
            code: code,
            phase: .observing,
            retry: code == .cancelled || code == .invalidInput ? .never : .userAction,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .cancelled || code == .invalidInput ? .none : .retrySafeRead
        ), scope: scope)
    }
}
