import Foundation

public enum OperationState: String, CaseIterable, Hashable, Sendable {
    case created
    case queued
    case waitingPrerequisites
    case running
    case cancelling
    case interrupted
    case recoveryRequired
    case cancelled
    case failed
    case succeeded

    public var isTerminal: Bool {
        self == .cancelled || self == .failed || self == .succeeded
    }

    /// The accepted ADR-019 state graph. Evidence is still required for each edge.
    public var legalSuccessors: Set<Self> {
        switch self {
        case .created:
            [.queued, .failed, .cancelled]
        case .queued:
            [.waitingPrerequisites, .running, .cancelled, .failed]
        case .waitingPrerequisites:
            [.queued, .failed, .cancelled]
        case .running:
            [.waitingPrerequisites, .cancelling, .failed, .succeeded, .interrupted, .recoveryRequired]
        case .cancelling:
            [.cancelled, .failed, .succeeded, .interrupted, .recoveryRequired]
        case .interrupted:
            [.queued, .cancelled, .failed, .recoveryRequired]
        case .recoveryRequired:
            [.running, .queued, .failed, .cancelled, .succeeded]
        case .cancelled, .failed, .succeeded:
            []
        }
    }
}

public enum OperationKind: String, CaseIterable, Hashable, Sendable {
    case install
    case reinstall
    case update
    case selfUpdate
    case profileRefresh
    case fullResign
    case remove
    case forgetRecord
    case signExport
    case backup
    case deactivate
    case activate
    case restore
    case jit
}

/// Work phase is independent of the operation's state and progress value.
public enum OperationPhase: String, CaseIterable, Hashable, Sendable {
    case acquired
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
    case backup
    case jit
}

public struct OperationPlanVersion: Hashable, Sendable {
    public let revision: UInt64
    public let digest: SHA256Digest

    public init(revision: UInt64, digest: SHA256Digest) {
        self.revision = revision
        self.digest = digest
    }
}

/// Opaque bearer capability that authorizes one M11 child to inherit an active M12 backup
/// conflict lock. Only M17 may mint the proof; callers can pass it to the authorized child but
/// cannot inspect, serialize, or reconstruct its secret material through the public API.
public struct ParentLockCapability: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let proof: Data

    @_spi(PrivateStore)
    public init(proof: Data) throws {
        guard proof.count == 32 else { throw ParentLockCapabilityError.invalidProof }
        self.proof = proof
    }

    @_spi(PrivateStore)
    public var proofBytes: Data { proof }

    var isWellFormed: Bool { proof.count == 32 }

    public var description: String { "ParentLockCapability(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ParentLockCapabilityError: Error, Equatable, Sendable {
    case invalidProof
}

public enum OperationPlanError: Error, Equatable, Sendable {
    case parentIsSelf
}

/// Immutable plan identity and frozen scope. It contains data only, never an executable closure.
public struct OperationPlan: Hashable, Sendable {
    public let kind: OperationKind
    public let context: FrozenContext
    public let requestID: RequestID
    public let parentOperationID: OperationID?
    public let version: OperationPlanVersion
    public let deadline: MonotonicDeadline

    public var operationID: OperationID { context.operationID }

    public init(
        kind: OperationKind,
        context: FrozenContext,
        requestID: RequestID,
        parentOperationID: OperationID? = nil,
        version: OperationPlanVersion,
        deadline: MonotonicDeadline
    ) throws {
        guard parentOperationID != context.operationID else {
            throw OperationPlanError.parentIsSelf
        }
        self.kind = kind
        self.context = context
        self.requestID = requestID
        self.parentOperationID = parentOperationID
        self.version = version
        self.deadline = deadline
    }
}

public enum OperationProgressError: Error, Equatable, Sendable {
    case completedExceedsTotal
}

/// Units are deliberately opaque (bytes or targets belong to the owner); a missing total is indeterminate.
public struct OperationProgress: Hashable, Sendable {
    public let completedUnits: UInt64
    public let totalUnits: UInt64?
    public let sequence: EventSequence
    public let estimatedWeight: UInt64?

    public var fractionCompleted: Double? {
        guard let totalUnits, totalUnits > 0 else { return nil }
        return Double(completedUnits) / Double(totalUnits)
    }

