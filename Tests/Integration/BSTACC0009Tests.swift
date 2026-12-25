import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure
import XCTest

final class BSTACC0009Tests: XCTestCase {
    func testEveryRetentionCombinationUsesItsOriginalOwnerAndNeverReplays() async throws {
        for mask in 0..<16 {
            let fixture = try await BSTAccountContinuityFixture.open()
            let account = try await activate(fixture)
            let request = try await makeRequest(fixture, account: account, retention: choices(mask))
            let decisions = LogoutTestDecision()
            let drain = LogoutTestDrain()
            let ports = LogoutTestPorts()
            let workflow = ports.workflow(fixture, drain: drain)
            let report = try await workflow.logout(request, decisions: decisions)

            XCTAssertEqual(try report.confirmedReceipt().request, request)
            XCTAssertEqual(report.selection.selectionRevision, 2)
            XCTAssertEqual(report.selection.accountGeneration, AccountGeneration(rawValue: 2))
            XCTAssertEqual(report.selection.sessionGeneration, SessionGeneration(rawValue: 2))
            XCTAssertEqual(Set(report.selection.retainedCredentials),
                           Set([try XCTUnwrap(account.account.credentialReference), account.session.credentialReference]))
            XCTAssertTrue(report.selection.credentialCoverageComplete)
            let recorded = await decisions.requests
            XCTAssertEqual(recorded, [request])
            let scopes = await drain.contexts
            XCTAssertEqual(scopes, [request.context])
            try await ports.assertEffects(receipt: report.selection)

            let retry = try await workflow.logout(request, decisions: decisions)
            XCTAssertEqual(try retry.confirmedReceipt(), try report.confirmedReceipt())
            try await ports.assertEffects(receipt: report.selection)
            let decisionCount = await decisions.requests.count
            XCTAssertEqual(decisionCount, 1)
            let after = try await fixture.selection()
            XCTAssertNil(after.intent.proposed.scope.accountID)
            try await fixture.store.close()
        }
    }

