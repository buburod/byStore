import Foundation
import XCTest
import Combine
import ByStoreDomain
@testable import ByStore

@MainActor
final class BSTAPP0015Tests: XCTestCase {
    func testProviderDisclosureUsesTheSameExactSceneAssignmentAndOneUseAnswer() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 96)
        let account = fixture.identifiers.account()
        let installation = fixture.identifiers.installation()
        let row = try ProviderRegistryEntry(
            id: fixture.identifiers.observation().rawValue,
            name: "Synthetic provider",
            endpoint: ProviderRegistryEndpoint("https://provider.example/acquire?PRIVATE-QUERY")
        )
        let scope = ProviderScope(
            installationID: installation, owner: .account(account),
            revision: ProviderRevision(
                providerID: row.bridgedProviderID,
                configurationRevision: ProviderConfigurationRevision(rawValue: 1),
                generation: ProviderGeneration(rawValue: 1)
            )
        )
        let registryID = try ConfigSnapshotID(
            scope: Scope(installationID: installation),
            schemaVersion: SettingSchema.v1Version, revision: ConfigurationRevision(rawValue: 4)
        )
        let selection = AnisetteSelection.remote(rowID: row.id, providerID: row.bridgedProviderID)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let request = try DecisionRequest(
            id: fixture.identifiers.decision(), operationID: fixture.identifiers.operation(),
            attemptID: fixture.identifiers.attempt(), generations: generations,
            deadline: .after(nanoseconds: 10_000_000_000, using: fixture.clock),
            choices: [.approve, .reject]
        )
        let intent = try ProviderTransitionIntent(
            operation: OperationIdentity(operationID: request.operationID, attemptID: request.attemptID),
            scope: scope, selection: selection,
            settingsID: ConfigSnapshotID(
                scope: scope.protectedStorageScope(), schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 3)
            ),
            registryID: registryID, generations: generations, deadline: request.deadline
        )
        let disclosure = try RemoteProviderDisclosure(
            intent: intent, row: row,
            status: ProviderRuntimeStatus(
                scope: scope, revision: ProviderStateRevision(rawValue: 2), generations: generations,
                selection: selection, availability: .available, localCapability: .unknown,
                endpointDigest: row.endpoint.digest, registryID: registryID, requiresDrain: true
            )
        )
        let prompt = try ProviderConsentPrompt(request: request, disclosure: disclosure)
        let broker: SceneDecisionBroker = SceneDecisionBroker(clock: fixture.clock)
        let injected: any DecisionPort = broker
        do {
            _ = try await injected.request(prompt, interaction: .backgroundReadOnly)
            XCTFail("Headless provider consent must be unavailable")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()), appShell: SceneRouterShellFake(), broker: broker
        )
        await router.start(phase: .active, launchReason: .sceneConnection)
        let waiting = Task { try await injected.request(prompt, interaction: .foreground) }
        await waitForPendingDecision(request.id, router: router)
        guard let assignment = router.pendingDecision else {
            waiting.cancel()
            return XCTFail("Expected typed consent at the decision presentation")
        }
        XCTAssertEqual(assignment.providerDisclosure, disclosure)
        XCTAssertEqual(assignment.providerDisclosure?.operatorOrigin, "https://provider.example")
        XCTAssertFalse(String(reflecting: assignment).contains("PRIVATE-QUERY"))

        let stripped = SceneDecisionAssignment(
            request: assignment.request, sceneID: assignment.sceneID, registration: assignment.registration,
            presentationID: assignment.presentationID
        )
        do {
            try await broker.submitAnswer(stripped, answer: makeAnswer(request))
            XCTFail("Only the assignment with the exact disclosure can answer")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let retainedAnswer = router.answerHandler(for: assignment)
        await retainedAnswer(.approve)
        let answer = try await waiting.value
        XCTAssertEqual(answer, makeAnswer(request))
        do {
            try await broker.submitAnswer(assignment, answer: answer)
            XCTFail("A resolved presentation cannot answer twice")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await router.stop()
    }

    func testDecisionRequiresForegroundSceneAndRejectsHeadlessRequests() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 61)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)

        do {
            _ = try await broker.request(request, interaction: .backgroundReadOnly)
            XCTFail("Background interaction must never manufacture a decision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.domain, .userInteraction)
        }

        let sceneID = ScenePresentationID(UUID())
        _ = await broker.registerScene(sceneID, identity: SceneRegistrationIdentity(generation: 1))
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An inactive scene is not an eligible decision presenter.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
    }

    func testAppShellAnswerRoutesToExactPendingDecisionAndRejectsWrongSceneAndAttempt() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 62)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }

        guard case .assignment(let presented?)? = await iterator.next() else {
            return XCTFail("The active scene should receive the exact typed request.")
        }
        XCTAssertEqual(presented.request, request)

        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("A duplicate pending DecisionID must not create another waiter.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let validAnswer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
        let otherSceneShell = SceneBoundAppShell(
            base: SceneRouterShellFake(),
            broker: broker,
            sceneID: ScenePresentationID(UUID())
        )
        do {
            try await otherSceneShell.answer(presented, with: validAnswer)
            XCTFail("A callback from another scene must not resolve the waiter.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let wrongAttempt = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: fixture.identifiers.attempt(99),
            generations: request.generations,
            choice: .approve
        )
        do {
            try await broker.submitAnswer(presented, answer: wrongAttempt)
            XCTFail("An answer bound to a different attempt must not resolve the waiter.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let exactSceneShell = SceneBoundAppShell(base: SceneRouterShellFake(), broker: broker, sceneID: sceneID)
        do {
            try await exactSceneShell.answer(request.id, with: validAnswer)
            XCTFail("The request-only AppShellPort overload has no presentation authority.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await exactSceneShell.answer(presented, with: validAnswer)
        let result = try await waiting.value
        XCTAssertEqual(result, validAnswer)
        guard case .assignment(nil)? = await iterator.next() else {
            return XCTFail("A completed prompt must be removed from its scene.")
        }

        do {
            try await exactSceneShell.answer(presented, with: validAnswer)
            XCTFail("A completed request cannot be consumed twice.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testLostSceneReassignsOnePendingDecisionToAnotherActiveScene() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 63)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let firstScene = ScenePresentationID(UUID())
        let secondScene = ScenePresentationID(UUID())
        let firstRegistration = SceneRegistrationIdentity(generation: 1)
        let secondRegistration = SceneRegistrationIdentity(generation: 1)
        guard let firstUpdates = await broker.registerScene(firstScene, identity: firstRegistration),
              let secondUpdates = await broker.registerScene(secondScene, identity: secondRegistration) else {
            return XCTFail("Independent first registrations should be accepted.")
        }
        var firstIterator = firstUpdates.makeAsyncIterator()
        var secondIterator = secondUpdates.makeAsyncIterator()
        await broker.setScene(firstScene, identity: firstRegistration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }

        guard case .assignment(let firstPresentation?)? = await firstIterator.next() else {
            return XCTFail("The first active scene should receive the prompt.")
        }
        XCTAssertEqual(firstPresentation.request.id, request.id)

        await broker.setScene(firstScene, identity: firstRegistration, transitionSequence: 2, active: false)
        guard case .assignment(nil)? = await firstIterator.next() else {
            return XCTFail("A lost scene must clear its local prompt.")
        }

        await broker.setScene(secondScene, identity: secondRegistration, transitionSequence: 1, active: true)
        guard case .assignment(let resumedPresentation?)? = await secondIterator.next() else {
            return XCTFail("The same pending request should resume in the newly active scene.")
        }
        XCTAssertEqual(resumedPresentation.request.id, request.id)
        XCTAssertNotEqual(firstPresentation.presentationID, resumedPresentation.presentationID)

        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
        do {
            try await broker.submitAnswer(firstPresentation, answer: answer)
            XCTFail("The former scene must lose authority when its presentation is detached.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await SceneBoundAppShell(base: SceneRouterShellFake(), broker: broker, sceneID: secondScene)
            .answer(resumedPresentation, with: answer)
        let resumedAnswer = try await waiting.value
        XCTAssertEqual(resumedAnswer, answer)
    }

    func testReassignmentToSameSceneMintsNewPresentationAndRejectsOldCallback() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 75)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(let original?)? = await iterator.next() else {
            return XCTFail("The request should have its first presentation assignment.")
        }

        await broker.setScene(sceneID, identity: registration, transitionSequence: 2, active: false)
        guard case .assignment(nil)? = await iterator.next() else {
            return XCTFail("The inactive scene must lose its current assignment.")
        }
        await broker.setScene(sceneID, identity: registration, transitionSequence: 3, active: true)
        guard case .assignment(let reassigned?)? = await iterator.next() else {
            return XCTFail("The pending request should be reassigned to the active scene.")
        }
        XCTAssertEqual(reassigned.request.id, original.request.id)
        XCTAssertNotEqual(reassigned.presentationID, original.presentationID)

        do {
            try await broker.submitAnswer(original, answer: makeAnswer(request))
            XCTFail("An answer from the previous presentation must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let staleDismissalResult = await broker.dismiss(original)
        XCTAssertFalse(staleDismissalResult, "A stale dismissal must not cancel the reassigned waiter.")
        try await broker.submitAnswer(reassigned, answer: makeAnswer(request))
        _ = try await waiting.value
    }

    func testExactDismissalCancelsOnceAndDuplicateDismissalIsHarmless() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 77)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(let assignment?)? = await iterator.next() else {
            return XCTFail("The active scene should receive the request.")
        }
        let firstDismissal = await broker.dismiss(assignment)
        let duplicateDismissal = await broker.dismiss(assignment)
        XCTAssertTrue(firstDismissal)
        XCTAssertFalse(duplicateDismissal)
        do {
            _ = try await waiting.value
            XCTFail("Dismissal must not manufacture a decision answer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testStaleSceneUnregistrationCannotRemoveNewerRegistration() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 76)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let oldRegistration = SceneRegistrationIdentity(generation: 1)
        let currentRegistration = SceneRegistrationIdentity(generation: 3)
        guard let oldUpdates = await broker.registerScene(sceneID, identity: oldRegistration) else {
            return XCTFail("The initial registration should be accepted.")
        }
        var oldIterator = oldUpdates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: oldRegistration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(.some)? = await oldIterator.next() else {
            return XCTFail("The initial scene should receive the pending request.")
        }

        guard let currentUpdates = await broker.registerScene(sceneID, identity: currentRegistration) else {
            return XCTFail("The newer lifecycle registration should replace the old one.")
        }
        var currentIterator = currentUpdates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: currentRegistration, transitionSequence: 1, active: true)
        await broker.unregisterScene(sceneID, stoppedAt: 2)

        guard case .assignment(let assignment?)? = await currentIterator.next() else {
            return XCTFail("The stale stop must not unregister the current scene or its reassigned request.")
        }
        XCTAssertEqual(assignment.request.id, request.id)
        try await broker.submitAnswer(assignment, answer: makeAnswer(request))
        _ = try await waiting.value
    }

    func testCancellationCompletesWaiterWithoutCreatingAnAnswerOrOperationCommand() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 64)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }

        guard case .assignment(let assignment?)? = await iterator.next() else {
            return XCTFail("The active scene should receive the request before cancellation.")
        }
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("Cancellation must not return an implicit choice.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }
        guard case .assignment(nil)? = await iterator.next() else {
            return XCTFail("Cancellation must clear the one scene presentation.")
        }

        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .cancelOperation
        )
        do {
            try await broker.submitAnswer(assignment, answer: answer)
            XCTFail("A late callback cannot replace the cancelled waiter.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testInclusiveDeadlineExpiresPendingDecisionAndRedactsPrivateIdentity() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 65)
        let clock = MutableDecisionClock(fixture.clock.now())
        let gate = ManualDecisionDeadlineGate()
        let broker = SceneDecisionBroker(clock: clock, waitForDeadline: { duration in
            try await gate.wait(duration)
        })
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let deadline = try MonotonicDeadline.after(nanoseconds: 50, using: clock)
        let request = try DecisionRequest(
            id: fixture.identifiers.decision(),
            operationID: fixture.initialSnapshot.operationID,
            attemptID: fixture.initialSnapshot.attemptID,
            generations: fixture.generations,
            deadline: deadline,
            choices: [.approve]
        )
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(let assignment?)? = await iterator.next() else {
            return XCTFail("The request should be presented before its deadline advances.")
        }
        await gate.waitUntilArmed()

        clock.set(deadline.instant)
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
        do {
            try await broker.submitAnswer(assignment, answer: answer)
            XCTFail("The deadline instant itself is expired.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        await gate.fire()
        do {
            _ = try await waiting.value
            XCTFail("An expired decision cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }

        let failure = Failure(
            classification: FailureClassification(
                domain: .userInteraction,
                code: .deadlineExceeded,
                phase: .awaitingDecision,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ),
            operationID: request.operationID,
            attemptID: request.attemptID
        )
        let privateOperationID = request.operationID.rawValue.uuidString
        XCTAssertFalse(String(describing: failure).contains(privateOperationID))
        XCTAssertFalse(String(reflecting: failure).contains(privateOperationID))
    }

    func testDeadlineTimerExpiresWithoutUserInput() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 66)
        let clock = MutableDecisionClock(fixture.clock.now())
        let gate = ManualDecisionDeadlineGate()
        let broker = SceneDecisionBroker(clock: clock, waitForDeadline: { duration in
            try await gate.wait(duration)
        })
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The first registration generation must be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try DecisionRequest(
            id: fixture.identifiers.decision(),
            operationID: fixture.initialSnapshot.operationID,
            attemptID: fixture.initialSnapshot.attemptID,
            generations: fixture.generations,
            deadline: try MonotonicDeadline.after(nanoseconds: 100, using: clock),
            choices: [.approve]
        )
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(.some)? = await iterator.next() else {
            return XCTFail("The active scene should receive the request.")
        }
        await gate.waitUntilArmed()
        await gate.fire()
        do {
            _ = try await waiting.value
            XCTFail("The deadline timer must finish the waiter without a UI response.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
    }

    func testRouterMapsTypedRouteWithoutExecutingItAndKeepsLastGoodOnFailure() async throws {
        let reference = PendingActionReference(id: UUID())
        let shell = SceneRouterShellFake(
            snapshot: LaunchSnapshot(
                schemaReadiness: .ready,
                configurationReadiness: .ready,
                interruptedOperationIDs: [],
                onboardingSteps: []
            ),
            routeDecision: .confirmation(reference)
        )
        let broker = SceneDecisionBroker()
        let router = SceneRouter(sceneID: ScenePresentationID(UUID()), appShell: shell, broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)
        XCTAssertEqual(router.screen, .empty)
        XCTAssertEqual(router.modal?.statusValue, .empty)
        await router.dismissModal()

        let route = UntrustedRoute(
            host: .install,
            actionReference: reference,
            nonce: RouteNonce(id: UUID())
        )
        let routed = await router.route(route)
        XCTAssertEqual(routed, .confirmation(reference))
        XCTAssertEqual(router.activeRoute?.destination, .confirmation(reference))
        let routeCount = await shell.routeCount()
        let effectCount = await shell.ownerEffectCount()
        XCTAssertEqual(routeCount, 1)
        XCTAssertEqual(effectCount, 0)

        await shell.failNextRoute()
        let failed = await router.route(UntrustedRoute(
            host: .install,
            actionReference: PendingActionReference(id: UUID()),
            nonce: RouteNonce(id: UUID())
        ))
        XCTAssertNil(failed)
        XCTAssertEqual(router.screen, .empty)
        XCTAssertEqual(router.activeRoute?.destination, .confirmation(reference))
        XCTAssertEqual(router.modal?.statusValue, .failure(.staleGeneration))
        router.navigateBack()
        XCTAssertNil(router.activeRoute)
        await router.stop()
    }

    func testSupersededRouteCannotPublishAfterNewerRoute() async throws {
        let shell = ControlledSceneRouterShell()
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: shell,
            broker: SceneDecisionBroker()
        )
        await router.start(phase: .active, launchReason: .sceneConnection)
        await router.dismissModal()
        let firstReference = PendingActionReference(id: UUID())
        let secondReference = PendingActionReference(id: UUID())
        let firstRoute = UntrustedRoute(host: .install, actionReference: firstReference, nonce: RouteNonce(id: UUID()))
        let secondRoute = UntrustedRoute(host: .source, actionReference: secondReference, nonce: RouteNonce(id: UUID()))
        let first = Task { @MainActor in await router.route(firstRoute) }
        await shell.waitUntilRouteCount(1)
        let second = Task { @MainActor in await router.route(secondRoute) }
        await shell.waitUntilRouteCount(2)

        await shell.completeRoute(2, with: .preview(secondReference))
        let secondResult = await second.value
        XCTAssertEqual(secondResult, .preview(secondReference))
        await shell.completeRoute(1, with: .confirmation(firstReference))
        let firstResult = await first.value
        XCTAssertNil(firstResult)
        XCTAssertEqual(router.activeRoute?.destination, .preview(secondReference))
        await router.stop()
    }

    func testStoppedSceneDoesNotPublishBootstrapAfterSuspendedTransition() async throws {
        let shell = SuspendedTransitionSceneRouterShell()
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: shell,
            broker: SceneDecisionBroker()
        )
        let start = Task { @MainActor in await router.start(phase: .active, launchReason: .sceneConnection) }
        await shell.waitUntilActiveTransitionStarts()

        await router.stop()
        await shell.resumeActiveTransition()
        await start.value

        let bootstrapCount = await shell.bootstrapCount()
        XCTAssertEqual(bootstrapCount, 0)
        XCTAssertEqual(router.screen, .loading)
        XCTAssertNil(router.modal)
    }

    func testDelayedCallbackFromPreviousDecisionCannotAnswerNextDecision() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 70)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: SceneRouterShellFake(), broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)

        let first = try makeDecisionRequest(fixture)
        let firstWaiter = Task { try await broker.request(first, interaction: .foreground) }
        await waitForPendingDecision(first.id, router: router)
        guard let firstPresentation = router.pendingDecision else {
            return XCTFail("The first decision must have a presentation identity.")
        }
        let delayedCallback = router.answerHandler(for: firstPresentation)

        let firstAnswer = makeAnswer(first)
        try await broker.submitAnswer(firstPresentation, answer: firstAnswer)
        let acceptedFirstAnswer = try await firstWaiter.value
        XCTAssertEqual(acceptedFirstAnswer, firstAnswer)
        await waitForPendingDecision(nil, router: router)

        let second = try makeDecisionRequest(fixture)
        let secondWaiter = Task { try await broker.request(second, interaction: .foreground) }
        await waitForPendingDecision(second.id, router: router)
        await delayedCallback(.approve)

        guard let secondPresentation = router.pendingDecision else {
            return XCTFail("The second decision must remain pending after the stale callback.")
        }
        do {
            try await broker.submitAnswer(secondPresentation, answer: makeAnswer(second))
        } catch {
            XCTFail("The previous presentation callback consumed the next decision: \(error)")
        }
        let acceptedSecondAnswer = try await secondWaiter.value
        XCTAssertEqual(acceptedSecondAnswer, makeAnswer(second))
        await router.stop()
    }

    func testBootstrapCompletionCannotReplaceAnActiveDecision() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 71)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: SceneRouterShellFake(), broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)
        let request = try makeDecisionRequest(fixture)
        let waiter = Task { try await broker.request(request, interaction: .foreground) }
        await waitForPendingDecision(request.id, router: router)

        await router.bootstrap(LaunchInput(sceneReason: .sceneConnection))

        assertDecisionPresented(request, by: router)
        guard let assignment = router.pendingDecision else { return XCTFail("Decision assignment is missing.") }
        try await broker.submitAnswer(assignment, answer: makeAnswer(request))
        _ = try await waiter.value
        await router.stop()
    }

    func testOrdinaryNavigationCannotHideAnActiveDecision() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 72)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let shell = ControlledSceneRouterShell()
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: shell, broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)
        let request = try makeDecisionRequest(fixture)
        let waiter = Task { try await broker.request(request, interaction: .foreground) }
        await waitForPendingDecision(request.id, router: router)

        let reference = PendingActionReference(id: UUID())
        let route = Task { @MainActor in
            await router.route(UntrustedRoute(host: .install, actionReference: reference, nonce: RouteNonce(id: UUID())))
        }
        await shell.waitUntilRouteCount(1)
        await shell.completeRoute(1, with: .preview(reference))
        let routeResult = await route.value
        XCTAssertEqual(routeResult, .preview(reference))
        assertDecisionPresented(request, by: router)

        guard let assignment = router.pendingDecision else { return XCTFail("Decision assignment is missing.") }
        try await broker.submitAnswer(assignment, answer: makeAnswer(request))
        _ = try await waiter.value
        await router.stop()
    }

    func testOlderDismissalCannotClearNewerPresentation() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 73)
        let broker = SuspendedPresentationBroker()
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: SceneRouterShellFake(), broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)
        let first = try makeDecisionRequest(fixture)
        await broker.present(first, to: sceneID)
        await waitForPendingDecision(first.id, router: router)

        let dismissal = Task { @MainActor in await router.dismissModal() }
        await broker.waitUntilDismissStarts()
        let second = try makeDecisionRequest(fixture)
        await broker.present(second, to: sceneID)
        await waitForPendingDecision(second.id, router: router)
        await broker.resumeDismissal()
        await dismissal.value

        assertDecisionPresented(second, by: router)
        await broker.resumeUnregister()
        await router.stop()
    }

    func testOlderStopCannotClearNewerLifecycleState() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 74)
        let broker = SuspendedPresentationBroker()
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: SceneRouterShellFake(), broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)

        let stopping = Task { @MainActor in await router.stop() }
        await broker.waitUntilUnregisterStarts()
        await router.start(phase: .active, launchReason: .sceneConnection)
        let request = try makeDecisionRequest(fixture)
        await broker.present(request, to: sceneID)
        await waitForPendingDecision(request.id, router: router)
        await broker.resumeUnregister()
        await stopping.value

        assertDecisionPresented(request, by: router)
        await router.stop()
    }

    func testOlderInactiveActivityTransitionCannotOverrideNewerActiveBrokerState() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 78)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let reordering = ReorderedSceneActivityBroker(base: broker)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await reordering.registerScene(sceneID, identity: registration) else {
            return XCTFail("The scene registration should be accepted.")
        }
        var iterator = updates.makeAsyncIterator()

        let olderInactive = Task {
            await reordering.setScene(sceneID, identity: registration, transitionSequence: 1, active: false)
        }
        await reordering.waitUntilFirstTransitionIsSuspended()
        await reordering.setScene(sceneID, identity: registration, transitionSequence: 2, active: true)
        await reordering.resumeFirstTransition()
        await olderInactive.value

        let request = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An expired request cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(
                failure.code,
                .deadlineExceeded,
                "The newer active state must remain authoritative after the older inactive update arrives."
            )
        }
        withExtendedLifetime(iterator) {}
    }

    func testOlderActiveActivityTransitionCannotReactivateNewerInactiveBrokerState() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 79)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let reordering = ReorderedSceneActivityBroker(base: broker)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await reordering.registerScene(sceneID, identity: registration) else {
            return XCTFail("The scene registration should be accepted.")
        }
        var iterator = updates.makeAsyncIterator()

        let olderActive = Task {
            await reordering.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        }
        await reordering.waitUntilFirstTransitionIsSuspended()
        await reordering.setScene(sceneID, identity: registration, transitionSequence: 2, active: false)
        await reordering.resumeFirstTransition()
        await olderActive.value

        let request = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An expired request cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(
                failure.code,
                .unavailable,
                "The older active update must not make an inactive scene eligible."
            )
        }
        withExtendedLifetime(iterator) {}
    }

    func testActivityTransitionFromPreviousRegistrationCannotActivateCurrentScene() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 81)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let sceneID = ScenePresentationID(UUID())
        let oldRegistration = SceneRegistrationIdentity(generation: 1)
        let currentRegistration = SceneRegistrationIdentity(generation: 2)
        guard await broker.registerScene(sceneID, identity: oldRegistration) != nil,
              let currentUpdates = await broker.registerScene(sceneID, identity: currentRegistration) else {
            return XCTFail("The newer registration should replace the previous lifecycle.")
        }
        var currentIterator = currentUpdates.makeAsyncIterator()

        await broker.setScene(
            sceneID,
            identity: oldRegistration,
            transitionSequence: UInt64.max,
            active: true
        )
        let request = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An expired request cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        await broker.setScene(
            sceneID,
            identity: currentRegistration,
            transitionSequence: 1,
            active: true
        )
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An expired request cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        withExtendedLifetime(currentIterator) {}
    }

    func testRouterSequencesActivityAtScenePhaseObservationBoundary() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 82)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let orderedBroker = ReorderedSceneActivityBroker(base: broker)
        await orderedBroker.setFirstTransitionSuspended(false)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: orderedBroker
        )
        await router.start(phase: .active, launchReason: .sceneConnection)

        router.observeScenePhase(.inactive)
        router.observeScenePhase(.active)
        await orderedBroker.waitUntilForwardedTransitionCount(3)

        let transitionSequences = await orderedBroker.forwardedTransitionSequences()
        XCTAssertEqual(Set(transitionSequences), Set<UInt64>([1, 2, 3]))
        let request = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("An expired request cannot produce an answer.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        await router.stop()
    }

    func testInactiveActiveReorderingReissuesDecisionForCurrentPresentation() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 84)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let orderedBroker = ReorderedSceneActivityBroker(base: broker)
        await orderedBroker.setFirstTransitionSuspended(false)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: orderedBroker
        )
        await router.start(phase: .active, launchReason: .sceneConnection)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        await waitForPendingDecision(request.id, router: router)
        guard let original = router.pendingDecision else {
            return XCTFail("The active lifecycle should own the initial presentation.")
        }

        await orderedBroker.setFirstTransitionSuspended(true)
        router.observeScenePhase(.inactive)
        await orderedBroker.waitUntilFirstTransitionIsSuspended()
        router.observeScenePhase(.active)
        await orderedBroker.waitUntilForwardedTransitionCount(2)
        await waitForPendingDecision(request.id, router: router)
        guard let current = router.pendingDecision else {
            return XCTFail("A current active scene should receive the pending decision again.")
        }
        XCTAssertNotEqual(current.presentationID, original.presentationID)

        await router.answer(.approve, from: original)
        XCTAssertEqual(router.pendingDecision, current)
        await orderedBroker.resumeFirstTransition()
        await orderedBroker.waitUntilForwardedTransitionCount(3)
        await router.answer(.approve, from: current)
        let resolved = try await waiting.value
        XCTAssertEqual(resolved, makeAnswer(request))
        await router.stop()
    }

    func testBrokerRejectsAnswerAfterCurrentSceneBecomesInactive() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 80)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let sceneID = ScenePresentationID(UUID())
        let registration = SceneRegistrationIdentity(generation: 1)
        guard let updates = await broker.registerScene(sceneID, identity: registration) else {
            return XCTFail("The current registration should be accepted.")
        }
        var iterator = updates.makeAsyncIterator()
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        guard case .assignment(let assignment?)? = await iterator.next() else {
            return XCTFail("The active scene should receive the presentation.")
        }

        await broker.setScene(sceneID, identity: registration, transitionSequence: 2, active: false)
        do {
            try await broker.submitAnswer(assignment, answer: makeAnswer(request))
            XCTFail("An inactive scene cannot submit consent for its former presentation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("The pending request remains unresolved after its scene becomes inactive.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testRouterRejectsConsentWhileObservedInactiveTransitionAwaitsBroker() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 83)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let orderedBroker = ReorderedSceneActivityBroker(base: broker)
        await orderedBroker.setFirstTransitionSuspended(false)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: orderedBroker
        )
        await router.start(phase: .active, launchReason: .sceneConnection)
        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let waiting = Task { try await broker.request(request, interaction: .foreground) }
        await waitForPendingDecision(request.id, router: router)
        guard let assignment = router.pendingDecision else {
            return XCTFail("The active lifecycle should own the current presentation.")
        }

        await orderedBroker.setFirstTransitionSuspended(true)
        router.observeScenePhase(.inactive)
        await orderedBroker.waitUntilFirstTransitionIsSuspended()
        await router.answer(.approve, from: assignment)
        await orderedBroker.resumeFirstTransition()
        await orderedBroker.waitUntilForwardedTransitionCount(2)

        waiting.cancel()
        do {
            _ = try await waiting.value
            XCTFail("The UI must not submit consent after it has observed inactivity, even while broker delivery is pending.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await router.stop()
    }

    func testStopStartClearsSceneRouteAndRequiresFreshBootstrapSnapshot() async throws {
        let shell = SuspendedSecondBootstrapSceneRouterShell()
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: shell,
            broker: SceneDecisionBroker()
        )
        await router.start(phase: .active, launchReason: .sceneConnection)
        let reference = PendingActionReference(id: UUID())
        let routed = await router.route(UntrustedRoute(
            host: .install,
            actionReference: reference,
            nonce: RouteNonce(id: UUID())
        ))
        XCTAssertNotNil(routed)
        XCTAssertNotNil(router.activeRoute)

        await router.stop()
        let restarting = Task { @MainActor in
            await router.start(phase: .active, launchReason: .sceneConnection)
        }
        await shell.waitUntilSecondBootstrapStarts()

        XCTAssertEqual(router.screen, .loading, "A new lifecycle must not inherit the previous bootstrap result.")
        XCTAssertNil(router.activeRoute, "An ephemeral route is not a persisted restoration reference.")

        await shell.completeSecondBootstrap(with: LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .ready,
            interruptedOperationIDs: [],
            onboardingSteps: []
        ))
        await restarting.value
        XCTAssertEqual(router.screen, .empty)
        XCTAssertNil(router.activeRoute)
        await router.stop()
    }

    func testOlderBootstrapCannotPublishIntoNewerLifecycle() async throws {
        let shell = SuspendedSecondBootstrapSceneRouterShell()
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: shell,
            broker: SceneDecisionBroker()
        )
        await router.start(phase: .active, launchReason: .sceneConnection)

        let oldBootstrap = Task { @MainActor in
            await router.bootstrap(LaunchInput(sceneReason: .sceneConnection))
        }
        await shell.waitUntilSecondBootstrapStarts()
        await router.stop()
        await router.start(phase: .active, launchReason: .sceneConnection)
        XCTAssertEqual(router.screen, .empty)
        XCTAssertEqual(router.modal?.statusValue, .empty)

        await shell.completeSecondBootstrap(with: LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .ready,
            interruptedOperationIDs: [OperationID(UUID())],
            onboardingSteps: []
        ))
        await oldBootstrap.value

        XCTAssertEqual(router.screen, .empty)
        XCTAssertEqual(router.modal?.statusValue, .empty)
        await router.stop()
    }

    func testStopReleasesItsObservationAndBrokerRegistration() async throws {
        let broker = SuspendedPresentationBroker()
        let sceneID = ScenePresentationID(UUID())
        let router = SceneRouter(sceneID: sceneID, appShell: SceneRouterShellFake(), broker: broker)
        await router.start(phase: .active, launchReason: .sceneConnection)
        guard let registration = await broker.registration(for: sceneID) else {
            return XCTFail("The active lifecycle should own a broker registration.")
        }
        await broker.resumeUnregister()
        await router.stop()
        await broker.waitUntilTerminated(registration)
        let remainingRegistration = await broker.registration(for: sceneID)
        XCTAssertNil(remainingRegistration)
    }

    func testInactivePhaseObservedDuringRegistrationCannotAdmitDecision() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 91)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let gatedBroker = SuspendedRegistrationBroker(base: broker)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: gatedBroker
        )
        let starting = Task { @MainActor in
            await router.start(phase: .active, launchReason: .sceneConnection)
        }

        await gatedBroker.waitUntilRegistrationReturnIsSuspended()
        router.observeScenePhase(.inactive)

        let duringRegistration = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(duringRegistration, interaction: .foreground)
            XCTFail("The authoritative broker must remain ineligible until registration activity is published.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertNil(router.pendingDecision)

        await gatedBroker.resumeRegistrationReturn()
        await starting.value

        let afterRegistration = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(afterRegistration, interaction: .foreground)
            XCTFail("The latest inactive observation must override the stale initial active argument.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        await router.stop()
    }

    func testActivePhaseObservedDuringRegistrationCanReceiveAndAnswerDecision() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 92)
        let broker = SceneDecisionBroker(clock: fixture.clock)
        let gatedBroker = SuspendedRegistrationBroker(base: broker)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: gatedBroker
        )
        let starting = Task { @MainActor in
            await router.start(phase: .inactive, launchReason: .sceneConnection)
        }

        await gatedBroker.waitUntilRegistrationReturnIsSuspended()
        router.observeScenePhase(.active)

        let request = try makeDecisionRequest(fixture)
        do {
            _ = try await broker.request(request, interaction: .foreground)
            XCTFail("A scene must not receive a decision before its current activity state is confirmed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        await gatedBroker.resumeRegistrationReturn()
        await starting.value

        let activeRequest = try makeDecisionRequest(fixture)
        let waiting = Task { try await broker.request(activeRequest, interaction: .foreground) }
        await waitForPendingDecision(activeRequest.id, router: router)
        guard let assignment = router.pendingDecision else {
            return XCTFail("A current active registration should receive the decision.")
        }
        await router.answer(.approve, from: assignment)
        let answer = try await waiting.value
        XCTAssertEqual(answer, makeAnswer(activeRequest))
        await router.stop()
    }

    func testLatestOfMultiplePhasesObservedDuringRegistrationControlsAdmission() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 93)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let gatedBroker = SuspendedRegistrationBroker(base: broker)
        let router = SceneRouter(
            sceneID: ScenePresentationID(UUID()),
            appShell: SceneRouterShellFake(),
            broker: gatedBroker
        )
        let starting = Task { @MainActor in
            await router.start(phase: .active, launchReason: .sceneConnection)
        }

        await gatedBroker.waitUntilRegistrationReturnIsSuspended()
        router.observeScenePhase(.inactive)
        router.observeScenePhase(.active)
        router.observeScenePhase(.background)

        let whileUnresolved = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(whileUnresolved, interaction: .foreground)
            XCTFail("No phase observation may activate the broker while registration is unresolved.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        await gatedBroker.resumeRegistrationReturn()
        await starting.value

        let afterRegistration = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(afterRegistration, interaction: .foreground)
            XCTFail("The final background observation must be the authoritative activity state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        await router.stop()
    }

    func testStoppedAndSupersededLifecycleCannotPublishLateRegistration() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 94)
        let clock = MutableDecisionClock(fixture.clock.now())
        let broker = SceneDecisionBroker(clock: clock)
        let gatedBroker = SuspendedRegistrationBroker(base: broker)
        let sceneID = ScenePresentationID(UUID())
        let shell = SceneRouterShellFake()
        let router = SceneRouter(sceneID: sceneID, appShell: shell, broker: gatedBroker)
        let oldStart = Task { @MainActor in
            await router.start(phase: .active, launchReason: .sceneConnection)
        }

        await gatedBroker.waitUntilRegistrationReturnIsSuspended()
        await router.stop()
        let currentStart = Task { @MainActor in
            await router.start(phase: .inactive, launchReason: .sceneConnection)
        }
        await currentStart.value

        await gatedBroker.resumeRegistrationReturn()
        await oldStart.value

        let afterOldCompletion = try expiredDecisionRequest(fixture, clock: clock)
        do {
            _ = try await broker.request(afterOldCompletion, interaction: .foreground)
            XCTFail("A late completion from the superseded active lifecycle must not activate the current scene.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let bootstrapCount = await shell.bootstrapCount()
        let transitionPhases = await shell.transitionPhases()
        XCTAssertEqual(bootstrapCount, 1)
        XCTAssertEqual(transitionPhases, [.inactive])
        await router.stop()
    }
}

