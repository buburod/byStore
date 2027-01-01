@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest
#if os(iOS)
import UIKit
#endif

@MainActor
final class BSTBGD0004Tests: XCTestCase {
    func testFetchUsesTheExistingBudgetAndAnObservedM11Commit() async throws {
        try await withTriggerProbe { p in
            let worker = await p.worker()
            let result = await worker.handle(p.f.request.trigger)
            guard case .newData(let work) = result.outcome else { return XCTFail() }
            XCTAssertEqual(work.map(\.identity), [p.f.child.identity])
            let events = await p.events
            XCTAssertEqual(events, ["select", "begin", "perform", "observe", "end"])
            let snapshot = await p.snapshot
            XCTAssertEqual(work[0].receipt, snapshot.completion)
        }
    }

    func testDisabledRefreshAndNoEligibleWorkDoNotAcquireOrSubmit() async throws {
        for mode in [TriggerProbe.Mode.disabled, .none] {
            try await withTriggerProbe(mode) { p in
                let result = await (await p.worker()).handle(p.f.request.trigger)
                XCTAssertEqual(result.outcome, .noData)
                let events = await p.events
                XCTAssertFalse(events.contains("begin")); XCTAssertFalse(events.contains("perform"))
            }
        }
    }

    func testRemoteNotificationUsesTheSameScopedOwnerPath() async throws {
        try await withTriggerProbe { p in
            let base = p.f.request.trigger
            let notification = try BackgroundTrigger(id: base.id, source: .notification, scope: base.scope,
                generations: base.generations, deadline: base.deadline, completionToken: base.completionToken)
            let result = await (await p.worker()).handle(notification)
            guard case .newData(let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(result.completionToken, notification.completionToken)
            XCTAssertEqual(committed.map(\.identity), [p.f.child.identity])
        }
    }

    func testNoOSTimeDefersWithoutM11Dispatch() async throws {
        try await withTriggerProbe(.noTime) { p in
            let result = await (await p.worker()).handle(p.f.request.trigger)
            XCTAssertEqual(result.outcome, .deferred(.budgetUnavailable, committed: []))
            let events = await p.events
            XCTAssertEqual(events, ["select", "begin"])
        }
    }

    func testSelectionFailurePreservesTheStoreAndRedactsTheAdapterError() async throws {
        try await withTriggerProbe(.selectionFailure) { p in
            let before = try await p.store.revision(for: p.f.child.scope, generations: p.f.child.generations)
            let result = await (await p.worker()).handle(p.f.request.trigger)
            guard case .failed(let failure, let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .unavailable); XCTAssertTrue(committed.isEmpty)
            XCTAssertFalse(String(describing: failure).contains("private-background-sentinel"))
            XCTAssertFalse(String(reflecting: result).contains("private-background-sentinel"))
            let after = try await p.store.revision(for: p.f.child.scope, generations: p.f.child.generations)
            XCTAssertEqual(before, after)
        }
    }

    func testWrongRequestTriggerCannotAcquireABudget() async throws {
        try await withTriggerProbe { p in
            let original = p.f.request.trigger
            let different = try BackgroundTrigger(id: .init(UUID()), source: .fetch, scope: original.scope,
                generations: original.generations, deadline: original.deadline, completionToken: .init())
            let result = await (await p.worker()).handle(different)
            guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .staleGeneration)
            let events = await p.events; XCTAssertFalse(events.contains("begin"))
        }
    }

