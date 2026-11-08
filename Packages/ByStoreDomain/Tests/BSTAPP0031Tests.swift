import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTAPP0031Tests: XCTestCase {
    func testAppShellContractsAreSendableAndDoNotExposeRawRouteOrDecisionSerialization() {
        requireSendable(LaunchInput.self)
        requireSendable(LaunchSnapshot.self)
        requireSendable(UntrustedRoute.self)
        requireSendable(RouteDecision.self)
        requireSendable(AppScenePhase.self)
        requireSendable((any AppShellPort).self)
        requireSendable((any DecisionPort).self)

        XCTAssertFalse(isEncodable(UntrustedRoute.self))
        XCTAssertFalse(isEncodable(RouteNonce.self))
        XCTAssertFalse(isEncodable(DecisionRequest.self))
        XCTAssertFalse(isEncodable(DecisionAnswer.self))
        XCTAssertEqual(
            RegisteredRouteHost.allCases,
            [.install, .source, .pairing, .certificate, .backupResponse, .action]
        )
        XCTAssertEqual(AppScenePhase.allCases, [.active, .inactive, .background])
    }

    func testAppShellPortCarriesLaunchRouteAndSceneValues() async throws {
        let action = PendingActionReference(id: uuid(1))
        let routeNonce = RouteNonce(id: uuid(2))
        let launch = LaunchInput(sceneReason: .externalAction, pendingAction: action)
        let snapshot = LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .notReady,
            interruptedOperationIDs: [operationID(3)],
            onboardingSteps: [.pairing, .externalVPN]
        )
        let route = UntrustedRoute(
            host: .backupResponse,
            actionReference: action,
            nonce: routeNonce
        )
        let shell = ShellSpy(snapshot: snapshot, routeDecision: .confirmation(action))

        let bootstrapped = try await shell.bootstrap(launch)
        let routeDecision = try await shell.route(route, interaction: .foreground)
        let receivedLaunch = await shell.receivedLaunch()
        let receivedRoute = await shell.receivedRoute()
        XCTAssertEqual(bootstrapped, snapshot)
        XCTAssertEqual(routeDecision, .confirmation(action))
        XCTAssertEqual(receivedLaunch, launch)
        XCTAssertEqual(receivedRoute, route)

        await shell.transition(.active)
        await shell.transition(.inactive)
        await shell.transition(.background)
        let phases = await shell.receivedPhases()
        XCTAssertEqual(phases, [.active, .inactive, .background])
    }

    func testAppShellBootstrapPreservesInjectedStorageFailure() async throws {
        let failure = Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .persistenceFailure,
                phase: .acquiring,
                retry: .afterReconciliation,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ),
            operationID: operationID(31)
        )
        let shell = ShellSpy(
            snapshot: LaunchSnapshot(
                schemaReadiness: .notReady,
                configurationReadiness: .notReady,
                interruptedOperationIDs: [],
                onboardingSteps: []
            ),
            routeDecision: .confirmation(PendingActionReference(id: uuid(32))),
            bootstrapFailure: failure
        )

        do {
            _ = try await shell.bootstrap(LaunchInput(sceneReason: .processStart))
            XCTFail("A startup storage failure must remain typed and visible to the caller.")
        } catch {
            XCTAssertEqual(error as? Failure, failure)
        }
    }

    func testAppShellDecisionAnswerRejectsMismatchedAndDuplicateCallbacks() async throws {
        let fixture = try DecisionFixture()
        let shell = ShellSpy(
            snapshot: fixture.launchSnapshot,
            routeDecision: .preview(fixture.actionReference)
        )

        do {
            try await shell.answer(decisionID(77), with: fixture.answer)
            XCTFail("A callback for another decision must be rejected.")
        } catch {
            XCTAssertEqual(error as? DecisionValidationError, .requestMismatch)
        }

        try await shell.answer(fixture.request.id, with: fixture.answer)
        do {
            try await shell.answer(fixture.request.id, with: fixture.answer)
            XCTFail("The same in-flight decision must complete at most once.")
        } catch {
            XCTAssertEqual(error as? DecisionValidationError, .alreadyConsumed)
        }
    }

    func testDecisionPortReturnsAttemptBoundAnswerAndPreservesInteractionPolicy() async throws {
        let fixture = try DecisionFixture()
        let port = DecisionPortSpy(outcome: .answer(fixture.answer))

        let answer = try await port.request(fixture.request, interaction: .foreground)

        XCTAssertEqual(answer, fixture.answer)
        XCTAssertEqual(
            try fixture.request.validate(answer, in: fixture.context, at: fixture.now),
            .approve
        )
        let calls = await port.calls()
        XCTAssertEqual(calls, [DecisionCall(requestID: fixture.request.id, interaction: .foreground)])
    }

    func testDecisionValidationRejectsRequestOperationAttemptGenerationAndChoiceMismatches() throws {
        let fixture = try DecisionFixture()

        let wrongRequest = fixture.answer.replacing(requestID: decisionID(91))
        assertValidationError(.requestMismatch, request: fixture.request, answer: wrongRequest, fixture: fixture)

        let wrongOperation = fixture.answer.replacing(operationID: operationID(92))
        assertValidationError(.operationMismatch, request: fixture.request, answer: wrongOperation, fixture: fixture)

        let wrongAttempt = fixture.answer.replacing(attemptID: attemptID(93))
        assertValidationError(.attemptMismatch, request: fixture.request, answer: wrongAttempt, fixture: fixture)

        let wrongGeneration = fixture.answer.replacing(
            generations: ContextGenerations(account: AccountGeneration(rawValue: 9))
        )
        assertValidationError(.generationMismatch, request: fixture.request, answer: wrongGeneration, fixture: fixture)

        let staleContext = DecisionValidationContext(
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 9))
        )
        XCTAssertThrowsError(
            try fixture.request.validate(fixture.answer, in: staleContext, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .generationMismatch)
        }

        let unofferedChoice = fixture.answer.replacing(choice: .retry)
        assertValidationError(.choiceNotOffered, request: fixture.request, answer: unofferedChoice, fixture: fixture)
    }

    func testDecisionValidationRejectsExpiredAndAlreadyConsumedResponses() throws {
        let fixture = try DecisionFixture()
        let deadline = MonotonicInstant(uptimeNanoseconds: 100)

        XCTAssertThrowsError(
            try fixture.request.validate(fixture.answer, in: fixture.context, at: deadline)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .expired)
        }

        let consumed = DecisionValidationContext(
            operationID: fixture.operationID,
            attemptID: fixture.attemptID,
            generations: fixture.generations,
            consumedRequestIDs: [fixture.request.id]
        )
        XCTAssertThrowsError(
            try fixture.request.validate(fixture.answer, in: consumed, at: fixture.now)
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, .alreadyConsumed)
        }
    }

    func testDecisionPortPreservesTypedUnavailableCancelledAndUnknownFailures() async throws {
        let fixture = try DecisionFixture()
        let unavailable = Failure(
            classification: FailureClassification(
                domain: .userInteraction,
                code: .unavailable,
                phase: .awaitingDecision,
                retry: .userAction,
                effectCertainty: .unavailable,
                recoveryAction: .chooseSupportedCapability
            ),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID
        )
        let unavailablePort = DecisionPortSpy(outcome: .failure(unavailable))

        do {
            _ = try await unavailablePort.request(fixture.request, interaction: .backgroundReadOnly)
            XCTFail("A headless decision must remain unavailable.")
        } catch {
            let failure = try XCTUnwrap(error as? Failure)
            XCTAssertEqual(failure.domain, .userInteraction)
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.phase, .awaitingDecision)
            XCTAssertEqual(failure.retry, .userAction)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
            XCTAssertEqual(failure.recoveryAction, .chooseSupportedCapability)
        }

        let cancellation = Failure.normalized(
            CancellationError(),
            as: FailureClassification(
                domain: .userInteraction,
                code: .unavailable,
                phase: .awaitingDecision,
                retry: .userAction,
                effectCertainty: .cancelled,
                recoveryAction: .chooseSupportedCapability
            ),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID
        )
        let cancellationPort = DecisionPortSpy(outcome: .failure(cancellation))

        do {
            _ = try await cancellationPort.request(fixture.request, interaction: .foreground)
            XCTFail("Cancellation must not produce a decision answer.")
        } catch {
            let failure = try XCTUnwrap(error as? Failure)
            XCTAssertEqual(failure.domain, .cancellation)
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .cancelled)
        }

        let secret = "decision-secret-canary-8391"
        let redactedFailure = Failure.normalized(
            NSError(
                domain: "private.decision.backend.\(secret)",
                code: -31,
                userInfo: [NSLocalizedDescriptionKey: "raw answer payload \(secret)"]
            ),
            as: FailureClassification(
                domain: .userInteraction,
                code: .backendFailure,
                phase: .awaitingDecision,
                retry: .afterReconciliation,
                effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            ),
            operationID: fixture.operationID,
            attemptID: fixture.attemptID
        )
        let uncertainPort = DecisionPortSpy(outcome: .failure(redactedFailure))
        do {
            _ = try await uncertainPort.request(fixture.request, interaction: .foreground)
            XCTFail("An uncertain result must remain a failure requiring reconciliation.")
        } catch {
            let failure = try XCTUnwrap(error as? Failure)
            XCTAssertEqual(failure, redactedFailure)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.retry, .afterReconciliation)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
        }

        let serialized = try JSONEncoder().encode(redactedFailure)
        let text = try XCTUnwrap(String(data: serialized, encoding: .utf8))
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains("private.decision.backend"))
        XCTAssertEqual(try JSONDecoder().decode(Failure.self, from: serialized), redactedFailure)
    }

    func testDecisionValidationPreservesExplicitCancellationChoiceWithoutTreatingItAsApproval() throws {
        let fixture = try DecisionFixture(choices: [.cancelOperation])
        let answer = fixture.answer.replacing(choice: .cancelOperation)

        XCTAssertEqual(
            try fixture.request.validate(answer, in: fixture.context, at: fixture.now),
            .cancelOperation
        )
        XCTAssertNotEqual(DecisionChoice.cancelOperation, DecisionChoice.approve)
    }

    private func assertValidationError(
        _ expected: DecisionValidationError,
        request: DecisionRequest,
        answer: DecisionAnswer,
        fixture: DecisionFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try request.validate(answer, in: fixture.context, at: fixture.now),
            file: file,
            line: line
        ) {
            XCTAssertEqual($0 as? DecisionValidationError, expected, file: file, line: line)
        }
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    private func uuid(_ byte: UInt8) -> UUID { Self.uuid(byte) }
    private func operationID(_ byte: UInt8) -> OperationID { OperationID(rawValue: uuid(byte)) }
    private func attemptID(_ byte: UInt8) -> AttemptID { AttemptID(rawValue: uuid(byte)) }
    private func decisionID(_ byte: UInt8) -> DecisionID { DecisionID(rawValue: uuid(byte)) }

    private func requireSendable<T: Sendable>(_ type: T.Type) {}
    private func isEncodable<T>(_ type: T.Type) -> Bool { type is any Encodable.Type }
}