    public init(
        completedUnits: UInt64,
        totalUnits: UInt64?,
        sequence: EventSequence,
        estimatedWeight: UInt64? = nil
    ) throws {
        if let totalUnits, completedUnits > totalUnits {
            throw OperationProgressError.completedExceedsTotal
        }
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
        self.sequence = sequence
        self.estimatedWeight = estimatedWeight
    }
}

public enum OperationEffectKind: String, CaseIterable, Hashable, Sendable {
    case download
    case portalMutation
    case artifactWrite
    case deviceInstall
    case deviceRemove
    case profileMutation
    case backupTransfer
    case jitMutation
    case other
}

/// Lifecycle of a described effect; this records progress and never invokes the effect.
public enum OperationEffectStatus: String, CaseIterable, Hashable, Sendable {
    case intended
    case submitted
    case acknowledged
    case observed
    case unknown
    case compensated
}

/// Typed description of one intended effect, frozen to one operation attempt and plan version.
public struct OperationEffectIntent: Hashable, Sendable {
    public let operationID: OperationID
    public let effectID: EffectID
    public let attemptID: AttemptID
    public let planVersion: OperationPlanVersion
    public let kind: OperationEffectKind
    public let scope: Scope
    public let generations: ContextGenerations
    public let subjectIDs: [EvidenceSubjectID]
    public let desiredDigest: SHA256Digest?
    public let priorDigest: SHA256Digest?
    public let deadline: MonotonicDeadline
    public let requiresObservation: Bool

    public init(
        operationID: OperationID,
        effectID: EffectID,
        attemptID: AttemptID,
        planVersion: OperationPlanVersion,
        kind: OperationEffectKind,
        scope: Scope,
        generations: ContextGenerations,
        subjectIDs: [EvidenceSubjectID],
        desiredDigest: SHA256Digest? = nil,
        priorDigest: SHA256Digest? = nil,
        deadline: MonotonicDeadline,
        requiresObservation: Bool
    ) {
        self.operationID = operationID
        self.effectID = effectID
        self.attemptID = attemptID
        self.planVersion = planVersion
        self.kind = kind
        self.scope = scope
        self.generations = generations
        self.subjectIDs = subjectIDs
        self.desiredDigest = desiredDigest
        self.priorDigest = priorDigest
        self.deadline = deadline
        self.requiresObservation = requiresObservation
    }
}

/// Immutable current effect facts. Historical persistence and execution are owned elsewhere.
public struct OperationEffect: Hashable, Sendable {
    public let intent: OperationEffectIntent
    public let status: OperationEffectStatus
    public let certainty: EffectCertainty?
    public let receipt: EffectReceipt?
    public let observation: Observation?

    public var isUnresolved: Bool {
        switch status {
        case .submitted, .unknown:
            true
        case .acknowledged:
            intent.requiresObservation || certainty == .partial || certainty == .unknown
        case .intended, .observed, .compensated:
            false
        }
    }

    public init(intent: OperationEffectIntent) {
        self.intent = intent
        status = .intended
        certainty = nil
        receipt = nil
        observation = nil
    }

    /// Restores an exact persisted effect value after checking its local evidence shape.
    /// The enclosing snapshot must still validate the effect against its frozen operation.
    public init(
        restoring intent: OperationEffectIntent,
        status: OperationEffectStatus,
        certainty: EffectCertainty?,
        receipt: EffectReceipt?,
        observation: Observation?
    ) throws {
        guard Self.isValidRestoration(
            intent: intent,
            status: status,
            certainty: certainty,
            receipt: receipt,
            observation: observation
        ) else {
            throw OperationSnapshotRestorationError.invalidSnapshot
        }
        self.init(
            intent: intent,
            status: status,
            certainty: certainty,
            receipt: receipt,
            observation: observation
        )
    }

    init(
        intent: OperationEffectIntent,
        status: OperationEffectStatus,
        certainty: EffectCertainty?,
        receipt: EffectReceipt?,
        observation: Observation?
    ) {
        self.intent = intent
        self.status = status
        self.certainty = certainty
        self.receipt = receipt
        self.observation = observation
    }

