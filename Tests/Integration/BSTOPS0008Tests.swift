@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Dispatch
import Foundation
import XCTest

final class BSTOPS0008Tests: XCTestCase {
    func testQueuedCancellationCommitsExactTerminalCursorAndSurvivesReopen() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let queued = try await f.start(journal, running: false)
        let flow = try f.flow(store)
        let events = try await f.events(flow, queued)
        var iterator = events.makeAsyncIterator()
        let cancelled = try await f.cancel(flow, queued)
        XCTAssertEqual(cancelled, .accepted)
        let terminal = try await f.snapshot(flow, queued)
        XCTAssertEqual(terminal.state, .cancelled)
        XCTAssertEqual(terminal.revision, try queued.revision.successor())
        XCTAssertTrue(terminal.cancellationRequested)
        let event = try await iterator.next()
        XCTAssertEqual(event?.terminalSnapshot, terminal)
        XCTAssertEqual(event?.committedRevision, terminal.revision)
        let end = try await iterator.next()
        XCTAssertNil(end)
        try await store.close()

        let reopened = try await f.open()
        let restoredFlow = try f.flow(reopened)
        let restored = try await f.snapshot(restoredFlow, queued)
        let repeated = try await f.cancel(restoredFlow, queued)
        XCTAssertEqual(restored, terminal)
        XCTAssertEqual(repeated, .alreadyTerminal)
        let replay = try await f.events(restoredFlow, queued)
        var reader = replay.makeAsyncIterator()
        let replayed = try await reader.next()
        XCTAssertEqual(replayed, event)
        try await reopened.close()
    }

    func testIndependentObserverDetachAndProgressAtOneHundredAreReadOnly() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let flow = try f.flow(store)
        let surviving = try await f.events(flow, running)
        var iterator = surviving.makeAsyncIterator()
        let departing = try await f.events(flow, running)
        let task = Task {
            var reader = departing.makeAsyncIterator()
            return try await reader.next()
        }
        task.cancel()
        let detached = try await task.value
        XCTAssertNil(detached)
        let unchanged = try await f.snapshot(flow, running)
        XCTAssertEqual(unchanged, running)

        let weighted = try OperationProgress(completedUnits: 200, totalUnits: 200, sequence: .init(rawValue: 1), estimatedWeight: 20)
        let progressed = try await f.advance(running, .progressUpdated(weighted), journal)
        let event = try await iterator.next()
        XCTAssertEqual(event?.committedRevision, progressed.revision)
        XCTAssertEqual(event?.event.payload, .progressUpdated(weighted))
        XCTAssertNil(event?.terminalSnapshot)
        let observed = try await f.snapshot(flow, running)
        XCTAssertEqual(observed.state, .running)
        XCTAssertEqual(observed.progress.fractionCompleted, 1)
        XCTAssertEqual(observed.progress.estimatedWeight, 20)
        XCTAssertNil(observed.completion)
        f.assertRedacted(observed)
        f.assertRedacted(try XCTUnwrap(event))

        let disposition = try await f.cancel(flow, running)
        XCTAssertEqual(disposition, .awaitingUninterruptibleCall)
        let request = try await iterator.next()
        XCTAssertEqual(request?.event.payload, .transition(to: .cancelling, evidence: .cancellationRequested))
        XCTAssertNil(request?.terminalSnapshot)
        let drained = try await f.finish(flow, running)
        XCTAssertEqual(drained.state, .cancelled)
        let terminalEvent = try await iterator.next()
        XCTAssertEqual(terminalEvent?.terminalSnapshot, drained)
        let end = try await iterator.next()
        XCTAssertNil(end)
        try await store.close()
    }

    func testInheritedBackupChildCancellationKeepsExactParentIdentityAndLock() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let parent = try await f.start(journal, kind: .backup)
        let child = try await f.start(journal, parent: parent)
        let expected = f.identity(child)
        let flow = try f.flow(store, requestStop: { XCTAssertEqual($0, expected) }, awaitDrain: { XCTAssertEqual($0, expected) })
        let disposition = try await f.cancel(flow, child)
        XCTAssertEqual(disposition, .awaitingUninterruptibleCall)
        let terminal = try await f.finish(flow, child)
        XCTAssertEqual(terminal.state, .cancelled)
        XCTAssertEqual(terminal.plan.parentOperationID, parent.operationID)
        let parentRead = try await journal.journal(
            .read(parent.operationID, scope: f.scope, generations: f.generations, after: parent.revision), owner: .backups
        )
        XCTAssertEqual(parentRead.outcome, .snapshot(parent))
        await f.expect(.staleGeneration) { _ = try await f.start(journal, running: false) }
        try await store.close()
    }

    func testCancellationJournalCannotFinalizeRecoveryRequiredOperation() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let flow = try f.flow(store)
        _ = try await f.cancel(flow, running)
        let cancelling = try await f.snapshot(flow, running)
        let recovery = try await f.advance(cancelling,
            .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.commitOutcomeUnknown)), journal)
        let payload = OperationEventPayload.transition(to: .cancelled, evidence: .recoveryCancelled)
        let event = OperationEvent(operationID: recovery.operationID, attemptID: recovery.attemptID,
                                   expectedRevision: recovery.revision, payload: payload)
        let terminal = try OperationReducer().reduce(recovery, event)
        let envelope = try CommittedOperationEvent(before: recovery, event: event, committedSnapshot: terminal)
        let owner = try f.owner(store)
        await f.expect(.userRejected) {
            _ = try await owner.commitCancellation(.commitOutcome(event: envelope, installedState: nil), deadline: f.deadline)
        }
        let unchanged = try await f.snapshot(flow, recovery)
        XCTAssertEqual(unchanged, recovery)
        try await store.close()
    }

    func testRealBlockingExecutorDrainsBeforePublishingUnknownLateNativeReturn() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let submitted = try await f.submitEffect(running, journal)
        let executor = try NativeBlockingExecutor(deviceID: f.key.deviceID)
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiting = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let native = Task {
            await executor.execute(deadline: f.deadline, clock: f.clock) {
                entered.continuation.yield(())
                guard release.wait(timeout: .now() + 30) == .success else {
                    return Result<Bool, Failure>.failure(f.failure(.deadlineExceeded))
                }
                return .success(true)
            }
        }
        var started = entered.stream.makeAsyncIterator()
        _ = await started.next()
        let attempt = f.identity(submitted)
        let flow = try f.flow(store, requestStop: { selected in
            XCTAssertEqual(selected, attempt)
            native.cancel()
        }, awaitDrain: { selected in
            XCTAssertEqual(selected, attempt)
            waiting.continuation.yield(())
            let result = await native.value
            XCTAssertTrue(result.wasInvoked)
            XCTAssertTrue(result.cancellationRequested)
            guard case .requiresReconciliation(.success(true), _) = result.effectiveOutcome else {
                return XCTFail("The native return cannot confirm the effect.")
            }
        })
        let events = try await f.events(flow, submitted)
        var iterator = events.makeAsyncIterator()
        let disposition = try await f.cancel(flow, submitted)
        XCTAssertEqual(disposition, .awaitingUninterruptibleCall)
        let request = try await iterator.next()
        XCTAssertNil(request?.terminalSnapshot)
        let finishing = Task { try await f.finish(flow, submitted) }
        var pendingDrain = waiting.stream.makeAsyncIterator()
        _ = await pendingDrain.next()
        let during = try await f.snapshot(flow, submitted)
        XCTAssertEqual(during.state, .cancelling)
        XCTAssertEqual(during.effects, submitted.effects)
        let outstanding = await executor.outstandingJobCount
        XCTAssertEqual(outstanding, 1)

        release.signal()
        let outcome = try await finishing.value
        XCTAssertEqual(outcome.state, .recoveryRequired)
        XCTAssertEqual(outcome.recoveryReason, .effectOutcomeUnknown)
        XCTAssertEqual(outcome.effects, submitted.effects)
        XCTAssertNil(outcome.completion)
        let recoveryEvent = try await iterator.next()
        XCTAssertEqual(recoveryEvent?.event.payload, .transition(to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown)))
        XCTAssertNil(recoveryEvent?.terminalSnapshot)

        let lateReceipt = f.receipt(submitted)
        await f.expect(.staleGeneration) {
            _ = try await f.advance(submitted, .effectAcknowledged(lateReceipt, attemptID: submitted.attemptID), journal)
        }
        let reread = try await f.snapshot(flow, submitted)
        XCTAssertEqual(reread, outcome)
        let remaining = await executor.outstandingJobCount
        XCTAssertEqual(remaining, 0)
        try await store.close()
    }

    func testRenewalAndFullResignCancellationRetainIndependentlyObservedEffects() async throws {
        for kind in [OperationKind.profileRefresh, .fullResign] {
            let f = try ProgressFixture()
            defer { f.persistence.cleanup() }
            let store = try await f.open()
            let journal = f.journal(store)
            let running = try await f.start(journal, kind: kind)
            let submitted = try await f.submitEffect(running, journal)
            let flow = try f.flow(store)
            _ = try await f.cancel(flow, submitted)
            let cancelling = try await f.snapshot(flow, submitted)
            let acknowledged = try await f.advance(
                cancelling, .effectAcknowledged(f.receipt(cancelling), attemptID: cancelling.attemptID), journal
            )
            let observed = try await f.advance(
                acknowledged, .effectObserved(f.observation(acknowledged), attemptID: acknowledged.attemptID), journal
            )
            let terminal = try await f.finish(flow, submitted)
            XCTAssertEqual(terminal.state, .cancelled)
            XCTAssertEqual(terminal.effects, observed.effects)
            XCTAssertEqual(terminal.effects.first?.status, .observed)
            XCTAssertEqual(terminal.effectCertainty, .confirmed)
            XCTAssertNil(terminal.completion)
            try await store.close()
        }
    }

    func testPartialProfileReadbackStaysRecoverableAfterCancellationAndReopen() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal, kind: .profileRefresh)
        let submitted = try await f.submitEffect(running, journal)
        let flow = try f.flow(store)
        _ = try await f.cancel(flow, submitted)
        let cancelling = try await f.snapshot(flow, submitted)
        let mismatch = try SHA256Digest(bytes: Data(repeating: 0x32, count: 32))
        let observed = try await f.advance(cancelling,
            .effectObserved(f.observation(cancelling, actual: mismatch), attemptID: cancelling.attemptID), journal
        )
        let recovery = try await f.finish(flow, submitted)
        XCTAssertEqual(recovery.state, .recoveryRequired)
        XCTAssertEqual(recovery.recoveryReason, .partialEffect)
        XCTAssertEqual(recovery.effectCertainty, .partial)
        XCTAssertEqual(recovery.effects, observed.effects)
        XCTAssertNil(recovery.completion)
        try await store.close()

        let reopened = try await f.open()
        let restored = try await f.snapshot(f.flow(reopened), submitted)
        XCTAssertEqual(restored, recovery)
        try await reopened.close()
    }

    func testLateCleanupFailureCannotReplaceCommittedPrimaryFailure() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let pause = ProgressPause()
        let flow = try f.flow(store, awaitDrain: { _ in
            await pause.suspend()
            throw f.failure(.unavailable)
        })
        _ = try await f.cancel(flow, running)
        let finishing = Task { try await f.finish(flow, running) }
        await pause.waitUntilSuspended()
        let observed = try await f.snapshot(flow, running)
        let failed = try await f.advance(observed, .transition(to: .failed, evidence: .knownFailure(f.failure(.backendFailure))), journal)
        await pause.release()
        await f.expect(.unavailable) { _ = try await finishing.value }
        let preserved = try await f.snapshot(flow, running)
        XCTAssertEqual(preserved, failed)
        XCTAssertEqual(preserved.failure?.code, .backendFailure)
        let disposition = try await f.cancel(flow, running)
        XCTAssertEqual(disposition, .alreadyTerminal)
        try await store.close()
    }

    func testRollbackAndLostCancellationReceiptRequireCommittedReadback() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let flow = try f.flow(store, requestStop: { _ in XCTFail("A failed or unknown write cannot signal native work.") })
        let revision = try await store.recoveryStoreRevision(schema: f.schema)
        await store.armFaultForTesting(.failAfterOutboxWrite)
        await f.expect(.persistenceFailure) { _ = try await f.cancel(flow, running) }
        let rolledBack = try await f.snapshot(flow, running)
        let sameRevision = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(rolledBack, running)
        XCTAssertEqual(sameRevision, revision)

        await store.armFaultForTesting(.unknownAfterSave)
        await f.expect(.unknownOutcome) { _ = try await f.cancel(flow, running) }
        try await store.close()
        let reopened = try await f.open()
        let live = try f.flow(reopened)
        let committed = try await f.snapshot(live, running)
        XCTAssertEqual(committed.revision, try running.revision.successor())
        XCTAssertEqual(committed.state, .cancelling)
        let stream = try await f.events(live, running)
        var iterator = stream.makeAsyncIterator()
        let cancellation = try await iterator.next()
        XCTAssertEqual(cancellation?.committedRevision, committed.revision)
        XCTAssertNil(cancellation?.terminalSnapshot)
        let repeated = try await f.cancel(live, running)
        XCTAssertEqual(repeated, .awaitingUninterruptibleCall)
        let checked = try await f.snapshot(live, running)
        XCTAssertEqual(checked, committed)
        try await reopened.close()
    }

    func testForeignScopeWrongGenerationAndCancelledOrExpiredReadsFailBeforeMutation() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let running = try await f.start(f.journal(store))
        let flow = try f.flow(store)
        let wrong = try Scope(installationID: .init(UUID()), accountID: f.scope.accountID, teamID: f.scope.teamID,
                              deviceID: f.scope.deviceID, appID: f.scope.appID)
        await f.expect(.invalidInput) {
            _ = try await flow.snapshot(running.operationID, scope: wrong, generations: f.generations, deadline: f.deadline)
        }
        await f.expect(.staleGeneration) {
            _ = try await flow.cancel(running.operationID, scope: f.scope, generations: f.nextGenerations, deadline: f.deadline)
        }
        await f.expect(.deadlineExceeded) {
            _ = try await flow.events(running.operationID, after: running.revision, scope: f.scope,
                                      generations: f.generations, deadline: .init(instant: f.clock.now()))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await f.cancel(flow, running)
        }
        await f.expect(.cancelled) { _ = try await cancelled.value }
        let unchanged = try await f.snapshot(flow, running)
        XCTAssertEqual(unchanged, running)
        try await store.close()
    }

    func testStaleLiveGenerationRejectsDeliveryFromPreviouslyRegisteredStream() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let flow = try f.flow(store)
        let stream = try await f.events(flow, running)
        try await f.fence.replace(f.nextGenerations, for: f.scope)
        let progress = try OperationProgress(completedUnits: 1, totalUnits: nil, sequence: .init(rawValue: 1))
        let progressed = try await f.advance(running, .progressUpdated(progress), journal)
        await f.expect(.staleGeneration) {
            var iterator = stream.makeAsyncIterator()
            _ = try await iterator.next()
        }
        let stored = try await journal.journal(
            .read(running.operationID, scope: f.scope, generations: f.generations, after: running.revision), owner: .appManagement
        )
        XCTAssertEqual(stored.outcome, .snapshot(progressed))
        XCTAssertNil(progressed.progress.fractionCompleted)
        try await store.close()
    }

    func testMismatchedAttemptAndGenerationChangeDuringDrainCannotPublishTerminalState() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let journal = f.journal(store)
        let running = try await f.start(journal)
        let pause = ProgressPause()
        let flow = try f.flow(store, awaitDrain: { _ in await pause.suspend() })
        _ = try await f.cancel(flow, running)
        let current = try await f.snapshot(flow, running)
        let staleAttempt = OperationIdentity(operationID: current.operationID, attemptID: .init(UUID()), requestID: current.plan.requestID)
        await f.expect(.staleGeneration) {
            _ = try await flow.finishCancellation(staleAttempt, scope: f.scope, generations: f.generations, deadline: f.deadline)
        }
        let pending = Task { try await f.finish(flow, running) }
        await pause.waitUntilSuspended()
        try await f.fence.replace(f.nextGenerations, for: f.scope)
        await pause.release()
        await f.expect(.staleGeneration) { _ = try await pending.value }
        let stored = try await journal.journal(
            .read(current.operationID, scope: f.scope, generations: f.generations, after: current.revision), owner: .appManagement
        )
        XCTAssertEqual(stored.outcome, .snapshot(current))
        try await store.close()
    }

    func testDrainReceiptCannotPublishAfterObservationDeadline() async throws {
        let f = try ProgressFixture()
        defer { f.persistence.cleanup() }
        let store = try await f.open()
        let running = try await f.start(f.journal(store))
        let clock = ProgressTestClock()
        let flow = try f.flow(store, clock: clock, awaitDrain: { _ in clock.move(to: f.deadline.instant) })
        _ = try await f.cancel(flow, running)
        let original = try await f.snapshot(flow, running)
        await f.expect(.deadlineExceeded) { _ = try await f.finish(flow, running) }
        let fresh = try f.flow(store)
        let unchanged = try await f.snapshot(fresh, running)
        XCTAssertEqual(unchanged, original)
        try await store.close()
    }
}

