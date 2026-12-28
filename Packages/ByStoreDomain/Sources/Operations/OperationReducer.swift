import Foundation

/// Deterministic, side-effect-free evaluator for operation events.
///
/// The reducer describes facts and legal next state only. Effect execution, locks,
/// journaling, persistence and crash discovery remain owned by workflow/infrastructure ports.
public struct OperationReducer: Sendable {
    public init() {}

    public func reduce(
        _ snapshot: OperationSnapshot,
        _ event: OperationEvent
    ) throws -> OperationSnapshot {
        guard event.operationID == snapshot.operationID,
              event.attemptID == snapshot.attemptID else {
            throw rejection(snapshot, code: .staleGeneration)
        }
        guard event.expectedRevision == snapshot.revision else {
            throw rejection(snapshot, code: .staleGeneration)
        }

        var draft = OperationDraft(snapshot)
        switch event.payload {
        case .transition(let target, let evidence):
            try applyTransition(to: target, evidence: evidence, draft: &draft)
        case .phaseUpdated(let phase):
            try updatePhase(phase, draft: &draft)
        case .progressUpdated(let progress):
            try updateProgress(progress, draft: &draft)
        case .effectIntended(let intent, let at):
            try addEffectIntent(intent, at: at, draft: &draft)
        case .effectSubmitted(let effectID, let attemptID, let at):
            try markSubmitted(effectID, attemptID: attemptID, at: at, draft: &draft)
        case .effectAcknowledged(let receipt, let attemptID):
            try acknowledge(receipt, attemptID: attemptID, draft: &draft)
        case .effectObserved(let observation, let attemptID):
            try observe(observation, attemptID: attemptID, compensated: false, draft: &draft)
        case .effectMarkedUnknown(let effectID, let attemptID):
            try markUnknown(effectID, attemptID: attemptID, draft: &draft)
        case .effectCompensated(let observation, let attemptID):
            try observe(observation, attemptID: attemptID, compensated: true, draft: &draft)
        }

        do {
            draft.revision = try snapshot.revision.successor()
        } catch {
            throw rejection(snapshot, code: .invariantViolation)
        }
        return draft.snapshot
    }

    /// Starts a terminal retry as a linked, new operation. The caller supplies a newly
    /// frozen plan and attempt; this method never mutates or reopens the terminal snapshot.
    public func makeRetry(
        of previous: OperationSnapshot,
        using plan: OperationPlan,
        attemptID: AttemptID
    ) throws -> OperationSnapshot {
        guard previous.state == .failed || previous.state == .cancelled,
              !previous.hasUnresolvedEffects,
              previous.effectCertainty != .partial,
              previous.effectCertainty != .unknown,
              plan.operationID != previous.operationID,
              attemptID != previous.attemptID,
              plan.requestID != previous.plan.requestID,
              plan.kind == previous.plan.kind,
              plan.version == previous.plan.version,
              plan.context.scope == previous.plan.context.scope,
              plan.context.planDigests == previous.plan.context.planDigests else {
            throw rejection(previous, code: .invariantViolation)
        }

        return OperationSnapshot(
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
            retryOf: previous.operationID
        )
    }
}

private struct OperationDraft {
    let plan: OperationPlan
    var attemptID: AttemptID
    var revision: EventSequence
    var state: OperationState
    var phase: OperationPhase?
    var progress: OperationProgress
    var effects: [OperationEffect]
    var cancellationRequested: Bool
    var failure: Failure?
    var completion: OperationCommitReceipt?
    var waitingPrerequisite: OperationPrerequisite?
    var recoveryReason: OperationRecoveryReason?
    var executionMode: OperationExecutionMode
    let retryOf: OperationID?

    init(_ snapshot: OperationSnapshot) {
        plan = snapshot.plan
        attemptID = snapshot.attemptID
        revision = snapshot.revision
        state = snapshot.state
        phase = snapshot.phase
        progress = snapshot.progress
        effects = snapshot.effects
        cancellationRequested = snapshot.cancellationRequested
        failure = snapshot.failure
        completion = snapshot.completion
        waitingPrerequisite = snapshot.waitingPrerequisite
        recoveryReason = snapshot.recoveryReason
        executionMode = snapshot.executionMode
        retryOf = snapshot.retryOf
    }