    func testStalePolicyAfterSelectionCannotIssueWork() async throws {
        try await withTriggerProbe(.staleSelection) { p in
            let result = await (await p.worker()).handle(p.f.request.trigger)
            guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .staleGeneration)
            let events = await p.events; XCTAssertFalse(events.contains("begin"))
        }
    }

    func testCancelledWakeDoesNotSelectOrStartWork() async throws {
        try await withTriggerProbe { p in
            let worker = await p.worker()
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await worker.handle(p.f.request.trigger)
            }
            let result = await task.value
            guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .cancelled)
            let events = await p.events; XCTAssertTrue(events.isEmpty)
        }
    }

    func testCancellationAfterEmptySelectionIsNotReportedAsConfirmedNoData() async throws {
        try await withTriggerProbe(.cancelSelection) { p in
            let worker = await p.worker()
            let task = Task { await worker.handle(p.f.request.trigger) }
            let result = await task.value
            guard case .failed(let failure, _) = result.outcome else { return XCTFail("Cancelled selection became success") }
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testCancellationAfterAcquisitionReleasesTheAssertion() async throws {
        try await withTriggerProbe(.cancelBegin) { p in
            let task = Task { await (await p.worker()).handle(p.f.request.trigger) }
            let result = await task.value
            guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .cancelled)
            let events = await p.events; XCTAssertEqual(events.filter { $0 == "end" }.count, 1)
            XCTAssertFalse(events.contains("perform"))
        }
    }

    func testExpiredSelectionAndExpiredAssertionNeverStartM11() async throws {
        for mode in [TriggerProbe.Mode.expireSelection, .expireBegin] {
            try await withTriggerProbe(mode) { p in
                let result = await (await p.worker()).handle(p.f.request.trigger)
                guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
                XCTAssertEqual(failure.code, .deadlineExceeded)
                let events = await p.events; XCTAssertFalse(events.contains("perform"))
                XCTAssertEqual(events.filter { $0 == "end" }.count, mode == .expireBegin ? 1 : 0)
            }
        }
    }

    func testUnknownOutcomeKeepsTheOriginalWorkReferenceAndOwnerEvidence() async throws {
        try await withTriggerProbe(.unknown) { p in
            let result = await (await p.worker()).handle(p.f.request.trigger)
            guard case .failed(let failure, let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .unknownOutcome)
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(committed.map(\.identity), [p.f.child.identity])
            let events = await p.events; XCTAssertEqual(events.filter { $0 == "perform" }.count, 1)
        }
    }

    func testUnmatchedReceiptCannotBecomeNewDataOrACommittedPartialResult() async throws {
        try await withTriggerProbe(.forged) { p in
            let result = await (await p.worker()).handle(p.f.request.trigger)
            guard case .failed(let failure, let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .integrityFailure); XCTAssertTrue(committed.isEmpty)
        }
    }

    func testGenerationChangeAfterReadbackDoesNotEraseVerifiedCommitsOrBecomeSuccess() async throws {
        try await withTriggerProbe(.staleObserve) { p in
            let result = await (await p.worker()).handle(p.f.request.trigger)
            guard case .failed(let failure, let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertEqual(committed.map(\.identity), [p.f.child.identity])
        }
    }

    func testDuplicateWakeCannotDispatchOrReleaseAgain() async throws {
        try await withTriggerProbe { p in
            let worker = await p.worker()
            _ = await worker.handle(p.f.request.trigger)
            let events = await p.events
            let duplicate = await worker.handle(p.f.request.trigger)
            guard case .failed(let failure, _) = duplicate.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .duplicateIdentity)
            let after = await p.events; XCTAssertEqual(events, after)
        }
    }

    func testExpiryRequestsOwnerCancellationAndKeepsTheDrainingOwnerAlive() async throws {
        try await withTriggerProbe(.paused) { p in
            let worker = await p.worker()
            let run = Task { await worker.handle(p.f.request.trigger) }
            await p.gate.entered()
            await worker.expire()
            let before = await p.events
            XCTAssertTrue(before.contains("end")); XCTAssertTrue(before.contains("cancel-owner"))
            XCTAssertFalse(before.contains("owner-returned"))
            await p.gate.open()
            let result = await run.value
            guard case .failed(let failure, let committed) = result.outcome else { return XCTFail() }
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(committed.map(\.identity), [p.f.child.identity])
            let after = await p.events; XCTAssertEqual(after.filter { $0 == "end" }.count, 1)
            XCTAssertTrue(after.contains("owner-returned"))
        }
    }

    func testOtherTriggerSourcesRemainWithTheirOwnAdapters() async throws {
        for source in [BackgroundTriggerSource.intent, .foreground] {
            try await withTriggerProbe { p in
                let base = p.f.request.trigger
                let input = try BackgroundTrigger(id: base.id, source: source, scope: base.scope,
                    generations: base.generations, deadline: base.deadline,
                    completionToken: source == .foreground ? nil : .init())
                let result = await (await p.worker()).handle(input)
                guard case .failed(let failure, _) = result.outcome else { return XCTFail() }
                XCTAssertEqual(failure.code, .invalidInput)
            }
        }
    }

    func testDurableM11CorrelationRemainsRecoverableWithoutRedispatch() async throws {
        try await withTriggerProbe { p in
            let lifecycle = await p.lifecycle()
            _ = try await lifecycle.persistIntent(p.f.initial, authorizedBy: p.f.request, resources: p.f.resources)
            guard case .deferred(let trigger, let state) = try await lifecycle.recover(p.f.child) else { return XCTFail() }
            XCTAssertEqual(trigger, p.f.request.trigger.id); XCTAssertEqual(state, p.f.initial)
            let events = await p.events; XCTAssertFalse(events.contains("perform"))
        }
    }
}

