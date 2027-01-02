import ByStoreDomain
import Foundation

/// M14 owns one optional service per installation. A session borrows an already
/// admitted budget and cannot create work or establish a longer execution window.
@MainActor
final class BackgroundKeepalive {
    struct Driver: Sendable {
        typealias Interruption = @MainActor @Sendable (FailureCode) -> Void

        let service: KeepaliveService
        let mode: M14BackgroundServiceMode
        let start: @MainActor @Sendable (@escaping Interruption) throws -> Void
        let observe: @MainActor @Sendable () -> KeepaliveServiceDisposition
        let stop: @MainActor @Sendable () throws -> Void
    }

    private struct Session {
        let token = UUID()
        let policy: KeepalivePolicy
        let budget: BudgetLease
        let driver: Driver
        var starting = true
        var endReason: FailureCode?
        var deadlineTask: Task<Void, Never>?
        var budgetTask: Task<Void, Never>?
    }

    private typealias Authority = BackgroundAudioKeepalive.Authority
    private let installationID: InstallationID
    private let clock: any MonotonicClock
    private let readAuthority: BackgroundAudioKeepalive.ReadAuthority
    private let wait: @Sendable (UInt64) async throws -> Void
    private var updating = false
    private var session: Session?
    private var retired: (budgetID: BudgetLeaseID, reason: FailureCode)?

    init(installationID: InstallationID, clock: any MonotonicClock,
         readAuthority: @escaping BackgroundAudioKeepalive.ReadAuthority,
         wait: @escaping @Sendable (UInt64) async throws -> Void) {
        self.installationID = installationID
        self.clock = clock
        self.readAuthority = readAuthority
        self.wait = wait
    }

    func requestAuthorization(for policy: KeepalivePolicy, using driver: Driver,
                              consume: () async throws -> Bool, prompt: () throws -> Void) async throws {
        try beginUpdate(policy)
        defer { updating = false }
        let authority = try await currentAuthority(for: policy)
        try validateMode(policy, configured: authority.configuration, using: driver)
        let admitted: Bool
        do {
            admitted = try await consume()
        } catch {
            throw normalized(error, scope: policy.scope)
        }
        let beforePrompt = try await currentAuthority(for: policy)
        try validateMode(policy, configured: beforePrompt.configuration, using: driver)
        guard admitted else { throw failure(.userRejected, scope: policy.scope) }
        do {
            try prompt()
        } catch {
            throw normalized(error, scope: policy.scope, code: .unknownOutcome, phase: .submitted)
        }
    }