private actor SuspendedRegistrationBroker: SceneDecisionBrokerPort {
    private let base: SceneDecisionBroker
    private var shouldSuspendNextRegistration = true
    private var registrationReturnContinuation: CheckedContinuation<Void, Never>?
    private var registrationWaiters: [CheckedContinuation<Void, Never>] = []

    init(base: SceneDecisionBroker) {
        self.base = base
    }

    func registerScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity
    ) async -> AsyncStream<SceneDecisionEvent>? {
        let updates = await base.registerScene(sceneID, identity: identity)
        guard shouldSuspendNextRegistration else { return updates }
        shouldSuspendNextRegistration = false
        await withCheckedContinuation { continuation in
            registrationReturnContinuation = continuation
            let waiters = registrationWaiters
            registrationWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        return updates
    }

    func setScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity,
        transitionSequence: UInt64,
        active: Bool
    ) async {
        await base.setScene(
            sceneID,
            identity: identity,
            transitionSequence: transitionSequence,
            active: active
        )
    }

    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async {
        await base.unregisterScene(sceneID, stoppedAt: generation)
    }

    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws {
        try await base.submitAnswer(assignment, answer: answer)
    }

    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool {
        await base.dismiss(assignment)
    }

    func waitUntilRegistrationReturnIsSuspended() async {
        if registrationReturnContinuation != nil { return }
        await withCheckedContinuation { registrationWaiters.append($0) }
    }

    func resumeRegistrationReturn() {
        registrationReturnContinuation?.resume()
        registrationReturnContinuation = nil
    }
}