@MainActor
private func withTriggerProbe(_ mode: TriggerProbe.Mode = .success, _ body: (TriggerProbe) async throws -> Void) async throws {
    let f = try BackgroundLifecycleFixture(), store = try await f.storage.open()
    let p = try TriggerProbe(f, store: store, mode: mode)
    do { try await body(p); try await store.close(); f.storage.cleanup() }
    catch { try? await store.close(); f.storage.cleanup(); throw error }
}

private final class TriggerClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: value) } }
    func set(_ value: UInt64) { lock.withLock { self.value = value } }
}

private actor TriggerProbe {
    enum Mode: Sendable { case success, disabled, none, noTime, selectionFailure, staleSelection, cancelSelection,
        cancelBegin, expireSelection, expireBegin, unknown, forged, staleObserve, paused }
    let f: BackgroundLifecycleFixture
    let store: PrivateStore
    let clock = TriggerClock()
    let gate = BackgroundCallbackGate()
    let mode: Mode
    private(set) var events: [String] = []
    private(set) var snapshot: OperationSnapshot
    private var revision: UInt64 = 2
    init(_ f: BackgroundLifecycleFixture, store: PrivateStore, mode: Mode) throws {
        self.f = f; self.store = store; self.mode = mode
        snapshot = try Self.completed(f)
    }
    func policy() throws -> BackgroundTriggerLifecycle.PolicyWitness { try f.policy(enabled: mode != .disabled, revision: revision) }
    func lifecycle() -> BackgroundTriggerLifecycle {
        BackgroundTriggerLifecycle(journal: OperationJournalStore(store: store, schema: f.storage.schema).journal,
            currentPolicy: { _ in try await self.policy() }, clock: clock)
    }
    func worker() -> AutomaticBackgroundRefreshTrigger {
        AutomaticBackgroundRefreshTrigger(lifecycle: lifecycle(), current: { _ in try await self.policy() },
            select: { try await self.select($0) }, begin: { try await self.begin($0) }, perform: { try await self.perform($0) },
            observe: { try await self.observe($0) }, cancel: { _ in await self.note("cancel-owner") }, clock: clock)
    }
    func note(_ text: String) { events.append(text) }
    func select(_ trigger: BackgroundTrigger) throws -> BudgetRequest? {
        events.append("select")
        switch mode {
        case .none: return nil
        case .selectionFailure: throw NSError(domain: "private-background-sentinel", code: 4)
        case .staleSelection: revision = 3
        case .cancelSelection: withUnsafeCurrentTask { $0?.cancel() }; return nil
        case .expireSelection: clock.set(trigger.deadline.instant.uptimeNanoseconds)
        default: break
        }
        return try BudgetRequest(requestID: f.request.requestID, trigger: trigger, work: f.request.work,
            minimumDurationNanoseconds: f.request.minimumDurationNanoseconds, authorization: f.request.authorization)
    }
    func begin(_ request: BudgetRequest) throws -> BackgroundTriggerLifecycle.SystemAssertion {
        events.append("begin")
        if mode == .noTime { throw failure(.unavailable) }
        if mode == .cancelBegin { withUnsafeCurrentTask { $0?.cancel() } }
        if mode == .expireBegin { clock.set(request.trigger.deadline.instant.uptimeNanoseconds) }
        return .init(deadline: request.trigger.deadline, end: { await self.note("end") })
    }
    func perform(_ lease: BudgetLease) async throws -> TriggerCompletionOutcome {
        events.append("perform")
        if mode == .paused { await gate.wait(); events.append("owner-returned") }
        XCTAssertEqual(lease.request.work, f.request.work)
        XCTAssertEqual(lease.request.trigger.id, f.request.trigger.id)
        var receipt = snapshot.completion!
        if mode == .forged {
            receipt = .init(operationID: receipt.operationID, attemptID: receipt.attemptID,
                planVersion: .init(revision: 9, digest: receipt.planVersion.digest), observedEffectIDs: receipt.observedEffectIDs,
                outcomeDigest: receipt.outcomeDigest, committedAt: receipt.committedAt)
        }
        let work = try BackgroundCommittedWork(triggerID: f.request.trigger.id, identity: f.child.identity,
            kind: .profileRefresh, scope: f.child.scope, generations: f.child.generations, receipt: receipt)
        if mode == .unknown { return .failed(failure(.unknownOutcome, certainty: .unknown), committed: [work]) }
        return .newData([work])
    }
    func observe(_ work: BackgroundWorkReference) throws -> OperationSnapshot {
        events.append("observe")
        XCTAssertEqual(work, f.child)
        if mode == .staleObserve { revision = 3 }
        return snapshot
    }
    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: .init(domain: .system, code: code, phase: .observing,
            retry: .never, effectCertainty: certainty, recoveryAction: .none), scope: f.child.scope)
    }
    static func completed(_ f: BackgroundLifecycleFixture) throws -> OperationSnapshot {
        var state = f.initial
        let now = f.storage.clock.now()
        func advance(_ payload: OperationEventPayload) throws {
            state = try OperationReducer().reduce(state, .init(operationID: state.operationID,
                attemptID: state.attemptID, expectedRevision: state.revision, payload: payload))
        }
        try advance(.transition(to: .queued, evidence: .planAdmitted(.init(requestID: state.plan.requestID,
            version: state.plan.version, disposition: .accepted, at: now))))
        try advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied, conflictLock: .satisfied,
            preconditions: .satisfied, currentGenerations: state.generations, at: now))))
        let effect = EffectIntent(operationID: state.operationID, effectID: .init(UUID()), attemptID: state.attemptID,
            planVersion: state.plan.version, kind: .profileMutation, scope: state.scope, generations: state.generations,
            subjectIDs: [.operation(state.operationID)], deadline: state.plan.deadline, requiresObservation: true)
        try advance(.effectIntended(effect, at: now))
        try advance(.effectSubmitted(effectID: effect.effectID, attemptID: state.attemptID, at: now))
        let evidence = RedactedEvidence(level: .independentlyObserved)
        let receipt = EffectReceipt(operationID: state.operationID, effectID: effect.effectID, scope: state.scope,
            generations: state.generations, subjectIDs: effect.subjectIDs, recordedAt: Date(timeIntervalSince1970: 100),
            certainty: .confirmed, evidence: evidence)
        try advance(.effectAcknowledged(receipt, attemptID: state.attemptID))
        try advance(.effectObserved(.init(id: .init(UUID()), operationID: state.operationID, effectID: effect.effectID,
            scope: state.scope, generations: state.generations, subjectIDs: effect.subjectIDs,
            observedAt: receipt.recordedAt, evidence: evidence), attemptID: state.attemptID))
        let committed = OperationCommitReceipt(operationID: state.operationID, attemptID: state.attemptID,
            planVersion: state.plan.version, observedEffectIDs: [effect.effectID], outcomeDigest: state.plan.version.digest,
            committedAt: Date(timeIntervalSince1970: 100))
        try advance(.transition(to: .succeeded, evidence: .committed(committed, at: now)))
        return state
    }
}

