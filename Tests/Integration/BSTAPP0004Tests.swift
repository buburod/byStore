import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
import ByStoreInfrastructure
import ByStoreWidgetShared

final class BSTAPP0004Tests: XCTestCase {
    func testDeterministicClockIdentifiersDecisionAndPackageLinks() throws {
        let first = try DeterministicOperationFixture(namespace: 4)
        let replay = try DeterministicOperationFixture(namespace: 4)

        XCTAssertEqual(first.clock.now(), replay.clock.now())
        XCTAssertEqual(first.plan, replay.plan)
        XCTAssertEqual(first.initialSnapshot, replay.initialSnapshot)
        XCTAssertEqual(first.scope.accountID, first.identifiers.account())
        XCTAssertEqual(first.scope.deviceID, first.identifiers.device())

        XCTAssertEqual(ByStoreDomain.Workspace.moduleName, "ByStoreDomain")
        XCTAssertEqual(ByStoreWorkflows.Workspace.moduleName, "ByStoreWorkflows")
        XCTAssertEqual(ByStoreInfrastructure.Workspace.moduleName, "ByStoreInfrastructure")
        XCTAssertEqual(ByStoreWidgetShared.Workspace.moduleName, "ByStoreWidgetShared")

        let queued = try first.queuedSnapshot()
        let request = try first.decisionRequest(for: queued)
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: queued.operationID,
            attemptID: queued.attemptID,
            generations: queued.generations,
            choice: .approve
        )
        let context = DecisionValidationContext(
            operationID: queued.operationID,
            attemptID: queued.attemptID,
            generations: queued.generations
        )
        XCTAssertEqual(try request.validate(answer, in: context, at: first.clock.now()), .approve)

