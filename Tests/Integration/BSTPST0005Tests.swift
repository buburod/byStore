@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTPST0005Tests: XCTestCase {
    func testCommittedEventsReplayInOrderAfterStoreReconstruction() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)

        let reopened = try await fixture.makeJournal()
        let reopenedOutbox = CommittedEventOutbox(journal: reopened)
        let request = fixture.request(operation: operation.plan.operationID)
        guard case .events(let page) = try await reopenedOutbox.replay(request) else {
            return XCTFail("Complete unpruned history must replay as committed events.")
        }
        XCTAssertEqual(page.events.map(\.committedRevision.rawValue), [1, 2, 3])
        XCTAssertEqual(page.events.map(\.operationID), Array(repeating: operation.plan.operationID, count: 3))
        XCTAssertEqual(page.cursor.rawValue, 3)
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(page.currentSnapshot.state, .failed)
        XCTAssertEqual(page.terminalSnapshot, page.currentSnapshot)
        XCTAssertEqual(page.events.last?.isTerminal, true)
    }

    func testUncommittedAndFailedCASEventsNeverAppearInReplay() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queuedEvent = fixture.event(operation.initial, .transition(
            to: .queued,
            evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                requestID: operation.plan.requestID,
                version: operation.plan.version,
                disposition: .accepted,
                at: fixture.base.clock.now()
            ))
        ))
        let queued = try fixture.base.reduce(operation.initial, queuedEvent.payload)

        guard case .events(let empty) = try await outbox.replay(fixture.request(operation: operation.plan.operationID)) else {
            return XCTFail("An uncommitted reducer candidate must not be exposed.")
        }
        XCTAssertTrue(empty.events.isEmpty)

        _ = try await journal.journal(
            .transition(before: operation.initial, event: queuedEvent, committedSnapshot: queued),
            owner: .appManagement
        )
        let staleFailure = fixture.failure(for: operation.initial, code: .invalidInput)
        let staleEvent = fixture.event(operation.initial, .transition(to: .failed, evidence: .invalidPlan(staleFailure)))
        let staleSnapshot = try fixture.base.reduce(operation.initial, staleEvent.payload)
        do {
            _ = try await journal.journal(
                .transition(before: operation.initial, event: staleEvent, committedSnapshot: staleSnapshot),
                owner: .appManagement
            )
            XCTFail("A failed CAS event must not become publishable.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        guard case .events(let page) = try await outbox.replay(fixture.request(operation: operation.plan.operationID)) else {
            return XCTFail("The successful CAS event must remain replayable.")
        }
        XCTAssertEqual(page.events.count, 1)
        XCTAssertEqual(page.events.first?.event, queuedEvent)
        XCTAssertEqual(page.cursor, queued.revision)
    }

    func testReplayRejectsWrongOwnerScopeGenerationAndFutureCursor() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        _ = try await fixture.commitQueued(operation, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)

        do {
            _ = try await outbox.replay(CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: .artifacts,
                scope: request.scope,
                generations: request.generations,
                after: request.after
            ))
            XCTFail("A wrong owner must not read the operation stream.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let otherScope = try Scope(
            installationID: request.scope.installationID,
            accountID: fixture.base.identifiers.account(8),
            deviceID: fixture.base.identifiers.device()
        )
        do {
            _ = try await outbox.replay(CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: request.owner,
                scope: otherScope,
                generations: request.generations,
                after: request.after
            ))
            XCTFail("A wrong owner scope must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let changedGenerations = ContextGenerations(
            account: AccountGeneration(rawValue: 2),
            device: request.generations.device
        )
        do {
            _ = try await outbox.replay(CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: request.owner,
                scope: request.scope,
                generations: changedGenerations,
                after: request.after
            ))
            XCTFail("A stale owner generation must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        do {
            _ = try await outbox.replay(CommittedEventReplayRequest(
                operationID: request.operationID,
                owner: request.owner,
                scope: request.scope,
                generations: request.generations,
                after: EventSequence(rawValue: 99)
            ))
            XCTFail("A future cursor must not advance beyond the committed revision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testOutboxPublicDescriptionsDoNotExposePrivateIdentity() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        _ = try await fixture.commitQueued(operation, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        let values = [
            String(describing: request),
            String(reflecting: request),
            String(describing: outbox),
            String(reflecting: outbox)
        ].joined(separator: " ")

        XCTAssertFalse(values.contains(operation.plan.operationID.rawValue.uuidString))
        XCTAssertFalse(values.contains(fixture.base.scope.installationID.rawValue.uuidString))
    }

    func testMissingRetainedEventReturnsTypedOwnerValidatedResynchronization() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        _ = try await fixture.commitRunning(queued, using: journal)
        try await journal.removeCommittedEventForTesting(
            operationID: operation.plan.operationID,
            revision: EventSequence(rawValue: 1)
        )
        let reopenedJournal = try await fixture.makeJournal()
        let reopenedOutbox = CommittedEventOutbox(journal: reopenedJournal)

        guard case .resynchronize(let result) = try await reopenedOutbox.replay(
            fixture.request(operation: operation.plan.operationID)
        ) else {
            return XCTFail("A history gap must request explicit resynchronization.")
        }
        XCTAssertEqual(result.failure.code, .unavailable)
        XCTAssertEqual(result.snapshot.operationID, operation.plan.operationID)
        XCTAssertEqual(result.snapshot.scope, fixture.base.scope)
        XCTAssertEqual(result.snapshot.revision.rawValue, 2)
    }

    func testDeliveryAppliesAndAcknowledgesPrunedCursorResynchronization() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        let terminal = try await fixture.commitFailure(running, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        try await journal.removeCommittedEventForTesting(
            operationID: operation.plan.operationID,
            revision: EventSequence(rawValue: 1)
        )
        let projection = SyntheticSnapshotProjection()

        try await outbox.deliver(
            for: request,
            to: .widgetProjection,
            apply: { _ in XCTFail("A pruned history gap must be reconciled as a snapshot.") },
            applyResynchronization: { snapshot in await projection.apply(snapshot) }
        )

        let appliedSnapshots = await projection.snapshots()
        let acknowledgedCursor = try await journal.readConsumerAcknowledgement(request, consumer: .widgetProjection)
        XCTAssertEqual(appliedSnapshots, [terminal])
        XCTAssertEqual(acknowledgedCursor, terminal.revision)
    }

    func testSnapshotAcknowledgementIsWidgetOnlyAndBoundToExpectedCursor() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        let initialRequest = fixture.request(operation: operation.plan.operationID)

        do {
            _ = try await journal.acknowledgeConsumerSnapshot(
                running,
                request: initialRequest,
                consumer: .notifications
            )
            XCTFail("Event-driven notification obligations cannot be replaced by a snapshot.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let rejectedNotificationCursor = try await journal.readConsumerAcknowledgement(initialRequest, consumer: .notifications)
        XCTAssertNil(rejectedNotificationCursor)

        let storageBoundary = fixture.makeStore()
        guard case .ready = try await storageBoundary.open(fixture.schema) else {
            return XCTFail("The lower-level storage boundary must open for policy enforcement coverage.")
        }
        do {
            _ = try await storageBoundary.acknowledgeConsumerSnapshot(
                running,
                request: initialRequest,
                consumer: .notifications,
                schema: fixture.schema
            )
            XCTFail("The storage implementation must also reject event-consumer snapshot acknowledgements.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let cursorAfterStorageRejection = try await journal.readConsumerAcknowledgement(initialRequest, consumer: .notifications)
        XCTAssertNil(cursorAfterStorageRejection)

        _ = try await journal.acknowledgeConsumerSnapshot(
            running,
            request: initialRequest,
            consumer: .widgetProjection
        )
        // An exact retry after an unknown response is idempotent.
        _ = try await journal.acknowledgeConsumerSnapshot(
            running,
            request: initialRequest,
            consumer: .widgetProjection
        )

        let terminal = try await fixture.commitFailure(running, using: journal)
        do {
            _ = try await journal.acknowledgeConsumerSnapshot(
                terminal,
                request: initialRequest,
                consumer: .widgetProjection
            )
            XCTFail("A stale expected cursor cannot advance a widget acknowledgement.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let cursorAfterStaleSnapshot = try await journal.readConsumerAcknowledgement(initialRequest, consumer: .widgetProjection)
        XCTAssertEqual(cursorAfterStaleSnapshot, running.revision)

        let currentRequest = fixture.request(operation: operation.plan.operationID, after: running.revision)
        _ = try await journal.acknowledgeConsumerSnapshot(
            terminal,
            request: currentRequest,
            consumer: .widgetProjection
        )
        let finalWidgetCursor = try await journal.readConsumerAcknowledgement(currentRequest, consumer: .widgetProjection)
        XCTAssertEqual(finalWidgetCursor, terminal.revision)
    }

    func testEventConsumerOverflowReplaysEveryCommittedEventWithoutSnapshotSkipping() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        var current = try await fixture.commitRunning(queued, using: journal)

        for unit in 1...70 {
            let progress = try OperationProgress(
                completedUnits: UInt64(unit),
                totalUnits: 100,
                sequence: EventSequence(rawValue: UInt64(unit))
            )
            current = try await fixture.commit(.progressUpdated(progress), from: current, using: journal)
        }
        let intent = try fixture.base.effectIntent(for: current, ordinal: 77)
        current = try await fixture.commit(
            .effectIntended(intent, at: fixture.base.clock.now()),
            from: current,
            using: journal
        )
        let terminal = try await fixture.commitFailure(current, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        let eventProjection = SyntheticProjection()
        let snapshotProjection = SyntheticSnapshotProjection()

        try await outbox.deliver(
            for: request,
            to: .notifications,
            apply: { event in await eventProjection.apply(event) },
            applyResynchronization: { snapshot in await snapshotProjection.apply(snapshot) }
        )

        let delivered = await eventProjection.appliedEvents()
        XCTAssertEqual(delivered.map(\.committedRevision.rawValue), Array(1...Int(terminal.revision.rawValue)).map(UInt64.init))
        XCTAssertTrue(delivered.contains { event in
            if case .effectIntended(let deliveredIntent, _) = event.event.payload { return deliveredIntent == intent }
            return false
        })
        XCTAssertEqual(delivered.last?.terminalSnapshot, terminal)
        let appliedSnapshots = await snapshotProjection.snapshots()
        XCTAssertTrue(appliedSnapshots.isEmpty)
        let notificationCursor = try await journal.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertEqual(notificationCursor, terminal.revision)

        // Reconstructing the consumer from its durable cursor does not replay acknowledged effects.
        try await outbox.deliver(
            for: request,
            to: .notifications,
            apply: { event in await eventProjection.apply(event) }
        )
        let repeatAppliedCount = await eventProjection.appliedCount()
        XCTAssertEqual(repeatAppliedCount, delivered.count)
    }

    func testEventConsumerCannotSnapshotPastPrunedRequiredHistory() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        guard case .events(let page) = try await CommittedEventOutbox(journal: journal).replay(request) else {
            return XCTFail("The initial committed event must be available for acknowledgement.")
        }
        let first = try XCTUnwrap(page.events.first)
        _ = try await journal.acknowledgeConsumerEvent(first, request: request, consumer: .notifications)
        try await journal.removeCommittedEventForTesting(
            operationID: operation.plan.operationID,
            revision: EventSequence(rawValue: 2)
        )

        let reopened = try await fixture.makeJournal()
        let outbox = CommittedEventOutbox(journal: reopened)
        let snapshots = SyntheticSnapshotProjection()
        do {
            try await outbox.deliver(
                for: request,
                to: .notifications,
                apply: { _ in },
                applyResynchronization: { snapshot in await snapshots.apply(snapshot) }
            )
            XCTFail("Missing mandatory history cannot be replaced by the terminal snapshot.")
        } catch let recovery as CommittedEventResynchronization {
            XCTAssertEqual(recovery.snapshot.revision, EventSequence(rawValue: 3))
        }
        let appliedSnapshots = await snapshots.snapshots()
        XCTAssertTrue(appliedSnapshots.isEmpty)
        let cursorAfterFailedRecovery = try await reopened.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertEqual(cursorAfterFailedRecovery, first.committedRevision)
    }

    func testDuplicateAcknowledgementRemainsIdempotentAfterEventPruning() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        _ = try await fixture.commitQueued(operation, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        guard case .events(let page) = try await outbox.replay(request) else {
            return XCTFail("The committed event must be available before its first acknowledgement.")
        }
        let event = try XCTUnwrap(page.events.first)

        let first = try await journal.acknowledgeConsumerEvent(event, request: request, consumer: .diagnostics)
        guard case .acknowledged(let firstCursor) = first else {
            return XCTFail("The first durable acknowledgement should be confirmed.")
        }
        XCTAssertEqual(firstCursor, event.committedRevision)
        try await journal.removeCommittedEventForTesting(
            operationID: operation.plan.operationID,
            revision: event.committedRevision
        )

        let duplicate = try await journal.acknowledgeConsumerEvent(event, request: request, consumer: .diagnostics)
        guard case .acknowledged(let duplicateCursor) = duplicate else {
            return XCTFail("The duplicate acknowledgement should remain idempotent after pruning.")
        }
        XCTAssertEqual(duplicateCursor, event.committedRevision)
        let persistedCursor = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(persistedCursor, event.committedRevision)
    }

    func testConsumerAcknowledgementsAreIndependentMonotonicAndDurable() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        let projection = SyntheticProjection()

        try await outbox.deliver(for: request, to: .diagnostics) { event in
            await projection.apply(event)
        }
        let initialProjectionCount = await projection.appliedCount()
        XCTAssertEqual(initialProjectionCount, 3)
        let diagnosticsCursor = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(
            diagnosticsCursor?.rawValue,
            3
        )
        let notificationCursor = try await journal.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertNil(notificationCursor)

        let reopened = try await fixture.makeJournal()
        let reopenedOutbox = CommittedEventOutbox(journal: reopened)
        try await reopenedOutbox.deliver(for: request, to: .diagnostics) { event in
            await projection.apply(event)
        }
        let reopenedProjectionCount = await projection.appliedCount()
        XCTAssertEqual(reopenedProjectionCount, 3)
        let reopenedDiagnosticsCursor = try await reopened.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(
            reopenedDiagnosticsCursor?.rawValue,
            3
        )
    }

    func testFailedConsumerDoesNotAdvanceItsCursorOrBlockAnotherConsumer() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)

        do {
            try await outbox.deliver(for: request, to: .notifications) { _ in
                throw ProjectionFailure.rejected
            }
            XCTFail("A rejected projection must remain unacknowledged.")
        } catch ProjectionFailure.rejected {
            // Expected synthetic delivery failure.
        }
        let rejectedNotificationCursor = try await journal.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertNil(rejectedNotificationCursor)

        let projection = SyntheticProjection()
        try await outbox.deliver(for: request, to: .widgetProjection) { event in
            await projection.apply(event)
        }
        let widgetProjectionCount = await projection.appliedCount()
        XCTAssertEqual(widgetProjectionCount, 3)
        let stillRejectedNotificationCursor = try await journal.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertNil(stillRejectedNotificationCursor)
    }

    func testUnknownAcknowledgementIsReconciledFromDurableState() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)

        let uncertainJournal = try await fixture.makeJournal(fault: .unknownAfterSave)
        let outbox = CommittedEventOutbox(journal: uncertainJournal)
        let projection = SyntheticProjection()
        try await outbox.deliver(for: fixture.request(operation: operation.plan.operationID), to: .diagnostics) { event in
            await projection.apply(event)
        }
        let reconciledProjectionCount = await projection.appliedCount()
        XCTAssertEqual(reconciledProjectionCount, 3)
        let reconciledCursor = try await uncertainJournal.readConsumerAcknowledgement(
            fixture.request(operation: operation.plan.operationID),
            consumer: .diagnostics
        )
        XCTAssertEqual(
            reconciledCursor?.rawValue,
            3
        )
    }

    func testFailedAcknowledgementSaveDoesNotReportSuccess() async throws {
        let fixture = try OutboxFixture()
        let (journal, _, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        _ = try await fixture.commitFailure(running, using: journal)
        let failedJournal = try await fixture.makeJournal(fault: .saveFailedBeforeCommit)
        let outbox = CommittedEventOutbox(journal: failedJournal)
        let projection = SyntheticProjection()

        do {
            try await outbox.deliver(for: fixture.request(operation: operation.plan.operationID), to: .diagnostics) { event in
                await projection.apply(event)
            }
            XCTFail("An uncommitted acknowledgement cannot be reported as successful.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let appliedBeforeAckFailure = await projection.appliedCount()
        XCTAssertEqual(appliedBeforeAckFailure, 1)
        let durableCursor = try await journal.readConsumerAcknowledgement(
            fixture.request(operation: operation.plan.operationID),
            consumer: .diagnostics
        )
        XCTAssertNil(durableCursor)

        let reopenedJournal = try await fixture.makeJournal()
        let reopenedOutbox = CommittedEventOutbox(journal: reopenedJournal)
        try await reopenedOutbox.deliver(
            for: fixture.request(operation: operation.plan.operationID),
            to: .diagnostics
        ) { event in
            await projection.apply(event)
        }
        let appliedAfterIdempotentRetry = await projection.appliedCount()
        let acknowledgedAfterRetry = try await reopenedJournal.readConsumerAcknowledgement(
            fixture.request(operation: operation.plan.operationID),
            consumer: .diagnostics
        )
        XCTAssertEqual(appliedAfterIdempotentRetry, 3)
        XCTAssertEqual(acknowledgedAfterRetry?.rawValue, 3)
    }

    func testReplayToLiveHandoffAndIndependentObserverDetach() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        let survivingStream = try await outbox.events(for: request)
        var survivingIterator = survivingStream.makeAsyncIterator()

        let shortLivedObserver = Task { () throws -> CommittedOperationEvent? in
            let stream = try await outbox.events(for: request)
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        let firstEvent = try await shortLivedObserver.value
        let survivingFirstEvent = try await survivingIterator.next()
        XCTAssertEqual(firstEvent?.committedRevision.rawValue, 1)
        XCTAssertEqual(survivingFirstEvent, firstEvent)

        let secondWriter = try await fixture.makeJournal()
        let running = try await fixture.commitRunning(queued, using: secondWriter)
        let secondEvent = try await survivingIterator.next()
        XCTAssertEqual(secondEvent?.committedRevision.rawValue, 2)

        let terminal = try await fixture.commitFailure(running, using: secondWriter)
        let terminalEvent = try await survivingIterator.next()
        XCTAssertEqual(terminalEvent?.committedRevision, terminal.revision)
        XCTAssertTrue(terminalEvent?.isTerminal == true)
        let afterTerminal = try await survivingIterator.next()
        XCTAssertNil(afterTerminal)
        let terminalRead = try await journal.journal(
            .read(operation.plan.operationID, scope: fixture.base.scope, generations: fixture.base.generations, after: .init(rawValue: 0)),
            owner: .appManagement
        )
        XCTAssertEqual(terminalRead.certainty, .confirmed)
    }

    func testConcurrentAcknowledgementsRemainMonotonic() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        _ = try await fixture.commitRunning(queued, using: journal)
        guard case .events(let page) = try await outbox.replay(
            fixture.request(operation: operation.plan.operationID)
        ) else {
            return XCTFail("Committed events must be replayable before acknowledgement.")
        }
        let first = try XCTUnwrap(page.events.first)
        let second = try XCTUnwrap(page.events.dropFirst().first)
        let request = fixture.request(operation: operation.plan.operationID)
        let barrier = OutboxTwoPartyBarrier()

        let firstTask = Task {
            await barrier.wait()
            return try await journal.acknowledgeConsumerEvent(first, request: request, consumer: .diagnostics)
        }
        let secondTask = Task {
            await barrier.wait()
            return try await journal.acknowledgeConsumerEvent(second, request: request, consumer: .diagnostics)
        }
        var staleRejected = 0
        for task in [firstTask, secondTask] {
            do {
                _ = try await task.value
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
                staleRejected += 1
            }
        }
        XCTAssertEqual(staleRejected, 1)

        let cursorAfterRace = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(cursorAfterRace, EventSequence(rawValue: 1))
        let secondRequest = fixture.request(operation: operation.plan.operationID, after: try XCTUnwrap(cursorAfterRace))
        _ = try await journal.acknowledgeConsumerEvent(second, request: secondRequest, consumer: .diagnostics)
        do {
            _ = try await journal.acknowledgeConsumerEvent(first, request: request, consumer: .diagnostics)
            XCTFail("A stale acknowledgement cannot be reported as an exact duplicate after the cursor advanced.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let finalCursor = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(finalCursor?.rawValue, 2)
    }

    func testEventAcknowledgementRequiresExpectedCursorOwnerAndExactDuplicate() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        guard case .events(let page) = try await outbox.replay(request) else {
            return XCTFail("The committed queued event must be replayable.")
        }
        let event = try XCTUnwrap(page.events.first)

        do {
            _ = try await journal.acknowledgeConsumerEvent(
                event,
                request: fixture.request(operation: operation.plan.operationID, after: EventSequence(rawValue: 99)),
                consumer: .diagnostics
            )
            XCTFail("A malformed future cursor cannot authorize an acknowledgement.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let wrongOwner = CommittedEventReplayRequest(
            operationID: request.operationID,
            owner: .artifacts,
            scope: request.scope,
            generations: request.generations,
            after: .init(rawValue: 0)
        )
        do {
            _ = try await journal.acknowledgeConsumerEvent(event, request: wrongOwner, consumer: .diagnostics)
            XCTFail("An event cannot be acknowledged under a different owner.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let cursorBeforeValidAck = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertNil(cursorBeforeValidAck)

        _ = try await journal.acknowledgeConsumerEvent(event, request: request, consumer: .diagnostics)
        let differentTime = MonotonicInstant(uptimeNanoseconds: fixture.base.clock.now().uptimeNanoseconds + 1)
        let alteredEvent = fixture.event(operation.initial, .transition(
            to: .queued,
            evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                requestID: operation.plan.requestID,
                version: operation.plan.version,
                disposition: .accepted,
                at: differentTime
            ))
        ))
        let alteredEnvelope = try CommittedOperationEvent(
            before: operation.initial,
            event: alteredEvent,
            committedSnapshot: queued
        )
        do {
            _ = try await journal.acknowledgeConsumerEvent(alteredEnvelope, request: request, consumer: .diagnostics)
            XCTFail("An event with the same revision but different content is not an exact duplicate.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let cursorAfterAlteredAck = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(cursorAfterAlteredAck, event.committedRevision)
    }

    func testProgressOverflowReturnsLatestSnapshotWithoutSkippingDurableEvents() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        let intent = try fixture.base.effectIntent(for: running, ordinal: 77)
        var current = try await fixture.commit(
            .effectIntended(intent, at: fixture.base.clock.now()),
            from: running,
            using: journal
        )
        var latestProgress = try OperationProgress(
            completedUnits: 0,
            totalUnits: 100,
            sequence: EventSequence(rawValue: 0)
        )

        for unit in 1...70 {
            latestProgress = try OperationProgress(
                completedUnits: UInt64(unit),
                totalUnits: 100,
                sequence: EventSequence(rawValue: UInt64(unit))
            )
            current = try await fixture.commit(.progressUpdated(latestProgress), from: current, using: journal)
        }

        // All durable input is committed before the deliberately slow observer starts. This
        // makes the overflow boundary deterministic and ensures the resync snapshot represents
        // the newest progress and effect state, not merely the event that crossed capacity.
        let request = fixture.request(operation: operation.plan.operationID, after: operation.initial.revision)
        let stream = try await outbox.events(for: request)
        await outbox.waitForBackpressureTerminationForTesting()

        var iterator = stream.makeAsyncIterator()
        var received: [CommittedOperationEvent] = []
        for _ in 0..<CommittedEventOutbox.observerBufferCapacity {
            guard let event = try await iterator.next() else {
                return XCTFail("The bounded buffer must retain its accepted prefix before resynchronization.")
            }
            received.append(event)
        }
        XCTAssertEqual(received.map(\.committedRevision.rawValue), Array(1...64))
        if case .transition(to: .queued, evidence: .planAdmitted) = received[0].event.payload {
            // Expected committed state transition.
        } else {
            XCTFail("Queued state must remain ahead of progress in the bounded buffer.")
        }
        if case .transition(to: .running, evidence: .readiness) = received[1].event.payload {
            // Expected committed state transition.
        } else {
            XCTFail("Running state must remain ahead of progress in the bounded buffer.")
        }
        if case .effectIntended(let bufferedIntent, _) = received[2].event.payload {
            XCTAssertEqual(bufferedIntent, intent)
        } else {
            XCTFail("Effect intent must remain ordered after state transitions.")
        }
        let progressSequence = received.dropFirst(3).compactMap { event -> UInt64? in
            guard case .progressUpdated(let progress) = event.event.payload else { return nil }
            return progress.sequence.rawValue
        }
        XCTAssertEqual(progressSequence, Array(1...61).map(UInt64.init))
        XCTAssertEqual(progressSequence, progressSequence.sorted())
        do {
            _ = try await iterator.next()
            XCTFail("Progress overflow must produce a typed snapshot resynchronization.")
        } catch let resynchronization as CommittedEventResynchronization {
            XCTAssertEqual(resynchronization.failure.code, .unavailable)
            XCTAssertEqual(resynchronization.snapshot.revision, current.revision)
            XCTAssertEqual(resynchronization.snapshot.progress, latestProgress)
            XCTAssertEqual(resynchronization.snapshot.effects.first?.intent, intent)
            XCTAssertEqual(resynchronization.snapshot.effects.first?.status, .intended)
        }

        guard case .events(let replayed) = try await outbox.replay(request) else {
            return XCTFail("Observer overflow must not prune or skip committed history.")
        }
        XCTAssertEqual(replayed.events.count, 73)
        XCTAssertEqual(replayed.events.first?.committedRevision.rawValue, 1)
        XCTAssertEqual(replayed.events.last?.committedRevision, current.revision)
    }

    func testDeliverReturnsOnlyAfterTerminalApplicationAndDurableAcknowledgement() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        let terminal = try await fixture.commitFailure(running, using: journal)
        let request = fixture.request(operation: operation.plan.operationID)
        let projection = SyntheticProjection()

        try await outbox.deliver(for: request, to: .diagnostics) { event in
            await projection.apply(event)
        }
        let appliedCount = await projection.appliedCount()
        let appliedEvents = await projection.appliedEvents()
        let cursor = try await journal.readConsumerAcknowledgement(request, consumer: .diagnostics)
        XCTAssertEqual(appliedCount, 3)
        XCTAssertEqual(appliedEvents.last?.terminalSnapshot, terminal)
        XCTAssertEqual(cursor, terminal.revision)

        // A reconstructed consumer already at the acknowledged terminal cursor may complete
        // after authoritative snapshot reconciliation without applying the terminal event twice.
        try await outbox.deliver(for: request, to: .diagnostics) { event in
            await projection.apply(event)
        }
        let repeatedAppliedCount = await projection.appliedCount()
        XCTAssertEqual(repeatedAppliedCount, 3)
    }

    func testNonterminalObserverExhaustionGetsOneBoundedRecoveryThenTypedFailure() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let request = fixture.request(operation: operation.plan.operationID)
        let beforeRegistrations = await journal.committedEventChangeRegistrationCountForTesting(
            operationID: operation.plan.operationID
        )

        let delivery = Task { () -> FailureCode? in
            do {
                try await outbox.deliver(for: request, to: .diagnostics) { _ in }
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return .backendFailure
            }
        }

        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 1
        )
        await journal.finishCommittedEventObserverForTesting(
            operationID: operation.plan.operationID,
            registrationNumber: beforeRegistrations + 1
        )
        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 2
        )
        await journal.finishCommittedEventObserverForTesting(
            operationID: operation.plan.operationID,
            registrationNumber: beforeRegistrations + 2
        )

        let failureCode = await delivery.value
        await journal.waitForNoCommittedEventObserversForTesting(operationID: operation.plan.operationID)
        XCTAssertEqual(failureCode, .unavailable)
        let registrations = await journal.committedEventChangeRegistrationCountForTesting(
            operationID: operation.plan.operationID
        )
        XCTAssertEqual(
            registrations,
            beforeRegistrations + 2,
            "Unexpected stream termination must not create an unbounded resubscription loop."
        )
        guard case .snapshot(let snapshot) = try await journal.journal(
            .read(operation.plan.operationID, scope: fixture.base.scope, generations: fixture.base.generations, after: operation.initial.revision),
            owner: .appManagement
        ).outcome else {
            return XCTFail("Observation interruption must leave the owning operation readable.")
        }
        XCTAssertEqual(snapshot.state, .created, "Observer termination must not cancel the operation.")
    }

    func testDeliveryCancellationIsTypedDetachesObserverAndLeavesOperationUnchanged() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let request = fixture.request(operation: operation.plan.operationID)
        let beforeRegistrations = await journal.committedEventChangeRegistrationCountForTesting(
            operationID: operation.plan.operationID
        )
        let delivery = Task { () -> FailureCode? in
            do {
                try await outbox.deliver(for: request, to: .notifications) { _ in }
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return .backendFailure
            }
        }

        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 1
        )
        delivery.cancel()
        let failureCode = await delivery.value
        await journal.waitForNoCommittedEventObserversForTesting(operationID: operation.plan.operationID)
        XCTAssertEqual(failureCode, .cancelled)
        let cursor = try await journal.readConsumerAcknowledgement(request, consumer: .notifications)
        XCTAssertNil(cursor)
        guard case .snapshot(let snapshot) = try await journal.journal(
            .read(operation.plan.operationID, scope: fixture.base.scope, generations: fixture.base.generations, after: operation.initial.revision),
            owner: .appManagement
        ).outcome else {
            return XCTFail("Cancellation must leave the operation readable.")
        }
        XCTAssertEqual(snapshot.state, .created, "Cancelling delivery must not cancel the owning operation.")
    }

    func testInterruptedDeliveryDoesNotTerminateAnIndependentObserver() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let request = fixture.request(operation: operation.plan.operationID)
        let beforeRegistrations = await journal.committedEventChangeRegistrationCountForTesting(
            operationID: operation.plan.operationID
        )
        let delivery = Task { () -> FailureCode? in
            do {
                try await outbox.deliver(for: request, to: .diagnostics) { _ in }
                return nil
            } catch let failure as Failure {
                return failure.code
            } catch {
                return .backendFailure
            }
        }
        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 1
        )

        let peerStream = try await outbox.events(for: request)
        var peerIterator = peerStream.makeAsyncIterator()
        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 2
        )
        await journal.finishCommittedEventObserverForTesting(
            operationID: operation.plan.operationID,
            registrationNumber: beforeRegistrations + 1
        )
        await journal.waitForCommittedEventChangeRegistrationForTesting(
            operationID: operation.plan.operationID,
            atLeast: beforeRegistrations + 3
        )
        await journal.finishCommittedEventObserverForTesting(
            operationID: operation.plan.operationID,
            registrationNumber: beforeRegistrations + 3
        )
        let deliveryFailure = await delivery.value
        XCTAssertEqual(deliveryFailure, .unavailable)

        let queued = try await fixture.commitQueued(operation, using: journal)
        let peerEvent = try await peerIterator.next()
        XCTAssertEqual(peerEvent?.committedRevision, queued.revision)
    }

    func testObserverAlreadyAtTerminalCursorCompletesWithoutRepeatingTerminalEvent() async throws {
        let fixture = try OutboxFixture()
        let (journal, outbox, operation) = try await fixture.admittedOperation()
        let queued = try await fixture.commitQueued(operation, using: journal)
        let running = try await fixture.commitRunning(queued, using: journal)
        let terminal = try await fixture.commitFailure(running, using: journal)
        let stream = try await outbox.events(for: fixture.request(
            operation: operation.plan.operationID,
            after: terminal.revision
        ))
        var iterator = stream.makeAsyncIterator()
        let repeatedTerminal = try await iterator.next()
        XCTAssertNil(repeatedTerminal)
        let current = try await journal.journal(
            .read(operation.plan.operationID, scope: fixture.base.scope, generations: fixture.base.generations, after: terminal.revision),
            owner: .appManagement
        )
        guard case .snapshot(let snapshot) = current.outcome else { return XCTFail("Terminal snapshot must remain readable.") }
        XCTAssertEqual(snapshot, terminal)
    }

}