    var snapshot: OperationSnapshot {
        OperationSnapshot(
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
    }

    var operationID: OperationID { plan.operationID }
    var scope: Scope { plan.context.scope }
    var generations: ContextGenerations { plan.context.generations }
    var hasUnresolvedEffects: Bool { effects.contains(where: \.isUnresolved) }

}

private extension OperationReducer {
    func applyTransition(
        to target: OperationState,
        evidence: OperationTransitionEvidence,
        draft: inout OperationDraft
    ) throws {
        let source = draft.state
        guard source.legalSuccessors.contains(target) else {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }

        switch (source, target, evidence) {
        case (.created, .queued, .planAdmitted(let admission)):
            guard admission.requestID == draft.plan.requestID,
                  admission.version == draft.plan.version,
                  admission.disposition == .accepted else {
                throw rejection(draft.snapshot, code: .invalidInput)
            }
            try validateGenerationAndDeadline(draft.generations, at: admission.at, draft: draft)
            draft.state = .queued
            draft.failure = nil

        case (.created, .failed, .invalidPlan(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)

        case (.created, .cancelled, .cancelledBeforeStart):
            draft.state = .cancelled
            draft.cancellationRequested = true

        case (.queued, .waitingPrerequisites, .prerequisiteUnavailable(let prerequisite)):
            draft.state = .waitingPrerequisites
            draft.waitingPrerequisite = prerequisite

        case (.queued, .running, .readiness(let readiness)):
            try validateGuardResult(readiness.dependencies, draft: draft)
            try validateGuardResult(readiness.conflictLock, draft: draft)
            try validateGuardResult(readiness.preconditions, draft: draft)
            try validateGenerationAndDeadline(
                readiness.currentGenerations,
                at: readiness.at,
                draft: draft
            )
            guard draft.executionMode == .normal else {
                throw rejection(draft.snapshot, code: .invariantViolation)
            }
            draft.state = .running
            draft.waitingPrerequisite = nil
            draft.phase = .acquired

        case (.queued, .cancelled, .cancellationRequested),
             (.queued, .cancelled, .cancelledBeforeStart),
             (.waitingPrerequisites, .cancelled, .cancellationRequested),
             (.waitingPrerequisites, .cancelled, .cancelledBeforeStart):
            // A previous safe wait may have retained confirmed effects. Cancelling leaves
            // that ledger intact and still requires all effects to be settled.
            guard !draft.hasUnresolvedEffects, !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .cancelled
            draft.cancellationRequested = true
            draft.waitingPrerequisite = nil

        case (.queued, .failed, .planInvalidated(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            guard !draft.hasUnresolvedEffects else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)

        case (.waitingPrerequisites, .queued, .prerequisiteResolved(let resolution)):
            guard let prerequisite = draft.waitingPrerequisite else {
                throw rejection(draft.snapshot, code: .invariantViolation)
            }
            try validateGenerationAndDeadline(
                resolution.currentGenerations,
                at: resolution.at,
                draft: draft
            )
            try validatePrerequisiteResolution(prerequisite, resolution: resolution, draft: draft)
            draft.state = .queued
            draft.waitingPrerequisite = nil

        case (.waitingPrerequisites, .failed, .prerequisiteRejected(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)
            draft.waitingPrerequisite = nil

        case (.waitingPrerequisites, .failed, .deadlineExceeded(let at)):
            try validateDeadlineExceeded(at, draft: draft)
            draft.state = .failed
            draft.failure = rejection(draft.snapshot, code: .deadlineExceeded, phase: .awaitingDecision)
            draft.waitingPrerequisite = nil

        case (
            .running,
            .waitingPrerequisites,
            .safeBoundary(let prerequisite, let currentGenerations, let at, let pendingCallCount)
        ):
            try validateGenerationAndDeadline(currentGenerations, at: at, draft: draft)
            guard draft.executionMode == .normal,
                  !draft.cancellationRequested,
                  pendingCallCount == 0,
                  !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .waitingPrerequisites
            draft.waitingPrerequisite = prerequisite

        case (.running, .cancelling, .cancellationRequested):
            draft.state = .cancelling
            draft.cancellationRequested = true

        case (.running, .failed, .knownFailure(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            guard !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)

        case (.running, .failed, .deadlineExceeded(let at)):
            try validateDeadlineExceeded(at, draft: draft)
            guard !draft.hasUnresolvedEffects else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = rejection(
                draft.snapshot,
                code: .deadlineExceeded,
                phase: failurePhase(for: draft.phase)
            )

        case (.running, .succeeded, .committed(let receipt, let at)),
             (.cancelling, .succeeded, .committed(let receipt, let at)),
             (.recoveryRequired, .succeeded, .committed(let receipt, let at)):
            try validateCommit(
                receipt,
                at: at,
                allowExpiredDeadline: source == .recoveryRequired
                    || (source == .running && draft.executionMode == .observationOnly),
                draft: draft
            )
            draft.state = .succeeded
            draft.completion = receipt
            draft.failure = nil
            draft.recoveryReason = nil

        case (.running, .interrupted, .processRestarted),
             (.cancelling, .interrupted, .processRestarted):
            guard !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .interrupted

        case (.running, .recoveryRequired, .uncertainOutcome(let reason)),
             (.cancelling, .recoveryRequired, .uncertainOutcome(let reason)),
             (.interrupted, .recoveryRequired, .uncertainOutcome(let reason)):
            try validateRecoveryReason(reason, draft: draft)
            draft.state = .recoveryRequired
            draft.recoveryReason = reason
            draft.executionMode = .normal

        case (.cancelling, .cancelled, .callsDrained):
            guard draft.cancellationRequested,
                  !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .cancelled
            draft.failure = nil

        case (.cancelling, .failed, .knownFailure(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            guard !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)

        case (.interrupted, .queued, .localCheckpointResumable(let evidence)):
            let reconciledEffectIDs = Set(
                draft.effects.filter { $0.status != .intended }.map { $0.intent.effectID }
            )
            guard evidence.attemptID == draft.attemptID,
                  evidence.planVersion == draft.plan.version,
                  evidence.currentGenerations == draft.generations,
                  !draft.plan.deadline.isExpired(at: evidence.at),
                  !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft),
                  evidence.reconciledEffectIDs == reconciledEffectIDs else {
                throw rejection(draft.snapshot, code: .staleGeneration)
            }
            draft.state = .queued
            draft.executionMode = .normal
            draft.failure = nil

        case (.interrupted, .cancelled, .cancelledWithoutExternalEffects):
            guard draft.effects.allSatisfy({ $0.status == .intended }) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .cancelled
            draft.cancellationRequested = true

        case (.interrupted, .failed, .irrecoverableInputLost(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: false)
            guard !draft.hasUnresolvedEffects,
                  draft.effects.allSatisfy({ $0.status == .intended || $0.status == .observed || $0.status == .compensated }) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)

        case (.recoveryRequired, .running, .beginObserveOnlyReconciliation):
            guard draft.recoveryReason != nil else {
                throw rejection(draft.snapshot, code: .invariantViolation)
            }
            draft.state = .running
            draft.executionMode = .observationOnly
            draft.phase = .observing

        case (.recoveryRequired, .queued, .recoveryResolvedForNewAttempt(let evidence)):
            guard evidence.attemptID == draft.attemptID,
                  evidence.newAttemptID != draft.attemptID,
                  evidence.planVersion == draft.plan.version,
                  evidence.currentGenerations == draft.generations,
                  !draft.plan.deadline.isExpired(at: evidence.at),
                  !draft.hasUnresolvedEffects,
                  !hasUncertainOrPartialEffects(draft),
                  evidence.authorization == .startNewAttempt else {
                throw rejection(draft.snapshot, code: .staleGeneration)
            }
            draft.state = .queued
            draft.attemptID = evidence.newAttemptID
            draft.phase = nil
            draft.progress = try resetProgress(draft.progress, for: draft.snapshot)
            draft.cancellationRequested = false
            draft.failure = nil
            draft.completion = nil
            draft.waitingPrerequisite = nil
            draft.recoveryReason = nil
            draft.executionMode = .normal

        case (.recoveryRequired, .failed, .knownFailure(let failure)):
            try validateFailure(failure, for: draft, allowingPartial: true)
            guard draft.recoveryReason != nil,
                  !draft.hasUnresolvedEffects,
                  !draft.effects.contains(where: { $0.certainty == .unknown }) else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .failed
            draft.failure = boundFailure(failure, draft: draft)
            draft.executionMode = .normal

        case (.recoveryRequired, .cancelled, .recoveryCancelled):
            guard draft.recoveryReason != nil,
                  !draft.hasUnresolvedEffects else {
                throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
            }
            draft.state = .cancelled
            draft.cancellationRequested = true
            draft.executionMode = .normal

        default:
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        if draft.state.isTerminal { draft.recoveryReason = nil }
        if draft.state != .running && draft.state != .cancelling { draft.executionMode = .normal }
    }

    func updatePhase(_ phase: OperationPhase, draft: inout OperationDraft) throws {
        switch draft.state {
        case .running where draft.executionMode == .normal:
            break
        case .cancelling where phase == .cleaning:
            break
        case .running where draft.executionMode == .observationOnly && phase == .observing:
            break
        default:
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        draft.phase = phase
    }

    func updateProgress(_ progress: OperationProgress, draft: inout OperationDraft) throws {
        guard draft.state == .running,
              draft.executionMode == .normal,
              progress.sequence.rawValue > draft.progress.sequence.rawValue,
              progress.completedUnits >= draft.progress.completedUnits,
              totalDidNotShrink(from: draft.progress.totalUnits, to: progress.totalUnits) else {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        draft.progress = progress
    }

    func addEffectIntent(
        _ intent: OperationEffectIntent,
        at: MonotonicInstant,
        draft: inout OperationDraft
    ) throws {
        guard draft.state == .running,
              draft.executionMode == .normal,
              !draft.cancellationRequested,
              !draft.plan.deadline.isExpired(at: at),
              !intent.deadline.isExpired(at: at),
              intent.deadline.instant <= draft.plan.deadline.instant,
              intent.operationID == draft.operationID,
              intent.attemptID == draft.attemptID,
              intent.planVersion == draft.plan.version,
              intent.scope == draft.scope,
              intent.generations == draft.generations,
              !draft.effects.contains(where: { $0.intent.effectID == intent.effectID }) else {
            throw rejection(draft.snapshot, code: .invalidInput)
        }
        draft.effects.append(OperationEffect(intent: intent))
    }

    func markSubmitted(
        _ effectID: EffectID,
        attemptID: AttemptID,
        at: MonotonicInstant,
        draft: inout OperationDraft
    ) throws {
        guard draft.executionMode == .normal, draft.state == .running || draft.state == .cancelling,
              attemptID == draft.attemptID,
              let index = effectIndex(effectID, attemptID: attemptID, in: draft.effects),
              draft.effects[index].status == .intended else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let effect = draft.effects[index]
        draft.effects[index] = OperationEffect(
            intent: effect.intent,
            status: .submitted,
            certainty: .unknown,
            receipt: nil,
            observation: nil
        )
        // `at` is captured by the event producer for audit/replay; a factual send record
        // remains admissible even if delivery to the reducer arrives after the deadline.
        _ = at
    }

    func acknowledge(
        _ receipt: EffectReceipt,
        attemptID: AttemptID,
        draft: inout OperationDraft
    ) throws {
        guard stateAcceptsEffectEvidence(draft),
              attemptID == draft.attemptID,
              receipt.operationID == draft.operationID,
              let index = effectIndex(receipt.effectID, attemptID: attemptID, in: draft.effects) else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let effect = draft.effects[index]
        guard effect.status == .submitted || effect.status == .unknown,
              receipt.scope == effect.intent.scope,
              receipt.generations == effect.intent.generations,
              receipt.subjectIDs == effect.intent.subjectIDs,
              receipt.certainty != .unknown else {
            throw rejection(draft.snapshot, code: .invalidInput)
        }
        draft.effects[index] = OperationEffect(
            intent: effect.intent,
            status: .acknowledged,
            certainty: receipt.certainty,
            receipt: receipt,
            observation: nil
        )
    }

    func observe(
        _ observation: Observation,
        attemptID: AttemptID,
        compensated: Bool,
        draft: inout OperationDraft
    ) throws {
        guard stateAcceptsEffectEvidence(draft),
              attemptID == draft.attemptID,
              observation.operationID == draft.operationID,
              let effectID = observation.effectID,
              let index = effectIndex(effectID, attemptID: attemptID, in: draft.effects) else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let effect = draft.effects[index]
        if let service = effect.receipt?.serviceGeneration, observation.serviceGeneration != service {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let priorStatusAllowsObservation = effect.status == .submitted
            || effect.status == .unknown
            || effect.status == .acknowledged
            || (effect.status == .observed && effect.certainty == .partial)
        guard priorStatusAllowsObservation,
              observation.scope == effect.intent.scope,
              observation.generations == effect.intent.generations,
              observation.subjectIDs == effect.intent.subjectIDs,
              isIndependent(observation.evidence.level) else {
            throw rejection(draft.snapshot, code: .invalidInput)
        }

        let certainty: EffectCertainty
        if compensated {
            guard let prior = effect.intent.priorDigest,
                  observation.evidence.expectedDigest == prior,
                  observation.evidence.actualDigest == prior else {
                throw rejection(draft.snapshot, code: .integrityFailure)
            }
            certainty = .confirmed
        } else if let expected = effect.intent.desiredDigest {
            guard observation.evidence.expectedDigest == expected,
                  let actual = observation.evidence.actualDigest else {
                throw rejection(draft.snapshot, code: .integrityFailure)
            }
            certainty = actual == expected ? .confirmed : .partial
        } else {
            certainty = .confirmed
        }

        draft.effects[index] = OperationEffect(
            intent: effect.intent,
            status: compensated ? .compensated : .observed,
            certainty: certainty,
            receipt: effect.receipt,
            observation: observation
        )
    }

    func markUnknown(
        _ effectID: EffectID,
        attemptID: AttemptID,
        draft: inout OperationDraft
    ) throws {
        guard stateAcceptsEffectEvidence(draft),
              attemptID == draft.attemptID,
              let index = effectIndex(effectID, attemptID: attemptID, in: draft.effects) else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let effect = draft.effects[index]
        guard effect.status == .intended || effect.status == .submitted || effect.status == .acknowledged else {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        draft.effects[index] = OperationEffect(
            intent: effect.intent,
            status: .unknown,
            certainty: .unknown,
            receipt: effect.receipt,
            observation: nil
        )
    }

    func validatePrerequisiteResolution(
        _ prerequisite: OperationPrerequisite,
        resolution: OperationPrerequisiteResolutionEvidence,
        draft: OperationDraft
    ) throws {
        guard case .foregroundInteraction(let request) = prerequisite else {
            guard resolution.answer == nil, resolution.decisionContext == nil else {
                throw rejection(draft.snapshot, code: .invalidInput)
            }
            return
        }
        guard let answer = resolution.answer,
              let context = resolution.decisionContext,
              context.operationID == draft.operationID,
              context.attemptID == draft.attemptID,
              context.generations == draft.generations else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        do {
            let choice = try request.validate(answer, in: context, at: resolution.at)
            guard choice == .approve
                    || choice == .continueOperation
                    || choice == .retry
                    || choice == .chooseSupportedAlternative else {
                throw rejection(draft.snapshot, code: .userRejected)
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
    }

    func validateGenerationAndDeadline(
        _ generations: ContextGenerations,
        at: MonotonicInstant,
        draft: OperationDraft
    ) throws {
        guard generations == draft.generations else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        guard !draft.plan.deadline.isExpired(at: at) else {
            throw rejection(draft.snapshot, code: .deadlineExceeded)
        }
    }

    func validateGuardResult(_ result: OperationGuardResult, draft: OperationDraft) throws {
        switch result {
        case .satisfied:
            return
        case .unavailable:
            throw rejection(draft.snapshot, code: .unavailable)
        case .rejected(let failure):
            try validateFailure(failure, for: draft, allowingPartial: false)
            throw boundFailure(failure, draft: draft)
        }
    }

    func validateDeadlineExceeded(_ at: MonotonicInstant, draft: OperationDraft) throws {
        guard !draft.hasUnresolvedEffects else {
            throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
        }
        guard !hasUncertainOrPartialEffects(draft) else {
            throw rejection(draft.snapshot, code: .partialEffect, certainty: .partial)
        }
        guard draft.plan.deadline.isExpired(at: at) else {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
    }

    func validateCommit(
        _ receipt: OperationCommitReceipt,
        at: MonotonicInstant,
        allowExpiredDeadline: Bool,
        draft: OperationDraft
    ) throws {
        guard (allowExpiredDeadline || !draft.plan.deadline.isExpired(at: at)),
              receipt.operationID == draft.operationID,
              receipt.attemptID == draft.attemptID,
              receipt.planVersion == draft.plan.version else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        guard !draft.hasUnresolvedEffects else {
            throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
        }

        let allEffects = draft.snapshot.effectsForCommit
        let requiredObserved = Set(allEffects.filter { $0.status == .observed }.map { $0.intent.effectID })
        guard receipt.observedEffectIDs == requiredObserved,
              allEffects.allSatisfy({ effect in
                  guard !effect.isUnresolved else { return false }
                  switch effect.status {
                  case .acknowledged:
                      return !effect.intent.requiresObservation && effect.certainty == .confirmed
                  case .observed:
                      return effect.certainty == .confirmed
                  case .intended, .submitted, .unknown, .compensated:
                      return false
                  }
              }) else {
            throw rejection(draft.snapshot, code: .unknownOutcome, certainty: .unknown)
        }
    }

    func validateRecoveryReason(_ reason: OperationRecoveryReason, draft: OperationDraft) throws {
        let valid: Bool
        switch reason {
        case .effectOutcomeUnknown:
            valid = draft.hasUnresolvedEffects
        case .partialEffect:
            valid = draft.effects.contains(where: { $0.certainty == .partial })
        case .commitOutcomeUnknown:
            valid = !draft.hasUnresolvedEffects && draft.completion == nil
        case .restoreStateUncertain:
            valid = !draft.effects.isEmpty
        }
        guard valid else {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
    }

    func validateFailure(
        _ failure: Failure,
        for draft: OperationDraft,
        allowingPartial: Bool
    ) throws {
        guard failure.operationID == nil || failure.operationID == draft.operationID,
              failure.attemptID == nil || failure.attemptID == draft.attemptID,
              failure.scope == nil || failure.scope == draft.scope else {
            throw rejection(draft.snapshot, code: .staleGeneration)
        }
        let hasIssuedEffect = draft.effects.contains { $0.status != .intended }
        if hasIssuedEffect {
            guard failure.effectCertainty == draft.snapshot.effectCertainty else {
                throw rejection(draft.snapshot, code: .invariantViolation)
            }
        } else if failure.effectCertainty != .unavailable && failure.effectCertainty != .cancelled {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        if failure.code == .unknownOutcome && failure.effectCertainty != .unknown {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        if failure.code == .partialEffect && failure.effectCertainty != .partial {
            throw rejection(draft.snapshot, code: .invariantViolation)
        }
        if failure.effectCertainty == .unknown || (!allowingPartial && failure.effectCertainty == .partial) {
            throw rejection(draft.snapshot, code: .unknownOutcome, certainty: failure.effectCertainty)
        }
    }

    func boundFailure(_ failure: Failure, draft: OperationDraft) -> Failure {
        Failure(
            classification: failure.classification,
            operationID: draft.operationID,
            attemptID: draft.attemptID,
            scope: draft.scope,
            backendCode: failure.backendCode
        )
    }

    func hasUncertainOrPartialEffects(_ draft: OperationDraft) -> Bool {
        draft.effects.contains {
            $0.certainty == .unknown || $0.certainty == .partial
        }
    }

    func stateAcceptsEffectEvidence(_ draft: OperationDraft) -> Bool {
        switch draft.state {
        case .running, .cancelling:
            true
        case .recoveryRequired:
            true
        default:
            false
        }
    }

    func effectIndex(
        _ effectID: EffectID,
        attemptID: AttemptID,
        in effects: [OperationEffect]
    ) -> Int? {
        effects.firstIndex {
            $0.intent.effectID == effectID && $0.intent.attemptID == attemptID
        }
    }

    func isIndependent(_ level: EvidenceLevel) -> Bool {
        level == .independentlyObserved || level == .cryptographicallyVerified
    }

    func totalDidNotShrink(from old: UInt64?, to new: UInt64?) -> Bool {
        switch (old, new) {
        case (nil, _):
            true
        case (let old?, let new?):
            new >= old
        case (_?, nil):
            false
        }
    }

    func resetProgress(_ progress: OperationProgress, for snapshot: OperationSnapshot) throws -> OperationProgress {
        do {
            return try OperationProgress(
                completedUnits: 0,
                totalUnits: nil,
                sequence: progress.sequence.successor()
            )
        } catch {
            throw rejection(snapshot, code: .invariantViolation)
        }
    }

    func failurePhase(for phase: OperationPhase?) -> FailurePhase {
        guard let phase else { return .unknown }
        return switch phase {
        case .acquired:
            .acquiring
        case .inspected:
            .inspected
        case .customized:
            .customized
        case .identityResolved:
            .identityResolved
        case .profilesPrepared:
            .profilesPrepared
        case .signed:
            .signed
        case .verified:
            .verified
        case .packaged:
            .packaged
        case .transferring:
            .transferring
        case .submitted:
            .submitted
        case .observing:
            .observing
        case .committing:
            .committing
        case .cleaning:
            .cleaning
        case .backup, .jit:
            .unknown
        }
    }

    func rejection(
        _ snapshot: OperationSnapshot,
        code: FailureCode,
        phase: FailurePhase? = nil,
        certainty: EffectCertainty? = nil
    ) -> Failure {
        let resolvedCertainty = certainty ?? snapshot.effectCertainty ?? (snapshot.hasUnresolvedEffects ? .unknown : .unavailable)
        let classification: FailureClassification
        switch code {
        case .deadlineExceeded:
            classification = FailureClassification(
                domain: .application,
                code: code,
                phase: phase ?? failurePhase(for: snapshot.phase),
                retry: .newAttempt,
                effectCertainty: resolvedCertainty,
                recoveryAction: .startNewAttempt
            )
        case .staleGeneration, .unknownOutcome, .partialEffect:
            classification = FailureClassification(
                domain: .application,
                code: code,
                phase: phase ?? failurePhase(for: snapshot.phase),
                retry: .afterReconciliation,
                effectCertainty: resolvedCertainty,
                recoveryAction: .reconcileEffect
            )
        case .unavailable:
            classification = FailureClassification(
                domain: .application,
                code: code,
                phase: phase ?? failurePhase(for: snapshot.phase),
                retry: .userAction,
                effectCertainty: resolvedCertainty,
                recoveryAction: .chooseSupportedCapability
            )
        case .userRejected:
            classification = FailureClassification(
                domain: .userInteraction,
                code: code,
                phase: phase ?? failurePhase(for: snapshot.phase),
                retry: .never,
                effectCertainty: resolvedCertainty,
                recoveryAction: .none
            )
        default:
            classification = FailureClassification(
                domain: .application,
                code: code,
                phase: phase ?? failurePhase(for: snapshot.phase),
                retry: .never,
                effectCertainty: resolvedCertainty,
                recoveryAction: .none
            )
        }
        return Failure(
            classification: classification,
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            scope: snapshot.scope
        )
    }

    func rejection(
        _ draft: OperationDraft,
        code: FailureCode,
        phase: FailurePhase? = nil,
        certainty: EffectCertainty? = nil
    ) -> Failure {
        rejection(draft.snapshot, code: code, phase: phase, certainty: certainty)
    }

}
