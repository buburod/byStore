import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTOPS0001Tests: XCTestCase {
    private let reducer = OperationReducer()

    func testEveryStatePairMatchesTheAcceptedTransitionGraph() throws {
        let fixture = try Fixture()
        XCTAssertEqual(OperationState.allCases.count, 10)

        for source in OperationState.allCases {
            for target in OperationState.allCases {
                let snapshot = fixture.snapshot(state: source)
                let evidence = fixture.validEvidence(from: source, to: target, snapshot: snapshot)
                let event = OperationEvent(
                    operationID: snapshot.operationID,
                    attemptID: snapshot.attemptID,
                    expectedRevision: snapshot.revision,
                    payload: .transition(to: target, evidence: evidence)
                )
                let isAllowed = source.legalSuccessors.contains(target)

                if isAllowed {
                    let next = try reducer.reduce(snapshot, event)
                    XCTAssertEqual(next.state, target, "Expected \(source) -> \(target)")
                    XCTAssertEqual(next.revision.rawValue, snapshot.revision.rawValue + 1)
                } else {
                    XCTAssertThrowsError(try reducer.reduce(snapshot, event), "Unexpected \(source) -> \(target)") {
                        XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
                    }
                }
            }
        }
    }

    func testEveryAllowedTransitionRejectsAStaleRevision() throws {
        let fixture = try Fixture()

        for source in OperationState.allCases {
            for target in source.legalSuccessors {
                let snapshot = fixture.snapshot(state: source)
                let evidence = fixture.validEvidence(from: source, to: target, snapshot: snapshot)
                let staleEvent = OperationEvent(
                    operationID: snapshot.operationID,
                    attemptID: snapshot.attemptID,
                    expectedRevision: EventSequence(rawValue: snapshot.revision.rawValue + 1),
                    payload: .transition(to: target, evidence: evidence)
                )
                XCTAssertThrowsError(try reducer.reduce(snapshot, staleEvent)) {
                    XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
                }
            }
        }
    }

    func testEveryAllowedTransitionRejectsEvidenceFromTheWrongTransition() throws {
        let fixture = try Fixture()
        let wrongAdmission = OperationPlanAdmissionEvidence(
            requestID: Fixture.requestID(88),
            version: fixture.defaultPlan.version,
            disposition: .accepted,
            at: fixture.now
        )

        for source in OperationState.allCases {
            for target in source.legalSuccessors {
                let snapshot = fixture.snapshot(state: source)
                let event = fixture.event(
                    snapshot,
                    .transition(to: target, evidence: .planAdmitted(wrongAdmission))
                )
                XCTAssertThrowsError(try reducer.reduce(snapshot, event), "Expected guard rejection for \(source) -> \(target)")
            }
        }
    }

    func testEqualInputsProduceEqualOutputsAndDuplicateEventsAreRejected() throws {
        let fixture = try Fixture()
        let snapshot = fixture.snapshot(state: .created)
        let event = fixture.event(
            snapshot,
            .transition(
                to: .queued,
                evidence: .planAdmitted(fixture.admission(for: snapshot))
            )
        )

        let first = try reducer.reduce(snapshot, event)
        let replay = try reducer.reduce(snapshot, event)
        XCTAssertEqual(first, replay)

        XCTAssertThrowsError(try reducer.reduce(first, event)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongOperation = OperationEvent(
            operationID: Fixture.operationID(77),
            attemptID: snapshot.attemptID,
            expectedRevision: snapshot.revision,
            payload: event.payload
        )
        XCTAssertThrowsError(try reducer.reduce(snapshot, wrongOperation)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let wrongAttempt = OperationEvent(
            operationID: snapshot.operationID,
            attemptID: Fixture.attemptID(77),
            expectedRevision: snapshot.revision,
            payload: event.payload
        )
        XCTAssertThrowsError(try reducer.reduce(snapshot, wrongAttempt)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testAdmissionReadinessAndPrerequisiteGuardsRejectConflictExpiryAndStaleGeneration() throws {
        let fixture = try Fixture()
        let created = fixture.snapshot(state: .created)
        let conflictingAdmission = OperationPlanAdmissionEvidence(
            requestID: Fixture.requestID(77),
            version: created.plan.version,
            disposition: .accepted,
            at: fixture.now
        )
        XCTAssertThrowsError(
            try reducer.reduce(created, fixture.event(created, .transition(to: .queued, evidence: .planAdmitted(conflictingAdmission))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let admitted = try fixture.enqueue(created)
        let unavailableReadiness = fixture.readiness(
            for: admitted,
            dependencies: .unavailable
        )
        XCTAssertThrowsError(
            try reducer.reduce(admitted, fixture.event(admitted, .transition(to: .running, evidence: .readiness(unavailableReadiness))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }

        let staleReadiness = fixture.readiness(
            for: admitted,
            currentGenerations: ContextGenerations(device: DeviceGeneration(rawValue: 9))
        )
        XCTAssertThrowsError(
            try reducer.reduce(admitted, fixture.event(admitted, .transition(to: .running, evidence: .readiness(staleReadiness))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let expiredReadiness = fixture.readiness(for: admitted, at: fixture.expiredAt)
        XCTAssertThrowsError(
            try reducer.reduce(admitted, fixture.event(admitted, .transition(to: .running, evidence: .readiness(expiredReadiness))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testDecisionPrerequisiteRequiresLiveAttemptBoundApproval() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let request = try DecisionRequest(
            id: Fixture.decisionID(1),
            operationID: running.operationID,
            attemptID: running.attemptID,
            generations: running.generations,
            deadline: MonotonicDeadline(instant: fixture.deadline),
            choices: [.approve, .cancelOperation]
        )
        let waiting = fixture.snapshot(
            state: .waitingPrerequisites,
            waitingPrerequisite: .foregroundInteraction(request)
        )
        let wrongAttempt = DecisionAnswer(
            requestID: request.id,
            operationID: running.operationID,
            attemptID: Fixture.attemptID(90),
            generations: running.generations,
            choice: .approve
        )
        let badResolution = OperationPrerequisiteResolutionEvidence(
            currentGenerations: running.generations,
            at: fixture.now,
            answer: wrongAttempt,
            decisionContext: DecisionValidationContext(
                operationID: running.operationID,
                attemptID: running.attemptID,
                generations: running.generations
            )
        )
        XCTAssertThrowsError(
            try reducer.reduce(waiting, fixture.event(waiting, .transition(to: .queued, evidence: .prerequisiteResolved(badResolution))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let rejectedAnswer = DecisionAnswer(
            requestID: request.id,
            operationID: running.operationID,
            attemptID: running.attemptID,
            generations: running.generations,
            choice: .cancelOperation
        )
        let rejectedResolution = OperationPrerequisiteResolutionEvidence(
            currentGenerations: running.generations,
            at: fixture.now,
            answer: rejectedAnswer,
            decisionContext: DecisionValidationContext(
                operationID: running.operationID,
                attemptID: running.attemptID,
                generations: running.generations
            )
        )
        XCTAssertThrowsError(
            try reducer.reduce(waiting, fixture.event(waiting, .transition(to: .queued, evidence: .prerequisiteResolved(rejectedResolution))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: running.operationID,
            attemptID: running.attemptID,
            generations: running.generations,
            choice: .approve
        )
        let approved = OperationPrerequisiteResolutionEvidence(
            currentGenerations: running.generations,
            at: fixture.now,
            answer: answer,
            decisionContext: DecisionValidationContext(
                operationID: running.operationID,
                attemptID: running.attemptID,
                generations: running.generations
            )
        )
        XCTAssertEqual(
            try reducer.reduce(waiting, fixture.event(waiting, .transition(to: .queued, evidence: .prerequisiteResolved(approved)))).state,
            .queued
        )
    }

    func testSafeWaitCancellationAndFailureRequireResolvedEffects() throws {
        let fixture = try Fixture()
        let idleRunning = fixture.snapshot(state: .running)
        let pendingCallWait = OperationTransitionEvidence.safeBoundary(
            prerequisite: .deviceReadiness,
            currentGenerations: idleRunning.generations,
            at: fixture.now,
            pendingCallCount: 1
        )
        XCTAssertThrowsError(
            try reducer.reduce(idleRunning, fixture.event(idleRunning, .transition(to: .waitingPrerequisites, evidence: pendingCallWait)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }

        let intent = fixture.intent(for: fixture.snapshot(state: .running), effect: 1)
        let unresolved = OperationEffect(
            intent: intent,
            status: .submitted,
            certainty: .unknown,
            receipt: nil,
            observation: nil
        )
        let running = fixture.snapshot(state: .running, effects: [unresolved])
        let waitEvidence = OperationTransitionEvidence.safeBoundary(
            prerequisite: .deviceReadiness,
            currentGenerations: running.generations,
            at: fixture.now,
            pendingCallCount: 0
        )
        XCTAssertThrowsError(
            try reducer.reduce(running, fixture.event(running, .transition(to: .waitingPrerequisites, evidence: waitEvidence)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }
        XCTAssertThrowsError(
            try reducer.reduce(running, fixture.event(running, .transition(to: .failed, evidence: .knownFailure(fixture.failure(for: running)))))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }

        let cancelling = fixture.snapshot(state: .cancelling, effects: [unresolved], cancellationRequested: true)
        XCTAssertThrowsError(
            try reducer.reduce(cancelling, fixture.event(cancelling, .transition(to: .cancelled, evidence: .callsDrained)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }
    }

    func testOperationSnapshotDiagnosticsRedactPrivateIdentity() throws {
        let snapshot = try Fixture().snapshot(state: .running)
        let descriptions = [String(describing: snapshot), String(reflecting: snapshot)]
        for description in descriptions {
            for id in [snapshot.scope.installationID.rawValue, snapshot.operationID.rawValue, snapshot.attemptID.rawValue] {
                XCTAssertFalse(description.contains(id.uuidString))
            }
        }
    }

    func testInterruptedCancellationCanFinishAfterRestartWithoutExternalEffects() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let cancelling = try reducer.reduce(running, fixture.event(running, .transition(to: .cancelling, evidence: .cancellationRequested)))
        let interrupted = try reducer.reduce(cancelling, fixture.event(cancelling, .transition(to: .interrupted, evidence: .processRestarted)))
        XCTAssertTrue(interrupted.cancellationRequested)

        let cancelled = try reducer.reduce(
            interrupted,
            fixture.event(interrupted, .transition(to: .cancelled, evidence: .cancelledWithoutExternalEffects))
        )
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(cancelled.cancellationRequested)
        XCTAssertTrue(cancelled.effects.isEmpty)
    }

    func testCancellationAtSafeWaitOrAfterRequeueRetainsSettledEffects() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let digest = try Fixture.digest(10)
        let intent = fixture.intent(for: running, effect: 1, desiredDigest: digest, requiresObservation: true)
        let submitted = try fixture.submit(intent, from: running)
        let receipt = fixture.receipt(for: submitted, intent: intent, certainty: .confirmed)
        let acknowledged = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID))
        )
        let observation = fixture.observation(for: acknowledged, intent: intent, expected: digest, actual: digest)
        let observed = try reducer.reduce(
            acknowledged,
            fixture.event(acknowledged, .effectObserved(observation, attemptID: acknowledged.attemptID))
        )
        let waiting = try reducer.reduce(observed, fixture.event(observed, .transition(
            to: .waitingPrerequisites, evidence: .safeBoundary(prerequisite: .deviceReadiness,
                currentGenerations: observed.generations, at: fixture.now, pendingCallCount: 0)
        )))
        let queued = try reducer.reduce(waiting, fixture.event(waiting, .transition(
            to: .queued, evidence: .prerequisiteResolved(.init(currentGenerations: waiting.generations, at: fixture.now))
        )))
        for snapshot in [waiting, queued] {
            let cancelled = try reducer.reduce(
                snapshot, fixture.event(snapshot, .transition(to: .cancelled, evidence: .cancellationRequested))
            )
            XCTAssertEqual(cancelled.state, .cancelled)
            XCTAssertTrue(cancelled.cancellationRequested)
            XCTAssertEqual(cancelled.effects, observed.effects)
            XCTAssertNil(cancelled.waitingPrerequisite)
        }
    }

    func testRestartWithUncertainEffectRequiresRecoveryInsteadOfInterruption() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let intent = fixture.intent(for: running, effect: 1)
        let submitted = try fixture.submit(intent, from: running)

        XCTAssertThrowsError(
            try reducer.reduce(submitted, fixture.event(submitted, .transition(to: .interrupted, evidence: .processRestarted)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }

        let recovery = try reducer.reduce(
            submitted,
            fixture.event(submitted, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
        )
        XCTAssertEqual(recovery.state, .recoveryRequired)
    }

    func testProgressPhaseAndEffectCertaintyRemainSeparateAndProgressIsMonotonic() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let progress100 = try OperationProgress(
            completedUnits: 100,
            totalUnits: 100,
            sequence: EventSequence(rawValue: 1),
            estimatedWeight: 100
        )
        let progressed = try reducer.reduce(running, fixture.event(running, .progressUpdated(progress100)))
        XCTAssertEqual(progressed.state, .running)
        XCTAssertEqual(progressed.progress.fractionCompleted, 1)
        XCTAssertNil(progressed.completion)

        let phaseEvent = fixture.event(progressed, .phaseUpdated(.packaged))
        let phased = try reducer.reduce(progressed, phaseEvent)
        XCTAssertEqual(phased.phase, .packaged)
        XCTAssertEqual(phased.progress, progress100)
        XCTAssertEqual(phased.state, .running)

        let decreasing = try OperationProgress(
            completedUnits: 99,
            totalUnits: 100,
            sequence: EventSequence(rawValue: 2)
        )
        XCTAssertThrowsError(try reducer.reduce(phased, fixture.event(phased, .progressUpdated(decreasing)))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }

        let successFromProgressAlone = fixture.event(
            phased,
            .transition(to: .succeeded, evidence: .cancellationRequested)
        )
        XCTAssertThrowsError(try reducer.reduce(phased, successFromProgressAlone)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
    }

    func testEffectIntentSubmissionAcknowledgementAndReadbackAreAttemptScoped() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let desired = try Fixture.digest(2)
        let prior = try Fixture.digest(3)
        let intent = fixture.intent(
            for: running,
            effect: 1,
            desiredDigest: desired,
            priorDigest: prior,
            requiresObservation: true
        )

        let intended = try reducer.reduce(running, fixture.event(running, .effectIntended(intent, at: fixture.now)))
        XCTAssertEqual(intended.effects.first?.status, .intended)
        let submitted = try reducer.reduce(
            intended,
            fixture.event(intended, .effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID, at: fixture.now))
        )
        XCTAssertEqual(submitted.effects.first?.status, .submitted)
        XCTAssertEqual(submitted.effectCertainty, .unknown)

        let receipt = fixture.receipt(for: submitted, intent: intent, certainty: .confirmed)
        let acknowledged = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID))
        )
        XCTAssertEqual(acknowledged.effects.first?.status, .acknowledged)
        XCTAssertTrue(acknowledged.hasUnresolvedEffects, "A required independent readback is still missing.")
        XCTAssertEqual(acknowledged.effectCertainty, .confirmed)

        let commitWithoutObservation = fixture.event(
            acknowledged,
            .transition(to: .succeeded, evidence: .committed(fixture.commit(for: acknowledged), at: fixture.now))
        )
        XCTAssertThrowsError(try reducer.reduce(acknowledged, commitWithoutObservation)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }

        let observation = fixture.observation(
            for: acknowledged,
            intent: intent,
            expected: desired,
            actual: desired
        )
        let observed = try reducer.reduce(
            acknowledged,
            fixture.event(acknowledged, .effectObserved(observation, attemptID: acknowledged.attemptID))
        )
        XCTAssertEqual(observed.effects.first?.status, .observed)
        XCTAssertEqual(observed.effectCertainty, .confirmed)
        XCTAssertFalse(observed.hasUnresolvedEffects)

        let committed = try reducer.reduce(
            observed,
            fixture.event(observed, .transition(to: .succeeded, evidence: .committed(fixture.commit(for: observed, observed: [intent.effectID]), at: fixture.now)))
        )
        XCTAssertEqual(committed.state, .succeeded)
        XCTAssertEqual(committed.completion?.observedEffectIDs, [intent.effectID])
    }

    func testUnknownEffectRequiresObserveOnlyReconciliationAndCannotBeReplayed() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let desired = try Fixture.digest(5)
        let intent = fixture.intent(for: running, effect: 1, desiredDigest: desired, requiresObservation: true)
        let intended = try reducer.reduce(running, fixture.event(running, .effectIntended(intent, at: fixture.now)))
        let submitted = try reducer.reduce(
            intended,
            fixture.event(intended, .effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID, at: fixture.now))
        )
        let markedUnknown = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectMarkedUnknown(effectID: intent.effectID, attemptID: running.attemptID))
        )
        let recovery = try reducer.reduce(
            markedUnknown,
            fixture.event(markedUnknown, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
        )
        XCTAssertEqual(recovery.recoveryReason, .effectOutcomeUnknown)

        let observationOnly = try reducer.reduce(
            recovery,
            fixture.event(recovery, .transition(to: .running, evidence: .beginObserveOnlyReconciliation))
        )
        XCTAssertEqual(observationOnly.executionMode, .observationOnly)
        XCTAssertEqual(observationOnly.phase, .observing)
        XCTAssertThrowsError(
            try reducer.reduce(observationOnly, fixture.event(observationOnly, .effectIntended(intent, at: fixture.now)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(
            try reducer.reduce(
                observationOnly,
                fixture.event(observationOnly, .effectSubmitted(effectID: intent.effectID, attemptID: running.attemptID, at: fixture.now))
            )
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let observation = fixture.observation(
            for: observationOnly,
            intent: intent,
            expected: desired,
            actual: desired
        )
        let observed = try reducer.reduce(
            observationOnly,
            fixture.event(observationOnly, .effectObserved(observation, attemptID: running.attemptID))
        )
        XCTAssertEqual(observed.effects.first?.status, .observed)
        XCTAssertFalse(observed.hasUnresolvedEffects)

        let committed = try reducer.reduce(
            observed,
            fixture.event(observed, .transition(to: .succeeded, evidence: .committed(fixture.commit(for: observed, observed: [intent.effectID]), at: fixture.expiredAt)))
        )
        XCTAssertEqual(committed.state, .succeeded, "Read-only reconciliation may commit the proved result after the execution deadline.")
    }

    func testPartialObservationCanBeReconciledAndCannotReportSuccessEarly() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let desired = try Fixture.digest(7)
        let prior = try Fixture.digest(8)
        let intent = fixture.intent(
            for: running,
            effect: 1,
            desiredDigest: desired,
            priorDigest: prior,
            requiresObservation: true
        )
        let submitted = try fixture.submit(intent, from: running)
        let receipt = fixture.receipt(for: submitted, intent: intent, certainty: .partial)
        let acknowledged = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID))
        )
        let partialObservation = fixture.observation(
            for: acknowledged,
            intent: intent,
            expected: desired,
            actual: prior
        )
        let partial = try reducer.reduce(
            acknowledged,
            fixture.event(acknowledged, .effectObserved(partialObservation, attemptID: acknowledged.attemptID))
        )
        XCTAssertEqual(partial.effectCertainty, .partial)
        XCTAssertFalse(partial.hasUnresolvedEffects, "Partial is a known, read-back state even though it is not success.")

        let recovery = try reducer.reduce(
            partial,
            fixture.event(partial, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.partialEffect)))
        )
        let observationOnly = try reducer.reduce(
            recovery,
            fixture.event(recovery, .transition(to: .running, evidence: .beginObserveOnlyReconciliation))
        )
        let repairedObservation = fixture.observation(
            for: observationOnly,
            intent: intent,
            expected: desired,
            actual: desired
        )
        let confirmed = try reducer.reduce(
            observationOnly,
            fixture.event(observationOnly, .effectObserved(repairedObservation, attemptID: observationOnly.attemptID))
        )
        XCTAssertEqual(confirmed.effectCertainty, .confirmed)
        let committed = try reducer.reduce(
            confirmed,
            fixture.event(confirmed, .transition(to: .succeeded, evidence: .committed(fixture.commit(for: confirmed, observed: [intent.effectID]), at: fixture.expiredAt)))
        )
        XCTAssertEqual(committed.state, .succeeded)
    }

    func testCompletionWinsCancellationOnlyWithMatchingReadbackAndCommit() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let desired = try Fixture.digest(10)
        let intent = fixture.intent(for: running, effect: 1, desiredDigest: desired, requiresObservation: true)
        let submitted = try fixture.submit(intent, from: running)
        let receipt = fixture.receipt(for: submitted, intent: intent, certainty: .confirmed)
        let acknowledged = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID))
        )
        let cancelling = try reducer.reduce(
            acknowledged,
            fixture.event(acknowledged, .transition(to: .cancelling, evidence: .cancellationRequested))
        )
        XCTAssertTrue(cancelling.cancellationRequested)

        let noReadback = fixture.event(
            cancelling,
            .transition(to: .succeeded, evidence: .committed(fixture.commit(for: cancelling), at: fixture.now))
        )
        XCTAssertThrowsError(try reducer.reduce(cancelling, noReadback))

        let observation = fixture.observation(
            for: cancelling,
            intent: intent,
            expected: desired,
            actual: desired
        )
        let observed = try reducer.reduce(
            cancelling,
            fixture.event(cancelling, .effectObserved(observation, attemptID: cancelling.attemptID))
        )
        let succeeded = try reducer.reduce(
            observed,
            fixture.event(observed, .transition(to: .succeeded, evidence: .committed(fixture.commit(for: observed, observed: [intent.effectID]), at: fixture.now)))
        )
        XCTAssertEqual(succeeded.state, .succeeded)
        XCTAssertTrue(succeeded.cancellationRequested, "A committed result remains authoritative after cancellation was requested.")
        let restored = try OperationSnapshot(restoring: succeeded.plan, attemptID: succeeded.attemptID,
            revision: succeeded.revision, state: succeeded.state, phase: succeeded.phase, progress: succeeded.progress,
            effects: succeeded.effects, cancellationRequested: succeeded.cancellationRequested, failure: succeeded.failure,
            completion: succeeded.completion, waitingPrerequisite: succeeded.waitingPrerequisite,
            recoveryReason: succeeded.recoveryReason, executionMode: succeeded.executionMode, retryOf: succeeded.retryOf)
        XCTAssertEqual(restored, succeeded)
    }

    func testTerminalStatesAreImmutableAndRetryCreatesNewLinkedIdentity() throws {
        let fixture = try Fixture()
        let failed = fixture.snapshot(state: .failed)
        let attemptedReopen = fixture.event(
            failed,
            .transition(to: .queued, evidence: .cancellationRequested)
        )
        XCTAssertThrowsError(try reducer.reduce(failed, attemptedReopen)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }

        let newPlan = try fixture.plan(operation: 70, request: 71)
        let retry = try reducer.makeRetry(of: failed, using: newPlan, attemptID: Fixture.attemptID(72))
        XCTAssertEqual(retry.state, .created)
        XCTAssertEqual(retry.operationID, newPlan.operationID)
        XCTAssertEqual(retry.retryOf, failed.operationID)
        XCTAssertNotEqual(retry.operationID, failed.operationID)
        XCTAssertNotEqual(retry.plan.requestID, failed.plan.requestID)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNil(failed.retryOf)

        let unresolvedIntent = fixture.intent(for: failed, effect: 73)
        let unresolved = OperationEffect(
            intent: unresolvedIntent,
            status: .unknown,
            certainty: .unknown,
            receipt: nil,
            observation: nil
        )
        let unsafeTerminal = fixture.snapshot(state: .failed, effects: [unresolved])
        XCTAssertThrowsError(try reducer.makeRetry(of: unsafeTerminal, using: newPlan, attemptID: Fixture.attemptID(72))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }

        let partialIntent = fixture.intent(for: failed, effect: 74)
        let partialTerminal = fixture.snapshot(
            state: .failed,
            effects: [
                OperationEffect(
                    intent: partialIntent,
                    status: .observed,
                    certainty: .partial,
                    receipt: nil,
                    observation: nil
                )
            ]
        )
        XCTAssertThrowsError(try reducer.makeRetry(of: partialTerminal, using: newPlan, attemptID: Fixture.attemptID(72))) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
    }

    func testEffectCertaintyAndCommitEvidenceSurviveAnAuthorizedNewAttempt() throws {
        let fixture = try Fixture()
        let firstAttempt = fixture.snapshot(state: .recoveryRequired, recoveryReason: .commitOutcomeUnknown)
        let expected = try Fixture.digest(14)
        let priorAttemptIntent = fixture.intent(
            for: firstAttempt,
            effect: 1,
            desiredDigest: expected,
            requiresObservation: true
        )
        let priorObservation = fixture.observation(
            for: firstAttempt,
            intent: priorAttemptIntent,
            expected: expected,
            actual: expected
        )
        let priorAttemptEffect = OperationEffect(
            intent: priorAttemptIntent,
            status: .observed,
            certainty: .confirmed,
            receipt: nil,
            observation: priorObservation
        )
        let recovery = fixture.snapshot(
            state: .recoveryRequired,
            effects: [priorAttemptEffect],
            recoveryReason: .commitOutcomeUnknown
        )
        let queued = try reducer.reduce(
            recovery,
            fixture.event(
                recovery,
                .transition(
                    to: .queued,
                    evidence: .recoveryResolvedForNewAttempt(
                        OperationRecoveryResumeEvidence(
                            attemptID: recovery.attemptID,
                            newAttemptID: Fixture.attemptID(15),
                            planVersion: recovery.plan.version,
                            currentGenerations: recovery.generations,
                            at: fixture.now,
                            authorization: .startNewAttempt
                        )
                    )
                )
            )
        )
        XCTAssertEqual(queued.attemptID, Fixture.attemptID(15))
        XCTAssertEqual(queued.effectCertainty, .confirmed)
        XCTAssertEqual(queued.effects.first?.intent.attemptID, recovery.attemptID)

        let running = try reducer.reduce(
            queued,
            fixture.event(queued, .transition(to: .running, evidence: .readiness(fixture.readiness(for: queued))))
        )
        let success = try reducer.reduce(
            running,
            fixture.event(
                running,
                .transition(
                    to: .succeeded,
                    evidence: .committed(
                        fixture.commit(for: running, observed: [priorAttemptIntent.effectID]),
                        at: fixture.now
                    )
                )
            )
        )
        XCTAssertEqual(success.state, .succeeded)
        XCTAssertEqual(success.completion?.attemptID, queued.attemptID)
        XCTAssertEqual(success.completion?.observedEffectIDs, [priorAttemptIntent.effectID])
    }

    func testCompensationRequiresIndependentReadbackOfThePriorDigest() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let desired = try Fixture.digest(12)
        let prior = try Fixture.digest(13)
        let intent = fixture.intent(
            for: running,
            effect: 1,
            desiredDigest: desired,
            priorDigest: prior,
            requiresObservation: true
        )
        let submitted = try fixture.submit(intent, from: running)
        let receipt = fixture.receipt(for: submitted, intent: intent, certainty: .confirmed)
        let acknowledged = try reducer.reduce(
            submitted,
            fixture.event(submitted, .effectAcknowledged(receipt, attemptID: submitted.attemptID))
        )

        let wrongRollbackObservation = fixture.observation(
            for: acknowledged,
            intent: intent,
            expected: desired,
            actual: desired
        )
        XCTAssertThrowsError(
            try reducer.reduce(acknowledged, fixture.event(acknowledged, .effectCompensated(wrongRollbackObservation, attemptID: acknowledged.attemptID)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }

        let rollbackObservation = fixture.observation(
            for: acknowledged,
            intent: intent,
            expected: prior,
            actual: prior
        )
        let compensated = try reducer.reduce(
            acknowledged,
            fixture.event(acknowledged, .effectCompensated(rollbackObservation, attemptID: acknowledged.attemptID))
        )
        XCTAssertEqual(compensated.effects.first?.status, .compensated)
        XCTAssertFalse(compensated.hasUnresolvedEffects)
    }

    func testStaleScopeGenerationAndAttemptEvidenceCannotAdvanceAnEffect() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let intent = fixture.intent(for: running, effect: 1)
        let foreignIntent = fixture.intent(for: running, effect: 2, attemptID: Fixture.attemptID(44))
        XCTAssertThrowsError(
            try reducer.reduce(running, fixture.event(running, .effectIntended(foreignIntent, at: fixture.now)))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let intended = try reducer.reduce(running, fixture.event(running, .effectIntended(intent, at: fixture.now)))
        let wrongAttemptEvent = fixture.event(
            intended,
            .effectSubmitted(effectID: intent.effectID, attemptID: Fixture.attemptID(44), at: fixture.now)
        )
        XCTAssertThrowsError(try reducer.reduce(intended, wrongAttemptEvent)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testExpiredOperationCanFailOnlyAfterUnresolvedEffectsAreReconciled() throws {
        let fixture = try Fixture()
        let running = fixture.snapshot(state: .running)
        let intent = fixture.intent(for: running, effect: 1)
        let submitted = try fixture.submit(intent, from: running)
        let deadlineEvent = fixture.event(
            submitted,
            .transition(to: .failed, evidence: .deadlineExceeded(at: fixture.expiredAt))
        )
        XCTAssertThrowsError(try reducer.reduce(submitted, deadlineEvent)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
        }

        let recovery = try reducer.reduce(
            submitted,
            fixture.event(submitted, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
        )
        let observationOnly = try reducer.reduce(
            recovery,
            fixture.event(recovery, .transition(to: .running, evidence: .beginObserveOnlyReconciliation))
        )
        let observation = fixture.observation(for: observationOnly, intent: intent)
        let observed = try reducer.reduce(
            observationOnly,
            fixture.event(observationOnly, .effectObserved(observation, attemptID: observationOnly.attemptID))
        )
        XCTAssertEqual(observed.effectCertainty, .confirmed)

        let expiredFailure = try reducer.reduce(
            observed,
            fixture.event(observed, .transition(to: .failed, evidence: .deadlineExceeded(at: fixture.expiredAt)))
        )
        XCTAssertEqual(expiredFailure.state, .failed)
        XCTAssertEqual(expiredFailure.failure?.code, .deadlineExceeded)
    }

    struct Fixture {
        let reducer = OperationReducer()
        let now = MonotonicInstant(uptimeNanoseconds: 50)
        let deadline = MonotonicInstant(uptimeNanoseconds: 100)
        let expiredAt = MonotonicInstant(uptimeNanoseconds: 100)
        let scope: Scope
        let generations = ContextGenerations()
        let defaultPlan: OperationPlan
        let defaultAttempt = Fixture.attemptID(2)

        init() throws {
            scope = try Scope(installationID: Fixture.installationID(1))
            defaultPlan = try Self.makePlan(
                operation: 1,
                request: 3,
                scope: scope,
                generations: generations,
                deadline: deadline
            )
        }

        func plan(
            operation: UInt8,
            request: UInt8,
            version: OperationPlanVersion? = nil
        ) throws -> OperationPlan {
            try Self.makePlan(
                operation: operation,
                request: request,
                scope: scope,
                generations: generations,
                deadline: deadline,
                version: version ?? defaultPlan.version
            )
        }

        func snapshot(
            state: OperationState = .created,
            effects: [OperationEffect] = [],
            cancellationRequested: Bool? = nil,
            waitingPrerequisite: OperationPrerequisite? = nil,
            recoveryReason: OperationRecoveryReason? = nil,
            executionMode: OperationExecutionMode = .normal,
            phase: OperationPhase? = nil
        ) -> OperationSnapshot {
            OperationSnapshot(
                plan: defaultPlan,
                attemptID: defaultAttempt,
                revision: EventSequence(rawValue: 0),
                state: state,
                phase: phase ?? defaultPhase(for: state),
                progress: try! OperationProgress(
                    completedUnits: 0,
                    totalUnits: nil,
                    sequence: EventSequence(rawValue: 0)
                ),
                effects: effects,
                cancellationRequested: cancellationRequested ?? (state == .cancelling),
                failure: nil,
                completion: nil,
                waitingPrerequisite: waitingPrerequisite ?? (state == .waitingPrerequisites ? .capability : nil),
                recoveryReason: recoveryReason ?? (state == .recoveryRequired ? .commitOutcomeUnknown : nil),
                executionMode: executionMode,
                retryOf: nil
            )
        }

        func enqueue(_ snapshot: OperationSnapshot) throws -> OperationSnapshot {
            try reducer.reduce(snapshot, event(snapshot, .transition(to: .queued, evidence: .planAdmitted(admission(for: snapshot)))))
        }

        func event(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
            OperationEvent(
                operationID: snapshot.operationID,
                attemptID: snapshot.attemptID,
                expectedRevision: snapshot.revision,
                payload: payload
            )
        }

        func admission(for snapshot: OperationSnapshot) -> OperationPlanAdmissionEvidence {
            OperationPlanAdmissionEvidence(
                requestID: snapshot.plan.requestID,
                version: snapshot.plan.version,
                disposition: .accepted,
                at: now
            )
        }

        func readiness(
            for snapshot: OperationSnapshot,
            dependencies: OperationGuardResult = .satisfied,
            conflictLock: OperationGuardResult = .satisfied,
            preconditions: OperationGuardResult = .satisfied,
            currentGenerations: ContextGenerations? = nil,
            at: MonotonicInstant? = nil
        ) -> OperationReadinessEvidence {
            OperationReadinessEvidence(
                dependencies: dependencies,
                conflictLock: conflictLock,
                preconditions: preconditions,
                currentGenerations: currentGenerations ?? snapshot.generations,
                at: at ?? now
            )
        }

        func intent(
            for snapshot: OperationSnapshot,
            effect: UInt8,
            attemptID: AttemptID? = nil,
            desiredDigest: SHA256Digest? = nil,
            priorDigest: SHA256Digest? = nil,
            requiresObservation: Bool = false
        ) -> OperationEffectIntent {
            OperationEffectIntent(
                operationID: snapshot.operationID,
                effectID: Self.effectID(effect),
                attemptID: attemptID ?? snapshot.attemptID,
                planVersion: snapshot.plan.version,
                kind: .deviceInstall,
                scope: snapshot.scope,
                generations: snapshot.generations,
                subjectIDs: [.operation(snapshot.operationID)],
                desiredDigest: desiredDigest,
                priorDigest: priorDigest,
                deadline: snapshot.plan.deadline,
                requiresObservation: requiresObservation
            )
        }

        func submit(_ intent: OperationEffectIntent, from snapshot: OperationSnapshot) throws -> OperationSnapshot {
            let intended = try reducer.reduce(snapshot, event(snapshot, .effectIntended(intent, at: now)))
            return try reducer.reduce(
                intended,
                event(intended, .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: now))
            )
        }

        func receipt(
            for snapshot: OperationSnapshot,
            intent: OperationEffectIntent,
            certainty: EffectCertainty
        ) -> EffectReceipt {
            EffectReceipt(
                operationID: snapshot.operationID,
                effectID: intent.effectID,
                scope: intent.scope,
                generations: intent.generations,
                subjectIDs: intent.subjectIDs,
                recordedAt: Date(timeIntervalSince1970: 2),
                certainty: certainty,
                evidence: RedactedEvidence(level: .serviceAcknowledged)
            )
        }

        func observation(
            for snapshot: OperationSnapshot,
            intent: OperationEffectIntent,
            expected: SHA256Digest? = nil,
            actual: SHA256Digest? = nil
        ) -> Observation {
            Observation(
                id: ObservationID(rawValue: intent.effectID.rawValue),
                operationID: snapshot.operationID,
                effectID: intent.effectID,
                scope: intent.scope,
                generations: intent.generations,
                subjectIDs: intent.subjectIDs,
                observedAt: Date(timeIntervalSince1970: 3),
                evidence: RedactedEvidence(
                    level: .independentlyObserved,
                    expectedDigest: expected,
                    actualDigest: actual
                )
            )
        }

        func commit(
            for snapshot: OperationSnapshot,
            observed: Set<EffectID> = []
        ) -> OperationCommitReceipt {
            OperationCommitReceipt(
                operationID: snapshot.operationID,
                attemptID: snapshot.attemptID,
                planVersion: snapshot.plan.version,
                observedEffectIDs: observed,
                outcomeDigest: try! Self.digest(99),
                committedAt: Date(timeIntervalSince1970: 4)
            )
        }

        func failure(
            for snapshot: OperationSnapshot,
            operationID: OperationID? = nil,
            attemptID: AttemptID? = nil,
            certainty: EffectCertainty? = nil
        ) -> Failure {
            let effectCertainty = certainty ?? snapshot.effectCertainty ?? .unavailable
            return Failure(
                classification: FailureClassification(
                    domain: .application,
                    code: .backendFailure,
                    phase: .unknown,
                    retry: .never,
                    effectCertainty: effectCertainty,
                    recoveryAction: .none
                ),
                operationID: operationID ?? snapshot.operationID,
                attemptID: attemptID ?? snapshot.attemptID,
                scope: snapshot.scope
            )
        }

        func validEvidence(
            from source: OperationState,
            to target: OperationState,
            snapshot: OperationSnapshot
        ) -> OperationTransitionEvidence {
            switch (source, target) {
            case (.created, .queued):
                .planAdmitted(admission(for: snapshot))
            case (.created, .failed):
                .invalidPlan(failure(for: snapshot))
            case (.created, .cancelled):
                .cancelledBeforeStart
            case (.queued, .waitingPrerequisites):
                .prerequisiteUnavailable(.deviceReadiness)
            case (.queued, .running):
                .readiness(readiness(for: snapshot))
            case (.queued, .cancelled), (.waitingPrerequisites, .cancelled):
                .cancellationRequested
            case (.queued, .failed):
                .planInvalidated(failure(for: snapshot))
            case (.waitingPrerequisites, .queued):
                .prerequisiteResolved(OperationPrerequisiteResolutionEvidence(currentGenerations: snapshot.generations, at: now))
            case (.waitingPrerequisites, .failed):
                .prerequisiteRejected(failure(for: snapshot))
            case (.running, .waitingPrerequisites):
                .safeBoundary(
                    prerequisite: .deviceReadiness,
                    currentGenerations: snapshot.generations,
                    at: now,
                    pendingCallCount: 0
                )
            case (.running, .cancelling):
                .cancellationRequested
            case (.running, .failed), (.cancelling, .failed), (.recoveryRequired, .failed):
                .knownFailure(failure(for: snapshot))
            case (.running, .succeeded), (.cancelling, .succeeded), (.recoveryRequired, .succeeded):
                .committed(commit(for: snapshot), at: now)
            case (.running, .interrupted), (.cancelling, .interrupted):
                .processRestarted
            case (.running, .recoveryRequired), (.cancelling, .recoveryRequired), (.interrupted, .recoveryRequired):
                .uncertainOutcome(.commitOutcomeUnknown)
            case (.cancelling, .cancelled):
                .callsDrained
            case (.interrupted, .queued):
                .localCheckpointResumable(
                    OperationResumeEvidence(
                        attemptID: snapshot.attemptID,
                        planVersion: snapshot.plan.version,
                        currentGenerations: snapshot.generations,
                        at: now,
                        checkpointDigest: try! Self.digest(21),
                        reconciledEffectIDs: Set(
                            snapshot.effects.filter { $0.status != .intended }.map { $0.intent.effectID }
                        )
                    )
                )
            case (.interrupted, .cancelled):
                .cancelledWithoutExternalEffects
            case (.interrupted, .failed):
                .irrecoverableInputLost(failure(for: snapshot))
            case (.recoveryRequired, .running):
                .beginObserveOnlyReconciliation
            case (.recoveryRequired, .queued):
                .recoveryResolvedForNewAttempt(
                    OperationRecoveryResumeEvidence(
                        attemptID: snapshot.attemptID,
                        newAttemptID: Self.attemptID(52),
                        planVersion: snapshot.plan.version,
                        currentGenerations: snapshot.generations,
                        at: now,
                        authorization: .startNewAttempt
                    )
                )
            case (.recoveryRequired, .cancelled):
                .recoveryCancelled
            default:
                .cancelledBeforeStart
            }
        }

        func digest(_ suffix: UInt8) throws -> SHA256Digest {
            try Self.digest(suffix)
        }

        static func digest(_ suffix: UInt8) throws -> SHA256Digest {
            try SHA256Digest(bytes: Data(repeating: suffix, count: 32))
        }

        static func operationID(_ suffix: UInt8) -> OperationID { OperationID(rawValue: uuid(suffix)) }
        static func attemptID(_ suffix: UInt8) -> AttemptID { AttemptID(rawValue: uuid(suffix)) }
        static func requestID(_ suffix: UInt8) -> RequestID { RequestID(rawValue: uuid(suffix)) }
        static func effectID(_ suffix: UInt8) -> EffectID { EffectID(rawValue: uuid(suffix)) }
        static func decisionID(_ suffix: UInt8) -> DecisionID { DecisionID(rawValue: uuid(suffix)) }
        static func observationID(_ suffix: UInt8) -> ObservationID { ObservationID(rawValue: uuid(suffix)) }
        static func installationID(_ suffix: UInt8) -> InstallationID { InstallationID(rawValue: uuid(suffix)) }

        static func uuid(_ suffix: UInt8) -> UUID {
            UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
        }

        static func makePlan(
            operation: UInt8,
            request: UInt8,
            scope: Scope,
            generations: ContextGenerations,
            deadline: MonotonicInstant,
            version: OperationPlanVersion? = nil
        ) throws -> OperationPlan {
            let operationID = Self.operationID(operation)
            let context = try FrozenContext(
                operationID: operationID,
                scope: scope,
                configurationRevision: ConfigurationRevision(rawValue: 0),
                generations: generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 10)),
                interactionPolicy: .foreground
            )
            return try OperationPlan(
                kind: .install,
                context: context,
                requestID: Self.requestID(request),
                version: version ?? OperationPlanVersion(revision: 1, digest: try Self.digest(1)),
                deadline: MonotonicDeadline(instant: deadline)
            )
        }

        private func defaultPhase(for state: OperationState) -> OperationPhase? {
            switch state {
            case .running: .acquired
            case .cancelling: .cleaning
            case .recoveryRequired: .observing
            default: nil
            }
        }
    }
}