    private static func isValidRestoration(
        intent: OperationEffectIntent,
        status: OperationEffectStatus,
        certainty: EffectCertainty?,
        receipt: EffectReceipt?,
        observation: Observation?
    ) -> Bool {
        switch status {
        case .intended:
            return certainty == nil && receipt == nil && observation == nil
        case .submitted:
            return certainty == .unknown && receipt == nil && observation == nil
        case .acknowledged:
            guard let certainty, certainty != .unknown,
                  let receipt, observation == nil else { return false }
            return receipt.operationID == intent.operationID
                && receipt.effectID == intent.effectID
                && receipt.scope == intent.scope
                && receipt.generations == intent.generations
                && receipt.subjectIDs == intent.subjectIDs
                && receipt.certainty == certainty
        case .observed, .compensated:
            guard let certainty,
                  let observation,
                  observation.operationID == intent.operationID,
                  observation.effectID == intent.effectID,
                  observation.scope == intent.scope,
                  observation.generations == intent.generations,
                  observation.subjectIDs == intent.subjectIDs,
                  (observation.evidence.level == .independentlyObserved
                    || observation.evidence.level == .cryptographicallyVerified) else { return false }
            if status == .compensated {
                guard certainty == .confirmed,
                      let prior = intent.priorDigest else { return false }
                return observation.evidence.expectedDigest == prior
                    && observation.evidence.actualDigest == prior
            }
            if let desired = intent.desiredDigest {
                guard observation.evidence.expectedDigest == desired,
                      let actual = observation.evidence.actualDigest else { return false }
                return certainty == (actual == desired ? .confirmed : .partial)
            }
            return certainty == .confirmed
        case .unknown:
            guard certainty == .unknown, observation == nil else { return false }
            return receipt.map {
                $0.operationID == intent.operationID
                    && $0.effectID == intent.effectID
                    && $0.scope == intent.scope
                    && $0.generations == intent.generations
                    && $0.subjectIDs == intent.subjectIDs
                    && $0.certainty != .unknown
            } ?? true
        }
    }
}

public enum OperationPrerequisite: Hashable, Sendable {
    case accountSession
    case teamSelection
    case deviceReadiness
    case runtimeBudget
    case capability
    case foregroundInteraction(DecisionRequest)
}

public enum OperationGuardResult: Hashable, Sendable {
    case satisfied
    case unavailable
    case rejected(Failure)
}

/// Explicit evidence sampled by the owner before execution may begin.
public struct OperationReadinessEvidence: Hashable, Sendable {
    public let dependencies: OperationGuardResult
    public let conflictLock: OperationGuardResult
    public let preconditions: OperationGuardResult
    public let currentGenerations: ContextGenerations
    public let at: MonotonicInstant

    public init(
        dependencies: OperationGuardResult,
        conflictLock: OperationGuardResult,
        preconditions: OperationGuardResult,
        currentGenerations: ContextGenerations,
        at: MonotonicInstant
    ) {
        self.dependencies = dependencies
        self.conflictLock = conflictLock
        self.preconditions = preconditions
        self.currentGenerations = currentGenerations
        self.at = at
    }
}

public enum OperationAdmissionDisposition: Hashable, Sendable {
    case accepted
    case duplicateSamePlan(existingOperationID: OperationID)
    case requestConflict
}

public struct OperationPlanAdmissionEvidence: Hashable, Sendable {
    public let requestID: RequestID
    public let version: OperationPlanVersion
    public let disposition: OperationAdmissionDisposition
    public let at: MonotonicInstant

    public init(
        requestID: RequestID,
        version: OperationPlanVersion,
        disposition: OperationAdmissionDisposition,
        at: MonotonicInstant
    ) {
        self.requestID = requestID
        self.version = version
        self.disposition = disposition
        self.at = at
    }
}

/// A workflow-supplied result for resolving a typed prerequisite or decision.
public struct OperationPrerequisiteResolutionEvidence: Hashable, Sendable {
    public let currentGenerations: ContextGenerations
    public let at: MonotonicInstant
    public let answer: DecisionAnswer?
    public let decisionContext: DecisionValidationContext?

    public init(
        currentGenerations: ContextGenerations,
        at: MonotonicInstant,
        answer: DecisionAnswer? = nil,
        decisionContext: DecisionValidationContext? = nil
    ) {
        self.currentGenerations = currentGenerations
        self.at = at
        self.answer = answer
        self.decisionContext = decisionContext
    }
}

public struct OperationResumeEvidence: Hashable, Sendable {
    public let attemptID: AttemptID
    public let planVersion: OperationPlanVersion
    public let currentGenerations: ContextGenerations
    public let at: MonotonicInstant
    public let checkpointDigest: SHA256Digest
    public let reconciledEffectIDs: Set<EffectID>