private actor ReorderedSceneActivityBroker: SceneDecisionBrokerPort {
    private let base: SceneDecisionBroker
    private var shouldSuspendFirstTransition = true
    private var firstTransitionSeen = false
    private var firstTransitionContinuation: CheckedContinuation<Void, Never>?
    private var firstTransitionWaiters: [CheckedContinuation<Void, Never>] = []
    private var forwardedSequences: [UInt64] = []
    private var forwardedCountWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(base: SceneDecisionBroker) {
        self.base = base
    }

    func registerScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity
    ) async -> AsyncStream<SceneDecisionEvent>? {
        await base.registerScene(sceneID, identity: identity)
    }

    func setScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity,
        transitionSequence: UInt64,
        active: Bool
    ) async {
        if shouldSuspendFirstTransition, !firstTransitionSeen {
            firstTransitionSeen = true
            await withCheckedContinuation { continuation in
                firstTransitionContinuation = continuation
                let ready = firstTransitionWaiters
                firstTransitionWaiters.removeAll()
                ready.forEach { $0.resume() }
            }
        }
        await base.setScene(
            sceneID,
            identity: identity,
            transitionSequence: transitionSequence,
            active: active
        )
        forwardedSequences.append(transitionSequence)
        let ready = forwardedCountWaiters.filter { $0.0 <= forwardedSequences.count }
        forwardedCountWaiters.removeAll { $0.0 <= forwardedSequences.count }
        ready.forEach { $0.1.resume() }
    }

    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async {
        await base.unregisterScene(sceneID, stoppedAt: generation)
    }

    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws {
        try await base.submitAnswer(assignment, answer: answer)
    }

    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool {
        await base.dismiss(assignment)
    }

    func waitUntilFirstTransitionIsSuspended() async {
        if firstTransitionContinuation != nil { return }
        await withCheckedContinuation { firstTransitionWaiters.append($0) }
    }

    func setFirstTransitionSuspended(_ shouldSuspend: Bool) {
        shouldSuspendFirstTransition = shouldSuspend
    }

    func waitUntilForwardedTransitionCount(_ count: Int) async {
        if forwardedSequences.count >= count { return }
        await withCheckedContinuation { forwardedCountWaiters.append((count, $0)) }
    }

    func forwardedTransitionSequences() -> [UInt64] {
        forwardedSequences
    }

    func resumeFirstTransition() {
        firstTransitionContinuation?.resume()
        firstTransitionContinuation = nil
    }
}

