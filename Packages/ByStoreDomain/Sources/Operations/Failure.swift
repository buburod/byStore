import Foundation

/// Stable category for an operation failure. Raw backend domains and messages are never stored here.
public enum FailureDomain: String, Hashable, Codable, Sendable {
    case application
    case authentication
    case authorization
    case configuration
    case persistence
    case transport
    case device
    case artifact
    case security
    case userInteraction
    case cancellation
    case system
}

/// Stable, redacted failure code suitable for UI mapping and diagnostics.
public enum FailureCode: String, Hashable, Codable, Sendable {
    case invalidInput
    case staleGeneration
    case deadlineExceeded
    case cancelled
    case unavailable
    case userRejected
    case duplicateIdentity
    case conflictingIdentity
    case backendFailure
    case transportFailure
    case persistenceFailure
    case integrityFailure
    case partialEffect
    case unknownOutcome
    case invariantViolation
}

/// Operation phase at which a failure was observed.
public enum FailurePhase: String, Hashable, Codable, Sendable {
    case validating
    case acquiring
    case inspected
    case customized
    case identityResolved
    case profilesPrepared
    case signed
    case verified
    case packaged
    case transferring
    case submitted
    case observing
    case committing
    case cleaning
    case awaitingDecision
    case unknown
}

public enum RetryDisposition: String, Hashable, Codable, Sendable {
    case never
    case safeRead
    case afterReconciliation
    case newAttempt
    case userAction
}

public enum RecoveryAction: String, Hashable, Codable, Sendable {
    case none
    case retrySafeRead
    case reconcileEffect
    case startNewAttempt
    case reauthenticate
    case repairConfiguration
    case restoreConnectivity
    case chooseSupportedCapability
    case contactSupport
}

/// The non-sensitive classification shared by failures and their consumers.
public struct FailureClassification: Hashable, Codable, Sendable {
    public let domain: FailureDomain
    public let code: FailureCode
    public let phase: FailurePhase
    public let retry: RetryDisposition
    public let effectCertainty: EffectCertainty
    public let recoveryAction: RecoveryAction

    public init(
        domain: FailureDomain,
        code: FailureCode,
        phase: FailurePhase,
        retry: RetryDisposition,
        effectCertainty: EffectCertainty,
        recoveryAction: RecoveryAction
    ) {
        self.domain = domain
        self.code = code
        self.phase = phase
        self.retry = retry
        self.effectCertainty = effectCertainty
        self.recoveryAction = recoveryAction
    }
}

/// Redacted failure envelope. It stores stable codes and an optional numeric backend code only;
/// raw Error values, NSError domains, descriptions, and userInfo are deliberately not retained.
public struct Failure: Error, Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let classification: FailureClassification
    public let operationID: OperationID?
    public let attemptID: AttemptID?
    public let scope: Scope?
    public let backendCode: Int?

    public var domain: FailureDomain { classification.domain }
    public var code: FailureCode { classification.code }
    public var phase: FailurePhase { classification.phase }
    public var retry: RetryDisposition { classification.retry }
    public var effectCertainty: EffectCertainty { classification.effectCertainty }
    public var recoveryAction: RecoveryAction { classification.recoveryAction }

    /// A diagnostic-safe representation. Identity-bearing scope and operation fields remain
    /// available to typed consumers but are excluded from ordinary string and debug rendering.
    public var description: String {
        "Failure(domain: \(domain.rawValue), code: \(code.rawValue), phase: \(phase.rawValue), retry: \(retry.rawValue), effectCertainty: \(effectCertainty.rawValue), recoveryAction: \(recoveryAction.rawValue))"
    }

    public var debugDescription: String { description }

    public init(
        classification: FailureClassification,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        scope: Scope? = nil,
        backendCode: Int? = nil
    ) {
        self.classification = classification
        self.operationID = operationID
        self.attemptID = attemptID
        self.scope = scope
        self.backendCode = backendCode
    }

    /// Converts an error into stable metadata. Cancellation is normalized independently from
    /// transport/backend failures without erasing partial or unknown effect evidence. For other
    /// errors only NSError.code survives the boundary.
    public static func normalized(
        _ error: any Error,
        as classification: FailureClassification,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        scope: Scope? = nil
    ) -> Self {
        if let failure = error as? Self {
            return failure
        }

        if error is CancellationError {
            let needsReconciliation = classification.effectCertainty == .partial
                || classification.effectCertainty == .unknown
            let recoveryAction: RecoveryAction
            if needsReconciliation {
                recoveryAction = .reconcileEffect
            } else if classification.effectCertainty == .unavailable {
                recoveryAction = .chooseSupportedCapability
            } else {
                recoveryAction = .startNewAttempt
            }
            let cancellation = FailureClassification(
                domain: .cancellation,
                code: .cancelled,
                phase: classification.phase,
                retry: needsReconciliation ? .afterReconciliation : .newAttempt,
                effectCertainty: classification.effectCertainty,
                recoveryAction: recoveryAction
            )
            return Self(
                classification: cancellation,
                operationID: operationID,
                attemptID: attemptID,
                scope: scope
            )
        }

        return Self(
            classification: classification,
            operationID: operationID,
            attemptID: attemptID,
            scope: scope,
            backendCode: (error as NSError).code
        )
    }
}

