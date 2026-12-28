import ByStoreDomain
import Foundation

/// M14 correlates approved background work with its existing M11 journal.
/// The only trigger value in a durable child plan is its immutable correlation ID.
public actor BackgroundTriggerLifecycle {
    public struct PolicyWitness: Sendable {
        public let configuration: M14BackgroundConfiguration
        public let scope: Scope
        public let generations: ContextGenerations

        public init(configuration: M14BackgroundConfiguration, scope: Scope, generations: ContextGenerations) {
            self.configuration = configuration
            self.scope = scope
            self.generations = generations
        }
    }

    /// The platform owner supplies a finite assertion and an exact release action.
    public struct SystemAssertion: Sendable {
        public let deadline: MonotonicDeadline
        fileprivate let end: @Sendable () async -> Void

        public init(deadline: MonotonicDeadline, end: @escaping @Sendable () async -> Void) {
            self.deadline = deadline
            self.end = end
        }

        fileprivate func release() async {
            // Cleanup belongs to the assertion even when the owner or expiry task was cancelled.
            let cleanup = Task { await end() }
            await cleanup.value
        }
    }

    public enum Recovered: Sendable {
        case deferred(TriggerID, OperationSnapshot)
        case requiresReconciliation(TriggerID, OperationSnapshot)
        case terminal(TriggerID, OperationSnapshot)
    }

    public typealias Journal = @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata) async throws -> JournalReceipt
    public typealias CurrentPolicy = @Sendable (BackgroundTrigger) async throws -> PolicyWitness
    public typealias BeginAssertion = @Sendable (BudgetRequest) async throws -> SystemAssertion

    private struct Active {
        let lease: BudgetLease
        let assertion: SystemAssertion
        let signal: AsyncStream<BudgetLeaseInterruption>.Continuation
        let timer: Task<Void, Never>
    }

    private let journal: Journal
    private let currentPolicy: CurrentPolicy
    private let clock: any MonotonicClock
    private var acquiring: Set<TriggerID> = []
    private var active: [BudgetLeaseID: Active] = [:]

    public init(journal: @escaping Journal, currentPolicy: @escaping CurrentPolicy, clock: any MonotonicClock) {
        self.journal = journal
        self.currentPolicy = currentPolicy
        self.clock = clock
    }

    /// Commits the immutable child intent. Supplying the M11 resource mapping is
    /// part of admission; actual work still requires the separate owner path.
    public func persistIntent(_ child: OperationSnapshot, authorizedBy budget: BudgetRequest,
                              resources: JournalRecoveryMetadata) async throws -> JournalReceipt {
        let context = child.plan.context
        let ref = try Self.reference(child)
        guard budget.work.contains(ref), context.backgroundTriggerID == budget.trigger.id,
              child.plan.parentOperationID == nil, child.plan.deadline.instant <= budget.trigger.deadline.instant,
              child.plan.deadline.instant <= (budget.authorization?.deadline.instant ?? budget.trigger.deadline.instant) else {
            throw failure(.staleGeneration, scope: child.scope, operation: ref.identity)
        }
        try await checkPolicy(budget, childRevision: context.configurationRevision)
        let command = JournalCommand.admit(plan: child.plan, initialSnapshot: child)
        try command.validate(owner: .appManagement, at: clock.now())
        let result = try await journal(command, .appManagement, resources)
        try validate(result, ref: ref)
        switch result.outcome {
        case .admitted(let actual) where actual == child:
            break
        case .duplicate(let actual) where actual.plan == child.plan && actual.attemptID == child.attemptID:
            break
        case .unknown:
            break
        default:
            throw failure(.staleGeneration, scope: child.scope, operation: ref.identity)
        }
        return result
    }

    /// Reads the child owner's authoritative snapshot after interruption or restart.
    /// No path through this observation recreates a budget or issues work.
    public func recover(_ ref: BackgroundWorkReference) async throws -> Recovered {
        let metadata = try JournalRecoveryMetadata(operationResources: .unchanged)
        let reply = try await journal(
            .read(ref.operationID, scope: ref.scope, generations: ref.generations, after: .init(rawValue: 0)),
            .appManagement, metadata
        )
        try validate(reply, ref: ref)
        if Task.isCancelled { throw failure(.cancelled, scope: ref.scope, operation: ref.identity) }
        if case .unknown(let failure) = reply.outcome { throw failure }
        guard case .snapshot(let snapshot) = reply.outcome, try Self.reference(snapshot) == ref,
              let trigger = snapshot.plan.context.backgroundTriggerID else {
            throw failure(.unavailable, scope: ref.scope, operation: ref.identity)
        }
        if snapshot.state == .recoveryRequired || snapshot.hasUnresolvedEffects
            || snapshot.effectCertainty == .unknown || snapshot.effectCertainty == .partial {
            return .requiresReconciliation(trigger, snapshot)
        }
        if snapshot.state.isTerminal { return .terminal(trigger, snapshot) }
        return .deferred(trigger, snapshot)
    }

    public func acquire(_ request: BudgetRequest, begin: BeginAssertion) async throws -> BudgetLease {
        let trigger = request.trigger
        guard !acquiring.contains(trigger.id),
              !active.values.contains(where: { $0.lease.request.trigger.id == trigger.id }) else {
            throw failure(.duplicateIdentity, scope: trigger.scope)
        }
        acquiring.insert(trigger.id)
        defer { acquiring.remove(trigger.id) }
        try await checkPolicy(request)
        let assertion = try await begin(request)
        do {
            try await checkPolicy(request)
            let now = clock.now()
            let deadline = MonotonicDeadline(instant: min(assertion.deadline.instant, trigger.deadline.instant,
                                                         request.authorization?.deadline.instant ?? trigger.deadline.instant))
            let (stream, continuation) = AsyncStream<BudgetLeaseInterruption>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let lease = try BudgetLease(id: .init(UUID()), request: request, issuedAt: now, deadline: deadline, cancellationSignal: stream)
            let delay = lease.remainingNanoseconds(at: now)
            let timer = Task {
                do { try await Task.sleep(nanoseconds: delay) }
                catch { return }
                await self.end(lease.id, interruption: .expired)
            }
            active[lease.id] = Active(lease: lease, assertion: assertion, signal: continuation, timer: timer)
            return lease
        } catch {
            await assertion.release()
            throw error
        }
    }

    /// Consume the exact assertion before awaiting its platform cleanup.
    public func end(_ id: BudgetLeaseID, interruption: BudgetLeaseInterruption? = nil) async {
        guard let entry = active.removeValue(forKey: id) else { return }
        entry.timer.cancel()
        if let interruption { entry.signal.yield(interruption) }
        entry.signal.finish()
        await entry.assertion.release()
    }

    private func checkPolicy(_ request: BudgetRequest, childRevision: ConfigurationRevision? = nil) async throws {
        let trigger = request.trigger
        try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: clock.now())
        let live = try await currentPolicy(trigger)
        try request.validate(currentScope: live.scope, currentGenerations: live.generations,
                             currentConfigurationRevision: live.configuration.revision, at: clock.now())
        guard live.configuration.scope.identity.installationID == trigger.scope.installationID,
              childRevision.map({ $0 == live.configuration.revision }) ?? true else {
            throw failure(.staleGeneration, scope: trigger.scope)
        }
        if trigger.source != .foreground && !live.configuration.isBackgroundRefreshEnabled {
            throw failure(.userRejected, scope: trigger.scope)
        }
    }

    private func validate(_ result: JournalReceipt, ref: BackgroundWorkReference) throws {
        guard result.operationID == ref.operationID, result.owner == .appManagement,
              result.revision.scope == ref.scope, result.revision.generations == ref.generations else {
            throw failure(.staleGeneration, scope: ref.scope, operation: ref.identity)
        }
    }

    private static func reference(_ snapshot: OperationSnapshot) throws -> BackgroundWorkReference {
        try BackgroundWorkReference(identity: OperationIdentity(operationID: snapshot.operationID,
            attemptID: snapshot.attemptID, parentOperationID: snapshot.plan.parentOperationID, requestID: snapshot.plan.requestID),
            kind: snapshot.plan.kind, scope: snapshot.scope, generations: snapshot.generations)
    }

    private func failure(_ code: FailureCode, scope: Scope, operation: OperationIdentity? = nil) -> Failure {
        let classification = FailureClassification(domain: code == .cancelled ? .cancellation : .authorization,
            code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none)
        return Failure(classification: classification, operationID: operation?.operationID,
                       attemptID: operation?.attemptID, scope: scope)
    }
}
