import ByStoreDomain
@testable import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTACC0004Tests: XCTestCase {
    func testOfferedDeliveryMethodsAndPushedCodePreserveExactBindings() async throws {
        let f = try ChallengeFixture(maximumResends: 2)
        for offer in [f.trusted, f.sms, f.voice, f.pushed] {
            let result = try await f.workflow.select(offer, interaction: .foreground)
            XCTAssertEqual(result, .waitingForCode(offer.method))
        }
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions.map(\.action), [.delivery(f.trusted), .delivery(f.sms), .delivery(f.voice)])
        XCTAssertTrue(submissions.allSatisfy { $0.challenge == f.challenge && $0.revision == f.progress.revision })
        XCTAssertEqual(Set(submissions.map(\.id)).count, 3)
        assertRedacted(f.sms)
        assertRedacted(submissions[1])
    }

    func testResendsAreExplicitAndShareOneAttemptBudgetAcrossChannels() async throws {
        let f = try ChallengeFixture(maximumResends: 1)
        let first = try await f.workflow.select(f.sms, interaction: .foreground)
        let resend = try await f.workflow.select(f.voice, interaction: .foreground)
        let refused = try await f.workflow.select(f.trusted, interaction: .foreground)
        XCTAssertEqual(first, .waitingForCode(.sms))
        XCTAssertEqual(resend, .waitingForCode(.voice))
        XCTAssertEqual(refused, .resendLimitReached)
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions.map(\.action), [.delivery(f.sms), .delivery(f.voice)])
    }

    func testHeadlessDeliveryAndAnswerDeferBeforeAnyServiceCall() async throws {
        let f = try ChallengeFixture()
        let delivery = try await f.workflow.select(f.sms, interaction: .backgroundReadOnly)
        let answer = try await f.workflow.answer(f.answer(), for: f.sms, interaction: .backgroundReadOnly)
        XCTAssertEqual(delivery, .deferred)
        XCTAssertEqual(answer, .deferred)
        let submissions = await f.peer.submissions
        XCTAssertTrue(submissions.isEmpty)
    }

    func testUnlistedPhoneAndCrossAttemptAnswersCannotReachTheService() async throws {
        let f = try ChallengeFixture()
        let stranger = TwoFactorMethods.Offer(method: .sms, destination: UUID())
        await expect(.userRejected, f) { _ = try await f.workflow.select(stranger, interaction: .foreground) }
        _ = try await f.workflow.select(f.sms, interaction: .foreground)
        await expect(.staleGeneration, f) {
            _ = try await f.workflow.answer(f.answer(operation: .init(operationID: f.challenge.operation.operationID,
                attemptID: .init(UUID()))), for: f.sms, interaction: .foreground)
        }
        await expect(.staleGeneration, f) {
            _ = try await f.workflow.answer(f.answer(), for: f.voice, interaction: .foreground)
        }
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions.map(\.action), [.delivery(f.sms)])
    }

    func testWrongCodeConsumesItsOpaqueHandleAndStopsAtTheAnswerLimit() async throws {
        let f = try ChallengeFixture(maximumAnswers: 2, mode: .invalidCode)
        _ = try await f.workflow.select(f.pushed, interaction: .foreground)
        let first = f.answer()
        let wrong = try await f.workflow.answer(first, for: f.pushed, interaction: .foreground)
        XCTAssertEqual(wrong, .invalidCode(remainingAnswers: 1))
        await expect(.userRejected, f) { _ = try await f.workflow.answer(first, for: f.pushed, interaction: .foreground) }
        let second = f.answer()
        let exhausted = try await f.workflow.answer(second, for: f.pushed, interaction: .foreground)
        let declined = try await f.workflow.answer(f.answer(), for: f.pushed, interaction: .foreground)
        XCTAssertEqual(exhausted, .answerLimitReached)
        XCTAssertEqual(declined, .answerLimitReached)
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions.map(\.action), [.answer(f.pushed, inputID: first.id), .answer(f.pushed, inputID: second.id)])
    }

    func testServiceLockoutAndAcceptedCodeAreDistinctTerminalOutcomes() async throws {
        for mode: ChallengePeer.Mode in [.locked, .accepted] {
            let f = try ChallengeFixture(mode: mode)
            _ = try await f.workflow.select(f.pushed, interaction: .foreground)
            let result = try await f.workflow.answer(f.answer(), for: f.pushed, interaction: .foreground)
            XCTAssertEqual(result, mode == .locked ? .locked : .codeAcceptedRequiresProof)
            await expect(.userRejected, f) { _ = try await f.workflow.select(f.trusted, interaction: .foreground) }
            let submissions = await f.peer.submissions
            XCTAssertEqual(submissions.count, 1)
        }
    }

    func testExpiryAndCancellationBeforeDispatchLeaveTheServiceUntouched() async throws {
        let elapsed = try ChallengeFixture()
        elapsed.clock.advance(to: elapsed.challenge.deadline.instant)
        await expect(.deadlineExceeded, elapsed) { _ = try await elapsed.workflow.select(elapsed.sms, interaction: .foreground) }
        let cancelled = try ChallengeFixture()
        await cancelled.workflow.cancel()
        await expect(.cancelled, cancelled) {
            _ = try await cancelled.workflow.select(cancelled.trusted, interaction: .foreground)
        }
        let elapsedSubmissions = await elapsed.peer.submissions
        let cancelledSubmissions = await cancelled.peer.submissions
        XCTAssertTrue(elapsedSubmissions.isEmpty)
        XCTAssertTrue(cancelledSubmissions.isEmpty)
    }

    func testDelayedOrForeignReceiptCannotAuthorizeAnOutcome() async throws {
        for mode: ChallengePeer.Mode in [.foreignReceipt, .cancelAfterSend, .advanceAfterSend] {
            let f = try ChallengeFixture(mode: mode)
            let task = Task {
                await self.expect(.unknownOutcome, f) { _ = try await f.workflow.select(f.trusted, interaction: .foreground) }
            }
            await task.value
            let submissions = await f.peer.submissions
            let pending = await f.workflow.pendingRecovery()
            XCTAssertEqual(pending, submissions.first)
            XCTAssertEqual(submissions.count, 1)
        }
    }

    func testDefinitiveDeliveryRefusalRemainsDistinctFromAnUncertainDispatch() async throws {
        let f = try ChallengeFixture(mode: .deliveryUnavailable)
        await expect(.unavailable, f) { _ = try await f.workflow.select(f.sms, interaction: .foreground) }
        let pending = await f.workflow.pendingRecovery()
        XCTAssertNil(pending)
        let delivered = try await f.workflow.select(f.voice, interaction: .foreground)
        XCTAssertEqual(delivered, .waitingForCode(.voice))
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions.map(\.action), [.delivery(f.sms), .delivery(f.voice)])
    }

    func testUnavailableAuthorityAfterDispatchRequiresExactReconciliation() async throws {
        let f = try ChallengeFixture(mode: .authorityUnavailableAfterSend)
        await expect(.unknownOutcome, f) { _ = try await f.workflow.select(f.sms, interaction: .foreground) }
        let recovery = await f.workflow.pendingRecovery()
        let pending = try XCTUnwrap(recovery)
        let submissions = await f.peer.submissions
        XCTAssertEqual(submissions, [pending])
        await f.peer.restoreAuthority()
        await expect(.unknownOutcome, f) { _ = try await f.workflow.select(f.sms, interaction: .foreground) }
        let unrelated = TwoFactorMethods.Submission(id: .init(rawValue: UUID()), challenge: f.challenge,
            revision: f.progress.revision, action: pending.action)
        await expect(.staleGeneration, f) { _ = try await f.workflow.reconcile(unrelated, deadline: f.challenge.deadline) }
        let resolved = try await f.workflow.reconcile(pending, deadline: f.challenge.deadline)
        XCTAssertEqual(resolved, .waitingForCode(.sms))
        let stillPending = await f.workflow.pendingRecovery()
        let after = await f.peer.submissions
        let observed = await f.peer.reconciliations
        XCTAssertNil(stillPending)
        XCTAssertEqual(after, [pending])
        XCTAssertEqual(observed, [pending])
    }

    func testRepairChallengeCannotBeInterpretedAsTwoFactor() throws {
        let f = try ChallengeFixture()
        let repairChallenge = try ChallengeID(rawValue: UUID(), operation: f.challenge.operation,
            scope: f.challenge.scope, kind: .accountRepair, permittedMethods: [.sms], deadline: f.challenge.deadline)
        let progress = try AccountChallengeProgress(operation: repairChallenge.operation, scope: repairChallenge.scope,
            revision: 1, progress: .waiting(repairChallenge))
        XCTAssertThrowsError(try TwoFactorMethods(progress: progress, offers: [f.sms], maximumResends: 1,
            maximumAnswers: 1, clock: f.clock, current: { _ in progress },
            dispatch: { _, _ in throw Unexpected() }, reconcile: { _, _ in throw Unexpected() })) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    private func expect(_ code: FailureCode, _ fixture: ChallengeFixture, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed challenge failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let attempt = problem.attemptID { XCTAssertEqual(attempt, fixture.challenge.operation.attemptID) }
            assertRedacted(problem)
        } catch {
            XCTFail("An unclassified error left the challenge boundary.", file: file, line: line)
        }
    }

    private func assertRedacted<Value>(_ value: Value) {
        XCTAssertFalse(String(describing: value).contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertFalse(String(reflecting: value).contains("11111111-2222-3333-4444-555555555555"))
    }
}

