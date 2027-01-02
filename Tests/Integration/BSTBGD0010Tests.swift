@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
@testable import ByStore
import XCTest

final class BSTBGD0010Tests: XCTestCase {
    func testNilOperationTerminatesWithoutAContinuation() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let workflow = f.workflow(start: { _, _ in nil })
        await fails(.unavailable) {
            try await workflow.perform(f.trigger, continueInForeground: { _ in
                XCTFail("No operation to continue"); return true
            })
        }
    }

    func testFirstCallbackBeforeAdmissionReturnsWinsAndTheInvocationIsSingleUse() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let accepted = try f.result(.noData)
        let late = try f.result(.deferred(.requiresForeground, committed: []))
        let workflow = f.workflow(start: { budget, finish in
            XCTAssertEqual(budget, f.budget)
            finish(accepted)
            finish(late)
            return { XCTFail("Completed work cannot be cancelled") }
        })
        let actual = try await workflow.perform(f.trigger, continueInForeground: { _ in
            XCTFail("No foreground required"); return false
        })
        XCTAssertEqual(actual, accepted)
        await fails(.duplicateIdentity) { try await workflow.perform(f.trigger, continueInForeground: { _ in true }) }
    }

    func testForegroundContinuesTheExistingOperation() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let accepted = try f.result(.noData)
        let job = ShortcutJob()
        let prompts = ShortcutSignals()
        let action = Task {
            try await f.workflow(start: job.start).perform(f.trigger) { budget in
                XCTAssertEqual(budget.requestID, f.budget.requestID)
                XCTAssertEqual(budget.work, f.budget.work)
                await prompts.signal()
                return true
            }
        }
        await job.started()
        await f.timer.move(to: ShortcutFixture.foreground)
        await prompts.wait()
        await job.report(accepted)
        let actual = try await action.value
        XCTAssertEqual(actual, accepted)
        let counts = await job.counts
        XCTAssertEqual(counts.starts, 1)
        XCTAssertEqual(counts.cancels, 0)
    }

    func testDeniedForegroundCancelsOnlyTheOriginalOperation() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let job = ShortcutJob()
        let action = Task {
            try await f.workflow(start: job.start).perform(f.trigger, continueInForeground: { _ in false })
        }
        await job.started()
        await f.timer.move(to: ShortcutFixture.foreground)
        let refusal = await fails(.userRejected) { try await action.value }
        XCTAssertEqual(refusal?.effectCertainty, .unknown)
        await job.cancelled()
        let counts = await job.counts
        XCTAssertEqual(counts.starts, 1)
        XCTAssertEqual(counts.cancels, 1)
        try await job.report(f.result(.noData))
    }

    func testAuthorizationExpiryFinishesWhileForegroundDecisionIsSuspended() async throws {
        let f = try ShortcutFixture(grant: 35_000_000_000)
        defer { f.base.storage.cleanup() }
        let job = ShortcutJob()
        let decision = ShortcutDecision()
        let action = Task {
            try await f.workflow(start: job.start).perform(f.trigger) { _ in await decision.wait() }
        }
        await job.started()
        await f.timer.move(to: ShortcutFixture.foreground)
        await decision.entered()
        await f.timer.move(to: 35_000_000_000)
        let failure = await fails(.deadlineExceeded) { try await action.value }
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        await decision.finish(true)
        await job.cancelled()
        let counts = await job.counts
        XCTAssertEqual(counts.starts, 1)
        XCTAssertEqual(counts.cancels, 1)
    }

    func testCallbackCannotWinAfterAuthorityExpiryWhileTheTimerIsSuspended() async throws {
        let grant: UInt64 = 20_000_000_000
        let f = try ShortcutFixture(grant: grant)
        defer { f.base.storage.cleanup() }
        let job = ShortcutJob()
        let timer = ShortcutDecision()
        let action = Task {
            try await f.workflow(start: job.start, sleep: { deadline in
                if deadline.uptimeNanoseconds == grant {
                    _ = await timer.wait()
                } else {
                    try await f.timer.sleep(until: deadline)
                }
            }).perform(f.trigger) { _ in XCTFail("Expired work must stay in the background"); return false }
        }
        await timer.entered()
        await job.started()
        await f.timer.move(to: grant)
        try await job.report(f.result(.noData))
        let failure = await fails(.deadlineExceeded) { try await action.value }
        await timer.finish(true)
        if failure != nil { await job.cancelled() }
    }

    func testCancellationDuringStartStillCancelsTheLateExactOwnerHandle() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let decision = ShortcutDecision()
        let cancelled = ShortcutSignals()
        let action = Task {
            try await f.workflow(start: { budget, _ in
                XCTAssertEqual(budget, f.budget)
                _ = await decision.wait()
                return { await cancelled.signal() }
            }).perform(f.trigger, continueInForeground: { _ in true })
        }
        await decision.entered()
        action.cancel()
        let failure = await fails(.cancelled) { try await action.value }
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        await decision.finish(true)
        await cancelled.wait()
    }

    func testCancellingDuringForegroundDecisionDrainsTheOriginalHandle() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let job = ShortcutJob()
        let decision = ShortcutDecision()
        let action = Task {
            try await f.workflow(start: job.start).perform(f.trigger) { _ in await decision.wait() }
        }
        await job.started()
        await f.timer.move(to: ShortcutFixture.foreground)
        await decision.entered()
        action.cancel()
        let failure = await fails(.cancelled) { try await action.value }
        await decision.finish(true)
        await job.cancelled()
        let counts = await job.counts
        XCTAssertEqual(failure?.effectCertainty, .unknown)
        XCTAssertEqual(counts.starts, 1)
        XCTAssertEqual(counts.cancels, 1)
        try await job.report(f.result(.noData))
    }

    func testStaleSelectionAndDisabledPolicyCannotDispatch() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let incorrect = try ShortcutFixture()
        defer { incorrect.base.storage.cleanup() }
        let start: SiriShortcutsRefresh.Start = { _, _ in XCTFail("Invalid authority reached M11"); return nil }
        await fails(.staleGeneration) {
            try await f.workflow(select: { _ in incorrect.budget }, start: start)
                .perform(f.trigger, continueInForeground: { _ in true })
        }
        let disabled = try f.base.policy(enabled: false)
        await fails(.userRejected) {
            try await f.workflow(current: { _ in disabled }, start: start)
                .perform(f.trigger, continueInForeground: { _ in true })
        }
    }

    func testStaleConfigurationDuringContinuationDoesNotAcceptTheOldOutcome() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let job = ShortcutJob()
        let authority = ShortcutAuthority(f.base)
        let action = Task {
            try await f.workflow(current: { try await authority.read($0) }, start: job.start).perform(f.trigger) { _ in
                await authority.replace()
                return true
            }
        }
        await job.started()
        await f.timer.move(to: ShortcutFixture.foreground)
        await fails(.staleGeneration) { try await action.value }
        await job.cancelled()
        try await job.report(f.result(.noData))
        let counts = await job.counts
        XCTAssertEqual(counts.starts, 1)
    }

    func testWrongCallbackIdentityAndStorageReadFailureCannotConfirmAResult() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let other = try ShortcutFixture()
        defer { other.base.storage.cleanup() }
        let wrong = try other.result(.noData)
        await fails(.staleGeneration) {
            try await f.workflow(start: { _, finish in
                finish(wrong)
                return {}
            }).perform(f.trigger, continueInForeground: { _ in false })
        }
        let snapshot = try await f.committedJournal()
        let committed = try f.work(snapshot)
        let failure = f.failure(.persistenceFailure, domain: .persistence)
        let candidate = try f.result(.newData([committed]))
        await fails(.persistenceFailure) {
            try await f.workflow(start: { _, finish in finish(candidate); return {} }, observe: { _ in throw failure })
                .perform(f.trigger, continueInForeground: { _ in false })
        }
    }

    func testCommittedJournalReadbackPreservesPartialAndRefusesForgedReceipt() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let snapshot = try await f.committedJournal()
        let committed = try f.work(snapshot)
        let cleanup = Failure(classification: .init(domain: .artifact, code: .partialEffect, phase: .cleaning,
            retry: .afterReconciliation, effectCertainty: .partial, recoveryAction: .reconcileEffect))
        for failure in [f.failure(.unknownOutcome, domain: .device), cleanup] {
            let candidate = try f.result(.failed(failure, committed: [committed]))
            let issued = try await f.workflow(start: { _, finish in finish(candidate); return {} }, observe: { _ in snapshot })
                .perform(f.trigger, continueInForeground: { _ in false })
            XCTAssertEqual(issued.outcome, candidate.outcome)
        }
        let success = try f.result(.newData([committed]))
        let confirmed = try await f.workflow(start: { _, finish in finish(success); return {} }, observe: { _ in snapshot })
            .perform(f.trigger, continueInForeground: { _ in false })
        XCTAssertEqual(confirmed, success)

        let receipt = committed.receipt
        let forged = OperationCommitReceipt(operationID: receipt.operationID, attemptID: receipt.attemptID,
            planVersion: .init(revision: receipt.planVersion.revision + 1, digest: receipt.planVersion.digest),
            observedEffectIDs: receipt.observedEffectIDs, outcomeDigest: receipt.outcomeDigest, committedAt: receipt.committedAt)
        let forgedWork = try BackgroundCommittedWork(triggerID: f.trigger.id, identity: committed.identity,
            kind: committed.kind, scope: committed.scope, generations: committed.generations, receipt: forged)
        let forgedCompletion = try f.result(.newData([forgedWork]))
        await fails(.staleGeneration) {
            try await f.workflow(start: { _, finish in finish(forgedCompletion); return {} }, observe: { _ in snapshot })
                .perform(f.trigger, continueInForeground: { _ in false })
        }
    }

    func testLegacyHandlerCompletesOnceForTheSelectedAppAndNilApp() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let ingress = SiriRefreshIngress()
        let handler = LegacyRefreshIntentHandler(ingress: ingress)
        let replies = ShortcutReplies()
        await handler.handle(continueInForeground: { _ in false }, completion: replies.append).value
        XCTAssertEqual(replies.codes, [.unavailable])
        let accepted = try f.result(.noData)
        let workflow = f.workflow(start: { _, finish in
            finish(accepted); finish(accepted)
            return {}
        })
        try await ingress.register { .init(workflow: workflow, trigger: f.trigger) }
        await handler.handle(continueInForeground: { _ in false }, completion: replies.append).value
        XCTAssertEqual(replies.successes, [accepted])
        XCTAssertEqual(replies.codes, [.unavailable])
    }

    #if os(iOS)
    @available(iOS 17, *)
    func testModernIntentReturnsAnOwnedResultAndUnselectedIntentFails() async throws {
        let f = try ShortcutFixture()
        defer { f.base.storage.cleanup() }
        let ingress = SiriRefreshIngress()
        do {
            _ = try await RefreshAllAppsIntent(ingress: ingress).perform()
            XCTFail("The intent had no owner")
        } catch {
            XCTAssertEqual((error as? RefreshAllAppsIntentFailure)?.code, .unavailable)
        }
        let accepted = try f.result(.noData)
        let workflow = f.workflow(start: { _, finish in finish(accepted); return {} })
        try await ingress.register { .init(workflow: workflow, trigger: f.trigger) }
        _ = try await RefreshAllAppsIntent(ingress: ingress).perform()
    }
    #endif

    @discardableResult
    private func fails<T>(_ code: FailureCode, _ work: () async throws -> T,
                          file: StaticString = #filePath, line: UInt = #line) async -> Failure? {
        do {
            _ = try await work()
            XCTFail("Expected \(code)", file: file, line: line)
            return nil
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            for representation in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(representation.contains("example.synthetic.refresh"), file: file, line: line)
                if let scope = failure?.scope {
                    XCTAssertFalse(representation.contains(scope.installationID.rawValue.uuidString), file: file, line: line)
                }
            }
            return failure
        }
    }
}