private struct ProgressFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let scope: Scope
    let schema: StoreSchema
    let key: InstalledApplicationKey
    let generations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 1))
    let nextGenerations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1), device: .init(rawValue: 2))
    let fence: ConfigurationGenerationFenceCoordinator
    let digest: SHA256Digest
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    var clock: ArtifactRepositoryClock { persistence.clock }
    var deadline: MonotonicDeadline { persistence.deadline }

    init() throws {
        let base = try ArtifactRepositoryFixture()
        persistence = base
        key = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: .init(rawValue: "example.private.progress"))
        scope = try Scope(installationID: base.installation, accountID: .init(UUID()), teamID: .init("PRIVATE-PROGRESS-TEAM"),
                          deviceID: key.deviceID, appID: .installed(key))
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.appManagementWriterSchemaVersion, minimumReadableVersion: 1)
        fence = ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: base.clock)
        digest = try SHA256Digest(bytes: Data(repeating: 0x31, count: 32))
    }

    func open() async throws -> PrivateStore {
        let store = PrivateStore(rootURL: persistence.root, installationID: persistence.installation, clock: clock,
                                 journalWallTime: { date })
        switch try await store.open(schema) {
        case .ready: return store
        case .locked(let failure), .unavailable(let failure), .corrupt(let failure): throw failure
        case .unsupportedSchema, .migrationRequired: throw CocoaError(.fileReadCorruptFile)
        }
    }

    func journal(_ store: PrivateStore) -> OperationJournalStore { OperationJournalStore(store: store, schema: schema) }

    func flow(
        _ store: PrivateStore, clock projectionClock: (any MonotonicClock)? = nil,
        requestStop: @escaping @Sendable (OperationIdentity) async -> Void = { _ in },
        awaitDrain: @escaping @Sendable (OperationIdentity) async throws -> Void = { _ in }
    ) throws -> InstallProgressAndCancellation {
        try InstallProgressAndCancellation(journal: owner(store), clock: projectionClock ?? clock,
                                           requestStop: requestStop, awaitDrain: awaitDrain)
    }

    func owner(_ store: PrivateStore) throws -> AppManagementRepository {
        try AppManagementRepository(store: store, schema: schema, installationID: persistence.installation,
                                    generations: fence, clock: clock)
    }

    func start(
        _ journal: OperationJournalStore, kind: OperationKind = .install, running: Bool = true, parent: OperationSnapshot? = nil
    ) async throws -> OperationSnapshot {
        let operation = persistence.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: generations,
            deadline: .init(instant: date.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: kind, context: context, requestID: XCTUnwrap(operation.requestID),
                                    parentOperationID: parent?.operationID, version: .init(revision: 1, digest: digest), deadline: deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        let admission: JournalCommand
        if let parent {
            let issued = try await journal.journal(.authorizeBackupChild(parent: identity(parent), childPlan: plan,
                                                                        childAttemptID: operation.attemptID), owner: .backups)
            guard case .backupChildCapabilityIssued(let capability) = issued.outcome else { throw failure(.persistenceFailure) }
            admission = .admitBackupChild(plan: plan, initialSnapshot: initial, capability: capability)
        } else {
            admission = .admit(plan: plan, initialSnapshot: initial)
        }
        _ = try await journal.journal(admission, owner: OperationOwner.owner(for: kind),
                                      recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let queued = try await advance(initial, .transition(to: .queued, evidence: .planAdmitted(
            .init(requestID: plan.requestID, version: plan.version, disposition: .accepted, at: clock.now()))), journal)
        guard running else { return queued }
        return try await advance(queued, .transition(to: .running, evidence: .readiness(
            .init(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                  currentGenerations: generations, at: clock.now()))), journal)
    }

    func advance(_ before: OperationSnapshot, _ payload: OperationEventPayload, _ journal: OperationJournalStore) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: payload)
        let next = try OperationReducer().reduce(before, event)
        let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: next)
        let command = next.state.isTerminal
            ? JournalCommand.commitOutcome(event: envelope, installedState: nil)
            : .transition(before: before, event: event, committedSnapshot: next)
        let receipt = try await journal.journal(command, owner: OperationOwner.owner(for: before.plan.kind),
            recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree))
        switch receipt.outcome {
        case .transitioned(envelope), .outcomeCommitted(envelope, installedState: nil): return next
        default: throw failure(.persistenceFailure)
        }
    }

    func submitEffect(_ before: OperationSnapshot, _ journal: OperationJournalStore) async throws -> OperationSnapshot {
        let intent = OperationEffectIntent(operationID: before.operationID, effectID: .init(UUID()), attemptID: before.attemptID,
            planVersion: before.plan.version, kind: before.plan.kind == .profileRefresh ? .profileMutation : .deviceInstall,
            scope: scope, generations: generations, subjectIDs: [.installedApplication(key), .profile(.init(digest: digest))],
            desiredDigest: digest, priorDigest: nil, deadline: deadline, requiresObservation: true)
        let intended = try await advance(before, .effectIntended(intent, at: clock.now()), journal)
        return try await advance(intended, .effectSubmitted(effectID: intent.effectID, attemptID: before.attemptID, at: clock.now()), journal)
    }

    func receipt(_ snapshot: OperationSnapshot) -> EffectReceipt {
        let effect = snapshot.effects[0]
        return EffectReceipt(operationID: snapshot.operationID, effectID: effect.intent.effectID, scope: scope,
            generations: generations, serviceGeneration: .init(serviceID: .init(rawValue: "synthetic.progress"), generation: .init(rawValue: 1)),
            subjectIDs: effect.intent.subjectIDs, recordedAt: date, certainty: .confirmed, evidence: .init(level: .serviceAcknowledged))
    }

    func observation(_ snapshot: OperationSnapshot, actual: SHA256Digest? = nil) -> Observation {
        let effect = snapshot.effects[0]
        return Observation(id: .init(UUID()), operationID: snapshot.operationID, effectID: effect.intent.effectID, scope: scope,
            generations: generations, serviceGeneration: effect.receipt?.serviceGeneration, subjectIDs: effect.intent.subjectIDs,
            observedAt: date, evidence: .init(level: .independentlyObserved, expectedDigest: digest, actualDigest: actual ?? digest))
    }

    func identity(_ snapshot: OperationSnapshot) -> OperationIdentity {
        OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                          parentOperationID: snapshot.plan.parentOperationID, requestID: snapshot.plan.requestID)
    }

    func snapshot(_ flow: InstallProgressAndCancellation, _ original: OperationSnapshot) async throws -> OperationSnapshot {
        try await flow.snapshot(original.operationID, scope: scope, generations: generations, deadline: deadline)
    }

    func events(_ flow: InstallProgressAndCancellation, _ original: OperationSnapshot) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error> {
        try await flow.events(original.operationID, after: original.revision, scope: scope, generations: generations, deadline: deadline)
    }

    func cancel(_ flow: InstallProgressAndCancellation, _ original: OperationSnapshot) async throws -> CancelDisposition {
        try await flow.cancel(original.operationID, scope: scope, generations: generations, deadline: deadline)
    }

    func finish(_ flow: InstallProgressAndCancellation, _ original: OperationSnapshot) async throws -> OperationSnapshot {
        try await flow.finishCancellation(identity(original), scope: scope, generations: generations, deadline: deadline)
    }

    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }

    func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            assertRedacted(failure, file: file, line: line)
        } catch {
            XCTFail("Expected typed failure, got \(error)", file: file, line: line)
        }
    }

    func assertRedacted(_ value: Any, file: StaticString = #filePath, line: UInt = #line) {
        for text in [String(describing: value), String(reflecting: value)] {
            for sentinel in ["PRIVATE-PROGRESS-TEAM", key.effectiveBundleID.rawValue, persistence.installation.rawValue.uuidString] {
                XCTAssertFalse(text.contains(sentinel), file: file, line: line)
            }
        }
    }
}

private actor ProgressPause {
    private var waiting: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation { continuation in
            waiting = continuation
            arrival?.resume()
            arrival = nil
        }
    }

    func waitUntilSuspended() async {
        if waiting == nil { await withCheckedContinuation { arrival = $0 } }
    }

    func release() {
        let continuation = waiting
        waiting = nil
        continuation?.resume()
    }
}

private final class ProgressTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = MonotonicInstant(uptimeNanoseconds: 10)

    func now() -> MonotonicInstant { lock.withLock { current } }
    func move(to instant: MonotonicInstant) { lock.withLock { current = instant } }
}