private extension BSTAPP0015Tests {
    func makeDecisionRequest(_ fixture: DeterministicOperationFixture) throws -> DecisionRequest {
        try DecisionRequest(
            id: fixture.identifiers.decision(),
            operationID: fixture.initialSnapshot.operationID,
            attemptID: fixture.initialSnapshot.attemptID,
            generations: fixture.generations,
            deadline: try MonotonicDeadline.after(nanoseconds: 10_000_000_000, using: fixture.clock),
            choices: [.approve]
        )
    }

    func makeAnswer(_ request: DecisionRequest) -> DecisionAnswer {
        DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
    }

    func expiredDecisionRequest(
        _ fixture: DeterministicOperationFixture,
        clock: MutableDecisionClock
    ) throws -> DecisionRequest {
        let deadline = try MonotonicDeadline.after(nanoseconds: 1, using: clock)
        clock.set(deadline.instant)
        return try DecisionRequest(
            id: fixture.identifiers.decision(),
            operationID: fixture.initialSnapshot.operationID,
            attemptID: fixture.initialSnapshot.attemptID,
            generations: fixture.generations,
            deadline: deadline,
            choices: [.approve]
        )
    }

    func waitForPendingDecision(_ id: DecisionID?, router: SceneRouter) async {
        if router.pendingDecision?.request.id == id { return }
        let changed = expectation(description: "router receives decision state \(id?.rawValue.uuidString ?? "none")")
        let observation = router.$pendingDecision.sink { request in
            if request?.request.id == id { changed.fulfill() }
        }
        await fulfillment(of: [changed], timeout: 5)
        observation.cancel()
    }

