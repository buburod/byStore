import ByStoreDomain
import Foundation

/// M03 keeps repair outstanding until its fresh, scoped reauthentication returns
/// authoritative progress. An accepted browser handoff alone grants no session.
public actor AccountRepair {
    public struct Handoff: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let id: RequestID
        public let requirement: AccountRepairRequirement
        public let revision: UInt64
        public let destination: URL

        public var description: String { "AccountRepair.Handoff(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct HandoffReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Result: Hashable, Sendable { case opened, notOpened, unknown }

        public let handoff: Handoff
        public let result: Result

        public init(handoff: Handoff, result: Result) {
            self.handoff = handoff
            self.result = result
        }

        public var description: String { "AccountRepair.HandoffReceipt(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Retry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let scope: AccountTeamScope
        public let deadline: MonotonicDeadline

        public init(operation: OperationIdentity, scope: AccountTeamScope, deadline: MonotonicDeadline) {
            self.operation = operation
            self.scope = scope
            self.deadline = deadline
        }

        public var description: String { "AccountRepair.Retry(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Outcome: Equatable, Sendable {
        case awaitingReturn(Handoff)
        case deferred(AccountRepairRequirement)
        case cancelled(AccountRepairRequirement)
        case handoffUnavailable(AccountRepairRequirement)
        case progress(AccountChallengeProgress)
    }

    public typealias Current = @Sendable (AccountTeamScope) async throws -> AccountChallengeProgress
    public typealias OpenBrowser = @Sendable (Handoff) async throws -> HandoffReceipt
    public typealias ReadHandoff = @Sendable (Handoff, MonotonicDeadline) async throws -> HandoffReceipt
    public typealias AuthenticateAgain = @Sendable (Retry) async throws -> AccountChallengeProgress
    public typealias ReadRetry = @Sendable (Retry, MonotonicDeadline) async throws -> AccountChallengeProgress?

    private enum Phase: Equatable {
        case waiting
        case deciding
        case opening(Handoff)
        case awaitingReturn(Handoff)
        case handoffUnknown(Handoff)
        case retrying(Retry)
        case retryUnknown(Retry)
        case finished
    }

    private let progress: AccountChallengeProgress
    private let requirement: AccountRepairRequirement
    private let destination: URL
    private let clock: any MonotonicClock
    private let current: Current
    private let openBrowser: OpenBrowser
    private let readHandoff: ReadHandoff
    private let authenticateAgain: AuthenticateAgain
    private let readRetry: ReadRetry
    private var phase: Phase = .waiting

    /// The M03 transport supplies the exact admitted HTTPS hosts for its accepted
    /// realm. An omitted service URL uses the pinned developer-account destination.
    public init(progress: AccountChallengeProgress, proposedDestination: URL?, admittedHosts: Set<String>,
                clock: any MonotonicClock, current: @escaping Current, openBrowser: @escaping OpenBrowser,
                readHandoff: @escaping ReadHandoff, authenticateAgain: @escaping AuthenticateAgain,
                readRetry: @escaping ReadRetry) throws {
        guard case .repairRequired(let requirement) = progress.progress else {
            throw Self.failure(.invalidInput, progress: progress)
        }
        let fallback = URL(string: "https://developer.apple.com/account")
        guard let destination = proposedDestination ?? fallback, destination.absoluteString.utf8.count <= 4_096,
              let parts = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              admittedHosts.contains(host) else { throw Self.failure(.userRejected, progress: progress) }
        self.progress = progress
        self.requirement = requirement
        self.destination = destination
        self.clock = clock
        self.current = current
        self.openBrowser = openBrowser
        self.readHandoff = readHandoff
        self.authenticateAgain = authenticateAgain
        self.readRetry = readRetry
    }

    public func begin(interaction: InteractionPolicy, decisions: any DecisionPort) async throws -> Outcome {
        guard interaction == .foreground else { return .deferred(requirement) }
        try check(requirement.deadline)
        guard phase == .waiting else { throw busyFailure() }
        phase = .deciding
        defer { if phase == .deciding { phase = .waiting } }
        try await requireOriginal()
        let decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: requirement.operation.operationID,
            attemptID: requirement.operation.attemptID, generations: requirement.scope.generations,
            deadline: requirement.deadline, choices: [.continueOperation, .cancelOperation, .deferOperation])
        let answer = try await request(decision, decisions: decisions)
        try await requireOriginal()
        let validation = DecisionValidationContext(operationID: requirement.operation.operationID,
            attemptID: requirement.operation.attemptID, generations: requirement.scope.generations)
        let choice: DecisionChoice
        do {
            choice = try decision.validate(answer, in: validation, at: clock.now())
        } catch DecisionValidationError.expired {
            throw failure(.deadlineExceeded)
        } catch {
            throw failure(.staleGeneration)
        }
        switch choice {
        case .cancelOperation:
            phase = .finished
            return .cancelled(requirement)
        case .deferOperation:
            return .deferred(requirement)
        case .continueOperation:
            break
        default:
            throw failure(.userRejected)
        }

        try check(requirement.deadline)
        let handoff = Handoff(id: .init(rawValue: UUID()), requirement: requirement, revision: progress.revision,
            destination: destination)
        phase = .opening(handoff)
        do {
            let receipt = try await openBrowser(handoff)
            try await requireOriginal()
            return try apply(receipt, for: handoff)
        } catch {
            phase = .handoffUnknown(handoff)
            throw failure(.unknownOutcome)
        }
    }

    public func pendingHandoff() -> Handoff? {
        guard case .handoffUnknown(let handoff) = phase else { return nil }
        return handoff
    }

    public func reconcileHandoff(_ handoff: Handoff, deadline: MonotonicDeadline) async throws -> Outcome {
        guard phase == .handoffUnknown(handoff) else { throw failure(.staleGeneration) }
        try check(deadline)
        phase = .opening(handoff)
        do {
            let receipt = try await readHandoff(handoff, deadline)
            try check(deadline)
            try await requireOriginal()
            return try apply(receipt, for: handoff)
        } catch {
            phase = .handoffUnknown(handoff)
            throw failure(.unknownOutcome)
        }
    }

    /// The returning scene must explicitly ask to authenticate again. The owner
    /// supplies a new attempt to the existing sign-in path.
    public func resume(_ handoff: Handoff, retry: Retry, interaction: InteractionPolicy) async throws -> Outcome {
        guard interaction == .foreground else { return .deferred(requirement) }
        guard phase == .awaitingReturn(handoff) else { throw busyFailure() }
        try validate(retry)
        phase = .retrying(retry)
        do {
            try await requireOriginal()
            try check(retry.deadline)
        } catch {
            phase = .awaitingReturn(handoff)
            throw error
        }
        let update: AccountChallengeProgress
        do {
            update = try await authenticateAgain(retry)
        } catch let problem as Failure where problem.effectCertainty == .unavailable {
            phase = .finished
            throw problem
        } catch {
            phase = .retryUnknown(retry)
            throw failure(.unknownOutcome)
        }
        do {
            return try await complete(update, retry: retry, deadline: retry.deadline)
        } catch {
            // Authentication may already have published. An unavailable or stale
            // readback cannot erase that attempt or permit a second dispatch.
            phase = .retryUnknown(retry)
            throw failure(.unknownOutcome)
        }
    }

    public func pendingRetry() -> Retry? {
        guard case .retryUnknown(let retry) = phase else { return nil }
        return retry
    }

    public func reconcileRetry(_ retry: Retry, deadline: MonotonicDeadline) async throws -> Outcome {
        guard phase == .retryUnknown(retry) else { throw failure(.staleGeneration) }
        try check(deadline)
        phase = .retrying(retry)
        do {
            guard let update = try await readRetry(retry, deadline) else { throw failure(.unknownOutcome) }
            return try await complete(update, retry: retry, deadline: deadline)
        } catch {
            phase = .retryUnknown(retry)
            throw failure(.unknownOutcome)
        }
    }

    private func request(_ decision: DecisionRequest, decisions: any DecisionPort) async throws -> DecisionAnswer {
        do {
            return try await decisions.request(decision, interaction: .foreground)
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled)
        } catch {
            throw failure(.unavailable)
        }
    }

    private func apply(_ receipt: HandoffReceipt, for handoff: Handoff) throws -> Outcome {
        guard receipt.handoff == handoff else { throw failure(.unknownOutcome) }
        switch receipt.result {
        case .opened:
            phase = .awaitingReturn(handoff)
            return .awaitingReturn(handoff)
        case .notOpened:
            phase = .waiting
            return .handoffUnavailable(requirement)
        case .unknown:
            throw failure(.unknownOutcome)
        }
    }

    private func validate(_ retry: Retry) throws {
        try check(retry.deadline)
        try check(requirement.deadline)
        let prior = requirement.scope.generations
        let proposed = retry.scope.generations
        guard retry.operation.operationID == requirement.operation.operationID,
              retry.operation.attemptID != requirement.operation.attemptID,
              retry.scope.scope == requirement.scope.scope,
              (proposed.account?.rawValue ?? 0) >= (prior.account?.rawValue ?? 0),
              let proposedSession = proposed.session, proposedSession.rawValue >= (prior.session?.rawValue ?? 0),
              proposed.team == prior.team, proposed.device == prior.device, proposed.pairing == prior.pairing,
              retry.deadline.instant <= requirement.deadline.instant else { throw failure(.staleGeneration) }
    }

    private func complete(_ update: AccountChallengeProgress, retry: Retry,
                          deadline: MonotonicDeadline) async throws -> Outcome {
        try check(deadline)
        guard update.operation == retry.operation, update.scope == retry.scope,
              update.revision > progress.revision else { throw failure(.staleGeneration) }
        if case .succeeded(let snapshot) = update.progress {
            guard snapshot.status == .verified, snapshot.verifiedIdentity != nil,
                  snapshot.selectedMembership?.accountTeam.appleTeamID == retry.scope.teamID else {
                throw failure(.integrityFailure)
            }
        }
        guard try await readCurrent(retry.scope) == update else { throw failure(.staleGeneration) }
        try check(deadline)
        phase = .finished
        return .progress(update)
    }

    private func requireOriginal() async throws {
        try check(requirement.deadline)
        guard try await readCurrent(requirement.scope) == progress else { throw failure(.staleGeneration) }
        try check(requirement.deadline)
    }

    private func readCurrent(_ scope: AccountTeamScope) async throws -> AccountChallengeProgress {
        do {
            return try await current(scope)
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled)
        } catch {
            throw failure(.unavailable)
        }
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded) }
    }

    private func busyFailure() -> Failure {
        switch phase {
        case .handoffUnknown, .retryUnknown: failure(.unknownOutcome)
        default: failure(.staleGeneration)
        }
    }

    private func failure(_ code: FailureCode) -> Failure { Self.failure(code, progress: progress) }

    private static func failure(_ code: FailureCode, progress: AccountChallengeProgress) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: .authentication, code: code,
            phase: uncertain ? .observing : .awaitingDecision, retry: uncertain ? .afterReconciliation : .userAction,
            effectCertainty: uncertain ? .unknown : code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: progress.operation.operationID, attemptID: progress.operation.attemptID, scope: progress.scope.scope)
    }
}
