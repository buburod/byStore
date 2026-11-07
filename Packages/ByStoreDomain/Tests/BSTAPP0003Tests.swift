import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTAPP0003Tests: XCTestCase {
    func testMonotonicDeadlineUsesInjectedClockAndInclusiveExpiry() throws {
        let clock = FixedMonotonicClock(instant: MonotonicInstant(uptimeNanoseconds: 90))
        let deadline = try MonotonicDeadline.after(nanoseconds: 10, using: clock)

        XCTAssertEqual(deadline.instant, MonotonicInstant(uptimeNanoseconds: 100))
        XCTAssertFalse(deadline.isExpired(at: MonotonicInstant(uptimeNanoseconds: 99)))
        XCTAssertTrue(deadline.isExpired(at: MonotonicInstant(uptimeNanoseconds: 100)))
        XCTAssertTrue(deadline.isExpired(at: MonotonicInstant(uptimeNanoseconds: 101)))
    }

    func testMonotonicDeadlineRejectsNanosecondOverflow() {
        let clock = FixedMonotonicClock(instant: MonotonicInstant(uptimeNanoseconds: .max))

        XCTAssertThrowsError(try MonotonicDeadline.after(nanoseconds: 1, using: clock)) {
            XCTAssertEqual($0 as? MonotonicDeadlineError, .overflow)
        }
    }

    func testDecisionAnswerMustBeLiveForTheSameOperationAttemptAndGeneration() throws {
        let fixture = try DecisionFixture()
        let wrongRequestAnswer = DecisionAnswer(
            requestID: Self.decisionID(12),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: fixture.generations,
            choice: .approve
        )
        XCTAssertThrowsError(
            try fixture.request.validate(wrongRequestAnswer, in: fixture.context, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .requestMismatch)
        }

        let wrongOperationAnswer = fixture.makeAnswer(replacingOperationID: Self.operationID(9))
        XCTAssertThrowsError(
            try fixture.request.validate(wrongOperationAnswer, in: fixture.context, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .operationMismatch)
        }

        let changedGeneration = ContextGenerations(
            account: AccountGeneration(rawValue: 8),
            device: DeviceGeneration(rawValue: 12)
        )
        let staleContext = DecisionValidationContext(
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: changedGeneration
        )
        XCTAssertThrowsError(try fixture.request.validate(fixture.answer, in: staleContext, at: fixture.now)) {
            XCTAssertEqual($0 as? DecisionValidationError, .generationMismatch)
        }

        let changedAnswerGeneration = fixture.makeAnswer(
            replacingGenerations: ContextGenerations(
                account: AccountGeneration(rawValue: 8),
                device: DeviceGeneration(rawValue: 11)
            )
        )
        XCTAssertThrowsError(
            try fixture.request.validate(changedAnswerGeneration, in: fixture.context, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .generationMismatch)
        }

        let wrongAttemptAnswer = fixture.makeAnswer(replacingAttemptID: Self.attemptID(10))
        XCTAssertThrowsError(
            try fixture.request.validate(wrongAttemptAnswer, in: fixture.context, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .attemptMismatch)
        }
    }

    func testDecisionAnswerExpiresJustBeforeAtAndAfterDeadline() throws {
        let fixture = try DecisionFixture()
        let justBefore = MonotonicInstant(uptimeNanoseconds: 99)
        let atDeadline = MonotonicInstant(uptimeNanoseconds: 100)
        let justAfter = MonotonicInstant(uptimeNanoseconds: 101)

        XCTAssertEqual(try fixture.request.validate(fixture.answer, in: fixture.context, at: justBefore), .approve)
        XCTAssertThrowsError(try fixture.request.validate(fixture.answer, in: fixture.context, at: atDeadline)) {
            XCTAssertEqual($0 as? DecisionValidationError, .expired)
        }
        XCTAssertThrowsError(try fixture.request.validate(fixture.answer, in: fixture.context, at: justAfter)) {
            XCTAssertEqual($0 as? DecisionValidationError, .expired)
        }
    }

    func testConsumedDecisionRequestRejectsDuplicateAnswerWithoutConsumingItself() throws {
        let fixture = try DecisionFixture()
        let consumedContext = DecisionValidationContext(
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: fixture.generations,
            consumedRequestIDs: [fixture.request.id]
        )
        XCTAssertThrowsError(
            try fixture.request.validate(fixture.answer, in: consumedContext, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .alreadyConsumed)
        }

        XCTAssertEqual(try fixture.request.validate(fixture.answer, in: fixture.context, at: fixture.now), .approve)
        XCTAssertTrue(fixture.context.consumedRequestIDs.isEmpty)
    }

    func testDecisionRejectsUnrequestedChoiceAndMalformedChoiceLists() throws {
        let fixture = try DecisionFixture()
        let unrequested = fixture.makeAnswer(replacingChoice: .reject)
        XCTAssertThrowsError(try fixture.request.validate(unrequested, in: fixture.context, at: fixture.now)) {
            XCTAssertEqual($0 as? DecisionValidationError, .choiceNotOffered)
        }

        XCTAssertThrowsError(try DecisionFixture.makeRequest(choices: [])) {
            XCTAssertEqual($0 as? DecisionRequestError, .noChoices)
        }
        XCTAssertThrowsError(try DecisionFixture.makeRequest(choices: [.approve, .approve])) {
            XCTAssertEqual($0 as? DecisionRequestError, .duplicateChoices)
        }
    }

    func testCancellationChoiceIsAnExplicitAnswerAndUnavailableIsNotSuccess() throws {
        let fixture = try DecisionFixture(choices: [.cancelOperation])
        let answer = fixture.makeAnswer(replacingChoice: .cancelOperation)
        XCTAssertEqual(try fixture.request.validate(answer, in: fixture.context, at: fixture.now), .cancelOperation)

        let unavailable = Failure(
            classification: FailureClassification(
                domain: .device,
                code: .unavailable,
                phase: .acquiring,
                retry: .userAction,
                effectCertainty: .unavailable,
                recoveryAction: .chooseSupportedCapability
            )
        )
        XCTAssertEqual(unavailable.code, .unavailable)
        XCTAssertEqual(unavailable.effectCertainty, .unavailable)
        XCTAssertNotEqual(unavailable.effectCertainty, .confirmed)
    }

    func testCancellationErrorNormalizesWithoutErasingUnknownEffect() throws {
        let fixture = try DecisionFixture()
        let cancellation = Failure.normalized(
            CancellationError(),
            as: FailureClassification(
                domain: .transport,
                code: .transportFailure,
                phase: .transferring,
                retry: .safeRead,
                effectCertainty: .unknown,
                recoveryAction: .retrySafeRead
            ),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID
        )

        XCTAssertEqual(cancellation.domain, .cancellation)
        XCTAssertEqual(cancellation.code, .cancelled)
        XCTAssertEqual(cancellation.phase, .transferring)
        XCTAssertEqual(cancellation.retry, .afterReconciliation)
        XCTAssertEqual(cancellation.effectCertainty, .unknown)
        XCTAssertEqual(cancellation.recoveryAction, .reconcileEffect)
        XCTAssertNil(cancellation.backendCode)
    }

    func testFailureSerializationPreservesNumericCodeAndCertaintyButRedactsRawErrors() throws {
        let secret = "OTP-secret-canary-8391"
        let rawMessage = "raw backend response with token \(secret)"
        let backendError = NSError(
            domain: "private.backend.domain.\(secret)",
            code: -73,
            userInfo: [NSLocalizedDescriptionKey: rawMessage, "credential": secret]
        )
        let failure = Failure.normalized(
            backendError,
            as: FailureClassification(
                domain: .device,
                code: .backendFailure,
                phase: .observing,
                retry: .afterReconciliation,
                effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            ),
            operationID: Self.operationID(1),
            attemptID: Self.attemptID(2)
        )

        XCTAssertEqual(failure.backendCode, -73)
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertEqual(failure.retry, .afterReconciliation)
        let encoded = try JSONEncoder().encode(failure)
        let serialized = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(serialized.contains(secret))
        XCTAssertFalse(serialized.contains(rawMessage))
        XCTAssertFalse(serialized.contains("private.backend.domain"))
        XCTAssertEqual(try JSONDecoder().decode(Failure.self, from: encoded), failure)
    }

    func testPartialUnknownUnavailableAndCancelledCertaintyRemainDistinct() {
        let expected: [EffectCertainty] = [.partial, .unknown, .unavailable, .cancelled]
        XCTAssertEqual(Set(expected).count, expected.count)
        XCTAssertNotEqual(EffectCertainty.partial, .confirmed)
        XCTAssertNotEqual(EffectCertainty.unknown, .confirmed)
    }

    private static func operationID(_ suffix: UInt8) -> OperationID {
        OperationID(rawValue: uuid(suffix))
    }

    private static func attemptID(_ suffix: UInt8) -> AttemptID {
        AttemptID(rawValue: uuid(suffix))
    }

    private static func decisionID(_ suffix: UInt8) -> DecisionID {
        DecisionID(rawValue: uuid(suffix))
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }

    private struct FixedMonotonicClock: MonotonicClock {
        let instant: MonotonicInstant

        func now() -> MonotonicInstant {
            instant
        }
    }

    private struct DecisionFixture {
        let operationID = BSTAPP0003Tests.operationID(1)
        let attemptID = BSTAPP0003Tests.attemptID(2)
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 7),
            device: DeviceGeneration(rawValue: 11)
        )
        let now = MonotonicInstant(uptimeNanoseconds: 50)
        let request: DecisionRequest
        let context: DecisionValidationContext
        let answer: DecisionAnswer

        init(choices: [DecisionChoice] = [.approve]) throws {
            let id = BSTAPP0003Tests.decisionID(3)
            request = try DecisionRequest(
                id: id,
                operationID: operationID,
                attemptID: attemptID,
                generations: generations,
                deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)),
                choices: choices
            )
            context = DecisionValidationContext(
                operationID: operationID,
                attemptID: attemptID,
                generations: generations
            )
            answer = DecisionAnswer(
                requestID: id,
                operationID: operationID,
                attemptID: attemptID,
                generations: generations,
                choice: choices[0]
            )
        }

        static func makeRequest(choices: [DecisionChoice]) throws -> DecisionRequest {
            try DecisionRequest(
                id: BSTAPP0003Tests.decisionID(3),
                operationID: BSTAPP0003Tests.operationID(1),
                attemptID: BSTAPP0003Tests.attemptID(2),
                generations: ContextGenerations(),
                deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)),
                choices: choices
            )
        }

        func makeAnswer(
            replacingOperationID operationID: OperationID? = nil,
            replacingAttemptID attemptID: AttemptID? = nil,
            replacingGenerations generations: ContextGenerations? = nil,
            replacingChoice choice: DecisionChoice? = nil
        ) -> DecisionAnswer {
            DecisionAnswer(
                requestID: request.id,
                operationID: operationID ?? self.operationID,
                attemptID: attemptID ?? self.attemptID,
                generations: generations ?? self.generations,
                choice: choice ?? answer.choice
            )
        }
    }
}