private struct Unexpected: Error {}

private struct ChallengeFixture: Sendable {
    let clock = ChallengeClock()
    let progress: AccountChallengeProgress
    let challenge: ChallengeID
    let trusted = TwoFactorMethods.Offer(method: .trustedDevice)
    let sms = TwoFactorMethods.Offer(method: .sms, destination: UUID(uuid: (17,17,17,17,34,34,51,51,68,68,85,85,85,85,85,85)))
    let voice = TwoFactorMethods.Offer(method: .voice, destination: UUID())
    let pushed = TwoFactorMethods.Offer(method: .pushedCode)
    let peer: ChallengePeer
    let workflow: TwoFactorMethods

    init(maximumResends: UInt8 = 1, maximumAnswers: UInt8 = 2, mode: ChallengePeer.Mode = .accepted) throws {
        let scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 3), sessionGeneration: .init(rawValue: 4))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        challenge = try ChallengeID(rawValue: UUID(), operation: operation, scope: scope, kind: .twoFactor,
            permittedMethods: Set(ChallengeMethod.allCases), deadline: .init(instant: .init(uptimeNanoseconds: 200)))
        progress = try AccountChallengeProgress(operation: operation, scope: scope, revision: 3, progress: .waiting(challenge))
        let peer = ChallengePeer(progress: progress, clock: clock, mode: mode)
        self.peer = peer
        workflow = try TwoFactorMethods(progress: progress, offers: [trusted, sms, voice, pushed],
            maximumResends: maximumResends, maximumAnswers: maximumAnswers, clock: clock,
            current: { _ in try await peer.current() }, dispatch: { try await peer.send($0, answer: $1) },
            reconcile: { submission, _ in await peer.reconcile(submission) })
    }

    func answer(operation: OperationIdentity? = nil) -> SecretInput {
        SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountChallenge,
            operation: operation ?? challenge.operation, scope: challenge.scope.scope,
            generations: challenge.scope.generations, deadline: challenge.deadline)
    }
}

