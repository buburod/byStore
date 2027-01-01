import ByStoreDomain
import Foundation

/// One M14 wake opportunity. M11 remains responsible for preparing, submitting,
/// observing and committing the selected profile-refresh operations. M01 can
/// coordinate M09 source reads alongside this service without making M14 a
/// second catalog or application mutation owner.
public actor AutomaticBackgroundRefreshTrigger {
    public typealias Select = @Sendable (BackgroundTrigger) async throws -> BudgetRequest?
    public typealias Perform = @Sendable (BudgetLease) async throws -> TriggerCompletionOutcome
    public typealias Cancel = @Sendable ([BackgroundWorkReference]) async -> Void
    public typealias Observe = @Sendable (BackgroundWorkReference) async throws -> OperationSnapshot

    private let lifecycle: BackgroundTriggerLifecycle
    private let current: BackgroundTriggerLifecycle.CurrentPolicy
    private let select: Select
    private let begin: BackgroundTriggerLifecycle.BeginAssertion
    private let perform: Perform
    private let cancel: Cancel
    private let observe: Observe
    private let clock: any MonotonicClock
    private var started = false
    private var lease: BudgetLease?
    private var running: Task<TriggerCompletionOutcome, Error>?
    private var interrupted = false

    public init(lifecycle: BackgroundTriggerLifecycle, current: @escaping BackgroundTriggerLifecycle.CurrentPolicy,
                select: @escaping Select, begin: @escaping BackgroundTriggerLifecycle.BeginAssertion,
                perform: @escaping Perform, observe: @escaping Observe, cancel: @escaping Cancel, clock: any MonotonicClock) {
        self.lifecycle = lifecycle
        self.current = current
        self.select = select
        self.begin = begin
        self.perform = perform
        self.cancel = cancel
        self.observe = observe
        self.clock = clock
    }

    /// Fetch and remote notification wakes share the same bounded entry point.
    /// A duplicate cannot select or dispatch another operation. The platform
    /// adapter separately consumes its OS completion exactly once.
    public func handle(_ trigger: BackgroundTrigger) async -> TriggerCompletion {
        guard !started else { return completion(trigger, .failed(failure(.duplicateIdentity, trigger), committed: [])) }
        started = true
        do {
            guard trigger.source == .fetch || trigger.source == .notification else {
                throw failure(.invalidInput, trigger)
            }
            let policy = try await check(trigger)
            guard policy.configuration.isBackgroundRefreshEnabled else { return completion(trigger, .noData) }
            let selected = try await select(trigger)
            _ = try await check(trigger, revision: policy.configuration.revision)
            guard let request = selected else { return completion(trigger, .noData) }
            guard request.trigger == trigger else { throw failure(.staleGeneration, trigger) }
            let acquired: BudgetLease
            do { acquired = try await lifecycle.acquire(request, begin: begin) }
            catch {
                let value = normalized(error, trigger)
                if value.code == .unavailable { return completion(trigger, .deferred(.budgetUnavailable, committed: [])) }
                throw value
            }
            lease = acquired
            _ = try await check(trigger, revision: policy.configuration.revision)
            try acquired.validate(for: request, currentScope: policy.scope, currentGenerations: policy.generations,
                currentConfigurationRevision: policy.configuration.revision, at: clock.now())
            let work = Task { try await self.perform(acquired) }
            running = work
            let outcome = try await work.value
            running = nil
            var confirmed: [BackgroundCommittedWork] = []
            do {
                try await validate(outcome, for: request)
                confirmed = outcome.committedWork
                _ = try await check(trigger, revision: policy.configuration.revision)
                try acquired.validate(for: request, currentScope: policy.scope, currentGenerations: policy.generations,
                    currentConfigurationRevision: policy.configuration.revision, at: clock.now())
            } catch {
                // Keep only the actual owner's in-scope committed evidence.
                // A stale completion is never promoted to all-success.
                await lifecycle.end(acquired.id)
                lease = nil
                return completion(trigger, .failed(normalized(error, trigger), committed: confirmed))
            }
            await lifecycle.end(acquired.id)
            lease = nil
            return completion(trigger, outcome)
        } catch {
            running = nil
            if let lease { await lifecycle.end(lease.id); self.lease = nil }
            return completion(trigger, .failed(normalized(error, trigger), committed: []))
        }
    }

    /// Native expiration cancels observation and explicitly asks M11 to cancel
    /// its work. M11 keeps any submitted/unknown effects and borrowed resources
    /// until its own drain and reconciliation have finished.
    public func expire() async {
        guard !interrupted else { return }
        interrupted = true
        running?.cancel()
        if let lease {
            self.lease = nil
            await lifecycle.end(lease.id, interruption: .expired)
            await cancel(lease.request.work)
        }
    }

    private func check(_ trigger: BackgroundTrigger, revision: ConfigurationRevision? = nil) async throws
        -> BackgroundTriggerLifecycle.PolicyWitness {
        if interrupted { throw failure(.cancelled, trigger) }
        try trigger.validate(currentScope: trigger.scope, currentGenerations: trigger.generations, at: clock.now())
        let policy = try await current(trigger)
        try trigger.validate(currentScope: policy.scope, currentGenerations: policy.generations, at: clock.now())
        guard !interrupted, policy.configuration.scope.identity.installationID == trigger.scope.installationID,
              revision.map({ $0 == policy.configuration.revision }) ?? true else {
            throw failure(.staleGeneration, trigger)
        }
        return policy
    }

    private func validCommitted(_ values: [BackgroundCommittedWork], for request: BudgetRequest) -> [BackgroundCommittedWork] {
        values.filter { item in
            item.triggerID == request.trigger.id && request.work.contains { work in
                item.identity == work.identity && item.kind == work.kind && item.scope == work.scope
                    && item.generations == work.generations
            }
        }
    }

    private func validate(_ outcome: TriggerCompletionOutcome, for request: BudgetRequest) async throws {
        let committed = outcome.committedWork
        guard validCommitted(committed, for: request) == committed,
              Set(committed.map(\.operationID)).count == committed.count else {
            throw failure(.integrityFailure, request.trigger)
        }
        if case .newData = outcome {
            guard Set(committed.map(\.identity)) == Set(request.work.map(\.identity)) else {
                throw failure(.integrityFailure, request.trigger)
            }
        }
        for item in committed {
            guard let work = request.work.first(where: { $0.identity == item.identity }) else {
                throw failure(.integrityFailure, request.trigger)
            }
            let actual = try await observe(work)
            guard actual.operationID == item.operationID, actual.attemptID == item.identity.attemptID,
                  actual.scope == work.scope, actual.generations == work.generations,
                  actual.plan.kind == .profileRefresh, actual.state == .succeeded,
                  actual.plan.context.backgroundTriggerID == request.trigger.id,
                  actual.plan.version == item.receipt.planVersion, actual.completion == item.receipt,
                  !actual.hasUnresolvedEffects else { throw failure(.integrityFailure, request.trigger) }
        }
    }

    private func completion(_ trigger: BackgroundTrigger, _ outcome: TriggerCompletionOutcome) -> TriggerCompletion {
        do { return try TriggerCompletion(trigger: trigger, completedAt: clock.now(), outcome: outcome) }
        catch {
            // A failed outcome can finish after the OS deadline. It carries no
            // unsupported success or foreign-scope work from a rejected DTO.
            return try! TriggerCompletion(trigger: trigger, completedAt: clock.now(),
                outcome: .failed(normalized(error, trigger), committed: []))
        }
    }

    private func normalized(_ error: Error, _ trigger: BackgroundTrigger) -> Failure {
        if let typed = error as? Failure { return typed }
        return failure(error is CancellationError ? .cancelled : .unavailable, trigger)
    }

    private func failure(_ code: FailureCode, _ trigger: BackgroundTrigger) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .system,
            code: code, phase: .observing, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none), scope: trigger.scope)
    }
}
