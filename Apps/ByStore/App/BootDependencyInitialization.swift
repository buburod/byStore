import Foundation
import ByStoreDomain

/// Startup evidence belongs to the installation. It does not confer live owner authority.
enum BootDependencyResult: Sendable, CustomStringConvertible {
    case storageBlocked(StoreReadiness)
    case observed(store: StoreRevision, lifecycle: AppShellLifecycleSnapshot)
    case admissionBlocked(store: StoreRevision, lifecycle: AppShellLifecycleSnapshot)

    var launchSnapshot: LaunchSnapshot {
        switch self {
        case .storageBlocked:
            return LaunchSnapshot(schemaReadiness: .notReady, configurationReadiness: .notReady,
                                  interruptedOperationIDs: [], onboardingSteps: [])
        case .observed(_, let lifecycle):
            return Self.snapshot(for: lifecycle, writerAdmitted: true)
        case .admissionBlocked(_, let lifecycle):
            return Self.snapshot(for: lifecycle, writerAdmitted: false)
        }
    }

    private static func snapshot(for lifecycle: AppShellLifecycleSnapshot, writerAdmitted: Bool) -> LaunchSnapshot {
        let restorationAvailable: Bool
        switch lifecycle.restoration {
        case .available, .none: restorationAvailable = true
        case .stale, .unavailable: restorationAvailable = false
        }
        let ready = writerAdmitted && lifecycle.recovery == .complete && !lifecycle.recoveryReport.isPendingRecovery
            && restorationAvailable
        let recovery: LaunchRecoveryState
        switch lifecycle.recovery {
        case .complete: recovery = .complete
        case .pending:
            recovery = lifecycle.recoveryReport.hasUnresolvedWork ? .requiresReview : .observationBlocked
        case .unavailable: recovery = .observationBlocked
        }
        // Preservation never synthesizes an interrupted business operation identity.
        return LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: ready ? .ready : .notReady,
                              interruptedOperationIDs: [], onboardingSteps: lifecycle.onboardingSteps,
                              recovery: recovery)
    }

    var description: String { "BootDependencyResult(<redacted>)" }
}

/// M17 supplies the installation binding at storage admission in the production composition.
enum BootDependencyLoad: Sendable {
    case storageBlocked(StoreReadiness)
    case opened(StoreRevision, schema: StoreSchema, lifecycle: AppShellLifecycle,
                verifyAdmission: (@Sendable (AppShellLifecycleSnapshot) async throws -> Bool)? = nil)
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

    private let load: @Sendable (MonotonicDeadline) async throws -> BootDependencyLoad
    private let scope: Scope?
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
        waitForDeadline: @escaping @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void = BootDependencyInitialization.sleep
    ) throws {
        let scope = try Scope(installationID: lifecycle.installationID)
        try self.init(clock: lifecycle.clock, scope: scope, timeoutNanoseconds: timeoutNanoseconds,
                      waitForDeadline: waitForDeadline) { _ in
            let readiness = try await openStore(schema)
            guard let revision = readiness.revision else { return .storageBlocked(readiness) }
            return .opened(revision, schema: schema, lifecycle: lifecycle)
        }
    }

    init(
        clock: any MonotonicClock,
        scope: Scope? = nil,
        timeoutNanoseconds: UInt64 = 30_000_000_000,
        waitForDeadline: @escaping @Sendable (MonotonicDeadline, any MonotonicClock) async throws -> Void = BootDependencyInitialization.sleep,
        load: @escaping @Sendable (MonotonicDeadline) async throws -> BootDependencyLoad
    ) throws {
        guard timeoutNanoseconds > 0 else { throw Self.failure(.invalidInput, scope: scope) }
        self.scope = scope
        self.load = load
        self.clock = clock
        self.timeoutNanoseconds = timeoutNanoseconds
        self.waitForDeadline = waitForDeadline
    }

    private nonisolated static func sleep(_ deadline: MonotonicDeadline, _ clock: any MonotonicClock) async throws {
        let now = clock.now().uptimeNanoseconds
        let limit = deadline.instant.uptimeNanoseconds
        if now < limit { try await Task.sleep(nanoseconds: limit - now) }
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
        let loaded = try await load(deadline)
        try check(deadline)
        switch loaded {
        case .storageBlocked(let readiness):
            return .storageBlocked(readiness)
        case .opened(let revision, let schema, let lifecycle, let verifyAdmission):
            let installation = try Scope(installationID: lifecycle.installationID)
            try revision.validate(schema: schema, scope: installation, generations: ContextGenerations())
            let observed = try await lifecycle.bootstrap(launch, before: deadline)
            try check(deadline)
            let writerAdmitted = try await verifyAdmission?(observed) ?? true
            try check(deadline)
            return writerAdmitted ? .observed(store: revision, lifecycle: observed)
                : .admissionBlocked(store: revision, lifecycle: observed)
        }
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

    private static func failure(_ code: FailureCode, scope: Scope?) -> Failure {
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