private actor ChallengePeer {
    enum Mode: Equatable, Sendable {
        case accepted, invalidCode, locked, foreignReceipt, cancelAfterSend, advanceAfterSend, authorityUnavailableAfterSend, deliveryUnavailable
    }

    private let progress: AccountChallengeProgress
    private let clock: ChallengeClock
    private let mode: Mode
    private var authorityUnavailable = false
    private(set) var submissions: [TwoFactorMethods.Submission] = []
    private(set) var reconciliations: [TwoFactorMethods.Submission] = []

    init(progress: AccountChallengeProgress, clock: ChallengeClock, mode: Mode) {
        self.progress = progress
        self.clock = clock
        self.mode = mode
    }

    func current() throws -> AccountChallengeProgress {
        if authorityUnavailable {
            throw Failure(classification: .init(domain: .authentication, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
        }
        return progress
    }

    func send(_ submission: TwoFactorMethods.Submission, answer: SecretInput?) throws -> TwoFactorMethods.Receipt {
        submissions.append(submission)
        switch submission.action {
        case .delivery:
            guard answer == nil else { throw Unexpected() }
            if mode == .deliveryUnavailable, submissions.count == 1 {
                throw Failure(classification: .init(domain: .transport, code: .unavailable, phase: .submitted,
                    retry: .userAction, effectCertainty: .unavailable, recoveryAction: .none))
            }
            if mode == .cancelAfterSend { withUnsafeCurrentTask { $0?.cancel() } }
            if mode == .advanceAfterSend { clock.advance(to: submission.challenge.deadline.instant) }
            if mode == .authorityUnavailableAfterSend { authorityUnavailable = true }
            let returned = mode == .foreignReceipt
                ? TwoFactorMethods.Submission(id: .init(rawValue: UUID()), challenge: submission.challenge,
                    revision: submission.revision, action: submission.action)
                : submission
            return .init(submission: returned, result: .delivered)
        case .answer(_, let inputID):
            guard answer?.id == inputID, answer?.operation == submission.challenge.operation else { throw Unexpected() }
            switch mode {
            case .invalidCode: return .init(submission: submission, result: .invalidCode)
            case .locked: return .init(submission: submission, result: .locked)
            default: return .init(submission: submission, result: .codeAccepted)
            }
        }
    }

    func restoreAuthority() { authorityUnavailable = false }
    func reconcile(_ submission: TwoFactorMethods.Submission) -> TwoFactorMethods.Receipt {
        reconciliations.append(submission)
        return .init(submission: submission, result: .delivered)
    }
}

private final class ChallengeClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value = MonotonicInstant(uptimeNanoseconds: 100)
    func now() -> MonotonicInstant { lock.withLock { value } }
    func advance(to next: MonotonicInstant) { lock.withLock { value = next } }
}