#if os(iOS)
@MainActor
final class BSTBGD0004AdapterTests: XCTestCase {
    func testNativeAssertionClampsItsDeadlineAndEndsOnce() throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        var ends = 0
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .init(rawValue: 42) },
            end: { id in XCTAssertEqual(id.rawValue, 42); ends += 1 }, remaining: { 0.5 })
        let assertion = try adapter.acquire(f.request, expiration: {})
        XCTAssertLessThan(assertion.deadline.instant, f.request.trigger.deadline.instant)
        assertion.end(); assertion.end()
        XCTAssertEqual(ends, 1)
    }

    func testDeniedNativeAssertionNeverInventsABudget() throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .invalid },
            end: { _ in XCTFail() }, remaining: { 1 })
        XCTAssertThrowsError(try adapter.acquire(f.request, expiration: {})) { XCTAssertEqual(($0 as? Failure)?.code, .unavailable) }
    }

    func testExpirationBeforeNativeIdentifierPublicationReleasesExactlyOnce() throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        var ends = 0
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, expire in expire(); return .init(rawValue: 42) },
            end: { _ in ends += 1 }, remaining: { 1 })
        XCTAssertThrowsError(try adapter.acquire(f.request, expiration: {}))
        XCTAssertEqual(ends, 1)
    }

    func testInsufficientOrNonfiniteTimeReleasesTheNativeAssertion() throws {
        for remaining in [0.0, Double.nan, Double.infinity] {
            let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
            var ends = 0
            let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .init(rawValue: 42) },
                end: { _ in ends += 1 }, remaining: { remaining })
            XCTAssertThrowsError(try adapter.acquire(f.request, expiration: {}))
            XCTAssertEqual(ends, 1)
        }
    }

    func testM01CanReportSourceOnlyChangesWithoutGivingM14CatalogAuthority() async throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .invalid }, end: { _ in }, remaining: { 1 })
        var results: [UIBackgroundFetchResult] = []
        let task = adapter.receive(f.request.trigger, handler: { _ in .newData }, expiration: {}, completion: { results.append($0) })
        await task?.value
        XCTAssertEqual(results, [.newData])
    }

    func testExpiredCallbackFinishesBeforeUncooperativeOwnerReturnsAndCannotFinishAgain() async throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let gate = BackgroundCallbackGate()
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .invalid }, end: { _ in }, remaining: { 1 })
        var results: [UIBackgroundFetchResult] = []
        let task = adapter.receive(f.request.trigger, handler: { _ in await gate.wait(); return .newData },
            expiration: {}, completion: { results.append($0) })
        await gate.entered()
        adapter.expire(); adapter.expire()
        XCTAssertEqual(results, [.failed])
        await gate.open(); await task?.value
        XCTAssertEqual(results, [.failed])
    }

    func testReplayedCallbackTokenIsConsumedOnlyOnce() async throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let gate = BackgroundCallbackGate()
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .invalid }, end: { _ in }, remaining: { 1 })
        var calls = 0
        let completion: @MainActor (UIBackgroundFetchResult) -> Void = { _ in calls += 1 }
        let task = adapter.receive(f.request.trigger, handler: { _ in await gate.wait(); return .noData }, expiration: {}, completion: completion)
        await gate.entered()
        let duplicate = adapter.receive(f.request.trigger, handler: { _ in XCTFail(); return .failed }, expiration: {}, completion: completion)
        XCTAssertNil(duplicate)
        await gate.open(); await task?.value
        XCTAssertEqual(calls, 1)
    }

    func testLateOwnerResultCannotReportDataAfterTheDeadline() async throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let clock = TriggerClock()
        let adapter = BackgroundTriggerAdapter(clock: clock, begin: { _, _ in .invalid }, end: { _ in }, remaining: { 1 })
        var result: UIBackgroundFetchResult?
        let task = adapter.receive(f.request.trigger, handler: { input in clock.set(input.deadline.instant.uptimeNanoseconds); return .newData },
            expiration: {}, completion: { result = $0 })
        await task?.value
        XCTAssertEqual(result, .failed)
    }

    func testExpiryBeforeCallbackRegistrationStillReturnsOneFailureWithoutOwnerWork() async throws {
        let f = try BackgroundLifecycleFixture(); defer { f.storage.cleanup() }
        let adapter = BackgroundTriggerAdapter(clock: f.storage.clock, begin: { _, _ in .invalid }, end: { _ in }, remaining: { 1 })
        var results: [UIBackgroundFetchResult] = []
        adapter.expire()
        let task = adapter.receive(f.request.trigger, handler: { _ in XCTFail(); return .newData },
            expiration: {}, completion: { results.append($0) })
        await task?.value
        XCTAssertEqual(results, [.failed])
    }
}
#endif

private actor BackgroundCallbackGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0; enteredWaiter?.resume(); enteredWaiter = nil } }
    func entered() async { if continuation == nil { await withCheckedContinuation { enteredWaiter = $0 } } }
    func open() { continuation?.resume(); continuation = nil }
}
