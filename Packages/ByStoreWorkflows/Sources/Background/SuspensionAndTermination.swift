import ByStoreDomain

/// Coordinates an application-wide lifecycle interruption with the existing owners.
/// There is one coordinator for the scoped interruption. Journaling and retention policy
/// remain with their owners, and a restart only reads the child's durable evidence.
public actor SuspensionAndTermination {
    public enum Event: Equatable, Sendable {
        case suspended
        case terminating
    }

    public enum Checkpoint: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case deferred(OperationSnapshot)
        case requiresReconciliation(OperationSnapshot)
        case terminal(OperationSnapshot)
        case unavailable(Failure)

        public var description: String {
            switch self {
            case .deferred: "Checkpoint(deferred)"
            case .requiresReconciliation: "Checkpoint(requiresReconciliation)"
            case .terminal: "Checkpoint(terminal)"
            case .unavailable: "Checkpoint(unavailable)"
            }
        }

        public var debugDescription: String { description }
    }

    public struct Report: Sendable {
        /// Checkpoints are in the order of the exact authorized work references.
        public let checkpoints: [Checkpoint]
        public let housekeepingFailure: Failure?
    }

    public typealias CurrentPolicy = @Sendable () async throws -> BackgroundTriggerLifecycle.PolicyWitness
    public typealias ApplyDiagnosticRetention = @Sendable (Scope, ContextGenerations, MonotonicDeadline) async throws -> Void
    public typealias StopCapture = @Sendable (Scope, ContextGenerations) async throws -> Void

    private let scope: Scope
    private let generations: ContextGenerations
    private let deadline: MonotonicDeadline
    private let lease: BudgetLease?
    private let lifecycle: BackgroundTriggerLifecycle
    private let clock: any MonotonicClock
    private let current: CurrentPolicy
    private let applyDiagnosticRetention: ApplyDiagnosticRetention
    private let stopCapture: StopCapture
    private var interrupted = false

    public init(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline, lease: BudgetLease?,
                lifecycle: BackgroundTriggerLifecycle, clock: any MonotonicClock, current: @escaping CurrentPolicy,
                applyDiagnosticRetention: @escaping ApplyDiagnosticRetention, stopCapture: @escaping StopCapture) throws {
        if let lease {
            let trigger = lease.request.trigger
            guard trigger.scope == scope, trigger.generations == generations else {
                throw Self.failure(.staleGeneration, scope: scope)
            }
        }
        self.scope = scope
        self.generations = generations
        self.deadline = MonotonicDeadline(instant: min(deadline.instant, lease?.deadline.instant ?? deadline.instant))
        self.lease = lease
        self.lifecycle = lifecycle
        self.clock = clock
        self.current = current
        self.applyDiagnosticRetention = applyDiagnosticRetention
        self.stopCapture = stopCapture
    }

    public func interrupt(_ event: Event) async throws -> Report {
        guard !interrupted else { throw Self.failure(.duplicateIdentity, scope: scope) }
        interrupted = true

        // This consumes only the exact P13 assertion. Existing operation owners retain
        // their borrows and decide when cancellation or reconciliation can complete.
        if let lease {
            await lifecycle.end(lease.id, interruption: event == .suspended ? .systemRevoked : .ownerCancelled)
        }

        var housekeepingFailure: Failure?
        if event == .terminating {
            let cleanup = Task { try await stopCapture(scope, generations) }
            do { try await cleanup.value }
            catch { housekeepingFailure = Self.housekeepingFailure(error, scope: scope) }
        }

        try await validateCurrent()
        var checkpoints: [Checkpoint] = []
        if let lease {
            for reference in lease.request.work {
                let checkpoint: Checkpoint
                do {
                    checkpoint = try await Self.readCheckpoint(reference, triggerID: lease.request.trigger.id, lifecycle: lifecycle)
                } catch {
                    checkpoint = .unavailable(Failure.normalized(error,
                        as: .init(domain: .persistence, code: .persistenceFailure, phase: .observing,
                                  retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                        operationID: reference.operationID, attemptID: reference.attemptID, scope: reference.scope))
                }
                try await validateCurrent()
                checkpoints.append(checkpoint)
            }
        }

        if event == .suspended {
            // The diagnostics owner applies its existing retention policy only. The
            // application-wide callback grants neither a clear-history nor a file capability.
            do { try await applyDiagnosticRetention(scope, generations, deadline) }
            catch { housekeepingFailure = Self.housekeepingFailure(error, scope: scope) }
            try await validateCurrent()
        }
        return Report(checkpoints: checkpoints, housekeepingFailure: housekeepingFailure)
    }

    /// The caller can observe an interrupted child after restart without an OS lease.
    /// No outcome here authorizes replay or constitutes an operation-success callback.
    public static func readCheckpoint(_ reference: BackgroundWorkReference, triggerID: TriggerID,
                                      lifecycle: BackgroundTriggerLifecycle) async throws -> Checkpoint {
        if Task.isCancelled { throw failure(.cancelled, scope: reference.scope) }
        switch try await lifecycle.recover(reference) {
        case .deferred(let trigger, let snapshot) where trigger == triggerID:
            return .deferred(snapshot)
        case .requiresReconciliation(let trigger, let snapshot) where trigger == triggerID:
            return .requiresReconciliation(snapshot)
        case .terminal(let trigger, let snapshot) where trigger == triggerID:
            return .terminal(snapshot)
        default:
            throw failure(.staleGeneration, scope: reference.scope)
        }
    }

    private func validateCurrent() async throws {
        try checkDeadline()
        let live: BackgroundTriggerLifecycle.PolicyWitness
        do { live = try await current() }
        catch {
            throw Failure.normalized(error, as: Self.failure(.unavailable, scope: scope).classification, scope: scope)
        }
        try checkDeadline()
        guard live.scope == scope, live.generations == generations,
              live.configuration.scope.identity.installationID == scope.installationID else {
            throw Self.failure(.staleGeneration, scope: scope)
        }
        if let lease {
            try lease.validate(for: lease.request, currentScope: live.scope, currentGenerations: live.generations,
                               currentConfigurationRevision: live.configuration.revision, at: clock.now())
        }
    }

    private func checkDeadline() throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope) }
        let now = clock.now()
        if deadline.isExpired(at: now) {
            throw Self.failure(.deadlineExceeded, scope: scope)
        }
    }

    private static func housekeepingFailure(_ error: any Error, scope: Scope) -> Failure {
        Failure.normalized(error, as: .init(domain: .system, code: .unavailable, phase: .cleaning,
                                             retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }

    private static func failure(_ code: FailureCode, scope: Scope) -> Failure {
        let cancelled = code == .cancelled
        let lifecycleFailure = cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: lifecycleFailure ? .cancellation : .authorization, code: code,
            phase: .observing, retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            scope: scope)
    }
}