private struct ShortcutFixture: Sendable {
    static let foreground: UInt64 = 27_000_000_010
    let base: BackgroundLifecycleFixture
    let trigger: BackgroundTrigger
    let budget: BudgetRequest
    let timer = ShortcutClock()

    init(grant: UInt64 = 60_000_000_000) throws {
        let base = try BackgroundLifecycleFixture()
        self.base = base
        let old = base.request.trigger
        trigger = try .init(id: old.id, source: .intent, scope: old.scope, generations: old.generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 60_000_000_000)), completionToken: .init())
        let permission = try BackgroundExecutionAuthorization(triggerID: trigger.id, scope: trigger.scope,
            generations: trigger.generations, deadline: .init(instant: .init(uptimeNanoseconds: grant)),
            permission: .userEnabledBackgroundRefresh(.init(rawValue: 2)), authorizedWork: [base.child])
        budget = try .init(requestID: base.request.requestID, trigger: trigger, work: [base.child],
            minimumDurationNanoseconds: 20, authorization: permission)
    }

    func workflow(current: BackgroundTriggerLifecycle.CurrentPolicy? = nil, select: SiriShortcutsRefresh.Select? = nil,
                  start: @escaping SiriShortcutsRefresh.Start,
                  observe: @escaping SiriShortcutsRefresh.Observe = { _ in throw FixtureIssue.unexpected },
                  sleep: SiriShortcutsRefresh.Sleep? = nil) -> SiriShortcutsRefresh {
        .init(current: current ?? { _ in base.witness }, select: select ?? { _ in budget },
            start: start, observe: observe, clock: timer, sleep: sleep ?? timer.sleep)
    }

    func result(_ outcome: TriggerCompletionOutcome) throws -> TriggerCompletion {
        try .init(trigger: trigger, completedAt: timer.now(), outcome: outcome)
    }

    func work(_ snapshot: OperationSnapshot) throws -> BackgroundCommittedWork {
        try .init(triggerID: trigger.id, identity: base.child.identity, kind: .profileRefresh, scope: snapshot.scope,
            generations: snapshot.generations, receipt: XCTUnwrap(snapshot.completion))
    }

    func failure(_ code: FailureCode, domain: FailureDomain) -> Failure {
        .init(classification: .init(domain: domain, code: code, phase: .observing,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect))
    }

    func committedJournal() async throws -> OperationSnapshot {
        let store = try await base.storage.open()
        do {
            let lifecycle = base.lifecycle(in: store)
            _ = try await lifecycle.persistIntent(base.initial, authorizedBy: budget, resources: base.resources)
            var state = base.initial
            let now = base.storage.clock.now()
            func advance(_ payload: OperationEventPayload) async throws {
                state = try await base.advance(payload, from: state, in: store)
            }
            try await advance(.transition(to: .queued, evidence: .planAdmitted(.init(requestID: state.plan.requestID,
                version: state.plan.version, disposition: .accepted, at: now))))
            try await advance(.transition(to: .running, evidence: .readiness(.init(dependencies: .satisfied,
                conflictLock: .satisfied, preconditions: .satisfied, currentGenerations: state.generations, at: now))))
            let effect = EffectIntent(operationID: state.operationID, effectID: .init(UUID()), attemptID: state.attemptID,
                planVersion: state.plan.version, kind: .profileMutation, scope: state.scope, generations: state.generations,
                subjectIDs: [.operation(state.operationID)], deadline: state.plan.deadline, requiresObservation: true)
            try await advance(.effectIntended(effect, at: now))
            try await advance(.effectSubmitted(effectID: effect.effectID, attemptID: state.attemptID, at: now))
            let evidence = RedactedEvidence(level: .independentlyObserved)
            let receipt = EffectReceipt(operationID: state.operationID, effectID: effect.effectID, scope: state.scope,
                generations: state.generations, subjectIDs: effect.subjectIDs, recordedAt: Date(timeIntervalSince1970: 100),
                certainty: .confirmed, evidence: evidence)
            try await advance(.effectAcknowledged(receipt, attemptID: state.attemptID))
            try await advance(.effectObserved(.init(id: .init(UUID()), operationID: state.operationID, effectID: effect.effectID,
                scope: state.scope, generations: state.generations, subjectIDs: effect.subjectIDs,
                observedAt: receipt.recordedAt, evidence: evidence), attemptID: state.attemptID))
            let commit = OperationCommitReceipt(operationID: state.operationID, attemptID: state.attemptID,
                planVersion: state.plan.version, observedEffectIDs: [effect.effectID], outcomeDigest: state.plan.version.digest,
                committedAt: receipt.recordedAt)
            let event = OperationEvent(operationID: state.operationID, attemptID: state.attemptID,
                expectedRevision: state.revision, payload: .transition(to: .succeeded, evidence: .committed(commit, at: now)))
            let terminal = try OperationReducer().reduce(state, event)
            let publication = try CommittedOperationEvent(before: state, event: event, committedSnapshot: terminal)
            let journal = OperationJournalStore(store: store, schema: base.storage.schema)
            let result = try await journal.journal(.commitOutcome(event: publication, installedState: nil), owner: .appManagement,
                recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree))
            XCTAssertEqual(result.outcome, .outcomeCommitted(publication, installedState: nil))
            try await store.close()
            let reopened = try await base.storage.open()
            let recovered = try await base.lifecycle(in: reopened).recover(base.child)
            try await reopened.close()
            guard case .terminal(let id, let snapshot) = recovered else { throw FixtureIssue.unexpected }
            XCTAssertEqual(id, trigger.id)
            return snapshot
        } catch {
            try? await store.close()
            throw error
        }
    }
}