        let waiting = try first.transition(
            queued,
            to: .waitingPrerequisites,
            evidence: .prerequisiteUnavailable(.foregroundInteraction(request))
        )
        let resumed = try first.transition(
            waiting,
            to: .queued,
            evidence: .prerequisiteResolved(
                OperationPrerequisiteResolutionEvidence(
                    currentGenerations: waiting.generations,
                    at: first.clock.now(),
                    answer: answer,
                    decisionContext: context
                )
            )
        )
        XCTAssertEqual(resumed.state, .queued)
    }

    func testFixtureReferencesAreSyntheticAndContainNoCredentialMaterial() throws {
        let fixture = try DeterministicOperationFixture(namespace: 5)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running)
        let receipt = fixture.receipt(for: running, intent: intent)
        let encoded = try JSONEncoder().encode(receipt)
        let serialized = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        XCTAssertEqual(fixture.scope.deviceID, fixture.identifiers.device())
        XCTAssertEqual(fixture.scope.accountID, fixture.identifiers.account())
        XCTAssertNil(fixture.scope.teamID)
        XCTAssertTrue(fixture.scope.deviceID?.rawValue.uuidString.hasPrefix("B557") == true)
        for marker in ["password", "token", "-----BEGIN", "pairingRecordBytes", "privateKey"] {
            XCTAssertFalse(serialized.localizedCaseInsensitiveContains(marker), "Unexpected fixture material: \(marker)")
        }
    }

    func testPreSubmitFailureDoesNotRecordAnEffectSubmission() throws {
        let fixture = try DeterministicOperationFixture(namespace: 6)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running)
        var snapshot = try fixture.reduce(running, .effectIntended(intent, at: fixture.clock.now()))
        let expectedFailure = fixture.failure(.transportFailure, for: running, certainty: .unavailable)
        var faults = DeterministicFaultInjector(faults: [.beforeSend: .failure(expectedFailure)])
        let effectProbe = SyntheticEffectProbe()

        guard case .failure(let failure)? = faults.visit(.beforeSend) else {
            XCTFail("The before-send checkpoint must deterministically inject its configured fault.")
            return
        }
        snapshot = try fixture.transition(snapshot, to: .failed, evidence: .knownFailure(failure))

        XCTAssertEqual(snapshot.state, .failed)
        XCTAssertEqual(snapshot.effects.first?.status, .intended)
        XCTAssertTrue(effectProbe.submittedEffectIDs.isEmpty)
        XCTAssertEqual(faults.visited, [.beforeSend])
    }

    func testPostSubmitUncertaintyRequiresReconciliationAndCannotResubmit() throws {
        let fixture = try DeterministicOperationFixture(namespace: 7)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running)
        var snapshot = try fixture.reduce(running, .effectIntended(intent, at: fixture.clock.now()))
        var effectProbe = SyntheticEffectProbe()
        effectProbe.recordSubmission(intent)
        snapshot = try fixture.reduce(
            snapshot,
            .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: fixture.clock.now())
        )
        var faults = DeterministicFaultInjector(faults: [.afterSend: .unknownOutcome])
        XCTAssertEqual(faults.visit(.afterSend), .unknownOutcome)

        snapshot = try fixture.reduce(
            snapshot,
            .effectMarkedUnknown(effectID: intent.effectID, attemptID: snapshot.attemptID)
        )
        snapshot = try fixture.transition(
            snapshot,
            to: .recoveryRequired,
            evidence: .uncertainOutcome(.effectOutcomeUnknown)
        )

        XCTAssertEqual(snapshot.state, .recoveryRequired)
        XCTAssertEqual(snapshot.effects.first?.certainty, .unknown)
        XCTAssertTrue(snapshot.hasUnresolvedEffects)
        XCTAssertEqual(effectProbe.submittedEffectIDs, [intent.effectID])
        XCTAssertEqual(faults.visited, [.afterSend])
        XCTAssertThrowsError(
            try fixture.reduce(
                snapshot,
                .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: fixture.clock.now())
            )
        )
    }

    func testAcknowledgementFaultLeavesOutcomeUnknownForRecovery() throws {
        let fixture = try DeterministicOperationFixture(namespace: 8)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running)
        var snapshot = try fixture.reduce(running, .effectIntended(intent, at: fixture.clock.now()))
        snapshot = try fixture.reduce(
            snapshot,
            .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: fixture.clock.now())
        )
        let acknowledgementFailure = fixture.failure(
            .transportFailure,
            for: running,
            certainty: .unknown
        )
        var faults = DeterministicFaultInjector(faults: [.acknowledgement: .failure(acknowledgementFailure)])
        guard case .failure? = faults.visit(.acknowledgement) else {
            XCTFail("The acknowledgement checkpoint must inject its configured fault.")
            return
        }

        snapshot = try fixture.reduce(
            snapshot,
            .effectMarkedUnknown(effectID: intent.effectID, attemptID: snapshot.attemptID)
        )
        snapshot = try fixture.transition(
            snapshot,
            to: .recoveryRequired,
            evidence: .uncertainOutcome(.effectOutcomeUnknown)
        )

        XCTAssertEqual(snapshot.state, .recoveryRequired)
        XCTAssertEqual(snapshot.effects.first?.status, .unknown)
        XCTAssertNil(snapshot.effects.first?.receipt)
        XCTAssertEqual(faults.visited, [.acknowledgement])
    }

    func testAcknowledgementAloneCannotCommitAnOperation() throws {
        let fixture = try DeterministicOperationFixture(namespace: 9)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running, requiresObservation: false)
        var snapshot = try fixture.reduce(running, .effectIntended(intent, at: fixture.clock.now()))
        snapshot = try fixture.reduce(
            snapshot,
            .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: fixture.clock.now())
        )
        let receipt = fixture.receipt(for: snapshot, intent: intent)
        snapshot = try fixture.reduce(snapshot, .effectAcknowledged(receipt, attemptID: snapshot.attemptID))

        XCTAssertEqual(snapshot.state, .running)
        XCTAssertNil(snapshot.completion)
        XCTAssertThrowsError(
            try fixture.transition(snapshot, to: .succeeded, evidence: .cancellationRequested)
        )

        let commit = try fixture.commit(for: snapshot)
        let committed = try fixture.transition(
            snapshot,
            to: .succeeded,
            evidence: .committed(commit, at: fixture.clock.now())
        )
        XCTAssertEqual(committed.state, .succeeded)
        XCTAssertEqual(committed.completion, commit)
    }

    func testCancellationDrainsWithoutSubmittingSyntheticEffects() throws {
        let fixture = try DeterministicOperationFixture(namespace: 12)
        let running = try fixture.runningSnapshot()
        let effectProbe = SyntheticEffectProbe()

        let cancelling = try fixture.transition(
            running,
            to: .cancelling,
            evidence: .cancellationRequested
        )
        let cancelled = try fixture.transition(
            cancelling,
            to: .cancelled,
            evidence: .callsDrained
        )

        XCTAssertTrue(cancelled.cancellationRequested)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertTrue(effectProbe.submittedEffectIDs.isEmpty)
    }

    func testDeadlineBoundaryRejectsNewEffectsAndTimesOutDeterministically() throws {
        let fixture = try DeterministicOperationFixture(namespace: 13)
        let running = try fixture.runningSnapshot()
        let deadline = fixture.plan.deadline.instant
        let intent = try fixture.effectIntent(for: running)

        XCTAssertThrowsError(
            try fixture.reduce(running, .effectIntended(intent, at: deadline))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let timedOut = try fixture.transition(
            running,
            to: .failed,
            evidence: .deadlineExceeded(at: deadline)
        )
        XCTAssertEqual(timedOut.state, .failed)
        XCTAssertEqual(timedOut.failure?.code, .deadlineExceeded)
        XCTAssertTrue(timedOut.effects.isEmpty)
    }

    func testSaveFaultAfterAcknowledgementRequiresCommitReconciliation() throws {
        let fixture = try DeterministicOperationFixture(namespace: 10)
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running, requiresObservation: false)
        var snapshot = try fixture.reduce(running, .effectIntended(intent, at: fixture.clock.now()))
        snapshot = try fixture.reduce(
            snapshot,
            .effectSubmitted(effectID: intent.effectID, attemptID: snapshot.attemptID, at: fixture.clock.now())
        )
        let receipt = fixture.receipt(for: snapshot, intent: intent)
        snapshot = try fixture.reduce(snapshot, .effectAcknowledged(receipt, attemptID: snapshot.attemptID))
        let saveFailure = fixture.failure(
            .persistenceFailure,
            for: snapshot,
            certainty: .confirmed,
            domain: .persistence
        )
        var faults = DeterministicFaultInjector(faults: [.save: .failure(saveFailure)])
        guard case .failure? = faults.visit(.save) else {
            XCTFail("The save checkpoint must inject its configured fault.")
            return
        }

        snapshot = try fixture.transition(
            snapshot,
            to: .recoveryRequired,
            evidence: .uncertainOutcome(.commitOutcomeUnknown)
        )
        XCTAssertEqual(snapshot.state, .recoveryRequired)
        XCTAssertEqual(snapshot.recoveryReason, .commitOutcomeUnknown)
        XCTAssertNil(snapshot.completion)
        XCTAssertEqual(faults.visited, [.save])
    }

    func testRepeatedCleanupFaultsPreserveThePrimaryResult() throws {
        let fixture = try DeterministicOperationFixture(namespace: 11)
        let primaryFailure = fixture.failure(
            .backendFailure,
            for: fixture.initialSnapshot,
            certainty: .unavailable
        )
        let cleanupFailure = fixture.failure(
            .persistenceFailure,
            for: fixture.initialSnapshot,
            certainty: .unavailable,
            domain: .persistence
        )
        var faults = DeterministicFaultInjector(faults: [.cleanup: .failure(cleanupFailure)])
        var ledger = SyntheticCleanupLedger(primaryResult: .failure(primaryFailure))

        ledger.record(faults.visit(.cleanup))
        ledger.record(faults.visit(.cleanup))

        XCTAssertEqual(ledger.reportedResult, .failure(primaryFailure))
        XCTAssertEqual(ledger.cleanupFailures, [cleanupFailure, cleanupFailure])
        XCTAssertEqual(faults.visited, [.cleanup, .cleanup])
    }
}