    public init(
        attemptID: AttemptID,
        planVersion: OperationPlanVersion,
        currentGenerations: ContextGenerations,
        at: MonotonicInstant,
        checkpointDigest: SHA256Digest,
        reconciledEffectIDs: Set<EffectID> = []
    ) {
        self.attemptID = attemptID
        self.planVersion = planVersion
        self.currentGenerations = currentGenerations
        self.at = at
        self.checkpointDigest = checkpointDigest
        self.reconciledEffectIDs = reconciledEffectIDs
    }
}

public enum OperationRecoveryReason: String, CaseIterable, Hashable, Sendable {
    case effectOutcomeUnknown
    case partialEffect
    case commitOutcomeUnknown
    case restoreStateUncertain
}

public struct OperationRecoveryResumeEvidence: Hashable, Sendable {
    public let attemptID: AttemptID
    public let newAttemptID: AttemptID
    public let planVersion: OperationPlanVersion
    public let currentGenerations: ContextGenerations
    public let at: MonotonicInstant
    public let authorization: RecoveryAction

    public init(
        attemptID: AttemptID,
        newAttemptID: AttemptID,
        planVersion: OperationPlanVersion,
        currentGenerations: ContextGenerations,
        at: MonotonicInstant,
        authorization: RecoveryAction
    ) {
        self.attemptID = attemptID
        self.newAttemptID = newAttemptID
        self.planVersion = planVersion
        self.currentGenerations = currentGenerations
        self.at = at
        self.authorization = authorization
    }
}

/// Data receipt proving an owner committed the operation outcome; it is not a persistence adapter.
public struct OperationCommitReceipt: Hashable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let planVersion: OperationPlanVersion
    public let observedEffectIDs: Set<EffectID>
    public let outcomeDigest: SHA256Digest
    public let committedAt: Date

    public init(
        operationID: OperationID,
        attemptID: AttemptID,
        planVersion: OperationPlanVersion,
        observedEffectIDs: Set<EffectID>,
        outcomeDigest: SHA256Digest,
        committedAt: Date
    ) {
        self.operationID = operationID
        self.attemptID = attemptID
        self.planVersion = planVersion
        self.observedEffectIDs = observedEffectIDs
        self.outcomeDigest = outcomeDigest
        self.committedAt = committedAt
    }
}

public enum OperationTransitionEvidence: Hashable, Sendable {
    case planAdmitted(OperationPlanAdmissionEvidence)
    case invalidPlan(Failure)
    case cancelledBeforeStart
    case prerequisiteUnavailable(OperationPrerequisite)
    case readiness(OperationReadinessEvidence)
    case planInvalidated(Failure)
    case prerequisiteResolved(OperationPrerequisiteResolutionEvidence)
    case prerequisiteRejected(Failure)
    case deadlineExceeded(at: MonotonicInstant)
    case safeBoundary(
        prerequisite: OperationPrerequisite,
        currentGenerations: ContextGenerations,
        at: MonotonicInstant,
        pendingCallCount: UInt64
    )
    case cancellationRequested
    case callsDrained
    case knownFailure(Failure)
    case committed(OperationCommitReceipt, at: MonotonicInstant)
    case processRestarted
    case localCheckpointResumable(OperationResumeEvidence)
    case cancelledWithoutExternalEffects
    case irrecoverableInputLost(Failure)
    case uncertainOutcome(OperationRecoveryReason)
    case beginObserveOnlyReconciliation
    case recoveryResolvedForNewAttempt(OperationRecoveryResumeEvidence)
    case recoveryCancelled
    case reconciliationIncomplete(OperationRecoveryReason)
}

public enum OperationEventPayload: Hashable, Sendable {
    case transition(to: OperationState, evidence: OperationTransitionEvidence)
    case phaseUpdated(OperationPhase)
    case progressUpdated(OperationProgress)
    case effectIntended(OperationEffectIntent, at: MonotonicInstant)
    case effectSubmitted(effectID: EffectID, attemptID: AttemptID, at: MonotonicInstant)
    case effectAcknowledged(EffectReceipt, attemptID: AttemptID)
    case effectObserved(Observation, attemptID: AttemptID)
    case effectMarkedUnknown(effectID: EffectID, attemptID: AttemptID)
    case effectCompensated(Observation, attemptID: AttemptID)
}