private enum FixtureIssue: Error { case unexpected }

private final class ShortcutClock: MonotonicClock, @unchecked Sendable {
    private struct Waiter {
        let deadline: MonotonicInstant
        let reply: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = MonotonicInstant(uptimeNanoseconds: 10)
    private var waits: [UUID: Waiter] = [:]
    func now() -> MonotonicInstant { lock.withLock { current } }

    func sleep(until deadline: MonotonicInstant) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, any Error>) in
                lock.withLock {
                    if Task.isCancelled { reply.resume(throwing: CancellationError()) }
                    else if current >= deadline { reply.resume() }
                    else { waits[id] = .init(deadline: deadline, reply: reply) }
                }
            }
        } onCancel: {
            let waiter = lock.withLock { waits.removeValue(forKey: id) }
            waiter?.reply.resume(throwing: CancellationError())
        }
    }

    func move(to time: UInt64) async {
        let due: [Waiter] = lock.withLock {
            current = .init(uptimeNanoseconds: time)
            let ids = waits.filter { $0.value.deadline <= current }.map(\.key)
            return ids.compactMap { waits.removeValue(forKey: $0) }
        }
        for item in due { item.reply.resume() }
    }
}

private actor ShortcutJob {
    private var finish: (@Sendable (TriggerCompletion) -> Void)?
    private let startSignal = ShortcutSignals()
    private let cancelSignal = ShortcutSignals()
    private var starts = 0
    private var cancels = 0
    var counts: (starts: Int, cancels: Int) { (starts, cancels) }

    func start(_ budget: BudgetRequest, finish: @escaping @Sendable (TriggerCompletion) -> Void)
        async throws -> SiriShortcutsRefresh.Cancel? {
        starts += 1
        self.finish = finish
        await startSignal.signal()
        return { await self.cancel() }
    }

    func started() async { await startSignal.wait() }
    func cancelled() async { await cancelSignal.wait() }
    func report(_ value: TriggerCompletion) { finish?(value) }

    private func cancel() async {
        cancels += 1
        await cancelSignal.signal()
    }
}

