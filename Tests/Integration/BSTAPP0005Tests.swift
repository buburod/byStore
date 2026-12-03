import Foundation
import SwiftUI
import XCTest
import ByStoreDomain
@testable import ByStore

@MainActor
final class BSTAPP0005Tests: XCTestCase {
    func testTypedRouteSceneAndDecisionDependenciesAreInjected() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 21)
        let recovery = CompositionRecoveryFake(owner: .artifacts)
        let recoveryPorts = try AppRecoveryPorts(
            persistence: recovery,
            journalDiscovery: recovery,
            outboxDiscovery: recovery,
            ownerParticipants: []
        )
        let shell = CompositionShellFake()
        let decision = ForegroundDecisionFake(choice: .approve)
        let composition = AppComposition(
            appShell: shell,
            decisionPort: decision,
            scopedServiceFactory: ImmediateServiceFactory(services: [:]),
            recoveryPorts: recoveryPorts
        )

        let reference = PendingActionReference(id: UUID())
        let routeInput = UntrustedRoute(
            host: .source,
            actionReference: reference,
            nonce: RouteNonce(id: UUID())
        )
        let route = try await composition.route(routeInput, interaction: .foreground)
        XCTAssertEqual(route, .preview(reference))
        let routedInput = await shell.lastRouteInput
        XCTAssertEqual(routedInput, routeInput)

        try await composition.transitionScene(to: .active)
        try await composition.transitionScene(to: .inactive)
        try await composition.transitionScene(to: .background)
        let phases = await shell.scenePhases
        XCTAssertEqual(phases, [.active, .inactive, .background])

        let request = try fixture.decisionRequest(for: fixture.initialSnapshot)
        let answer = try await composition.decisionPort.request(request, interaction: .foreground)
        XCTAssertEqual(answer.choice, .approve)
        XCTAssertEqual(answer.requestID, request.id)
        XCTAssertEqual(answer.operationID, request.operationID)

        let headlessComposition = try makeComposition(
            factory: ImmediateServiceFactory(services: [:])
        )
        do {
            _ = try await headlessComposition.decisionPort.request(request, interaction: .backgroundReadOnly)
            XCTFail("A headless composition must not manufacture a decision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
            XCTAssertEqual(failure.domain, .userInteraction)
        }
    }

    func testSceneAdapterMapsAllKnownPhases() throws {
        XCTAssertEqual(try AppScenePhaseAdapter.map(.active), .active)
        XCTAssertEqual(try AppScenePhaseAdapter.map(.inactive), .inactive)
        XCTAssertEqual(try AppScenePhaseAdapter.map(.background), .background)
    }

    func testRecoveryParticipantAbsenceRemainsExplicitlyIncomplete() throws {
        let fixture = try DeterministicOperationFixture(namespace: 22)
        let participant = CompositionRecoveryFake(owner: .artifacts)
        let partition = try RecoveryPartition(
            family: .artifactFiles,
            scope: fixture.scope,
            storage: .files(rootID: UUID())
        )
        let absentPorts = try AppRecoveryPorts(
            persistence: participant,
            journalDiscovery: participant,
            outboxDiscovery: participant,
            ownerParticipants: []
        )
        guard case .missing(let missingOwner) = absentPorts.participant(for: partition) else {
            return XCTFail("A missing owner port must remain an explicit incomplete participant.")
        }
        XCTAssertEqual(missingOwner, .artifacts)

        let registeredPorts = try AppRecoveryPorts(
            persistence: participant,
            journalDiscovery: participant,
            outboxDiscovery: participant,
            ownerParticipants: [participant]
        )
        guard case .registered(let registered) = registeredPorts.participant(for: partition) else {
            return XCTFail("The exact owner participant should be available to the injected seam.")
        }
        XCTAssertEqual(registered.owner, .artifacts)

        XCTAssertThrowsError(
            try AppRecoveryPorts(
                persistence: participant,
                journalDiscovery: participant,
                outboxDiscovery: participant,
                ownerParticipants: [participant, participant]
            )
        ) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testConcurrentSameScopeRequestsShareOneServiceAssembly() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 23)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)

        let first = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope)
        let secondStarted = MainActorStartSignal()
        let second = Task { @MainActor in
            secondStarted.signal()
            return try await composition.services(for: fixture.scope)
        }
        await secondStarted.waitUntilSignalled()

        let callCount = await factory.requestCount(for: fixture.scope)
        XCTAssertEqual(callCount, 1)
        await factory.resolve(fixture.scope, with: services)

        let firstServices = try await first.value
        let secondServices = try await second.value
        XCTAssertEqual(firstServices.scope, fixture.scope)
        XCTAssertEqual(secondServices.scope, fixture.scope)
        let finalCallCount = await factory.requestCount(for: fixture.scope)
        XCTAssertEqual(finalCallCount, 1)
    }

    func testCancellingOneSharedAssemblyConsumerPreservesTheOther() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 41)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)
        let first = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope)

        let secondStarted = MainActorStartSignal()
        let second = Task { @MainActor in
            secondStarted.signal()
            return try await composition.services(for: fixture.scope)
        }
        await secondStarted.waitUntilSignalled()
        first.cancel()
        do {
            _ = try await first.value
            XCTFail("The cancelled assembly consumer must not receive services.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }

        let attemptCountBeforeResolve = await factory.requestCount(for: fixture.scope)
        XCTAssertEqual(attemptCountBeforeResolve, 1)
        await factory.resolve(fixture.scope, with: services)
        let accepted = try await second.value
        XCTAssertEqual(accepted.scope, fixture.scope)
    }

    func testScopeSwitchRejectsLateServiceResultAndLeavesUnrelatedWorkRunning() async throws {
        let firstFixture = try DeterministicOperationFixture(namespace: 24)
        let secondFixture = try DeterministicOperationFixture(namespace: 25)
        let firstServices = AppScopedServices(
            scope: firstFixture.scope,
            operationObservation: CompositionObservationFake(snapshot: firstFixture.initialSnapshot)
        )
        let secondServices = AppScopedServices(
            scope: secondFixture.scope,
            operationObservation: CompositionObservationFake(snapshot: secondFixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)
        let unrelatedGate = AsyncTestGate()
        let unrelatedTask = Task { await unrelatedGate.wait() }
        await unrelatedGate.waitUntilStarted()

        let firstRequest = Task { @MainActor in try await composition.services(for: firstFixture.scope) }
        await factory.waitUntilRequested(for: firstFixture.scope)
        let secondRequest = Task { @MainActor in try await composition.services(for: secondFixture.scope) }
        await factory.waitUntilRequested(for: secondFixture.scope)

        let stillRunning = !unrelatedTask.isCancelled
        XCTAssertTrue(stillRunning, "Changing the selected scope must not cancel unrelated work.")
        await factory.resolve(secondFixture.scope, with: secondServices)
        let acceptedSecondServices = try await secondRequest.value
        XCTAssertEqual(acceptedSecondServices.scope, secondFixture.scope)

        // This factory deliberately ignores cancellation and returns late. The composition's
        // independent scope token must still prevent the obsolete result from escaping.
        await factory.resolve(firstFixture.scope, with: firstServices)
        do {
            _ = try await firstRequest.value
            XCTFail("An obsolete scope result must never be surfaced.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        await unrelatedGate.release()
        await unrelatedTask.value
    }

    func testCallerCancellationDoesNotPublishAServiceProjection() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 26)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)
        let request = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope)

        request.cancel()
        await factory.resolve(fixture.scope, with: services)
        do {
            _ = try await request.value
            XCTFail("A cancelled caller must not receive a service projection.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }
    }

    func testFailedServiceAssemblyCanBeRetriedForTheSameScope() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 39)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)

        let first = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope, count: 1)
        await factory.fail(fixture.scope, attempt: 1, with: fixture.failure(.transportFailure, for: fixture.initialSnapshot, certainty: .unavailable))
        do {
            _ = try await first.value
            XCTFail("A failed assembly must return its original failure.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .transportFailure)
        }

        let retry = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope, count: 2)
        await factory.resolve(fixture.scope, attempt: 2, with: services)
        let resolved = try await retry.value
        XCTAssertEqual(resolved.scope, fixture.scope)
        let attempts = await factory.requestCount(for: fixture.scope)
        XCTAssertEqual(attempts, 2)
    }

    func testLateCancelledAssemblyCannotClearSameScopeRetry() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 40)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let factory = ControlledServiceFactory()
        let composition = try makeComposition(factory: factory)

        let cancelledAttempt = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope, count: 1)
        cancelledAttempt.cancel()
        do {
            _ = try await cancelledAttempt.value
            XCTFail("The cancelled assembly consumer must not receive services.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }

        let retry = Task { @MainActor in try await composition.services(for: fixture.scope) }
        await factory.waitUntilRequested(for: fixture.scope, count: 2)
        await factory.resolve(fixture.scope, attempt: 1, with: services)
        await Task.yield()

        let attemptsAfterLateCompletion = await factory.requestCount(for: fixture.scope)
        XCTAssertEqual(attemptsAfterLateCompletion, 2)
        await factory.resolve(fixture.scope, attempt: 2, with: services)
        let resolved = try await retry.value
        XCTAssertEqual(resolved.scope, fixture.scope)
    }

    func testCancelledAssemblyReleasesCompositionBeforeLateFactoryResult() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 43)
        let factory = ControlledServiceFactory()
        var composition: AppComposition? = try makeComposition(factory: factory)
        let compositionReference = WeakAppCompositionReference(composition)
        var observation: CompositionObservationFake? = CompositionObservationFake(snapshot: fixture.initialSnapshot)
        let observationReference = WeakCompositionObservationReference(observation)
        var services: AppScopedServices? = AppScopedServices(
            scope: fixture.scope,
            operationObservation: try XCTUnwrap(observation)
        )

        let consumer = startServiceAssemblyConsumer(
            composition: try XCTUnwrap(composition),
            scope: fixture.scope
        )
        await factory.waitUntilRequested(for: fixture.scope)

        consumer.cancel()
        do {
            _ = try await consumer.value
            XCTFail("The cancelled service consumer must complete before its factory dependency.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }

        let pendingFactoryRequests = await factory.pendingRequestCount(for: fixture.scope)
        XCTAssertEqual(pendingFactoryRequests, 1, "The controlled factory must still be suspended.")
        composition = nil
        XCTAssertNil(compositionReference.value, "The cancelled read must not retain AppComposition.")
        let operationCancelCount = await observation?.operationCancelCount
        XCTAssertEqual(operationCancelCount, 0, "Presentation cancellation must not cancel owner work.")

        await resolveLateServices(factory, scope: fixture.scope, services: services)
        services = nil
        observation = nil
        await factory.waitUntilCompleted(for: fixture.scope)

        for _ in 0..<128 where observationReference.value != nil {
            await Task.yield()
        }
        XCTAssertNil(
            observationReference.value,
            "The completed auxiliary waiter must release the late service result."
        )
    }

    func testScopeSwitchDetachesObservationWithoutCancellingOperation() async throws {
        let firstFixture = try DeterministicOperationFixture(namespace: 27)
        let secondFixture = try DeterministicOperationFixture(namespace: 28)
        let observer = CompositionObservationFake(snapshot: firstFixture.initialSnapshot)
        let factory = ImmediateServiceFactory(services: [
            firstFixture.scope: AppScopedServices(scope: firstFixture.scope, operationObservation: observer),
            secondFixture.scope: AppScopedServices(
                scope: secondFixture.scope,
                operationObservation: CompositionObservationFake(snapshot: secondFixture.initialSnapshot)
            )
        ])
        let composition = try makeComposition(factory: factory)
        let recorder = EventRecorder()
        let event = try committedQueuedEvent(for: firstFixture)

        _ = try await composition.services(for: firstFixture.scope)
        try await composition.observe(
            firstFixture.initialSnapshot.operationID,
            after: firstFixture.initialSnapshot.revision,
            onEvent: { recorder.record($0) },
            onFailure: { recorder.record($0) }
        )
        await observer.waitUntilStreamInstalled()
        await observer.yield(event)
        await recorder.waitForEventCount(1)

        let unrelatedGate = AsyncTestGate()
        let unrelatedTask = Task { await unrelatedGate.wait() }
        await unrelatedGate.waitUntilStarted()
        _ = try await composition.services(for: secondFixture.scope)
        await observer.waitUntilTerminated()
        await observer.yield(event)

        let cancelCount = await observer.operationCancelCount
        XCTAssertEqual(cancelCount, 0, "Composition owns observation detachment, not operation cancellation.")
        let eventCount = recorder.eventCount
        XCTAssertEqual(eventCount, 1, "An event from the previous scope must not surface after the switch.")
        XCTAssertFalse(unrelatedTask.isCancelled)

        await unrelatedGate.release()
        await unrelatedTask.value
    }

    func testOlderSnapshotRequestCannotReplaceNewerObservation() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 32)
        let firstSnapshot = try snapshot(for: fixture, operationOrdinal: 1)
        let secondSnapshot = try snapshot(for: fixture, operationOrdinal: 2)
        let observer = ControlledCompositionObservation(
            snapshots: [firstSnapshot.operationID: firstSnapshot, secondSnapshot.operationID: secondSnapshot],
            blockedSnapshots: [firstSnapshot.operationID]
        )
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)

        let recorder = EventRecorder()
        let firstRequest = Task { @MainActor in
            try await composition.observe(
                firstSnapshot.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
        }
        await observer.waitUntilSnapshotRequested(firstSnapshot.operationID)

        let secondRequest = Task { @MainActor in
            try await composition.observe(
                secondSnapshot.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
        }
        try await secondRequest.value
        await observer.waitUntilStreamInstalled(secondSnapshot.operationID)

        await observer.releaseSnapshot(firstSnapshot.operationID)
        do {
            try await firstRequest.value
            XCTFail("An older observation request must not install after a newer request.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        await observer.yield(try committedQueuedEvent(for: fixture, snapshot: firstSnapshot))
        await observer.yield(try committedQueuedEvent(for: fixture, snapshot: secondSnapshot))
        await recorder.waitForEventCount(1)

        let firstEventRequestCount = await observer.eventRequestCount(firstSnapshot.operationID)
        let secondEventRequestCount = await observer.eventRequestCount(secondSnapshot.operationID)
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(recorder.operationIDs, [secondSnapshot.operationID])
        XCTAssertEqual(firstEventRequestCount, 0)
        XCTAssertEqual(secondEventRequestCount, 1)
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testOlderStreamAcquisitionCannotReplaceNewerObservation() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 33)
        let firstSnapshot = try snapshot(for: fixture, operationOrdinal: 1)
        let secondSnapshot = try snapshot(for: fixture, operationOrdinal: 2)
        let observer = ControlledCompositionObservation(
            snapshots: [firstSnapshot.operationID: firstSnapshot, secondSnapshot.operationID: secondSnapshot],
            blockedEvents: [firstSnapshot.operationID]
        )
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()

        let firstRequest = Task { @MainActor in
            try await composition.observe(
                firstSnapshot.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
        }
        await observer.waitUntilEventAcquisitionRequested(firstSnapshot.operationID)

        try await composition.observe(
            secondSnapshot.operationID,
            after: EventSequence(rawValue: 0),
            onEvent: { recorder.record($0) },
            onFailure: { recorder.record($0) }
        )
        await observer.waitUntilStreamInstalled(secondSnapshot.operationID)

        await observer.releaseEvents(firstSnapshot.operationID)
        do {
            try await firstRequest.value
            XCTFail("An obsolete stream acquisition must not replace the active observation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await observer.waitUntilTerminated(firstSnapshot.operationID)

        await observer.yield(try committedQueuedEvent(for: fixture, snapshot: firstSnapshot))
        await observer.yield(try committedQueuedEvent(for: fixture, snapshot: secondSnapshot))
        await recorder.waitForEventCount(1)

        let firstTerminationCount = await observer.terminationCount(firstSnapshot.operationID)
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(recorder.operationIDs, [secondSnapshot.operationID])
        XCTAssertEqual(firstTerminationCount, 1)
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testEventCursorRejectsDuplicateAndDeliversTypedFailureOnce() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 34)
        let observer = ControlledCompositionObservation(snapshots: [fixture.initialSnapshot.operationID: fixture.initialSnapshot])
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()
        try await composition.observe(
            fixture.initialSnapshot.operationID,
            after: EventSequence(rawValue: 0),
            onEvent: { recorder.record($0) },
            onFailure: { recorder.record($0) }
        )
        await observer.waitUntilStreamInstalled(fixture.initialSnapshot.operationID)

        let event = try committedQueuedEvent(for: fixture)
        await observer.yield(event)
        await observer.yield(event)
        await recorder.waitForFailureCount(1)

        XCTAssertEqual(recorder.eventCount, 1)
        XCTAssertEqual(recorder.failures.map(\.code), [.staleGeneration])
        XCTAssertEqual(recorder.operationIDs, [fixture.initialSnapshot.operationID])
        let deliveredScope = recorder.failures.first?.scope
        XCTAssertEqual(deliveredScope, fixture.scope)
    }

    func testSnapshotIdentityAndCursorAheadAreRejectedBeforeStreamAcquisition() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 43)
        let acceptedSnapshot = try snapshot(for: fixture, operationOrdinal: 1)
        let differentOperation = try snapshot(for: fixture, operationOrdinal: 2)
        let observer = ControlledCompositionObservation(
            snapshots: [differentOperation.operationID: acceptedSnapshot, acceptedSnapshot.operationID: acceptedSnapshot]
        )
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()

        do {
            try await composition.observe(
                differentOperation.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
            XCTFail("A snapshot for a different operation must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        do {
            try await composition.observe(
                acceptedSnapshot.operationID,
                after: EventSequence(rawValue: acceptedSnapshot.revision.rawValue + 1),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
            XCTFail("A cursor newer than the accepted snapshot must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let mismatchedOperationStreamCount = await observer.eventRequestCount(differentOperation.operationID)
        let futureCursorStreamCount = await observer.eventRequestCount(acceptedSnapshot.operationID)
        XCTAssertEqual(mismatchedOperationStreamCount, 0)
        XCTAssertEqual(futureCursorStreamCount, 0)
        XCTAssertTrue(recorder.operationIDs.isEmpty)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testStreamFailureIsDeliveredThroughTypedFailureRecorder() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 35)
        let observer = ControlledCompositionObservation(snapshots: [fixture.initialSnapshot.operationID: fixture.initialSnapshot])
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()
        try await composition.observe(
            fixture.initialSnapshot.operationID,
            after: EventSequence(rawValue: 0),
            onEvent: { recorder.record($0) },
            onFailure: { recorder.record($0) }
        )
        await observer.waitUntilStreamInstalled(fixture.initialSnapshot.operationID)
        let failure = fixture.failure(.transportFailure, for: fixture.initialSnapshot, certainty: .unavailable)
        await observer.finish(fixture.initialSnapshot.operationID, throwing: failure)
        await recorder.waitForFailureCount(1)

        XCTAssertEqual(recorder.failures, [failure])
        XCTAssertEqual(recorder.eventCount, 0)
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testCompositionReleaseTerminatesItsObservationStream() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 36)
        let observer = CompositionObservationFake(snapshot: fixture.initialSnapshot)
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        var composition: AppComposition? = try makeComposition(
            factory: ImmediateServiceFactory(services: [fixture.scope: services])
        )
        let compositionReference = WeakAppCompositionReference(composition)
        let recorder = EventRecorder()
        _ = try await composition?.services(for: fixture.scope)
        try await composition?.observe(
            fixture.initialSnapshot.operationID,
            after: fixture.initialSnapshot.revision,
            onEvent: { recorder.record($0) },
            onFailure: { recorder.record($0) }
        )
        await observer.waitUntilStreamInstalled()

        composition = nil
        XCTAssertNil(compositionReference.value)
        await observer.waitUntilTerminated()
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testCancellationDuringSnapshotReadReturnsWithoutProjection() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 37)
        let snapshot = try snapshot(for: fixture, operationOrdinal: 1)
        let observer = ControlledCompositionObservation(
            snapshots: [snapshot.operationID: snapshot],
            blockedSnapshots: [snapshot.operationID]
        )
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()
        let request = Task { @MainActor in
            try await composition.observe(
                snapshot.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
        }
        await observer.waitUntilSnapshotRequested(snapshot.operationID)
        request.cancel()
        do {
            try await request.value
            XCTFail("A cancelled snapshot read must not produce an owner observation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }
        await observer.releaseSnapshot(snapshot.operationID)
        let eventRequestCount = await observer.eventRequestCount(snapshot.operationID)
        XCTAssertEqual(eventRequestCount, 0)
        XCTAssertTrue(recorder.operationIDs.isEmpty)
        XCTAssertTrue(recorder.failures.isEmpty)
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testPreCancelledObservationDoesNotStartSnapshotRead() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 42)
        let observer = ControlledCompositionObservation(snapshots: [fixture.initialSnapshot.operationID: fixture.initialSnapshot])
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let recorder = EventRecorder()
        let startGate = AsyncTestGate()
        let request = Task { @MainActor in
            await startGate.wait()
            try await composition.observe(
                fixture.initialSnapshot.operationID,
                after: fixture.initialSnapshot.revision,
                onEvent: { recorder.record($0) },
                onFailure: { recorder.record($0) }
            )
        }
        await startGate.waitUntilStarted()
        request.cancel()
        await startGate.release()

        do {
            try await request.value
            XCTFail("A pre-cancelled observation must not start a read.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }
        let snapshotRequestCount = await observer.snapshotRequestCount(fixture.initialSnapshot.operationID)
        XCTAssertEqual(snapshotRequestCount, 0)
        XCTAssertTrue(recorder.operationIDs.isEmpty)
        XCTAssertTrue(recorder.failures.isEmpty)
    }

    func testCancellationDuringStreamAcquisitionPreservesExistingObservation() async throws {
        let fixture = try DeterministicOperationFixture(namespace: 38)
        let oldSnapshot = try snapshot(for: fixture, operationOrdinal: 1)
        let newSnapshot = try snapshot(for: fixture, operationOrdinal: 2)
        let observer = ControlledCompositionObservation(
            snapshots: [oldSnapshot.operationID: oldSnapshot, newSnapshot.operationID: newSnapshot],
            blockedEvents: [newSnapshot.operationID]
        )
        let services = AppScopedServices(scope: fixture.scope, operationObservation: observer)
        let composition = try makeComposition(factory: ImmediateServiceFactory(services: [fixture.scope: services]))
        _ = try await composition.services(for: fixture.scope)
        let oldRecorder = EventRecorder()
        try await composition.observe(
            oldSnapshot.operationID,
            after: EventSequence(rawValue: 0),
            onEvent: { oldRecorder.record($0) },
            onFailure: { oldRecorder.record($0) }
        )
        await observer.waitUntilStreamInstalled(oldSnapshot.operationID)

        let newRecorder = EventRecorder()
        let replacement = Task { @MainActor in
            try await composition.observe(
                newSnapshot.operationID,
                after: EventSequence(rawValue: 0),
                onEvent: { newRecorder.record($0) },
                onFailure: { newRecorder.record($0) }
            )
        }
        await observer.waitUntilEventAcquisitionRequested(newSnapshot.operationID)
        replacement.cancel()
        do {
            try await replacement.value
            XCTFail("A cancelled stream acquisition must not replace the existing observation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.domain, .cancellation)
        }
        await observer.releaseEvents(newSnapshot.operationID)

        await observer.yield(try committedQueuedEvent(for: fixture, snapshot: oldSnapshot))
        await oldRecorder.waitForEventCount(1)
        XCTAssertEqual(oldRecorder.operationIDs, [oldSnapshot.operationID])
        XCTAssertTrue(newRecorder.operationIDs.isEmpty)
        XCTAssertTrue(newRecorder.failures.isEmpty)
        let operationCancelCount = await observer.operationCancelCount
        XCTAssertEqual(operationCancelCount, 0)
    }

    func testFactoryResultMustMatchTheRequestedScope() async throws {
        let requested = try DeterministicOperationFixture(namespace: 29)
        let other = try DeterministicOperationFixture(namespace: 30)
        let factory = ImmediateServiceFactory(services: [
            requested.scope: AppScopedServices(
                scope: other.scope,
                operationObservation: CompositionObservationFake(snapshot: other.initialSnapshot)
            )
        ])
        let composition = try makeComposition(factory: factory)

        do {
            _ = try await composition.services(for: requested.scope)
            XCTFail("A service bundle for another scope must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
    }

    func testCompositionAndFailureDiagnosticsRedactScopeIdentity() throws {
        let fixture = try DeterministicOperationFixture(namespace: 31)
        let services = AppScopedServices(
            scope: fixture.scope,
            operationObservation: CompositionObservationFake(snapshot: fixture.initialSnapshot)
        )
        let composition = try makeComposition(
            factory: ImmediateServiceFactory(services: [fixture.scope: services])
        )
        let failure = Failure(
            classification: FailureClassification(
                domain: .authorization,
                code: .staleGeneration,
                phase: .observing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ),
            operationID: fixture.initialSnapshot.operationID,
            scope: fixture.scope
        )
        let sentinel = fixture.scope.installationID.rawValue.uuidString
        let rendered = [
            String(describing: composition),
            String(reflecting: composition),
            String(describing: services),
            String(reflecting: services),
            String(describing: failure),
            String(reflecting: failure)
        ].joined(separator: "\n")

        XCTAssertFalse(rendered.contains(sentinel))
        XCTAssertFalse(rendered.contains(fixture.initialSnapshot.operationID.rawValue.uuidString))
    }

    private func makeComposition(
        factory: any AppScopedServiceFactory
    ) throws -> AppComposition {
        let recovery = CompositionRecoveryFake(owner: .artifacts)
        let ports = try AppRecoveryPorts(
            persistence: recovery,
            journalDiscovery: recovery,
            outboxDiscovery: recovery,
            ownerParticipants: []
        )
        return AppComposition(
            appShell: CompositionShellFake(),
            decisionPort: UnavailableHeadlessDecisionPort(),
            scopedServiceFactory: factory,
            recoveryPorts: ports
        )
    }

    private func committedQueuedEvent(
        for fixture: DeterministicOperationFixture
    ) throws -> CommittedOperationEvent {
        try committedQueuedEvent(for: fixture, snapshot: fixture.initialSnapshot)
    }

    private func committedQueuedEvent(
        for fixture: DeterministicOperationFixture,
        snapshot before: OperationSnapshot
    ) throws -> CommittedOperationEvent {
        let payload = OperationEventPayload.transition(
            to: .queued,
            evidence: .planAdmitted(
                OperationPlanAdmissionEvidence(
                    requestID: before.plan.requestID,
                    version: before.plan.version,
                    disposition: .accepted,
                    at: fixture.clock.now()
                )
            )
        )
        let event = fixture.event(before, payload)
        return try CommittedOperationEvent(
            before: before,
            event: event,
            committedSnapshot: try OperationReducer().reduce(before, event)
        )
    }

    private func snapshot(
        for fixture: DeterministicOperationFixture,
        operationOrdinal: UInt32
    ) throws -> OperationSnapshot {
        let operationID = fixture.identifiers.operation(operationOrdinal)
        let context = try FrozenContext(
            operationID: operationID,
            scope: fixture.scope,
            configurationRevision: fixture.initialSnapshot.plan.context.configurationRevision,
            generations: fixture.generations,
            deadline: fixture.initialSnapshot.plan.context.deadline,
            interactionPolicy: fixture.initialSnapshot.plan.context.interactionPolicy
        )
        let plan = try OperationPlan(
            kind: fixture.plan.kind,
            context: context,
            requestID: fixture.identifiers.request(operationOrdinal),
            version: fixture.plan.version,
            deadline: fixture.plan.deadline
        )
        return try OperationSnapshot(plan: plan, attemptID: fixture.identifiers.attempt(operationOrdinal))
    }
}

private struct ForegroundDecisionFake: DecisionPort {
    let choice: DecisionChoice

    func request(
        _ request: DecisionRequest,
        interaction: InteractionPolicy
    ) async throws -> DecisionAnswer {
        DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: choice
        )
    }
}

private actor CompositionShellFake: AppShellPort {
    private(set) var lastRouteInput: UntrustedRoute?
    private(set) var scenePhases: [AppScenePhase] = []

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        LaunchSnapshot(
            schemaReadiness: .ready,
            configurationReadiness: .ready,
            interruptedOperationIDs: [],
            onboardingSteps: []
        )
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        lastRouteInput = input
        return .preview(input.actionReference)
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {}

    func transition(_ phase: AppScenePhase) async {
        scenePhases.append(phase)
    }
}

private actor ControlledServiceFactory: AppScopedServiceFactory {
    private var continuations: [Scope: [Int: CheckedContinuation<AppScopedServices, any Error>]] = [:]
    private var requestWaiters: [Scope: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private var completionWaiters: [Scope: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private var callCounts: [Scope: Int] = [:]
    private var completionCounts: [Scope: Int] = [:]

    func makeServices(for scope: Scope) async throws -> AppScopedServices {
        callCounts[scope, default: 0] += 1
        let attempt = callCounts[scope, default: 0]
        let services: AppScopedServices = try await withCheckedThrowingContinuation { continuation in
            continuations[scope, default: [:]][attempt] = continuation
            let pendingWaiters = requestWaiters[scope] ?? []
            let ready = pendingWaiters.filter { $0.0 <= attempt }
            requestWaiters[scope] = pendingWaiters.filter { $0.0 > attempt }
            ready.forEach { $0.1.resume() }
        }
        completionCounts[scope, default: 0] += 1
        let completed = completionCounts[scope, default: 0]
        let pendingWaiters = completionWaiters[scope] ?? []
        let ready = pendingWaiters.filter { $0.0 <= completed }
        completionWaiters[scope] = pendingWaiters.filter { $0.0 > completed }
        ready.forEach { $0.1.resume() }
        return services
    }

    func waitUntilRequested(for scope: Scope, count: Int = 1) async {
        if callCounts[scope, default: 0] >= count { return }
        await withCheckedContinuation { continuation in
            requestWaiters[scope, default: []].append((count, continuation))
        }
    }

    func requestCount(for scope: Scope) -> Int {
        callCounts[scope, default: 0]
    }

    func pendingRequestCount(for scope: Scope) -> Int {
        continuations[scope]?.count ?? 0
    }

    func waitUntilCompleted(for scope: Scope, count: Int = 1) async {
        if completionCounts[scope, default: 0] >= count { return }
        await withCheckedContinuation { continuation in
            completionWaiters[scope, default: []].append((count, continuation))
        }
    }

    func resolve(_ scope: Scope, attempt: Int = 1, with services: AppScopedServices) {
        guard let continuation = continuations[scope]?.removeValue(forKey: attempt) else { return }
        continuation.resume(returning: services)
    }

    func fail(_ scope: Scope, attempt: Int = 1, with error: any Error) {
        guard let continuation = continuations[scope]?.removeValue(forKey: attempt) else { return }
        continuation.resume(throwing: error)
    }
}

private actor ImmediateServiceFactory: AppScopedServiceFactory {
    private let services: [Scope: AppScopedServices]

    init(services: [Scope: AppScopedServices]) {
        self.services = services
    }

    func makeServices(for scope: Scope) async throws -> AppScopedServices {
        guard let result = services[scope] else {
            throw Failure(classification: FailureClassification(
                domain: .application,
                code: .unavailable,
                phase: .acquiring,
                retry: .safeRead,
                effectCertainty: .unavailable,
                recoveryAction: .retrySafeRead
            ))
        }
        return result
    }
}

private actor CompositionObservationFake: OperationObservationPort {
    private let storedSnapshot: OperationSnapshot
    private var continuation: AsyncThrowingStream<CommittedOperationEvent, any Error>.Continuation?
    private var streamWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminationWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminated = false
    private(set) var operationCancelCount = 0

    init(snapshot: OperationSnapshot) {
        storedSnapshot = snapshot
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        storedSnapshot
    }

    func events(
        _ id: OperationID,
        after cursor: EventSequence
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.recordTermination() }
            }
            Task { self.install(continuation) }
        }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        operationCancelCount += 1
        return .accepted
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan {
        throw unavailable
    }

    func waitUntilStreamInstalled() async {
        if continuation != nil { return }
        await withCheckedContinuation { streamWaiters.append($0) }
    }

    func waitUntilTerminated() async {
        if terminated { return }
        await withCheckedContinuation { terminationWaiters.append($0) }
    }

    func yield(_ event: CommittedOperationEvent) {
        continuation?.yield(event)
    }

    private func install(
        _ continuation: AsyncThrowingStream<CommittedOperationEvent, any Error>.Continuation
    ) {
        self.continuation = continuation
        let waiters = streamWaiters
        streamWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func recordTermination() {
        terminated = true
        let waiters = terminationWaiters
        terminationWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private var unavailable: Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ))
    }
}

private actor ControlledCompositionObservation: OperationObservationPort {
    private let snapshots: [OperationID: OperationSnapshot]
    private let snapshotGates: [OperationID: AsyncTestGate]
    private let eventGates: [OperationID: AsyncTestGate]
    private var snapshotCounts: [OperationID: Int] = [:]
    private var snapshotWaiters: [OperationID: [CheckedContinuation<Void, Never>]] = [:]
    private var continuations: [OperationID: AsyncThrowingStream<CommittedOperationEvent, any Error>.Continuation] = [:]
    private var streamWaiters: [OperationID: [CheckedContinuation<Void, Never>]] = [:]
    private var streamCounts: [OperationID: Int] = [:]
    private var eventRequestWaiters: [OperationID: [CheckedContinuation<Void, Never>]] = [:]
    private var terminationCounts: [OperationID: Int] = [:]
    private var terminationWaiters: [OperationID: [(Int, CheckedContinuation<Void, Never>)]] = [:]
    private(set) var operationCancelCount = 0

    init(
        snapshots: [OperationID: OperationSnapshot],
        blockedSnapshots: Set<OperationID> = [],
        blockedEvents: Set<OperationID> = []
    ) {
        self.snapshots = snapshots
        snapshotGates = Dictionary(uniqueKeysWithValues: blockedSnapshots.map { ($0, AsyncTestGate()) })
        eventGates = Dictionary(uniqueKeysWithValues: blockedEvents.map { ($0, AsyncTestGate()) })
    }

    func snapshot(_ id: OperationID) async throws -> OperationSnapshot {
        snapshotCounts[id, default: 0] += 1
        let waiters = snapshotWaiters.removeValue(forKey: id) ?? []
        waiters.forEach { $0.resume() }
        if let gate = snapshotGates[id] { await gate.wait() }
        guard let snapshot = snapshots[id] else { throw unavailable }
        return snapshot
    }

    func events(
        _ id: OperationID,
        after cursor: EventSequence
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, any Error> {
        streamCounts[id, default: 0] += 1
        let requestWaiters = eventRequestWaiters.removeValue(forKey: id) ?? []
        requestWaiters.forEach { $0.resume() }
        if let gate = eventGates[id] { await gate.wait() }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in
                Task { await self?.recordTermination(for: id) }
            }
            Task { self.install(continuation, for: id) }
        }
    }

    func cancel(_ id: OperationID) async throws -> CancelDisposition {
        operationCancelCount += 1
        return .accepted
    }

    func reconcile(_ id: OperationID) async throws -> RecoveryPlan { throw unavailable }

    func waitUntilSnapshotRequested(_ id: OperationID) async {
        if snapshotCounts[id, default: 0] > 0 { return }
        await withCheckedContinuation { snapshotWaiters[id, default: []].append($0) }
    }

    func releaseSnapshot(_ id: OperationID) async {
        await snapshotGates[id]?.release()
    }

    func waitUntilEventAcquisitionRequested(_ id: OperationID) async {
        if streamCounts[id, default: 0] > 0 { return }
        await withCheckedContinuation { eventRequestWaiters[id, default: []].append($0) }
    }

    func releaseEvents(_ id: OperationID) async {
        await eventGates[id]?.release()
    }

    func waitUntilStreamInstalled(_ id: OperationID) async {
        if continuations[id] != nil { return }
        await withCheckedContinuation { streamWaiters[id, default: []].append($0) }
    }

    func eventRequestCount(_ id: OperationID) -> Int { streamCounts[id, default: 0] }

    func snapshotRequestCount(_ id: OperationID) -> Int { snapshotCounts[id, default: 0] }

    func terminationCount(_ id: OperationID) -> Int { terminationCounts[id, default: 0] }

    func waitUntilTerminated(_ id: OperationID, count: Int = 1) async {
        if terminationCounts[id, default: 0] >= count { return }
        await withCheckedContinuation { terminationWaiters[id, default: []].append((count, $0)) }
    }

    func yield(_ event: CommittedOperationEvent) {
        continuations[event.operationID]?.yield(event)
    }

    func finish(_ id: OperationID, throwing failure: Failure) {
        continuations[id]?.finish(throwing: failure)
    }

    private func install(
        _ continuation: AsyncThrowingStream<CommittedOperationEvent, any Error>.Continuation,
        for id: OperationID
    ) {
        continuations[id] = continuation
        let waiters = streamWaiters.removeValue(forKey: id) ?? []
        waiters.forEach { $0.resume() }
    }

    private func recordTermination(for id: OperationID) {
        terminationCounts[id, default: 0] += 1
        let count = terminationCounts[id, default: 0]
        let pending = terminationWaiters[id] ?? []
        let ready = pending.filter { $0.0 <= count }
        terminationWaiters[id] = pending.filter { $0.0 > count }
        ready.forEach { $0.1.resume() }
    }

    private var unavailable: Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ))
    }
}

@MainActor
private final class EventRecorder {
    private(set) var eventCount = 0
    private(set) var operationIDs: [OperationID] = []
    private(set) var failures: [Failure] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var failureWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func record(_ event: CommittedOperationEvent) {
        eventCount += 1
        operationIDs.append(event.operationID)
        resumeSatisfiedWaiters()
    }

    func record(_ failure: Failure) {
        failures.append(failure)
        resumeSatisfiedFailureWaiters()
    }

    func waitForEventCount(_ count: Int) async {
        if eventCount >= count { return }
        await withCheckedContinuation { countWaiters.append((count, $0)) }
    }

    func waitForFailureCount(_ count: Int) async {
        if failures.count >= count { return }
        await withCheckedContinuation { failureWaiters.append((count, $0)) }
    }

    private func resumeSatisfiedWaiters() {
        let ready = countWaiters.filter { eventCount >= $0.0 }
        countWaiters.removeAll { eventCount >= $0.0 }
        ready.forEach { $0.1.resume() }
    }

    private func resumeSatisfiedFailureWaiters() {
        let ready = failureWaiters.filter { failures.count >= $0.0 }
        failureWaiters.removeAll { failures.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
}

private actor AsyncTestGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            started = true
            releaseContinuation = continuation
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

@MainActor
private final class MainActorStartSignal {
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        signalled = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func waitUntilSignalled() async {
        if signalled { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

@MainActor
private final class WeakAppCompositionReference {
    weak var value: AppComposition?

    init(_ value: AppComposition?) {
        self.value = value
    }
}

@MainActor
private final class WeakCompositionObservationReference {
    weak var value: CompositionObservationFake?

    init(_ value: CompositionObservationFake?) {
        self.value = value
    }
}

private func resolveLateServices(
    _ factory: ControlledServiceFactory,
    scope: Scope,
    services: AppScopedServices?
) async {
    guard let services else { return }
    await factory.resolve(scope, with: services)
}

@MainActor
private func startServiceAssemblyConsumer(
    composition: AppComposition,
    scope: Scope
) -> Task<AppScopedServices, any Error> {
    Task { try await composition.services(for: scope) }
}

private struct CompositionRecoveryFake: ResourceOwnerRecoveryPort,
    RecoveryJournalDiscoveryPort,
    RecoveryOutboxDiscoveryPort,
    PersistenceResourceRecoveryPort
{
    let owner: ProtectedValueOwner

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        throw unavailable
    }

    func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        .declined
    }

    func authorizeCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupAuthorization {
        throw unavailable
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw unavailable
    }

    func journalInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryJournalEntry> {
        throw unavailable
    }

    func outboxInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxHold> {
        throw unavailable
    }

    func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView {
        throw unavailable
    }

    func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> {
        throw unavailable
    }

    func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        throw unavailable
    }

    func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt {
        throw unavailable
    }

    func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt {
        throw unavailable
    }

    func readCleanup(
        _ identity: ResourceCleanupIdentity,
        in view: ResourceRecoveryView
    ) async throws -> ResourceCleanupReceipt? {
        throw unavailable
    }

    func reconcileCleanup(
        _ identity: ResourceCleanupIdentity,
        in view: ResourceRecoveryView
    ) async throws -> ResourceCleanupReceipt {
        throw unavailable
    }

    func endRecovery(_ view: ResourceRecoveryView) async {}

    private var unavailable: Failure {
        Failure(classification: FailureClassification(
            domain: .persistence,
            code: .unavailable,
            phase: .acquiring,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ))
    }
}