/// Monotonic time in nanoseconds from an unspecified clock origin.
/// It is intentionally not Codable because uptime values cannot safely survive a reboot.
public struct MonotonicInstant: Hashable, Sendable, Comparable {
    public let uptimeNanoseconds: UInt64

    public init(uptimeNanoseconds: UInt64) {
        self.uptimeNanoseconds = uptimeNanoseconds
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.uptimeNanoseconds < rhs.uptimeNanoseconds
    }

    public func advanced(byNanoseconds duration: UInt64) throws -> Self {
        let (value, overflowed) = uptimeNanoseconds.addingReportingOverflow(duration)
        guard !overflowed else {
            throw MonotonicDeadlineError.overflow
        }
        return Self(uptimeNanoseconds: value)
    }
}

public enum MonotonicDeadlineError: Error, Equatable, Sendable {
    case overflow
}

/// Clock port. Owners inject a platform monotonic source; Domain code never reads wall time.
public protocol MonotonicClock: Sendable {
    func now() -> MonotonicInstant
}

/// An in-process deadline measured against an injected monotonic clock.
/// It is intentionally not Codable; a workflow needing restart bounds stores a separate wall-clock bound.
public struct MonotonicDeadline: Hashable, Sendable {
    public let instant: MonotonicInstant

    public init(instant: MonotonicInstant) {
        self.instant = instant
    }

    public static func after(
        nanoseconds duration: UInt64,
        using clock: any MonotonicClock
    ) throws -> Self {
        Self(instant: try clock.now().advanced(byNanoseconds: duration))
    }

    /// Expiry is inclusive: the deadline instant itself is expired.
    public func isExpired(at now: MonotonicInstant) -> Bool {
        now >= instant
    }
}

/// A bounded, non-secret action that can be returned for a user decision.
/// Passwords, one-time codes, pairing material, and other secret inputs use separate non-Codable ports.
public enum DecisionChoice: String, Hashable, Sendable {
    case approve
    case reject
    case continueOperation
    case cancelOperation
    case retry
    case skip
    case deferOperation
    case chooseSupportedAlternative
}

public enum DecisionRequestError: Error, Equatable, Sendable {
    case noChoices
    case duplicateChoices
}

public enum DecisionValidationError: Error, Equatable, Sendable {
    case alreadyConsumed
    case requestMismatch
    case operationMismatch
    case attemptMismatch
    case generationMismatch
    case expired
    case choiceNotOffered
}

/// Current caller-owned attempt state used for pure decision validation.
/// `consumedRequestIDs` is only observed; this type does not mutate or persist consumption.
public struct DecisionValidationContext: Hashable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let generations: ContextGenerations
    public let consumedRequestIDs: Set<DecisionID>

    public init(
        operationID: OperationID,
        attemptID: AttemptID,
        generations: ContextGenerations,
        consumedRequestIDs: Set<DecisionID> = []
    ) {
        self.operationID = operationID
        self.attemptID = attemptID
        self.generations = generations
        self.consumedRequestIDs = consumedRequestIDs
    }
}

/// Attempt-bound, expiring decision request containing only redacted choices.
/// Requests are transient Domain values and are not Codable or persisted by this type.
public struct DecisionRequest: Hashable, Sendable {
    public let id: DecisionID
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let choices: [DecisionChoice]

    public init(
        id: DecisionID,
        operationID: OperationID,
        attemptID: AttemptID,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        choices: [DecisionChoice]
    ) throws {
        guard !choices.isEmpty else {
            throw DecisionRequestError.noChoices
        }
        guard Set(choices).count == choices.count else {
            throw DecisionRequestError.duplicateChoices
        }

        self.id = id
        self.operationID = operationID
        self.attemptID = attemptID
        self.generations = generations
        self.deadline = deadline
        self.choices = choices
    }

    /// Returns the selected choice only when the answer still matches the live attempt.
    /// Consumption remains the caller's responsibility after this pure validation succeeds.
    public func validate(
        _ answer: DecisionAnswer,
        in context: DecisionValidationContext,
        at now: MonotonicInstant
    ) throws -> DecisionChoice {
        guard !context.consumedRequestIDs.contains(id) else {
            throw DecisionValidationError.alreadyConsumed
        }
        guard answer.requestID == id else {
            throw DecisionValidationError.requestMismatch
        }
        guard operationID == context.operationID, answer.operationID == operationID else {
            throw DecisionValidationError.operationMismatch
        }
        guard attemptID == context.attemptID, answer.attemptID == attemptID else {
            throw DecisionValidationError.attemptMismatch
        }
        guard generations == context.generations, answer.generations == generations else {
            throw DecisionValidationError.generationMismatch
        }
        guard !deadline.isExpired(at: now) else {
            throw DecisionValidationError.expired
        }
        guard choices.contains(answer.choice) else {
            throw DecisionValidationError.choiceNotOffered
        }
        return answer.choice
    }
}

/// Non-secret answer bound to one request, operation, attempt, and generation snapshot.
/// Secret challenge values are intentionally not representable or Codable here.
public struct DecisionAnswer: Hashable, Sendable {
    public let requestID: DecisionID
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let generations: ContextGenerations
    public let choice: DecisionChoice

    public init(
        requestID: DecisionID,
        operationID: OperationID,
        attemptID: AttemptID,
        generations: ContextGenerations,
        choice: DecisionChoice
    ) {
        self.requestID = requestID
        self.operationID = operationID
        self.attemptID = attemptID
        self.generations = generations
        self.choice = choice
    }
}
