import ByStoreDomain
import Foundation

/// M14 owns one optional audio session per installation. The player borrows an already
/// admitted budget and cannot create work or establish a longer execution window.
@MainActor
public final class BackgroundAudioKeepalive {
    public struct Authority: Sendable {
        public let policy: KeepalivePolicy
        public let configuration: M14BackgroundConfiguration
        public let activeBudget: BudgetLease?

        public init(policy: KeepalivePolicy, configuration: M14BackgroundConfiguration, activeBudget: BudgetLease?) {
            self.policy = policy
            self.configuration = configuration
            self.activeBudget = activeBudget
        }
    }

    public struct Outcome: Sendable {
        public let observation: KeepaliveServiceObservation
        public let cleanupFailure: Failure?
    }

    public typealias ReadAuthority = @Sendable (KeepalivePolicy) async throws -> Authority
    public typealias Interruption = @MainActor @Sendable () -> Void
    public typealias Start = @MainActor @Sendable (@escaping Interruption) throws -> Void

    private struct Playback {
        let token = UUID()
        let policy: KeepalivePolicy
        let budget: BudgetLease
        var starting = true
        var endReason: FailureCode?
        var deadlineTask: Task<Void, Never>?
        var budgetTask: Task<Void, Never>?
    }

    private let installationID: InstallationID
    private let clock: any MonotonicClock
    private let readAuthority: ReadAuthority
    private let start: Start
    private let readPlaying: @MainActor @Sendable () -> Bool
    private let stop: @MainActor @Sendable () throws -> Void
    private let wait: @Sendable (UInt64) async throws -> Void
    private var updating = false
    private var playback: Playback?
    private var retired: (budgetID: BudgetLeaseID, reason: FailureCode)?

    public init(installationID: InstallationID, clock: any MonotonicClock, readAuthority: @escaping ReadAuthority,
                start: @escaping Start, readPlaying: @escaping @MainActor @Sendable () -> Bool,
                stop: @escaping @MainActor @Sendable () throws -> Void,
                wait: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.installationID = installationID
        self.clock = clock
        self.readAuthority = readAuthority
        self.start = start
        self.readPlaying = readPlaying
        self.stop = stop
        self.wait = wait
    }

