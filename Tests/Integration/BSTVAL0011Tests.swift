import ByStoreDomain
import Foundation
import XCTest

final class BSTVAL0011Tests: XCTestCase {
    func testAccountConfigurationBindsDefaultsChangesAndErrorsToFrozenScope() throws {
        let fixture = try DeterministicOperationFixture(namespace: 120)
        let scope = try SettingScope(
            installationID: fixture.identifiers.installation(),
            accountID: fixture.identifiers.account()
        )
        let otherScope = try SettingScope(
            installationID: fixture.identifiers.installation(),
            accountID: fixture.identifiers.account(2)
        )
        let revision = ConfigurationRevision(rawValue: 3)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let frozen = try FrozenContext(
            operationID: fixture.identifiers.operation(),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: fixture.wallClock.addingTimeInterval(10)),
            interactionPolicy: .foreground
        )
        let currentID = ConfigSnapshotID(scope: scope.identity, schemaVersion: 1, revision: revision)
        let current = try ConfigSnapshot(id: currentID, scope: scope, settings: [])
        let other = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: otherScope.identity, schemaVersion: 1, revision: revision),
            scope: otherScope,
            settings: []
        )
        let schema = try SettingSchema(
            descriptors: M03Settings.configurationDescriptors() + M01Settings.configurationDescriptors()
        )
        let setting = try SettingID("SET-065")
        let defaults = try ConfigurationCandidate(scope: scope, baseSnapshotID: currentID, context: frozen, entries: [])
        let defaultResult = try schema.validate(defaults, against: current, currentGenerations: generations, at: fixture.wallClock)
        let defaultSnapshot = try XCTUnwrap(defaultResult.proposedSnapshot)
        XCTAssertEqual(defaultSnapshot.setting(setting)?.value.booleanValue, true)
        XCTAssertEqual(defaultSnapshot.setting(setting)?.businessOwner, .accounts)
        XCTAssertEqual(defaultSnapshot.setting(setting)?.identity.scope, scope)

        let override = try SettingCandidateEntry(identifier: "keepSideSignHeadersAfterLogout", value: .boolean(false))
        let candidate = try ConfigurationCandidate(
            scope: scope, baseSnapshotID: currentID, context: frozen, entries: [override]
        )
        let result = try schema.validate(candidate, against: current, currentGenerations: generations, at: fixture.wallClock)
        let next = try XCTUnwrap(result.proposedSnapshot)
        XCTAssertEqual(next.setting(setting)?.value.booleanValue, false)
        XCTAssertNil(next.setting(try SettingID("SET-040")))
        XCTAssertEqual(next.scope, scope)
        XCTAssertEqual(next.revision.rawValue, 4)
        XCTAssertEqual(frozen.configurationRevision, revision)

        for (snapshot, actualGenerations, now, expected) in [
            (other, generations, fixture.wallClock, FailureCode.staleGeneration),
            (next, generations, fixture.wallClock, .staleGeneration),
            (current, ContextGenerations(account: AccountGeneration(rawValue: 3)), fixture.wallClock, .staleGeneration),
            (current, generations, frozen.deadline.instant, .deadlineExceeded)
        ] {
            XCTAssertThrowsError(try schema.validate(candidate, against: snapshot, currentGenerations: actualGenerations, at: now)) {
                let failure = $0 as? Failure
                XCTAssertEqual(failure?.code, expected)
                XCTAssertEqual(failure?.scope, scope.identity)
                XCTAssertEqual(failure?.operationID, frozen.operationID)
                XCTAssertFalse(String(describing: $0).contains(fixture.identifiers.account().rawValue.uuidString))
                XCTAssertFalse(String(reflecting: $0).contains(fixture.identifiers.account().rawValue.uuidString))
            }
        }

        let privateKey = "synthetic-private-unrecognized-setting"
        let malformed = try ConfigurationCandidate(
            scope: scope, baseSnapshotID: currentID, context: frozen,
            entries: [
                override,
                SettingCandidateEntry(identifier: "SET-040", value: .boolean(false)),
                SettingCandidateEntry(identifier: privateKey, value: .string("synthetic-private-value"))
            ]
        )
        let denied = try schema.validate(malformed, against: current, currentGenerations: generations, at: fixture.wallClock)
        XCTAssertEqual(Set(denied.issues.map(\.code)), [.wrongScope, .unknownIdentifier])
        XCTAssertNil(denied.proposedSnapshot)
        XCTAssertTrue(denied.normalizedChanges.isEmpty)
        XCTAssertFalse(String(reflecting: denied).contains(privateKey))
        XCTAssertFalse(String(reflecting: malformed).contains("synthetic-private-value"))
        XCTAssertEqual(current.id, currentID)
        XCTAssertTrue(current.settings.isEmpty)
        XCTAssertEqual(defaultSnapshot.setting(setting)?.value.booleanValue, true)
    }

    func testDecisionExpiresAtTheDeadlineAndRequiresUnconsumedAttemptAndGenerations() throws {
        let fixture = try DeterministicOperationFixture(namespace: 121)
        let operation = try fixture.queuedSnapshot()
        let request = try fixture.decisionRequest(for: operation)
        let approval = DecisionAnswer(
            requestID: request.id, operationID: operation.operationID, attemptID: operation.attemptID,
            generations: operation.generations, choice: .approve
        )
        let liveContext = DecisionValidationContext(
            operationID: operation.operationID, attemptID: operation.attemptID, generations: operation.generations
        )
        let consumed = DecisionValidationContext(
            operationID: operation.operationID, attemptID: operation.attemptID, generations: operation.generations,
            consumedRequestIDs: [request.id]
        )
        let wrongAttempt = DecisionValidationContext(
            operationID: operation.operationID, attemptID: fixture.identifiers.attempt(2),
            generations: operation.generations
        )
        let wrongGeneration = DecisionValidationContext(
            operationID: operation.operationID, attemptID: operation.attemptID,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 9))
        )
        let deadline = fixture.plan.deadline.instant
        let justBefore = MonotonicInstant(uptimeNanoseconds: deadline.uptimeNanoseconds - 1)

        XCTAssertEqual(try request.validate(approval, in: liveContext, at: justBefore), .approve)
        for (context, instant, expected) in [
            (consumed, justBefore, DecisionValidationError.alreadyConsumed),
            (wrongAttempt, justBefore, .attemptMismatch),
            (wrongGeneration, justBefore, .generationMismatch),
            (liveContext, deadline, .expired)
        ] {
            XCTAssertThrowsError(try request.validate(approval, in: context, at: instant)) {
                XCTAssertEqual($0 as? DecisionValidationError, expected)
            }
        }
    }

    func testFailedSaveAndCleanupPreserveTheEffectForObservationOnlyRecovery() throws {
        let fixture = try DeterministicOperationFixture(namespace: 122)
        let now = fixture.clock.now()
        let running = try fixture.runningSnapshot()
        let intent = try fixture.effectIntent(for: running)
        let prepared = try fixture.reduce(running, .effectIntended(intent, at: now))
        let submitted = try fixture.reduce(
            prepared, .effectSubmitted(effectID: intent.effectID, attemptID: prepared.attemptID, at: now)
        )
        let received = try fixture.reduce(
            submitted, .effectAcknowledged(fixture.receipt(for: submitted, intent: intent), attemptID: submitted.attemptID)
        )
        let prematureCommit = try fixture.commit(for: received)
        XCTAssertThrowsError(try fixture.transition(received, to: .succeeded, evidence: .committed(prematureCommit, at: now))) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
            XCTAssertEqual(($0 as? Failure)?.effectCertainty, .unknown)
        }
        let observation = fixture.observation(for: received, intent: intent)
        let observed = try fixture.reduce(received, .effectObserved(observation, attemptID: received.attemptID))
        let primary = fixture.failure(.persistenceFailure, for: observed, certainty: .unknown, domain: .persistence)
        let cleanup = fixture.failure(.backendFailure, for: observed, certainty: .unavailable, domain: .artifact)
        var faults = DeterministicFaultInjector(faults: [.save: .failure(primary), .cleanup: .failure(cleanup)])
        guard case .failure(let saveFailure)? = faults.visit(.save) else {
            return XCTFail("Expected the configured save fault")
        }
        var cleanupLedger = SyntheticCleanupLedger(primaryResult: .failure(saveFailure))
        cleanupLedger.record(faults.visit(.cleanup))
        XCTAssertEqual(cleanupLedger.reportedResult, .failure(primary))
        XCTAssertEqual(cleanupLedger.cleanupFailures, [cleanup])
        XCTAssertEqual(faults.visited, [.save, .cleanup])

        let recovery = try fixture.transition(observed, to: .recoveryRequired, evidence: .uncertainOutcome(.commitOutcomeUnknown))
        let observing = try fixture.transition(recovery, to: .running, evidence: .beginObserveOnlyReconciliation)
        XCTAssertEqual(observing.executionMode, .observationOnly)
        XCTAssertEqual(observing.effects, observed.effects)
        XCTAssertNil(observing.completion)
        XCTAssertThrowsError(
            try fixture.reduce(observing, .effectSubmitted(effectID: intent.effectID, attemptID: observing.attemptID, at: now))
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let incompleteCommit = try fixture.commit(for: observing)
        XCTAssertThrowsError(try fixture.transition(observing, to: .succeeded, evidence: .committed(incompleteCommit, at: now))) {
            XCTAssertEqual(($0 as? Failure)?.code, .unknownOutcome)
            XCTAssertEqual(($0 as? Failure)?.effectCertainty, .unknown)
        }
        let commit = try fixture.commit(for: observing, observedEffectIDs: [intent.effectID])
        let proved = try fixture.transition(observing, to: .succeeded, evidence: .committed(commit, at: fixture.plan.deadline.instant))
        XCTAssertEqual(proved.completion, commit)
        XCTAssertEqual(proved.effects.map(\.intent), [intent])
        XCTAssertEqual(proved.attemptID, received.attemptID)
        XCTAssertEqual(observed.state, .running)
        XCTAssertNil(observed.completion)
    }
}