/// Every event is compare-and-swap bound to the snapshot revision that produced it.
public struct OperationEvent: Hashable, Sendable {
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let expectedRevision: EventSequence
    public let payload: OperationEventPayload

    public init(
        operationID: OperationID,
        attemptID: AttemptID,
        expectedRevision: EventSequence,
        payload: OperationEventPayload
    ) {
        self.operationID = operationID
        self.attemptID = attemptID
        self.expectedRevision = expectedRevision
        self.payload = payload
    }
}

public enum OperationExecutionMode: String, Hashable, Sendable {
    case normal
    case observationOnly
}

/// Immutable snapshot consumed and produced by the pure reducer.
public struct OperationSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "OperationSnapshot(state: \(state.rawValue), revision: \(revision.rawValue))" }
    public var debugDescription: String { description }

    public let plan: OperationPlan
    public let attemptID: AttemptID
    public let revision: EventSequence
    public let state: OperationState
    public let phase: OperationPhase?
    public let progress: OperationProgress
    public let effects: [OperationEffect]
    public let cancellationRequested: Bool
    public let failure: Failure?
    public let completion: OperationCommitReceipt?
    public let waitingPrerequisite: OperationPrerequisite?
    public let recoveryReason: OperationRecoveryReason?
    public let executionMode: OperationExecutionMode
    public let retryOf: OperationID?

    public var operationID: OperationID { plan.operationID }
    public var scope: Scope { plan.context.scope }
    public var generations: ContextGenerations { plan.context.generations }
    public var hasUnresolvedEffects: Bool { effects.contains(where: \.isUnresolved) }

    /// Aggregate outcome is distinct from effect lifecycle, phase, and progress.
    public var effectCertainty: EffectCertainty? {
        guard !effects.isEmpty else {
            return cancellationRequested && state == .cancelled ? .cancelled : nil
        }

        let issued = effects.filter { $0.status != .intended }
        guard !issued.isEmpty else {
            return cancellationRequested && state == .cancelled ? .cancelled : nil
        }
        if issued.contains(where: { $0.status == .submitted || $0.status == .unknown || $0.certainty == .unknown }) {
            return .unknown
        }
        if issued.contains(where: { $0.certainty == .partial }) {
            return .partial
        }
        if issued.contains(where: { $0.certainty == .unavailable }) {
            return .unavailable
        }
        if issued.allSatisfy({ $0.certainty == .cancelled }) {
            return .cancelled
        }
        if issued.contains(where: { $0.certainty == nil }) {
            return .partial
        }
        if issued.contains(where: { $0.certainty == .cancelled }) {
            return .partial
        }
        return .confirmed
    }

    public init(plan: OperationPlan, attemptID: AttemptID) throws {
        self.init(
            plan: plan,
            attemptID: attemptID,
            revision: EventSequence(rawValue: 0),
            state: .created,
            phase: nil,
            progress: try OperationProgress(
                completedUnits: 0,
                totalUnits: nil,
                sequence: EventSequence(rawValue: 0)
            ),
            effects: [],
            cancellationRequested: false,
            failure: nil,
            completion: nil,
            waitingPrerequisite: nil,
            recoveryReason: nil,
            executionMode: .normal,
            retryOf: nil
        )
    }

    /// Restores a complete current snapshot from its typed persisted fields. This is not an
    /// event-log replay and does not authorize resuming effects; the persistence adapter must
    /// require fresh owner evidence before any post-restart execution.
    public init(
        restoring plan: OperationPlan,
        attemptID: AttemptID,
        revision: EventSequence,
        state: OperationState,
        phase: OperationPhase?,
        progress: OperationProgress,
        effects: [OperationEffect],
        cancellationRequested: Bool,
        failure: Failure?,
        completion: OperationCommitReceipt?,
        waitingPrerequisite: OperationPrerequisite?,
        recoveryReason: OperationRecoveryReason?,
        executionMode: OperationExecutionMode,
        retryOf: OperationID?
    ) throws {
        self.init(
            plan: plan,
            attemptID: attemptID,
            revision: revision,
            state: state,
            phase: phase,
            progress: progress,
            effects: effects,
            cancellationRequested: cancellationRequested,
            failure: failure,
            completion: completion,
            waitingPrerequisite: waitingPrerequisite,
            recoveryReason: recoveryReason,
            executionMode: executionMode,
            retryOf: retryOf
        )
        guard isValidRestoration else {
            throw OperationSnapshotRestorationError.invalidSnapshot
        }
    }

    init(
        plan: OperationPlan,
        attemptID: AttemptID,
        revision: EventSequence,
        state: OperationState,
        phase: OperationPhase?,
        progress: OperationProgress,
        effects: [OperationEffect],
        cancellationRequested: Bool,
        failure: Failure?,
        completion: OperationCommitReceipt?,
        waitingPrerequisite: OperationPrerequisite?,
        recoveryReason: OperationRecoveryReason?,
        executionMode: OperationExecutionMode,
        retryOf: OperationID?
    ) {
        self.plan = plan
        self.attemptID = attemptID
        self.revision = revision
        self.state = state
        self.phase = phase
        self.progress = progress
        self.effects = effects
        self.cancellationRequested = cancellationRequested
        self.failure = failure
        self.completion = completion
        self.waitingPrerequisite = waitingPrerequisite
        self.recoveryReason = recoveryReason
        self.executionMode = executionMode
        self.retryOf = retryOf
    }

    var effectsForCommit: [OperationEffect] {
        effects.filter { $0.intent.attemptID == attemptID || ($0.status != .intended && $0.status != .compensated) }
    }

    private var isValidRestoration: Bool {
        guard progress.sequence.rawValue <= revision.rawValue,
              Set(effects.map { $0.intent.effectID }).count == effects.count,
              effects.allSatisfy({ effect in
                  let intent = effect.intent
                  return intent.operationID == operationID
                      && (intent.attemptID == attemptID
                          || (!effect.isUnresolved && effect.certainty != .unknown && effect.certainty != .partial))
                      && intent.planVersion == plan.version
                      && intent.scope == scope
                      && intent.generations == generations
                      && intent.deadline.instant <= plan.deadline.instant
              }),
              !cancellationRequested
                || state == .cancelling || state == .interrupted || state == .recoveryRequired
                    || state.isTerminal || state == .queued,
              (state == .waitingPrerequisites) == (waitingPrerequisite != nil),
              (state == .succeeded) == (completion != nil),
              (state == .failed) == (failure != nil),
              executionMode != .observationOnly
                || (recoveryReason != nil
                    && ((state == .running && phase == .observing)
                        || (state == .cancelling && (phase == .observing || phase == .cleaning)))),
              state != .recoveryRequired || recoveryReason != nil else { return false }

        if let failure {
            guard (failure.operationID == nil || failure.operationID == operationID),
                  (failure.attemptID == nil || failure.attemptID == attemptID),
                  (failure.scope == nil || failure.scope == scope) else { return false }
            let hasIssuedEffect = effects.contains { $0.status != .intended }
            if hasIssuedEffect {
                guard failure.effectCertainty == effectCertainty else { return false }
            } else if failure.effectCertainty != .unavailable && failure.effectCertainty != .cancelled {
                return false
            }
        }

        if let recoveryReason {
            let valid: Bool
            // The recorded reason explains entry into recovery. Exact independent evidence
            // can settle the effect before the next owner transition is committed.
            switch recoveryReason {
            case .effectOutcomeUnknown:
                valid = effects.contains { $0.status != .intended }
            case .partialEffect:
                valid = effects.contains { $0.certainty == .partial || $0.status == .observed || $0.status == .compensated }
            case .commitOutcomeUnknown:
                valid = !hasUnresolvedEffects && completion == nil
            case .restoreStateUncertain:
                valid = !effects.isEmpty
            }
            guard valid else { return false }
        }

        if state == .interrupted {
            guard !hasUnresolvedEffects,
                  !effects.contains(where: { $0.certainty == .unknown || $0.certainty == .partial }) else {
                return false
            }
        }

        if state == .succeeded, let completion {
            let committedEffects = effectsForCommit
            let observedEffectIDs = Set(committedEffects.filter { $0.status == .observed }.map { $0.intent.effectID })
            guard completion.operationID == operationID,
                  completion.attemptID == attemptID,
                  completion.planVersion == plan.version,
                  completion.observedEffectIDs == observedEffectIDs,
                  committedEffects.allSatisfy({ effect in
                      !effect.isUnresolved && effect.certainty == .confirmed
                          && (effect.status == .observed
                              || (effect.status == .acknowledged && !effect.intent.requiresObservation))
                  }) else { return false }
        }
        return true
    }
}

public enum OperationSnapshotRestorationError: Error, Equatable, Sendable {
    case invalidSnapshot
}