    public func update(_ policy: KeepalivePolicy, budget: BudgetLease?) async throws -> Outcome {
        if Task.isCancelled { throw failure(.cancelled, scope: policy.scope) }
        guard policy.scope.installationID == installationID else { throw failure(.staleGeneration, scope: policy.scope) }
        guard !policy.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: policy.scope) }
        guard !updating else { throw failure(.unavailable, scope: policy.scope) }
        updating = true
        defer { updating = false }

        let authority: Authority
        do {
            authority = try await readAuthority(policy)
        } catch {
            throw Failure.normalized(error, as: failure(.unavailable, scope: policy.scope).classification, scope: policy.scope)
        }
        let live = authority.policy
        try policy.validate(currentScope: live.scope, currentGenerations: live.generations,
            currentConfigurationRevision: live.configurationRevision, currentServiceGeneration: live.serviceGeneration,
            at: clock.now())
        guard policy == live, authority.configuration.scope.identity.installationID == installationID,
              authority.configuration.revision == policy.configurationRevision else {
            throw failure(.staleGeneration, scope: policy.scope)
        }

        guard policy.desiredServices.contains(.audio) else {
            return stopPlayback(for: policy, reason: .cancelled)
        }
        guard policy.desiredServices == [.audio], authority.configuration.isBackgroundServiceEnabled,
              authority.configuration.backgroundServiceMode == .audio else {
            throw failure(.invalidInput, scope: policy.scope)
        }
        guard let activeBudget = authority.activeBudget else {
            let stopped = stopPlayback(for: policy, reason: .cancelled)
            if stopped.cleanupFailure != nil { return stopped }
            return outcome(.unavailable, for: policy)
        }
        guard let suppliedBudget = budget else {
            return outcome(.unavailable, for: policy)
        }
        guard matches(suppliedBudget, activeBudget) else { throw failure(.staleGeneration, scope: policy.scope) }
        let budget = activeBudget
        let now = clock.now()
        try budget.validate(for: budget.request, currentScope: policy.scope, currentGenerations: policy.generations,
            currentConfigurationRevision: policy.configurationRevision, at: now)

        if let current = playback {
            if current.policy == policy, matches(current.budget, budget), current.endReason == nil, readPlaying() {
                return outcome(.runningObserved, for: policy)
            }
            let stopped = stopPlayback(for: policy, reason: .cancelled)
            if stopped.cleanupFailure != nil { return stopped }
        }
        if let retired, retired.budgetID == budget.id {
            return outcome(.failed(failure(retired.reason, scope: policy.scope, phase: .observing)), for: policy)
        }

        let deadline = MonotonicDeadline(instant: min(policy.deadline.instant, budget.deadline.instant))
        if Task.isCancelled { throw failure(.cancelled, scope: policy.scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: policy.scope) }
        let session = Playback(policy: policy, budget: budget)
        playback = session
        var startFailure: Failure?
        do {
            try start { [weak self] in self?.interrupted(session.token, reason: .unavailable) }
            if !readPlaying() { startFailure = failure(.unavailable, scope: policy.scope, phase: .acquiring) }
        } catch {
            startFailure = Failure.normalized(error, as: failure(.unavailable, scope: policy.scope, phase: .acquiring)
                .classification, scope: policy.scope)
        }
        playback?.starting = false
        let afterStart = clock.now()
        if let reason = playback?.endReason { startFailure = startFailure ?? failure(reason, scope: policy.scope) }
        if Task.isCancelled { startFailure = startFailure ?? failure(.cancelled, scope: policy.scope) }
        if deadline.isExpired(at: afterStart) { startFailure = startFailure ?? failure(.deadlineExceeded, scope: policy.scope) }
        if let startFailure {
            let cleanup = endPlayback(reason: startFailure.code)
            let disposition: KeepaliveServiceDisposition = cleanup == nil ? .failed(startFailure) : .unknown(startFailure)
            return outcome(disposition, for: policy, cleanup: cleanup)
        }

        let remaining = deadline.instant.uptimeNanoseconds - afterStart.uptimeNanoseconds
        // Keep the cleanup owner alive until expiry or explicit retirement, even
        // when the scene or caller that requested playback is released.
        playback?.deadlineTask = Task { [self, wait] in
            do {
                try await wait(remaining)
            } catch {
                if !Task.isCancelled { interrupted(session.token, reason: .unavailable) }
                return
            }
            guard !Task.isCancelled else { return }
            interrupted(session.token, reason: .deadlineExceeded)
        }
        playback?.budgetTask = Task { [weak self] in
            var reason = FailureCode.cancelled
            for await event in budget.cancellationSignal {
                if event == .expired { reason = .deadlineExceeded }
                break
            }
            guard !Task.isCancelled else { return }
            self?.interrupted(session.token, reason: reason)
        }
        return outcome(.runningObserved, for: policy)
    }

    private func interrupted(_ token: UUID, reason: FailureCode) {
        guard playback?.token == token, playback?.endReason == nil else { return }
        playback?.endReason = reason
        if playback?.starting == false { _ = endPlayback(reason: reason) }
    }

    private func stopPlayback(for policy: KeepalivePolicy, reason: FailureCode) -> Outcome {
        let cleanup = endPlayback(reason: reason)
        return outcome(cleanup.map(KeepaliveServiceDisposition.unknown) ?? .stoppedObserved, for: policy, cleanup: cleanup)
    }

    /// Cleanup is allowed after expiry or cancellation, and a failed cleanup retains the
    /// exact session so no new player can start before it is reconciled.
    private func endPlayback(reason: FailureCode) -> Failure? {
        guard let current = playback else { return nil }
        playback?.endReason = current.endReason ?? reason
        current.deadlineTask?.cancel()
        current.budgetTask?.cancel()
        do {
            try stop()
            guard !readPlaying() else { return failure(.unknownOutcome, scope: current.policy.scope, phase: .cleaning) }
            retired = (current.budget.id, current.endReason ?? reason)
            playback = nil
            return nil
        } catch {
            return failure(.unknownOutcome, scope: current.policy.scope, phase: .cleaning)
        }
    }

    private func outcome(_ disposition: KeepaliveServiceDisposition, for policy: KeepalivePolicy,
                         cleanup: Failure? = nil) -> Outcome {
        let evidence: EvidenceLevel
        switch disposition {
        case .runningObserved, .stoppedObserved: evidence = .independentlyObserved
        default: evidence = .claim
        }
        return Outcome(observation: .init(service: .audio, policyRevision: policy.configurationRevision,
            serviceGeneration: policy.serviceGeneration, disposition: disposition, observedAt: clock.now(),
            evidence: .init(level: evidence)), cleanupFailure: cleanup)
    }

    private func matches(_ proposed: BudgetLease, _ current: BudgetLease) -> Bool {
        proposed.id == current.id && proposed.request == current.request
            && proposed.issuedAt == current.issuedAt && proposed.deadline == current.deadline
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