private struct OutboxFixture {
    let root: URL
    let base: DeterministicOperationFixture
    let schema: StoreSchema

    init() throws {
        base = try DeterministicOperationFixture(namespace: 42)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPST0005-\(UUID().uuidString)", isDirectory: true)
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: base.identifiers.installation(99).rawValue),
            version: 1,
            minimumReadableVersion: 1
        )
    }

    func makeStore(fault: PrivateStoreFault = .none) -> PrivateStore {
        PrivateStore(
            rootURL: root,
            installationID: base.scope.installationID,
            clock: base.clock,
            fault: fault,
            writerAuthorized: true
        )
    }

    func makeJournal(fault: PrivateStoreFault = .none) async throws -> OperationJournalStore {
        let store = makeStore(fault: fault)
        guard case .ready = try await store.open(schema) else {
            throw OutboxTestFailure.storeUnavailable
        }
        let journal = OperationJournalStore(store: store, schema: schema)
        return journal
    }

    func admittedOperation() async throws -> (OperationJournalStore, CommittedEventOutbox, OutboxOperation) {
        let journal = try await makeJournal()
        let plan = base.plan
        let initial = base.initialSnapshot
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
        return (journal, CommittedEventOutbox(journal: journal), OutboxOperation(plan: plan, initial: initial))
    }

    func request(operation: OperationID, after: EventSequence = EventSequence(rawValue: 0)) -> CommittedEventReplayRequest {
        CommittedEventReplayRequest(
            operationID: operation,
            owner: .appManagement,
            scope: base.scope,
            generations: base.generations,
            after: after
        )
    }

    func event(_ snapshot: OperationSnapshot, _ payload: OperationEventPayload) -> OperationEvent {
        base.event(snapshot, payload)
    }

    func commitQueued(_ operation: OutboxOperation, using journal: OperationJournalStore) async throws -> OperationSnapshot {
        let payload = OperationEventPayload.transition(to: .queued, evidence: .planAdmitted(OperationPlanAdmissionEvidence(
            requestID: operation.plan.requestID,
            version: operation.plan.version,
            disposition: .accepted,
            at: base.clock.now()
        )))
        return try await commit(payload, from: operation.initial, using: journal)
    }

    func commitRunning(_ queued: OperationSnapshot, using journal: OperationJournalStore) async throws -> OperationSnapshot {
        let payload = OperationEventPayload.transition(to: .running, evidence: .readiness(OperationReadinessEvidence(
            dependencies: .satisfied,
            conflictLock: .satisfied,
            preconditions: .satisfied,
            currentGenerations: base.generations,
            at: base.clock.now()
        )))
        return try await commit(payload, from: queued, using: journal)
    }

    func commit(_ payload: OperationEventPayload, from before: OperationSnapshot, using journal: OperationJournalStore) async throws -> OperationSnapshot {
        let event = self.event(before, payload)
        let after = try base.reduce(before, payload)
        _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after), owner: .appManagement)
        return after
    }

    func commitFailure(_ before: OperationSnapshot, using journal: OperationJournalStore) async throws -> OperationSnapshot {
        let failure = failure(for: before, code: .backendFailure)
        let payload = OperationEventPayload.transition(to: .failed, evidence: .knownFailure(failure))
        let event = self.event(before, payload)
        let terminal = try base.reduce(before, payload)
        let committed = try CommittedOperationEvent(before: before, event: event, committedSnapshot: terminal)
        _ = try await journal.journal(.commitOutcome(event: committed, installedState: nil), owner: .appManagement)
        return terminal
    }

    func failure(for snapshot: OperationSnapshot, code: FailureCode) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .application,
                code: code,
                phase: .committing,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ),
            operationID: snapshot.operationID,
            attemptID: snapshot.attemptID,
            scope: snapshot.scope
        )
    }
}

