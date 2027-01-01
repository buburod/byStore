import ByStoreDomain
import Foundation

/// Reads one M11 refresh attempt and its installed slot from M17. Committed P08
/// dates and P18 device observations describe different facts, especially when
/// publication fails. M18 collects completed history from the existing outbox.
public struct RefreshTimingHistory: Sendable {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let plan: OperationPlan
        public let attemptID: AttemptID
        public let installed: InstalledApplicationRevisionBinding

        public init(plan: OperationPlan, attemptID: AttemptID, selection: SelectionContext) throws {
            let scope = plan.context.scope
            guard plan.kind == .profileRefresh || plan.kind == .fullResign,
                  selection.selectedApplications.count == 1,
                  let installed = selection.expectedInstalledRevisions.first,
                  scope.appID == .installed(installed.key),
                  scope == selection.scope, plan.context.generations == selection.generations,
                  plan.context.configurationRevision == selection.configurationRevision,
                  plan.deadline == selection.deadline else {
                throw RefreshTimingHistory.failure(.invalidInput, plan: plan, attempt: attemptID)
            }
            self.plan = plan
            self.attemptID = attemptID
            self.installed = installed
        }

        public var debugDescription: String { "RefreshTimingHistory.Request(<redacted>)" }

        fileprivate var scope: Scope { plan.context.scope }
        fileprivate var generations: ContextGenerations { plan.context.generations }
        fileprivate func failure(_ code: FailureCode) -> Failure {
            RefreshTimingHistory.failure(code, plan: plan, attempt: attemptID)
        }
    }

    /// Independent observations may exist for just a subset of the installed
    /// profiles, including when none of the new dates could be saved.
    public struct ProfileObservation: Hashable, Sendable, CustomDebugStringConvertible {
        public let profileID: ProfileID
        public let effectID: EffectID
        public let observedAt: Date
        public var debugDescription: String { "RefreshTimingHistory.ProfileObservation(<redacted>)" }
    }

    public struct Snapshot: Hashable, Sendable, CustomDebugStringConvertible {
        public let attempt: OperationSnapshot
        /// The current committed record, which may come from a later attempt.
        public let installed: InstalledApplicationRecord
        public let observedProfiles: [ProfileObservation]
        public var debugDescription: String { "RefreshTimingHistory.Snapshot(<redacted>)" }
    }

    public typealias ReadAttempt = InstalledDetailsAndExpiration.ReadOperation
    public typealias ReadInstalled = @Sendable (
        InstalledAppID, Scope, ContextGenerations, MonotonicDeadline
    ) async throws -> InstalledApplicationRecord?
    public typealias ReadPublication = @Sendable (
        CommittedOperationEvent, AppInstalledStateSnapshot, MonotonicDeadline
    ) async throws -> JournalReceipt?

    private let readAttempt: ReadAttempt
    private let readInstalled: ReadInstalled
    private let readPublication: ReadPublication
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock

    public init(readAttempt: @escaping ReadAttempt, readInstalled: @escaping ReadInstalled,
                readPublication: @escaping ReadPublication, generations: any ConfigurationGenerationFence,
                clock: any MonotonicClock) {
        self.readAttempt = readAttempt
        self.readInstalled = readInstalled
        self.readPublication = readPublication
        self.generations = generations
        self.clock = clock
    }

    /// The caller supplies a new read budget. Reading an old attempt cannot
    /// reactivate its expired dispatch authority.
    public func inspect(_ request: Request, deadline: MonotonicDeadline) async throws -> Snapshot {
        try await check(request, deadline)
        let attempt = try await loadAttempt(request, deadline)
        let installed = try await read(request, deadline) {
            try await readInstalled(request.installed.installedApplicationID, request.scope, request.generations, deadline)
        }
        // A publication can atomically advance both records. Reject a result
        // assembled across that transaction.
        guard try await loadAttempt(request, deadline) == attempt else { throw request.failure(.staleGeneration) }
        guard let installed, installed.activity != .tombstone else { throw request.failure(.unavailable) }
        guard installed.installedApplicationID == request.installed.installedApplicationID,
              installed.key == request.installed.key, installed.scope == request.scope,
              installed.revision.rawValue >= request.installed.revision.rawValue,
              attempt.state != .succeeded || installed.revision.rawValue > request.installed.revision.rawValue else {
            throw request.failure(.staleGeneration)
        }
        let observations = try attempt.effects.compactMap { effect in
            try profileObservation(effect, request: request)
        }
        return Snapshot(attempt: attempt, installed: installed, observedProfiles: observations)
    }

    /// Read back the exact pending P08/P18/outbox transaction. A missing
    /// receipt leaves the attempt in owner recovery and authorizes no replay.
    public func reconcilePublication(
        _ event: CommittedOperationEvent, installed: AppInstalledStateSnapshot,
        for request: Request, deadline: MonotonicDeadline
    ) async throws -> JournalReceipt? {
        guard event.owner == .appManagement, let terminal = event.terminalSnapshot,
              terminal.state == .succeeded, terminal.plan == request.plan, terminal.attemptID == request.attemptID,
              installed.operationID == request.plan.operationID, installed.scope == request.scope,
              installed.generations == request.generations, installed.key == request.installed.key,
              installed.lastKnownGoodRecord?.installedApplicationID == request.installed.installedApplicationID,
              installed.lastKnownGoodRecord?.revision == request.installed.revision,
              installed.currentRecord?.installedApplicationID == request.installed.installedApplicationID else {
            throw request.failure(.staleGeneration)
        }
        try await check(request, deadline)
        let current = try await loadAttempt(request, deadline)
        // A rolled-back save can leave a recovery event at the proposed
        // terminal revision. Its outbox entry is not a publication receipt.
        guard current.state == .succeeded else { return nil }
        guard current == terminal else { throw request.failure(.staleGeneration) }
        guard let receipt = try await read(request, deadline, {
            try await readPublication(event, installed, deadline)
        }) else { return nil }
        guard receipt.owner == .appManagement, receipt.operationID == request.plan.operationID,
              receipt.revision.scope == request.scope, receipt.revision.generations == request.generations,
              receipt.outcome == .outcomeCommitted(event, installedState: installed) else {
            throw request.failure(.integrityFailure)
        }
        return receipt
    }

    private func loadAttempt(_ request: Request, _ deadline: MonotonicDeadline) async throws -> OperationSnapshot {
        let attempt = try await read(request, deadline) {
            try await readAttempt(request.plan.operationID, request.scope, request.generations, deadline)
        }
        guard attempt.plan == request.plan, attempt.attemptID == request.attemptID else {
            throw request.failure(.staleGeneration)
        }
        return attempt
    }

    private func profileObservation(_ effect: OperationEffect, request: Request) throws -> ProfileObservation? {
        guard effect.intent.kind == .profileMutation, effect.status == .observed else { return nil }
        let profiles = effect.intent.subjectIDs.compactMap { subject -> ProfileID? in
            guard case .profile(let id) = subject else { return nil }
            return id
        }
        guard profiles.count == 1, let profile = profiles.first, let observation = effect.observation,
              effect.intent.subjectIDs.contains(.installedApplication(request.installed.key)),
              effect.certainty == .confirmed, observation.evidence.level == .independentlyObserved,
              effect.intent.desiredDigest == profile.digest,
              observation.evidence.expectedDigest == profile.digest, observation.evidence.actualDigest == profile.digest,
              observation.observedAt.timeIntervalSince1970.isFinite else {
            throw request.failure(.integrityFailure)
        }
        return ProfileObservation(profileID: profile, effectID: effect.intent.effectID, observedAt: observation.observedAt)
    }

    private func read<T: Sendable>(
        _ request: Request, _ deadline: MonotonicDeadline, _ body: () async throws -> T
    ) async throws -> T {
        try checkBudget(request, deadline)
        do {
            let value = try await body()
            try await check(request, deadline)
            return value
        } catch { throw bound(error, request: request) }
    }

    private func check(_ request: Request, _ deadline: MonotonicDeadline) async throws {
        try checkBudget(request, deadline)
        let current: ContextGenerations
        do { current = try await generations.currentGenerations(for: request.scope) }
        catch { throw bound(error, request: request) }
        try checkBudget(request, deadline)
        guard current == request.generations else { throw request.failure(.staleGeneration) }
    }

    private func checkBudget(_ request: Request, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw request.failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw request.failure(.deadlineExceeded) }
    }

    private func bound(_ error: Error, request: Request) -> Failure {
        if error is CancellationError || Task.isCancelled { return request.failure(.cancelled) }
        let value = Failure.normalized(error, as: request.failure(.persistenceFailure).classification)
        return Failure(classification: value.classification, operationID: request.plan.operationID,
                       attemptID: request.attemptID, scope: request.scope, backendCode: value.backendCode)
    }

    private static func failure(_ code: FailureCode, plan: OperationPlan, attempt: AttemptID) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        let retry = code == .persistenceFailure
        return Failure(classification: .init(domain: cancelled ? .cancellation : (retry ? .persistence : .application),
            code: code, phase: .observing, retry: retry ? .safeRead : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: retry ? .retrySafeRead : .none),
            operationID: plan.operationID, attemptID: attempt, scope: plan.context.scope)
    }
}
