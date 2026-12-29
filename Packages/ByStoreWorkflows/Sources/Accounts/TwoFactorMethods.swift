import ByStoreDomain
import Foundation

/// M03 retains one actor for the live challenge and supplies the authorized service
/// offers and remaining attempt budgets. A verified code still requires fresh proof.
public actor TwoFactorMethods {
    public struct Offer: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let method: ChallengeMethod
        /// An opaque service-listed phone choice. It never contains a phone number.
        public let destination: UUID?

        public init(method: ChallengeMethod, destination: UUID? = nil) {
            self.method = method
            self.destination = destination
        }

        public var description: String { "TwoFactorMethods.Offer(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Submission: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Action: Hashable, Sendable { case delivery(Offer), answer(Offer, inputID: UUID) }

        public let id: RequestID
        public let challenge: ChallengeID
        public let revision: UInt64
        public let action: Action

        public var description: String { "TwoFactorMethods.Submission(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Receipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public enum Result: Hashable, Sendable {
            case delivered, invalidCode, codeAccepted, locked, notDispatched, unresolved
        }

        public let submission: Submission
        public let result: Result

        public init(submission: Submission, result: Result) {
            self.submission = submission
            self.result = result
        }

        public var description: String { "TwoFactorMethods.Receipt(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum Outcome: Equatable, Sendable {
        case waitingForCode(ChallengeMethod)
        case invalidCode(remainingAnswers: Int)
        case codeAcceptedRequiresProof
        case resendLimitReached
        case answerLimitReached
        case locked
        case deferred
        case cancelled
        case notDispatched
    }

    public typealias Current = @Sendable (AccountTeamScope) async throws -> AccountChallengeProgress
    /// The owner adapter can claim the protected answer once for this submission.
    /// The receipt carries only the binding and typed outcome.
    public typealias Dispatch = @Sendable (Submission, SecretInput?) async throws -> Receipt
    /// Readback must query the original submission. It cannot deliver or submit a code.
    public typealias Reconcile = @Sendable (Submission, MonotonicDeadline) async throws -> Receipt

    private let progress: AccountChallengeProgress
    private let challenge: ChallengeID
    private let offers: Set<Offer>
    private let maximumDeliveries: Int
    private let maximumAnswers: Int
    private let clock: any MonotonicClock
    private let current: Current
    private let dispatch: Dispatch
    private let reconcileOriginal: Reconcile

    private var activeOffer: Offer?
    private var deliveries = 0
    private var answers: Set<UUID> = []
    private var inFlight: Submission?
    private var unresolved: Submission?
    private var finished = false
    private var cancelled = false

    public init(progress: AccountChallengeProgress, offers: Set<Offer>, maximumResends: UInt8,
                maximumAnswers: UInt8, clock: any MonotonicClock, current: @escaping Current,
                dispatch: @escaping Dispatch, reconcile: @escaping Reconcile) throws {
        guard case .waiting(let challenge) = progress.progress, challenge.kind != .accountRepair,
              !offers.isEmpty, maximumAnswers > 0,
              offers.allSatisfy({ offer in
                  challenge.permittedMethods.contains(offer.method)
                      && ((offer.method == .sms || offer.method == .voice) == (offer.destination != nil))
              }) else {
            throw Self.failure(.invalidInput, progress: progress)
        }
        self.progress = progress
        self.challenge = challenge
        self.offers = offers
        self.maximumDeliveries = 1 + Int(maximumResends)
        self.maximumAnswers = Int(maximumAnswers)
        self.clock = clock
        self.current = current
        self.dispatch = dispatch
        self.reconcileOriginal = reconcile
    }

    public func select(_ offer: Offer, interaction: InteractionPolicy) async throws -> Outcome {
        guard interaction == .foreground else { return .deferred }
        try await requireAvailable()
        guard offers.contains(offer) else { throw failure(.userRejected) }

        // A pushed code is an observation from the original authenticated exchange.
        // Selecting it does not dispatch a second delivery.
        if offer.method == .pushedCode {
            activeOffer = offer
            return .waitingForCode(.pushedCode)
        }
        guard deliveries < maximumDeliveries else { return .resendLimitReached }
        deliveries += 1
        return try await perform(.delivery(offer), answer: nil)
    }

    public func answer(_ input: SecretInput, for offer: Offer, interaction: InteractionPolicy) async throws -> Outcome {
        guard interaction == .foreground else { return .deferred }
        try await requireAvailable()
        guard activeOffer == offer else { throw failure(.staleGeneration) }
        try challenge.validate(answer: input, at: clock.now())
        guard !answers.contains(input.id) else { throw failure(.userRejected) }
        guard answers.count < maximumAnswers else { return .answerLimitReached }
        answers.insert(input.id)
        return try await perform(.answer(offer, inputID: input.id), answer: input)
    }

    /// Cancellation fences both later user actions and delayed service callbacks.
    public func cancel() { cancelled = true }

    public func pendingRecovery() -> Submission? { unresolved }

    public func reconcile(_ submission: Submission, deadline: MonotonicDeadline) async throws -> Outcome {
        guard unresolved == submission, inFlight == nil else { throw failure(.staleGeneration) }
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
        inFlight = submission
        defer { inFlight = nil }
        let receipt: Receipt
        do {
            receipt = try await reconcileOriginal(submission, deadline)
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled)
        } catch {
            throw failure(.unknownOutcome)
        }
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
        guard receipt.submission == submission, receipt.result != .unresolved else { throw failure(.unknownOutcome) }
        if cancelled || challenge.deadline.isExpired(at: clock.now()) {
            unresolved = nil
            return .cancelled
        }
        try await requireCurrent()
        let outcome = try apply(receipt, for: submission)
        unresolved = nil
        return outcome
    }

    private func requireAvailable() async throws {
        try check()
        try requireIdle()
        try await requireCurrent()
        try requireIdle()
    }

    private func requireIdle() throws {
        if unresolved != nil { throw failure(.unknownOutcome) }
        guard inFlight == nil else { throw failure(.unavailable) }
        guard !finished else { throw failure(.userRejected) }
    }

    private func requireCurrent() async throws {
        try check()
        let state: AccountChallengeProgress
        do {
            state = try await current(challenge.scope)
        } catch let problem as Failure {
            throw problem
        } catch is CancellationError {
            throw failure(.cancelled)
        } catch {
            throw failure(.unavailable)
        }
        try check()
        guard state == progress else { throw failure(.staleGeneration) }
    }

    private func perform(_ action: Submission.Action, answer: SecretInput?) async throws -> Outcome {
        let submission = Submission(id: RequestID(rawValue: UUID()), challenge: challenge, revision: progress.revision,
            action: action)
        inFlight = submission
        defer { inFlight = nil }
        let receipt: Receipt
        do {
            receipt = try await dispatch(submission, answer)
        } catch let problem as Failure where problem.effectCertainty == .unavailable && !cancelled && !Task.isCancelled {
            // This classification applies only to dispatch. Unavailable readback
            // after dispatch never proves that the original effect did not happen.
            throw problem
        } catch {
            unresolved = submission
            throw failure(.unknownOutcome)
        }
        do {
            try await requireCurrent()
            return try apply(receipt, for: submission)
        } catch {
            unresolved = submission
            throw failure(.unknownOutcome)
        }
    }

    private func apply(_ receipt: Receipt, for submission: Submission) throws -> Outcome {
        guard receipt.submission == submission else { throw failure(.unknownOutcome) }
        switch (submission.action, receipt.result) {
        case (.delivery(let offer), .delivered):
            activeOffer = offer
            return .waitingForCode(offer.method)
        case (.answer, .invalidCode):
            let remaining = maximumAnswers - answers.count
            return remaining > 0 ? .invalidCode(remainingAnswers: remaining) : .answerLimitReached
        case (.answer, .codeAccepted):
            finished = true
            return .codeAcceptedRequiresProof
        case (_, .locked):
            finished = true
            return .locked
        case (_, .notDispatched):
            return .notDispatched
        default:
            throw failure(.unknownOutcome)
        }
    }

    private func check() throws {
        if cancelled || Task.isCancelled { throw failure(.cancelled) }
        if challenge.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded) }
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