private struct DecisionCall: Equatable, Sendable {
    let requestID: DecisionID
    let interaction: InteractionPolicy
}

private actor DecisionPortSpy: DecisionPort {
    enum Outcome: Sendable {
        case answer(DecisionAnswer)
        case failure(Failure)
    }

    private let outcome: Outcome
    private var recordedCalls: [DecisionCall] = []

    init(outcome: Outcome) {
        self.outcome = outcome
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        recordedCalls.append(DecisionCall(requestID: request.id, interaction: interaction))
        switch outcome {
        case let .answer(answer): return answer
        case let .failure(failure): throw failure
        }
    }

    func calls() -> [DecisionCall] { recordedCalls }
}

private actor ShellSpy: AppShellPort {
    private let snapshot: LaunchSnapshot
    private let routeDecision: RouteDecision
    private let bootstrapFailure: Failure?
    private var launchInput: LaunchInput?
    private var routeInput: UntrustedRoute?
    private var phases: [AppScenePhase] = []
    private var answeredDecisionIDs: Set<DecisionID> = []

    init(snapshot: LaunchSnapshot, routeDecision: RouteDecision, bootstrapFailure: Failure? = nil) {
        self.snapshot = snapshot
        self.routeDecision = routeDecision
        self.bootstrapFailure = bootstrapFailure
    }

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        launchInput = launch
        if let bootstrapFailure { throw bootstrapFailure }
        return snapshot
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        routeInput = input
        return routeDecision
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        guard answer.requestID == request else { throw DecisionValidationError.requestMismatch }
        guard answeredDecisionIDs.insert(request).inserted else { throw DecisionValidationError.alreadyConsumed }
    }

    func transition(_ phase: AppScenePhase) async {
        phases.append(phase)
    }

    func receivedLaunch() -> LaunchInput? { launchInput }
    func receivedRoute() -> UntrustedRoute? { routeInput }
    func receivedPhases() -> [AppScenePhase] { phases }
}