    func testRestartFindsTheOriginalSelectedCredentialsWithoutALiveSession() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        try await fixture.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: fixture.storage)
        let request = try await makeRequest(reopened, account: account)
        let ports = LogoutTestPorts()
        let report = try await ports.workflow(reopened).logout(request, decisions: LogoutTestDecision())
        XCTAssertEqual(Set(report.selection.retainedCredentials),
                       Set([try XCTUnwrap(account.account.credentialReference), account.session.credentialReference]))
        XCTAssertTrue(report.selection.credentialCoverageComplete)
        let inactive = try await reopened.owner.restore(account.session.reference, scope: account.scope)
        XCTAssertEqual(inactive, .invalidated(account.session.reference))
        try await reopened.store.close()

        let after = try await BSTAccountContinuityFixture.open(storage: fixture.storage)
        let restored = try await ports.workflow(after).reconcile(request)
        let observed = try XCTUnwrap(restored)
        XCTAssertEqual(observed.selection, report.selection)
        XCTAssertEqual(try observed.confirmedReceipt(), try report.confirmedReceipt())
        try await ports.assertEffects(receipt: report.selection)
        XCTAssertFalse(String(reflecting: observed.selection).contains(account.session.credentialReference.id.uuidString))
        try await after.store.close()
    }

    func testUncertainLocalCommitSurvivesReopenWithoutDispatchingCleanup() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let ports = LogoutTestPorts()
        await fixture.store.armAccountSelectionPublicationFaultForTesting(.unknownAfterSave)

        await expect(.unknownOutcome) { try await ports.workflow(fixture).logout(request, decisions: LogoutTestDecision()) }
        await ports.assertNoEffects()
        try await fixture.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: fixture.storage)
        let restored = try await ports.workflow(reopened).reconcile(request)
        let report = try XCTUnwrap(restored)
        XCTAssertEqual(report.selection.request, request)
        XCTAssertThrowsError(try report.confirmedReceipt()) { error in
            XCTAssertEqual((error as? Failure)?.code, .unknownOutcome)
        }
        let altered = AccountLogoutRequest(context: request.context, retention: choices(15))
        await expect(.staleGeneration) { try await ports.workflow(reopened).reconcile(altered) }
        await ports.assertNoEffects()
        try await reopened.store.close()
    }

    func testWrongConsentAndRejectedDrainPreserveTheSelectedAccount() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let ports = LogoutTestPorts()
        let drain = LogoutTestDrain(reject: true)
        let workflow = ports.workflow(fixture, drain: drain)
        await expect(.userRejected) { try await workflow.logout(request, decisions: LogoutTestDecision(wrongGeneration: true)) }
        let beforeDrain = await drain.contexts
        XCTAssertTrue(beforeDrain.isEmpty)
        await expect(.userRejected) { try await workflow.logout(request, decisions: LogoutTestDecision()) }
        let stillSelected = try await fixture.selection()
        XCTAssertEqual(stillSelected.intent.proposed.scope, account.scope.scope)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testFrozenSelectionCannotFollowAnAccountThroughAToBToA() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let original = try await activate(fixture)
        let request = try await makeRequest(fixture, account: original)
        let other = try fixture.candidate(account: 2, revision: 1, generation: 1, session: 1, attempt: 2)
        _ = try await fixture.select(other, source: original, selection: 1, destination: .new(other.scope.accountID))
        let renewed = try fixture.candidate(account: 1, revision: 2, generation: 2, session: 2, attempt: 3)
        let selected = try await fixture.select(renewed, source: other, selection: 2,
                                                destination: .existing(original.account.reference))
        let ports = LogoutTestPorts()
        let decision = LogoutTestDecision()
        await expect(.staleGeneration) { try await ports.workflow(fixture).logout(request, decisions: decision) }
        let after = try await fixture.selection()
        XCTAssertEqual(after, selected)
        let prompts = await decision.requests
        XCTAssertTrue(prompts.isEmpty)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testRenewedSessionRejectsTheOriginalLogoutBeforeConsent() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let original = try fixture.candidate(account: 1, revision: 1, generation: 1, session: 1, attempt: 1)
        _ = try await fixture.activate(original, selection: 1)
        let request = try await makeRequest(fixture, account: original)
        let renewed = try fixture.candidate(account: 1, revision: 2, generation: 1, session: 2, attempt: 2)
        let selection = try await fixture.activate(renewed, selection: 2)
        let ports = LogoutTestPorts()
        let decisions = LogoutTestDecision()
        await expect(.staleGeneration) { try await ports.workflow(fixture).logout(request, decisions: decisions) }
        let prompts = await decisions.requests
        let after = try await fixture.selection()
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(after, selection)
        let lease = try await fixture.owner.lease(renewed.scope, purpose: .portalRead)
        XCTAssertEqual(lease.reference, renewed.session.reference)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testCancellationWhileDrainingPreservesTheCurrentSelection() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let gate = LogoutTestGate()
        let drain = LogoutTestDrain(gate: gate)
        let ports = LogoutTestPorts()
        let task = Task { try await ports.workflow(fixture, drain: drain).logout(request, decisions: LogoutTestDecision()) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        await expect(.cancelled) { try await task.value }
        let selected = try await fixture.selection()
        XCTAssertEqual(selected.intent.proposed.scope, account.scope.scope)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testExpiredRequestPreservesTheSelectionWithoutPromptingOrDraining() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let original = request.context
        let expired = try AccountLogoutContext(account: original.account, scope: original.scope,
            selectionRevision: original.selectionRevision, operation: original.operation,
            deadline: MonotonicDeadline(instant: fixture.storage.clock.now()))
        let ports = LogoutTestPorts()
        let drain = LogoutTestDrain()
        let decisions = LogoutTestDecision()
        await expect(.deadlineExceeded) {
            try await ports.workflow(fixture, drain: drain)
                .logout(AccountLogoutRequest(context: expired, retention: request.retention), decisions: decisions)
        }
        let selected = try await fixture.selection()
        XCTAssertEqual(selected.intent.proposed.scope, account.scope.scope)
        let prompts = await decisions.requests
        let drains = await drain.contexts
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(drains.isEmpty)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testFailedSavePreservesAccountAndDoesNotRunProtectedCleanup() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let ports = LogoutTestPorts()
        let workflow = ports.workflow(fixture)
        await fixture.store.armAccountSelectionPublicationFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) { try await workflow.logout(request, decisions: LogoutTestDecision()) }
        let recovered = try await workflow.reconcile(request)
        XCTAssertNil(recovered)
        let unchanged = try await fixture.owner.account(account.account.reference, scope: account.scope)
        XCTAssertEqual(unchanged, account.account)
        _ = try await fixture.owner.lease(account.scope, purpose: .portalRead)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testLegacyUnselectionDoesNotEstablishCredentialRetirement() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        _ = try await fixture.owner.commitUnselection(request, decisions: LogoutTestDecision())
        try await fixture.store.close()
        let reopened = try await BSTAccountContinuityFixture.open(storage: fixture.storage)
        let ports = LogoutTestPorts()
        await expect(.unavailable) { try await ports.workflow(reopened).reconcile(request) }
        let selected = try await reopened.selection()
        XCTAssertNil(selected.intent.proposed.scope.accountID)
        await ports.assertNoEffects()
        try await reopened.store.close()
    }

    func testConfigurationChangeDuringDrainRejectsOriginalLocalWrite() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let gate = LogoutTestGate()
        let drain = LogoutTestDrain(gate: gate)
        let ports = LogoutTestPorts()
        let task = Task { try await ports.workflow(fixture, drain: drain).logout(request, decisions: LogoutTestDecision()) }
        await gate.waitUntilEntered()
        let (config, scope, setting) = try fixture.configuration()
        let base = try await config.snapshot(scope)
        let draft = try fixture.configurationDraft(base, setting: setting, attempt: 11, value: true)
        let proposed = try await config.preview(draft, expectedRevision: base.revision.rawValue)
        _ = try await config.commit(fixture.authorizing(proposed))
        await gate.release()
        await expect(.staleGeneration) { try await task.value }
        let after = try await fixture.selection()
        XCTAssertEqual(after.intent.proposed.scope, account.scope.scope)
        await ports.assertNoEffects()
        try await fixture.store.close()
    }

    func testPostCommitCancellationKeepsUnselectionAndStopsNewEffects() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let gate = LogoutTestGate()
        let ports = LogoutTestPorts(credentialGate: gate)
        let task = Task { try await ports.workflow(fixture).logout(request, decisions: LogoutTestDecision()) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()
        let report = try await task.value
        XCTAssertEqual(try report.results[.credentials]?.get().confirmed, .remove)
        XCTAssertThrowsError(try report.confirmedReceipt()) { error in
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
        let locals = try await fixture.selection()
        XCTAssertNil(locals.intent.proposed.scope.accountID)
        let laterEffects = await ports.provider.calls + ports.identities.calls + ports.configuration.calls
        XCTAssertTrue(laterEffects.isEmpty)
        try await fixture.store.close()
    }

    func testEachUncertainOrConflictingOwnerOutcomeRemainsIndependent() async throws {
        let fixture = try await BSTAccountContinuityFixture.open()
        let account = try await activate(fixture)
        let request = try await makeRequest(fixture, account: account)
        let ports = LogoutTestPorts(unavailable: [.providerState], wrongChoice: .anisetteHeaders, failIdentityCleanup: true)
        let workflow = ports.workflow(fixture)
        let report = try await workflow.logout(request, decisions: LogoutTestDecision())
        XCTAssertThrowsError(try report.results[.providerState]?.get()) { error in
            XCTAssertEqual((error as? Failure)?.code, .unknownOutcome)
        }
        XCTAssertThrowsError(try report.results[.anisetteHeaders]?.get()) { error in
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try report.results[.signingIdentities]?.get()) { error in
            XCTAssertEqual((error as? Failure)?.code, .persistenceFailure)
            XCTAssertFalse(String(reflecting: error).contains(request.context.account.accountID.rawValue.uuidString))
        }
        XCTAssertEqual(try report.results[.sideSignHeaders]?.get().effect, .sideSignHeaders)
        XCTAssertThrowsError(try report.confirmedReceipt())
        let observed = try await workflow.reconcile(request)
        XCTAssertEqual(observed?.selection, report.selection)
        let calls = await ports.provider.calls
        XCTAssertEqual(calls, [.providerState])
        try await fixture.store.close()
    }

    private func activate(_ fixture: BSTAccountContinuityFixture) async throws -> BSTAccountContinuityFixture.Candidate {
        let account = try fixture.candidate(account: 1, revision: 1, generation: 1, session: 1, team: 1, attempt: 1)
        _ = try await fixture.activate(account, selection: 1)
        return account
    }

    private func choices(_ mask: Int) -> LogoutRetention {
        let values = (0..<4).map { mask & (1 << $0) == 0 ? ScopedMaterialRetention.retainWithinOwnerScope : .remove }
        return LogoutRetention(signingIdentities: values[0], providerState: values[1], anisetteHeaders: values[2], sideSignHeaders: values[3])
    }

    private func makeRequest(
        _ fixture: BSTAccountContinuityFixture, account: BSTAccountContinuityFixture.Candidate,
        retention: LogoutRetention? = nil
    ) async throws -> AccountLogoutRequest {
        let context = try await fixture.owner.prepareLogout(account.account.reference, operation: fixture.operation(10),
                                                            deadline: fixture.storage.deadline)
        return AccountLogoutRequest(context: context, retention: retention ?? choices(0))
    }

    private func expect<T>(_ code: FailureCode, _ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await work()
            XCTFail("Expected a typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct LogoutTestPorts: Sendable {
    let credentials: LogoutTestEffect
    let identities: LogoutTestEffect
    let provider: LogoutTestEffect
    let configuration: LogoutTestEffect

    init(credentialGate: LogoutTestGate? = nil, unavailable: Set<AccountLogoutEffect> = [],
         wrongChoice: AccountLogoutEffect? = nil, failIdentityCleanup: Bool = false) {
        credentials = LogoutTestEffect(allowed: [.credentials], gate: credentialGate)
        identities = LogoutTestEffect(allowed: [.signingIdentities], failCleanup: failIdentityCleanup)
        provider = LogoutTestEffect(allowed: [.providerState], unavailable: unavailable)
        configuration = LogoutTestEffect(allowed: [.anisetteHeaders, .sideSignHeaders], wrongChoice: wrongChoice)
    }

    func workflow(_ fixture: BSTAccountContinuityFixture, drain: LogoutTestDrain = LogoutTestDrain()) -> LogoutRetentionWorkflow {
        LogoutRetentionWorkflow(selection: fixture.owner, jobs: drain, credentials: credentials, identities: identities,
                                provider: provider, configuration: configuration, clock: fixture.storage.clock)
    }

    func assertEffects(receipt: AccountUnselectionReceipt) async throws {
        let snapshots = await (credentials.calls, identities.calls, provider.calls, configuration.calls)
        XCTAssertEqual(snapshots.0, [.credentials])
        XCTAssertEqual(snapshots.1, [.signingIdentities])
        XCTAssertEqual(snapshots.2, [.providerState])
        XCTAssertEqual(snapshots.3, [.anisetteHeaders, .sideSignHeaders])
        let credential = try await credentials.readLogoutEffect(.credentials, after: receipt)
        let identity = try await identities.readLogoutEffect(.signingIdentities, after: receipt)
        let providerState = try await provider.readLogoutEffect(.providerState, after: receipt)
        let anisette = try await configuration.readLogoutEffect(.anisetteHeaders, after: receipt)
        let sideSign = try await configuration.readLogoutEffect(.sideSignHeaders, after: receipt)
        XCTAssertEqual(credential?.confirmed, .remove)
        XCTAssertEqual(identity?.confirmed, receipt.request.retention.signingIdentities)
        XCTAssertEqual(providerState?.confirmed, receipt.request.retention.providerState)
        XCTAssertEqual(anisette?.confirmed, receipt.request.retention.anisetteHeaders)
        XCTAssertEqual(sideSign?.confirmed, receipt.request.retention.sideSignHeaders)
    }

    func assertNoEffects() async {
        let calls = await credentials.calls + identities.calls + provider.calls + configuration.calls
        XCTAssertTrue(calls.isEmpty)
    }
}

private actor LogoutTestEffect: AccountLogoutEffectPort {
    let allowed: Set<AccountLogoutEffect>
    let gate: LogoutTestGate?
    let unavailable: Set<AccountLogoutEffect>
    let wrongChoice: AccountLogoutEffect?
    let failCleanup: Bool
    private(set) var calls: [AccountLogoutEffect] = []
    private var observed: [AccountLogoutEffect: AccountLogoutEffectReadback] = [:]

    init(allowed: Set<AccountLogoutEffect>, gate: LogoutTestGate? = nil, unavailable: Set<AccountLogoutEffect> = [],
         wrongChoice: AccountLogoutEffect? = nil, failCleanup: Bool = false) {
        self.allowed = allowed
        self.gate = gate
        self.unavailable = unavailable
        self.wrongChoice = wrongChoice
        self.failCleanup = failCleanup
    }

    func applyLogoutEffect(_ effect: AccountLogoutEffect, after selection: AccountUnselectionReceipt) async throws {
        XCTAssertTrue(allowed.contains(effect))
        XCTAssertFalse(calls.contains(effect))
        calls.append(effect)
        if let gate { await gate.pause() }
        if failCleanup {
            let context = selection.request.context
            throw AccountRepositoryFailure.make(.persistenceFailure, operation: context.operation, scope: context.scope.scope)
        }
        guard !unavailable.contains(effect) else { return }
        let requested = effect.choice(in: selection.request.retention)
        let choice: ScopedMaterialRetention = wrongChoice == effect ? (requested == .remove ? .retainWithinOwnerScope : .remove) : requested
        observed[effect] = AccountLogoutEffectReadback(selection: selection, effect: effect, confirmed: choice)
    }

    func readLogoutEffect(_ effect: AccountLogoutEffect, after selection: AccountUnselectionReceipt) async throws -> AccountLogoutEffectReadback? {
        XCTAssertTrue(allowed.contains(effect))
        return observed[effect]
    }
}

private actor LogoutTestDecision: DecisionPort {
    let wrongGeneration: Bool
    private(set) var requests: [AccountLogoutRequest] = []

    init(wrongGeneration: Bool = false) { self.wrongGeneration = wrongGeneration }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        XCTFail("Logout requires exact retention disclosure")
        return answer(request, choice: .reject)
    }

    func request(_ prompt: AccountLogoutConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        XCTAssertEqual(interaction, .foreground)
        requests.append(prompt.logout)
        return answer(prompt.request, choice: .approve)
    }

    private func answer(_ request: DecisionRequest, choice: DecisionChoice) -> DecisionAnswer {
        let generations = wrongGeneration ? ContextGenerations(account: request.generations.account, session: SessionGeneration(rawValue: 99)) : request.generations
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: generations, choice: choice)
    }
}

private actor LogoutTestDrain: AccountLogoutDrainPort {
    let gate: LogoutTestGate?
    let reject: Bool
    private(set) var contexts: [AccountLogoutContext] = []

    init(gate: LogoutTestGate? = nil, reject: Bool = false) { self.gate = gate; self.reject = reject }

    func withDrainedAccountJobs<Result: Sendable>(_ context: AccountLogoutContext,
                                                 _ commit: @Sendable () async throws -> Result) async throws -> Result {
        contexts.append(context)
        if let gate { await gate.pause() }
        if reject { throw AccountRepositoryFailure.make(.userRejected, operation: context.operation, scope: context.scope.scope) }
        return try await commit()
    }
}

private actor LogoutTestGate {
    private var arrived = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var departure: CheckedContinuation<Void, Never>?

    func pause() async {
        arrived = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { departure = $0 }
    }

    func waitUntilEntered() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        departure?.resume()
        departure = nil
    }
}
