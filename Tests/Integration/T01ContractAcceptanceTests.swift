import ByStoreDomain
import XCTest

final class T01ContractAcceptanceTests: XCTestCase {
    // The operation state transition contract in docs/ARCHITECTURE.md is the oracle.
    private let successors: [OperationState: Set<OperationState>] = [
        .created: [.queued, .failed, .cancelled],
        .queued: [.waitingPrerequisites, .running, .cancelled, .failed],
        .waitingPrerequisites: [.queued, .failed, .cancelled],
        .running: [.waitingPrerequisites, .cancelling, .failed, .succeeded, .interrupted, .recoveryRequired],
        .cancelling: [.cancelled, .failed, .succeeded, .interrupted, .recoveryRequired],
        .interrupted: [.queued, .cancelled, .failed, .recoveryRequired],
        .recoveryRequired: [.running, .queued, .failed, .cancelled, .succeeded],
        .cancelled: [],
        .failed: [],
        .succeeded: []
    ]

    func testEveryStatePairAgainstTheIndependentContract() throws {
        let fixture = try BSTOPS0001Tests.Fixture()
        let states = OperationState.allCases
        XCTAssertEqual(Set(states), Set(successors.keys))
        var accepted = 0
        var rejected = 0

        for source in states {
            let expected = try XCTUnwrap(successors[source])
            XCTAssertEqual(source.legalSuccessors, expected, "\(source)")
            let snapshot = fixture.snapshot(state: source)
            for target in states {
                let edge = "\(source) → \(target)"
                let evidence = fixture.validEvidence(from: source, to: target, snapshot: snapshot)
                let event = fixture.event(snapshot, .transition(to: target, evidence: evidence))
                if expected.contains(target) {
                    let result = try fixture.reducer.reduce(snapshot, event)
                    XCTAssertEqual(result.state, target, edge)
                    XCTAssertEqual(result.revision.rawValue, snapshot.revision.rawValue + 1, edge)
                    XCTAssertEqual(result.plan, snapshot.plan, edge)
                    XCTAssertEqual(result.effects, snapshot.effects, edge)
                    XCTAssertEqual(try fixture.reducer.reduce(snapshot, event), result, edge)
                    assertRejection(.staleGeneration, fixture: fixture, snapshot: result, event: event, edge: edge)
                    accepted += 1
                } else {
                    assertRejection(.invariantViolation, fixture: fixture, snapshot: snapshot, event: event, edge: edge)
                    rejected += 1
                }
            }
        }
        XCTAssertEqual(accepted, 30)
        XCTAssertEqual(rejected, 70)
    }

    func testEveryLegalEdgeRequiresItsOwnEvidenceAndCurrentOperationAttemptAndRevision() throws {
        let fixture = try BSTOPS0001Tests.Fixture()

        for source in OperationState.allCases {
            let snapshot = fixture.snapshot(state: source)
            for target in try XCTUnwrap(successors[source]) {
                let edge = "\(source) → \(target)"
                let evidence = fixture.validEvidence(from: source, to: target, snapshot: snapshot)
                let wrongEvidence = fixture.event(
                    snapshot, .transition(to: target, evidence: .planAdmitted(fixture.admission(for: snapshot)))
                )
                // Admission is valid evidence for only one edge. Exercise that edge with a
                // different evidence kind rather than a malformed instance of the right kind.
                let wrongTransition = source == .created && target == .queued
                    ? fixture.event(snapshot, .transition(to: target, evidence: .callsDrained))
                    : wrongEvidence
                assertRejection(.invariantViolation, fixture: fixture, snapshot: snapshot, event: wrongTransition, edge: edge)

                let payload = OperationEventPayload.transition(to: target, evidence: evidence)
                let unrelatedEvents = [
                    OperationEvent(
                        operationID: BSTOPS0001Tests.Fixture.operationID(77),
                        attemptID: snapshot.attemptID,
                        expectedRevision: snapshot.revision,
                        payload: payload
                    ),
                    OperationEvent(
                        operationID: snapshot.operationID,
                        attemptID: BSTOPS0001Tests.Fixture.attemptID(77),
                        expectedRevision: snapshot.revision,
                        payload: payload
                    ),
                    OperationEvent(
                        operationID: snapshot.operationID,
                        attemptID: snapshot.attemptID,
                        expectedRevision: EventSequence(rawValue: snapshot.revision.rawValue + 1),
                        payload: payload
                    )
                ]
                for event in unrelatedEvents {
                    assertRejection(.staleGeneration, fixture: fixture, snapshot: snapshot, event: event, edge: edge)
                }
            }
        }
    }

    private func assertRejection(
        _ code: FailureCode,
        fixture: BSTOPS0001Tests.Fixture,
        snapshot: OperationSnapshot,
        event: OperationEvent,
        edge: String
    ) {
        do {
            _ = try fixture.reducer.reduce(snapshot, event)
            XCTFail("Accepted invalid event for \(edge)")
        } catch {
            guard let failure = error as? Failure else {
                XCTFail("Expected a typed failure for \(edge)")
                return
            }
            XCTAssertEqual(failure.code, code, edge)
            XCTAssertEqual(failure.operationID, snapshot.operationID, edge)
            XCTAssertEqual(failure.attemptID, snapshot.attemptID, edge)
            XCTAssertEqual(failure.scope, snapshot.scope, edge)
            XCTAssertThrowsError(try fixture.reducer.reduce(snapshot, event), edge) {
                XCTAssertEqual($0 as? Failure, failure, edge)
            }
        }
    }
}