    func update(_ policy: KeepalivePolicy, budget: BudgetLease?, using driver: Driver) async throws
        -> BackgroundAudioKeepalive.Outcome {
        try beginUpdate(policy)
        defer { updating = false }
        let authority = try await currentAuthority(for: policy)

        guard policy.desiredServices.contains(driver.service) else {
            if policy.desiredServices.isEmpty || session?.driver.service == driver.service {
                return stopSession(for: policy, reporting: driver.service)
            }
            return outcome(.stoppedObserved, for: policy, service: driver.service)
        }
        try validateMode(policy, configured: authority.configuration, using: driver)
        guard let activeBudget = authority.activeBudget else {
            let stopped = stopSession(for: policy, reporting: driver.service)
            if stopped.cleanupFailure != nil { return stopped }
            return outcome(.unavailable, for: policy, service: driver.service)
        }
        guard let suppliedBudget = budget else {
            return outcome(.unavailable, for: policy, service: driver.service)
        }
        guard matches(suppliedBudget, activeBudget) else { throw failure(.staleGeneration, scope: policy.scope) }
        let budget = activeBudget
        let now = clock.now()
        try budget.validate(for: budget.request, currentScope: policy.scope, currentGenerations: policy.generations,
            currentConfigurationRevision: policy.configurationRevision, at: now)

        if let current = session {
            if current.policy == policy, current.driver.service == driver.service,
               matches(current.budget, budget), current.endReason == nil {
                let observed = current.driver.observe()
                if let disposition = activeObservation(observed, scope: policy.scope) {
                    return outcome(disposition, for: policy, service: driver.service)
                }
                if observed == .denied {
                    return stopSession(for: policy, reporting: driver.service, reason: .userRejected, success: .denied)
                }
            }
            let stopped = stopSession(for: policy, reporting: driver.service)
            if stopped.cleanupFailure != nil { return stopped }
        }
        if let retired, retired.budgetID == budget.id {
            let reason = failure(retired.reason, scope: policy.scope, phase: .observing)
            return outcome(failed(reason), for: policy, service: driver.service)
        }

        let deadline = MonotonicDeadline(instant: min(policy.deadline.instant, budget.deadline.instant))
        if Task.isCancelled { throw failure(.cancelled, scope: policy.scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: policy.scope) }
        let acquired = Session(policy: policy, budget: budget, driver: driver)
        session = acquired
        var startFailure: Failure?
        var disposition: KeepaliveServiceDisposition?
        do {
            try driver.start { [weak self] reason in self?.interrupted(acquired.token, reason: reason) }
            let observed = driver.observe()
            disposition = activeObservation(observed, scope: policy.scope)
            if disposition == nil {
                let reason: FailureCode = observed == .denied ? .userRejected : .unavailable
                startFailure = failure(reason, scope: policy.scope, phase: .acquiring)
            }
        } catch {
            startFailure = normalized(error, scope: policy.scope, phase: .acquiring)
        }
        session?.starting = false
        let afterStart = clock.now()
        if let reason = session?.endReason { startFailure = startFailure ?? failure(reason, scope: policy.scope) }
        if Task.isCancelled { startFailure = startFailure ?? failure(.cancelled, scope: policy.scope) }
        if deadline.isExpired(at: afterStart) { startFailure = startFailure ?? failure(.deadlineExceeded, scope: policy.scope) }
        if let startFailure {
            let cleanup = endSession(reason: startFailure.code)
            let result: KeepaliveServiceDisposition = cleanup == nil ? failed(startFailure) : .unknown(startFailure)
            return outcome(result, for: policy, service: driver.service, cleanup: cleanup)
        }

        let remaining = deadline.instant.uptimeNanoseconds - afterStart.uptimeNanoseconds
        // Keep the cleanup owner alive until expiry or explicit retirement, even
        // when the scene or caller that requested the service is released.
        session?.deadlineTask = Task { [self, wait] in
            do {
                try await wait(remaining)
            } catch {
                if !Task.isCancelled { interrupted(acquired.token, reason: .unavailable) }
                return
            }
            guard !Task.isCancelled else { return }
            interrupted(acquired.token, reason: .deadlineExceeded)
        }
        session?.budgetTask = Task { [weak self] in
            var reason = FailureCode.cancelled
            for await event in budget.cancellationSignal {
                if event == .expired { reason = .deadlineExceeded }
                break
            }
            guard !Task.isCancelled else { return }
            self?.interrupted(acquired.token, reason: reason)
        }
        return outcome(disposition ?? .unknown(failure(.unknownOutcome, scope: policy.scope, phase: .observing)),
            for: policy, service: driver.service)
    }

    private func beginUpdate(_ policy: KeepalivePolicy) throws {
        try checkTime(policy)
        guard policy.scope.installationID == installationID else { throw failure(.staleGeneration, scope: policy.scope) }
        guard !updating else { throw failure(.unavailable, scope: policy.scope) }
        updating = true
    }