private actor ShortcutSignals {
    private var signalled = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func signal() {
        signalled = true
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }
}

private actor ShortcutDecision {
    private var reply: CheckedContinuation<Bool, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func wait() async -> Bool {
        await withCheckedContinuation {
            reply = $0
            arrival?.resume()
            arrival = nil
        }
    }

    func entered() async {
        if reply != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func finish(_ value: Bool) {
        reply?.resume(returning: value)
        reply = nil
    }
}

private actor ShortcutAuthority {
    let base: BackgroundLifecycleFixture
    private var replaced = false
    init(_ base: BackgroundLifecycleFixture) { self.base = base }
    func replace() { replaced = true }
    func read(_ trigger: BackgroundTrigger) throws -> BackgroundTriggerLifecycle.PolicyWitness {
        try base.policy(revision: replaced ? 3 : 2)
    }
}

private final class ShortcutReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [Result<TriggerCompletion, Failure>] = []
    var codes: [FailureCode] { lock.withLock { received.compactMap { if case .failure(let issue) = $0 { issue.code } else { nil } } } }
    var successes: [TriggerCompletion] { lock.withLock { received.compactMap { try? $0.get() } } }
    func append(_ value: Result<TriggerCompletion, Failure>) { lock.withLock { received.append(value) } }
}
