import ByStoreDomain
import Foundation

/// One M14 intent invocation. M11 owns the original work, durable outcomes and
/// resource drain. Requesting the foreground only changes how that work is observed.
public actor SiriShortcutsRefresh {
    public typealias Select = @Sendable (BackgroundTrigger) async throws -> BudgetRequest?
    public typealias Cancel = @Sendable () async -> Void
    public typealias Start = @Sendable (
        BudgetRequest, @escaping @Sendable (TriggerCompletion) -> Void
    ) async throws -> Cancel?
    public typealias Observe = @Sendable (BackgroundWorkReference) async throws -> OperationSnapshot

    private struct Running: Sendable {
        let budget: BudgetRequest
        let cancel: Cancel
    }
    public typealias ContinueInForeground = @Sendable (BudgetRequest) async throws -> Bool
    public typealias Sleep = @Sendable (MonotonicInstant) async throws -> Void

    private enum Event: Sendable {
        case changed
        case foregroundDue
        case expired
        case completed(TriggerCompletion)
        case failed(Failure)
    }

    private static let foregroundDelay: UInt64 = 27_000_000_000
    private let current: BackgroundTriggerLifecycle.CurrentPolicy
    private let select: Select
    private let start: Start
    private let observe: Observe
    private let clock: any MonotonicClock
    private let sleep: Sleep
    private var started = false
    private var startRequested = false
    private var events: AsyncStream<Event>.Continuation?
    private var running: Running?
    private var authorizationTimer: Task<Void, Never>?
    private var authorizationDeadline: MonotonicDeadline?
    private var configurationRevision: ConfigurationRevision?
    private var reported: TriggerCompletion?

    public init(current: @escaping BackgroundTriggerLifecycle.CurrentPolicy, select: @escaping Select,
                start: @escaping Start, observe: @escaping Observe,
                clock: any MonotonicClock, sleep: Sleep? = nil) {
        self.current = current
        self.select = select
        self.start = start
        self.observe = observe
        self.clock = clock
        self.sleep = sleep ?? { deadline in
            let now = clock.now()
            if now < deadline {
                try await Task.sleep(nanoseconds: deadline.uptimeNanoseconds - now.uptimeNanoseconds)
            }
        }
    }

    public func perform(_ trigger: BackgroundTrigger,
                        continueInForeground: @escaping ContinueInForeground) async throws -> TriggerCompletion {
        guard !started else { throw failure(.duplicateIdentity, trigger) }
        started = true
        guard trigger.source == .intent, trigger.completionToken != nil else { throw failure(.invalidInput, trigger) }
        try checkTime(trigger)

        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingOldest(8))
        events = continuation
        let (callbacks, deliver) = AsyncStream<TriggerCompletion>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let observer = Task {
            var iterator = callbacks.makeAsyncIterator()
            if let value = await iterator.next() { receive(value) }
        }
        let admitted = Task { await admit(trigger, callback: { value in
            deliver.yield(value)
            deliver.finish()
        }) }
        let expiry = timer(at: trigger.deadline.instant, event: .expired, trigger: trigger)
        let now = clock.now().uptimeNanoseconds
        let (cutoff, overflow) = now.addingReportingOverflow(Self.foregroundDelay)
        let foregroundTimer = overflow || cutoff >= trigger.deadline.instant.uptimeNanoseconds ? nil
            : timer(at: .init(uptimeNanoseconds: cutoff), event: .foregroundDue, trigger: trigger)
        var verification: Task<Void, Never>?
        var foreground: Task<Void, Never>?
        var foregroundDue = false
        var finishedByOwner = false
        defer {
            events = nil
            continuation.finish()
            admitted.cancel()
            deliver.finish()
            observer.cancel()
            authorizationTimer?.cancel()
            authorizationTimer = nil
            expiry.cancel()
            foregroundTimer?.cancel()
            foreground?.cancel()
            verification?.cancel()
            if !finishedByOwner, let running {
                Task { await running.cancel() }
            }
            running = nil
            reported = nil
        }

        for await event in stream {
            if Task.isCancelled { throw failure(.cancelled, trigger) }
            switch event {
            case .expired:
                throw failure(.deadlineExceeded, trigger)
            case .failed(let issue):
                throw issue
            case .completed(let result):
                try checkTime(trigger)
                finishedByOwner = true
                return result
            case .foregroundDue:
                foregroundDue = true
            case .changed:
                break
            }

            guard let running, let revision = configurationRevision else { continue }
            if let reported {
                if verification == nil {
                    verification = Task { await validate(reported, for: trigger, budget: running.budget, revision: revision) }
                }
            } else if foregroundDue, foreground == nil {
                foreground = Task {
                    do {
                        _ = try await validateCurrent(trigger, revision: revision)
                        guard events != nil, reported == nil else { return }
                        let allowed = try await continueInForeground(running.budget)
                        _ = try await validateCurrent(trigger, revision: revision)
                        if !allowed, reported == nil { events?.yield(.failed(failure(.userRejected, trigger))) }
                    } catch {
                        if reported == nil { events?.yield(.failed(normalize(error, trigger))) }
                    }
                }
            }
        }
        throw failure(.cancelled, trigger)
    }

    private func admit(_ trigger: BackgroundTrigger, callback: @escaping @Sendable (TriggerCompletion) -> Void) async {
        do {
            let policy = try await validateCurrent(trigger)
            guard policy.configuration.isBackgroundRefreshEnabled else { throw failure(.userRejected, trigger) }
            guard let budget = try await select(trigger) else { throw failure(.unavailable, trigger) }
            let live = try await validateCurrent(trigger, revision: policy.configuration.revision)
            guard budget.trigger == trigger else { throw failure(.staleGeneration, trigger) }
            try budget.validate(currentScope: live.scope, currentGenerations: live.generations,
                currentConfigurationRevision: live.configuration.revision, at: clock.now())
            guard events != nil else { return }
            authorizationDeadline = budget.authorization?.deadline
            if let granted = authorizationDeadline?.instant, granted < trigger.deadline.instant {
                authorizationTimer = timer(at: granted, event: .expired, trigger: trigger)
            }
            startRequested = true
            guard let cancel = try await start(budget, callback) else {
                startRequested = false
                events?.yield(.failed(failure(.unavailable, trigger)))
                return
            }
            guard events != nil, !Task.isCancelled else {
                await cancel()
                return
            }
            running = Running(budget: budget, cancel: cancel)
            _ = try await validateCurrent(trigger, revision: live.configuration.revision)
            configurationRevision = live.configuration.revision
            events?.yield(.changed)
        } catch {
            events?.yield(.failed(normalize(error, trigger)))
        }
    }

    private func receive(_ completion: TriggerCompletion) {
        guard let events, reported == nil else { return }
        reported = completion
        events.yield(.changed)
    }

    private func validate(_ result: TriggerCompletion, for trigger: BackgroundTrigger, budget: BudgetRequest,
                          revision: ConfigurationRevision) async {
        do {
            let live = try await validateCurrent(trigger, revision: revision)
            try result.validate(for: trigger, currentScope: live.scope, currentGenerations: live.generations)
            for item in result.outcome.committedWork {
                guard let work = budget.work.first(where: {
                    $0.identity == item.identity && $0.scope == item.scope &&
                        $0.generations == item.generations && $0.kind == item.kind
                }) else { throw failure(.staleGeneration, trigger) }
                let committed = try await observe(work)
                _ = try await validateCurrent(trigger, revision: revision)
                guard committed.operationID == item.identity.operationID,
                      committed.attemptID == item.identity.attemptID,
                      committed.plan.requestID == item.identity.requestID,
                      committed.plan.parentOperationID == item.identity.parentOperationID,
                      committed.scope == item.scope,
                      committed.generations == item.generations, committed.plan.kind == item.kind,
                      committed.plan.context.backgroundTriggerID == trigger.id, committed.state == .succeeded,
                      committed.completion == item.receipt, !committed.hasUnresolvedEffects else {
                    throw failure(.staleGeneration, trigger)
                }
            }
            events?.yield(.completed(result))
        } catch {
            events?.yield(.failed(normalize(error, trigger)))
        }
    }

    private func validateCurrent(_ trigger: BackgroundTrigger, revision: ConfigurationRevision? = nil)
        async throws -> BackgroundTriggerLifecycle.PolicyWitness {
        try checkTime(trigger)
        let value = try await current(trigger)
        try checkTime(trigger)
        try trigger.validate(currentScope: value.scope, currentGenerations: value.generations, at: clock.now())
        guard value.configuration.scope.identity.installationID == trigger.scope.installationID,
              revision.map({ $0 == value.configuration.revision }) ?? true else { throw failure(.staleGeneration, trigger) }
        return value
    }

    private func timer(at deadline: MonotonicInstant, event: Event, trigger: BackgroundTrigger) -> Task<Void, Never> {
        Task {
            do {
                while clock.now() < deadline {
                    try await sleep(deadline)
                    try Task.checkCancellation()
                }
                if !Task.isCancelled { events?.yield(event) }
            } catch is CancellationError {
                return
            } catch {
                events?.yield(.failed(normalize(error, trigger)))
            }
        }
    }

    private func checkTime(_ trigger: BackgroundTrigger) throws {
        if Task.isCancelled { throw failure(.cancelled, trigger) }
        let now = clock.now()
        if trigger.deadline.isExpired(at: now) || authorizationDeadline?.isExpired(at: now) == true {
            throw failure(.deadlineExceeded, trigger)
        }
    }

    private func normalize(_ error: Error, _ trigger: BackgroundTrigger) -> Failure {
        error as? Failure ?? failure(error is CancellationError ? .cancelled : .backendFailure, trigger)
    }

    private func failure(_ code: FailureCode, _ trigger: BackgroundTrigger) -> Failure {
        let domain: FailureDomain
        switch code {
        case .cancelled, .deadlineExceeded: domain = .cancellation
        case .userRejected: domain = .userInteraction
        case .staleGeneration, .duplicateIdentity: domain = .authorization
        default: domain = .application
        }
        return .init(classification: .init(domain: domain, code: code, phase: .observing,
            retry: startRequested ? .afterReconciliation : .never,
            effectCertainty: startRequested ? .unknown : .unavailable,
            recoveryAction: startRequested ? .reconcileEffect : .none), scope: trigger.scope)
    }
}