private struct DecisionFixture {
    let operationID: OperationID
    let attemptID: AttemptID
    let generations: ContextGenerations
    let request: DecisionRequest
    let answer: DecisionAnswer
    let context: DecisionValidationContext
    let now: MonotonicInstant
    let actionReference: PendingActionReference

    var launchSnapshot: LaunchSnapshot {
        LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .ready,
            interruptedOperationIDs: [operationID],
            onboardingSteps: []
        )
    }

    init(choices: [DecisionChoice] = [.approve, .reject]) throws {
        operationID = OperationID(rawValue: Self.uuid(20))
        attemptID = AttemptID(rawValue: Self.uuid(21))
        generations = ContextGenerations(
            account: AccountGeneration(rawValue: 4),
            device: DeviceGeneration(rawValue: 8)
        )
        now = MonotonicInstant(uptimeNanoseconds: 99)
        request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(22)),
            operationID: operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)),
            choices: choices
        )
        answer = DecisionAnswer(
            requestID: request.id,
            operationID: operationID,
            attemptID: attemptID,
            generations: generations,
            choice: choices[0]
        )
        context = DecisionValidationContext(
            operationID: operationID,
            attemptID: attemptID,
            generations: generations
        )
        actionReference = PendingActionReference(id: Self.uuid(23))
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}

private extension DecisionAnswer {
    func replacing(
        requestID: DecisionID? = nil,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        generations: ContextGenerations? = nil,
        choice: DecisionChoice? = nil
    ) -> DecisionAnswer {
        DecisionAnswer(
            requestID: requestID ?? self.requestID,
            operationID: operationID ?? self.operationID,
            attemptID: attemptID ?? self.attemptID,
            generations: generations ?? self.generations,
            choice: choice ?? self.choice
        )
    }
}