    private func checkTime(_ policy: KeepalivePolicy) throws {
        if Task.isCancelled { throw failure(.cancelled, scope: policy.scope) }
        guard !policy.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: policy.scope) }
    }

    private func currentAuthority(for policy: KeepalivePolicy) async throws -> Authority {
        try checkTime(policy)
        let authority: Authority
        do {
            authority = try await readAuthority(policy)
        } catch {
            throw normalized(error, scope: policy.scope)
        }
        let live = authority.policy
        try policy.validate(currentScope: live.scope, currentGenerations: live.generations,
            currentConfigurationRevision: live.configurationRevision, currentServiceGeneration: live.serviceGeneration,
            at: clock.now())
        guard policy == live, authority.configuration.scope.identity.installationID == installationID,
              authority.configuration.revision == policy.configurationRevision else {
            throw failure(.staleGeneration, scope: policy.scope)
        }
        return authority
    }

    private func validateMode(_ policy: KeepalivePolicy, configured: M14BackgroundConfiguration,
                              using driver: Driver) throws {
        guard policy.desiredServices == [driver.service], configured.isBackgroundServiceEnabled,
              configured.backgroundServiceMode == driver.mode else {
            throw failure(.invalidInput, scope: policy.scope)
        }
    }

    private func activeObservation(_ status: KeepaliveServiceDisposition, scope: Scope) -> KeepaliveServiceDisposition? {
        switch status {
        case .runningObserved: .runningObserved
        case .unknown: .unknown(failure(.unknownOutcome, scope: scope, phase: .observing))
        default: nil
        }
    }

    private func failed(_ original: Failure) -> KeepaliveServiceDisposition {
        original.code == .userRejected ? .denied : .failed(original)
    }

    private func interrupted(_ token: UUID, reason: FailureCode) {
        guard session?.token == token, session?.endReason == nil else { return }
        session?.endReason = reason
        if session?.starting == false { _ = endSession(reason: reason) }
    }

    private func stopSession(for policy: KeepalivePolicy, reporting service: KeepaliveService,
                             reason: FailureCode = .cancelled, success: KeepaliveServiceDisposition = .stoppedObserved)
        -> BackgroundAudioKeepalive.Outcome {
        // The retained session keeps its own scope. Report uncertainty against
        // the current request without exposing the prior scope to its consumer.
        let uncertain = endSession(reason: reason) != nil
        let cleanup = uncertain ? failure(.unknownOutcome, scope: policy.scope, phase: .cleaning) : nil
        return outcome(cleanup.map(KeepaliveServiceDisposition.unknown) ?? success,
            for: policy, service: service, cleanup: cleanup)
    }

    /// Cleanup is allowed after expiry or cancellation, and a failed cleanup retains the
    /// exact session so no new service can start before it is reconciled.
    private func endSession(reason: FailureCode) -> Failure? {
        guard let current = session else { return nil }
        session?.endReason = current.endReason ?? reason
        current.deadlineTask?.cancel()
        current.budgetTask?.cancel()
        do {
            try current.driver.stop()
            guard current.driver.observe() == .stoppedObserved else {
                return failure(.unknownOutcome, scope: current.policy.scope, phase: .cleaning)
            }
            retired = (current.budget.id, current.endReason ?? reason)
            session = nil
            return nil
        } catch {
            return failure(.unknownOutcome, scope: current.policy.scope, phase: .cleaning)
        }
    }

    private func outcome(_ disposition: KeepaliveServiceDisposition, for policy: KeepalivePolicy,
                         service: KeepaliveService, cleanup: Failure? = nil) -> BackgroundAudioKeepalive.Outcome {
        let evidence: EvidenceLevel
        switch disposition {
        case .runningObserved, .stoppedObserved: evidence = .independentlyObserved
        default: evidence = .claim
        }
        return .init(observation: .init(service: service, policyRevision: policy.configurationRevision,
            serviceGeneration: policy.serviceGeneration, disposition: disposition, observedAt: clock.now(),
            evidence: .init(level: evidence)), cleanupFailure: cleanup)
    }

    private func matches(_ proposed: BudgetLease, _ current: BudgetLease) -> Bool {
        proposed.id == current.id && proposed.request == current.request
            && proposed.issuedAt == current.issuedAt && proposed.deadline == current.deadline
    }

    private func normalized(_ error: any Error, scope: Scope, code: FailureCode = .unavailable,
                            phase: FailurePhase = .validating) -> Failure {
        if let source = error as? Failure, let errorScope = source.scope, errorScope != scope {
            return failure(.staleGeneration, scope: scope, phase: phase)
        }
        return Failure.normalized(error, as: failure(code, scope: scope, phase: phase).classification, scope: scope)
    }

    private func failure(_ code: FailureCode, scope: Scope, phase: FailurePhase = .validating) -> Failure {
        let reconciliation = code == .unknownOutcome
        let cancelled = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelled ? .cancellation : .system, code: code, phase: phase,
            retry: reconciliation ? .afterReconciliation : .never,
            effectCertainty: reconciliation ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: reconciliation ? .reconcileEffect : .none), scope: scope)
    }
}