    func assertDecisionPresented(_ request: DecisionRequest, by router: SceneRouter) {
        guard let assignment = router.pendingDecision else {
            return XCTFail("Expected a current decision assignment.")
        }
        XCTAssertEqual(assignment.request, request)
        XCTAssertEqual(router.modal, .decision(assignment))
    }
}

private actor SuspendedPresentationBroker: SceneDecisionBrokerPort {
    private var streams: [ScenePresentationID: AsyncStream<SceneDecisionEvent>.Continuation] = [:]
    private var registrations: [ScenePresentationID: SceneRegistrationIdentity] = [:]
    private var latestGeneration: [ScenePresentationID: UInt64] = [:]
    private var terminatedRegistrations: Set<SceneRegistrationIdentity> = []
    private var terminationWaiters: [(SceneRegistrationIdentity, CheckedContinuation<Void, Never>)] = []
    private var dismissStarted = false
    private var dismissWaiters: [CheckedContinuation<Void, Never>] = []
    private var dismissContinuation: CheckedContinuation<Void, Never>?
    private var shouldSuspendDismissal = true
    private var unregisterStarted = false
    private var unregisterWaiters: [CheckedContinuation<Void, Never>] = []
    private var unregisterContinuation: CheckedContinuation<Void, Never>?
    private var shouldSuspendUnregister = true

    func registerScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity
    ) async -> AsyncStream<SceneDecisionEvent>? {
        guard identity.generation > latestGeneration[sceneID, default: 0] else { return nil }
        latestGeneration[sceneID] = identity.generation
        let pair = AsyncStream<SceneDecisionEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.recordTermination(identity) }
        }
        streams.removeValue(forKey: sceneID)?.finish()
        registrations[sceneID] = identity
        streams[sceneID] = pair.continuation
        return pair.stream
    }

    func setScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity,
        transitionSequence: UInt64,
        active: Bool
    ) async {}

    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async {
        unregisterStarted = true
        let ready = unregisterWaiters
        unregisterWaiters.removeAll()
        ready.forEach { $0.resume() }
        if shouldSuspendUnregister {
            await withCheckedContinuation { unregisterContinuation = $0 }
        }
        guard generation > latestGeneration[sceneID, default: 0] else { return }
        latestGeneration[sceneID] = generation
        guard (registrations[sceneID]?.generation ?? UInt64.max) < generation else { return }
        registrations.removeValue(forKey: sceneID)
        streams.removeValue(forKey: sceneID)?.finish()
    }

    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws {
        throw Failure(classification: FailureClassification(
            domain: .authorization,
            code: .staleGeneration,
            phase: .awaitingDecision,
            retry: .newAttempt,
            effectCertainty: .unavailable,
            recoveryAction: .startNewAttempt
        ))
    }

    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool {
        dismissStarted = true
        let ready = dismissWaiters
        dismissWaiters.removeAll()
        ready.forEach { $0.resume() }
        if shouldSuspendDismissal {
            await withCheckedContinuation { dismissContinuation = $0 }
        }
        return true
    }

    func present(_ request: DecisionRequest, to sceneID: ScenePresentationID) {
        guard let registration = registrations[sceneID] else { return }
        streams[sceneID]?.yield(.assignment(SceneDecisionAssignment(
            request: request,
            sceneID: sceneID,
            registration: registration,
            presentationID: DecisionPresentationIdentity()
        )))
    }

    func registration(for sceneID: ScenePresentationID) -> SceneRegistrationIdentity? {
        registrations[sceneID]
    }

    func waitUntilTerminated(_ identity: SceneRegistrationIdentity) async {
        if terminatedRegistrations.contains(identity) { return }
        await withCheckedContinuation { terminationWaiters.append((identity, $0)) }
    }

    private func recordTermination(_ identity: SceneRegistrationIdentity) {
        terminatedRegistrations.insert(identity)
        let ready = terminationWaiters.filter { $0.0 == identity }
        terminationWaiters.removeAll { $0.0 == identity }
        ready.forEach { $0.1.resume() }
    }

    func waitUntilDismissStarts() async {
        if dismissStarted { return }
        await withCheckedContinuation { dismissWaiters.append($0) }
    }

    func resumeDismissal() {
        shouldSuspendDismissal = false
        dismissContinuation?.resume()
        dismissContinuation = nil
    }

    func waitUntilUnregisterStarts() async {
        if unregisterStarted { return }
        await withCheckedContinuation { unregisterWaiters.append($0) }
    }

    func resumeUnregister() {
        shouldSuspendUnregister = false
        unregisterContinuation?.resume()
        unregisterContinuation = nil
    }
}