private struct OutboxOperation {
    let plan: OperationPlan
    let initial: OperationSnapshot
}

private actor SyntheticProjection {
    private var applied: Set<String> = []
    private var events: [CommittedOperationEvent] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func apply(_ event: CommittedOperationEvent) {
        let identity = "\(event.operationID.rawValue.uuidString):\(event.committedRevision.rawValue)"
        if applied.insert(identity).inserted {
            events.append(event)
            let ready = countWaiters.filter { $0.0 <= events.count }
            countWaiters.removeAll { $0.0 <= events.count }
            ready.forEach { $0.1.resume() }
        }
    }

    func appliedCount() -> Int { applied.count }
    func appliedEvents() -> [CommittedOperationEvent] { events }

    func waitUntilAppliedCount(_ target: Int) async {
        guard applied.count < target else { return }
        await withCheckedContinuation { countWaiters.append((target, $0)) }
    }
}

private actor SyntheticSnapshotProjection {
    private var applied: [OperationSnapshot] = []

    func apply(_ snapshot: OperationSnapshot) { applied.append(snapshot) }
    func snapshots() -> [OperationSnapshot] { applied }
}

private actor OutboxTwoPartyBarrier {
    private var arrivals = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrivals += 1
        if arrivals == 2 {
            let pending = waiters
            waiters.removeAll(keepingCapacity: false)
            pending.forEach { $0.resume() }
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private enum ProjectionFailure: Error { case rejected }
private enum OutboxTestFailure: Error { case storeUnavailable }