private actor SceneRouterShellFake: AppShellPort {
    private let snapshot: LaunchSnapshot
    private let routeDecision: RouteDecision
    private var routes: [UntrustedRoute] = []
    private var effects = 0
    private var shouldFailNextRoute = false
    private var bootstrapReads = 0
    private var sceneTransitions: [AppScenePhase] = []

    init(
        snapshot: LaunchSnapshot = LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .ready,
            interruptedOperationIDs: [],
            onboardingSteps: []
        ),
        routeDecision: RouteDecision = .operationNavigation(OperationID(UUID()))
    ) {
        self.snapshot = snapshot
        self.routeDecision = routeDecision
    }

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        bootstrapReads += 1
        return snapshot
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        routes.append(input)
        if shouldFailNextRoute {
            shouldFailNextRoute = false
            throw Failure(classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .validating,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ))
        }
        return routeDecision
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        effects += 1
    }

    func transition(_ phase: AppScenePhase) async {
        sceneTransitions.append(phase)
    }

    func routeCount() -> Int { routes.count }
    func ownerEffectCount() -> Int { effects }
    func bootstrapCount() -> Int { bootstrapReads }
    func transitionPhases() -> [AppScenePhase] { sceneTransitions }
    func failNextRoute() { shouldFailNextRoute = true }
}

private actor ControlledSceneRouterShell: AppShellPort {
    private var routeCount = 0
    private var routeContinuations: [Int: CheckedContinuation<RouteDecision, any Error>] = [:]
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        LaunchSnapshot(schemaReadiness: .ready, configurationReadiness: .ready, interruptedOperationIDs: [], onboardingSteps: [])
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        routeCount += 1
        let ordinal = routeCount
        let ready = countWaiters.filter { $0.0 <= routeCount }
        countWaiters.removeAll { $0.0 <= routeCount }
        ready.forEach { $0.1.resume() }
        return try await withCheckedThrowingContinuation { routeContinuations[ordinal] = $0 }
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {}
    func transition(_ phase: AppScenePhase) async {}

    func waitUntilRouteCount(_ count: Int) async {
        if routeCount >= count { return }
        await withCheckedContinuation { countWaiters.append((count, $0)) }
    }

    func completeRoute(_ ordinal: Int, with decision: RouteDecision) {
        routeContinuations.removeValue(forKey: ordinal)?.resume(returning: decision)
    }
}

private actor SuspendedSecondBootstrapSceneRouterShell: AppShellPort {
    private let ready = LaunchSnapshot(
        schemaReadiness: .ready,
        configurationReadiness: .ready,
        interruptedOperationIDs: [],
        onboardingSteps: []
    )
    private var bootstrapCalls = 0
    private var secondBootstrapStarted = false
    private var secondBootstrapWaiters: [CheckedContinuation<Void, Never>] = []
    private var secondBootstrap: CheckedContinuation<LaunchSnapshot, any Error>?

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        bootstrapCalls += 1
        guard bootstrapCalls == 2 else { return ready }
        secondBootstrapStarted = true
        let readyWaiters = secondBootstrapWaiters
        secondBootstrapWaiters.removeAll()
        readyWaiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation { secondBootstrap = $0 }
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        .operationNavigation(OperationID(UUID()))
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {}
    func transition(_ phase: AppScenePhase) async {}

    func waitUntilSecondBootstrapStarts() async {
        if secondBootstrapStarted { return }
        await withCheckedContinuation { secondBootstrapWaiters.append($0) }
    }

    func completeSecondBootstrap(with snapshot: LaunchSnapshot) {
        secondBootstrap?.resume(returning: snapshot)
        secondBootstrap = nil
    }
}

private actor SuspendedTransitionSceneRouterShell: AppShellPort {
    private let snapshot = LaunchSnapshot(
        schemaReadiness: .ready,
        configurationReadiness: .ready,
        interruptedOperationIDs: [],
        onboardingSteps: []
    )
    private var bootstrapReads = 0
    private var activeTransitionContinuation: CheckedContinuation<Void, Never>?
    private var activeTransitionStarted = false
    private var transitionStartWaiters: [CheckedContinuation<Void, Never>] = []

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        bootstrapReads += 1
        return snapshot
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        .operationNavigation(OperationID(UUID()))
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {}

    func transition(_ phase: AppScenePhase) async {
        guard phase == .active else { return }
        activeTransitionStarted = true
        let waiters = transitionStartWaiters
        transitionStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { activeTransitionContinuation = $0 }
    }

    func waitUntilActiveTransitionStarts() async {
        if activeTransitionStarted { return }
        await withCheckedContinuation { transitionStartWaiters.append($0) }
    }

    func resumeActiveTransition() {
        activeTransitionContinuation?.resume()
        activeTransitionContinuation = nil
    }

    func bootstrapCount() -> Int { bootstrapReads }
}

private final class MutableDecisionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant: MonotonicInstant

    init(_ instant: MonotonicInstant) {
        self.instant = instant
    }

    func now() -> MonotonicInstant {
        lock.lock()
        defer { lock.unlock() }
        return instant
    }

    func set(_ instant: MonotonicInstant) {
        lock.lock()
        self.instant = instant
        lock.unlock()
    }
}

private actor ManualDecisionDeadlineGate {
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var armedWaiters: [CheckedContinuation<Void, Never>] = []

    func wait(_ duration: UInt64) async throws {
        let id = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            waiters[id] = continuation
            let ready = armedWaiters
            armedWaiters.removeAll()
            ready.forEach { $0.resume() }
        }
    }

    func waitUntilArmed() async {
        if !waiters.isEmpty { return }
        await withCheckedContinuation { armedWaiters.append($0) }
    }

    func fire() {
        let continuations = Array(waiters.values)
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}
