import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTACC0005Tests: XCTestCase {
    func testBrowserReturnStillRequiresRepairWhenFreshProofSaysSo() async throws {
        let f = try RepairFixture()
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        assertRedacted(handoff)
        XCTAssertEqual(handoff.destination, f.destination)
        let before = await f.authority.events
        XCTAssertEqual(before, ["open"])

        let result = try await actor.resume(handoff, retry: f.retry, interaction: .foreground)
        guard case .progress(let update) = result, case .repairRequired(let remaining) = update.progress else {
            return XCTFail("Browser return cannot resolve an outstanding repair.")
        }
        XCTAssertEqual(remaining.operation, f.retry.operation)
        XCTAssertEqual(remaining.reason, f.requirement.reason)
        let after = await f.authority.events
        XCTAssertEqual(after, ["open", "authenticate"])
        await expect(.staleGeneration, f) {
            _ = try await actor.resume(handoff, retry: f.retry, interaction: .foreground)
        }
    }

    func testOnlyFreshOwnerAuthenticationCanPublishVerifiedProgress() async throws {
        let f = try RepairFixture(mode: .resolved)
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        let result = try await actor.resume(handoff, retry: f.retry, interaction: .foreground)
        guard case .progress(let update) = result, case .succeeded(let snapshot) = update.progress else {
            return XCTFail("Expected current verified account progress.")
        }
        XCTAssertEqual(update.operation, f.retry.operation)
        XCTAssertEqual(update.scope, f.retry.scope)
        XCTAssertEqual(snapshot.reference.accountID, f.retry.scope.accountID)
        XCTAssertEqual(snapshot.status, .verified)
    }

    func testRepairFallbackUsesOnlyThePinnedApprovedHTTPSDestination() async throws {
        let f = try RepairFixture(useFallback: true)
        let handoff = try await approvedHandoff(f, f.workflow())
        XCTAssertEqual(handoff.destination.absoluteString, "https://developer.apple.com/account")
        XCTAssertThrowsError(try f.workflow(admittedHosts: ["account.apple.com"])) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
    }

    func testUnsafeOrUnapprovedDestinationsAreRejectedBeforeUserOrBrowserAction() async throws {
        let f = try RepairFixture()
        for raw in [
            "http://developer.apple.com/account", "https://developer.apple.com.evil.invalid/account",
            "https://user@developer.apple.com/account", "https://developer.apple.com:444/account",
            "javascript:alert(1)", "https://developer.apple.com/account?q=" + String(repeating: "a", count: 4_096)
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try f.workflow(destinationOverride: url)) {
                XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
            }
        }
        let answers = await f.decisions.requests
        let events = await f.authority.events
        XCTAssertTrue(answers.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }

    func testHeadlessAndExplicitDeferralCannotOpenOrAuthenticate() async throws {
        let f = try RepairFixture()
        let actor = try f.workflow()
        let headless = try await actor.begin(interaction: .backgroundReadOnly, decisions: f.decisions)
        XCTAssertEqual(headless, .deferred(f.requirement))
        let requests = await f.decisions.requests
        XCTAssertTrue(requests.isEmpty)
        let deferred = try await actor.begin(interaction: .foreground, decisions: RepairDecisions(choice: .deferOperation))
        XCTAssertEqual(deferred, .deferred(f.requirement))
        let handoff = try await approvedHandoff(f, actor)
        let headlessRetry = try await actor.resume(handoff, retry: f.retry, interaction: .backgroundReadOnly)
        XCTAssertEqual(headlessRetry, .deferred(f.requirement))
        let events = await f.authority.events
        XCTAssertEqual(events, ["open"])
    }

    func testExplicitCancellationLeavesRepairRequiredAndDoesNotOpen() async throws {
        let f = try RepairFixture()
        let actor = try f.workflow()
        let result = try await actor.begin(interaction: .foreground, decisions: RepairDecisions(choice: .cancelOperation))
        XCTAssertEqual(result, .cancelled(f.requirement))
        let current = try await f.authority.current()
        let events = await f.authority.events
        XCTAssertEqual(current, f.progress)
        XCTAssertTrue(events.isEmpty)
    }

    func testForeignStaleAndExpiredDecisionsDoNotOpenBrowser() async throws {
        let f = try RepairFixture()
        let actor = try f.workflow()
        await expect(.staleGeneration, f) {
            _ = try await actor.begin(interaction: .foreground, decisions: RepairDecisions(wrongRequest: true))
        }
        await expect(.staleGeneration, f) {
            _ = try await actor.begin(interaction: .foreground, decisions: RepairDecisions(afterPrompt: {
                try await f.authority.advanceOriginal()
            }))
        }
        let expiring = try RepairFixture()
        let expiringActor = try expiring.workflow()
        await expect(.deadlineExceeded, expiring) {
            _ = try await expiringActor.begin(interaction: .foreground, decisions: RepairDecisions(afterPrompt: {
                expiring.clock.advance(to: expiring.requirement.deadline.instant)
            }))
        }
        let events = await f.authority.events
        let otherEvents = await expiring.authority.events
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(otherEvents.isEmpty)
    }

    func testUnknownHandoffRequiresOriginalReadbackWithoutOpeningAgain() async throws {
        let f = try RepairFixture(mode: .unknownOpen)
        let actor = try f.workflow()
        await expect(.unknownOutcome, f) { _ = try await actor.begin(interaction: .foreground, decisions: f.decisions) }
        let pending = await actor.pendingHandoff()
        let exact = try XCTUnwrap(pending)
        await expect(.unknownOutcome, f) { _ = try await actor.begin(interaction: .foreground, decisions: f.decisions) }
        let result = try await actor.reconcileHandoff(exact, deadline: f.requirement.deadline)
        XCTAssertEqual(result, .awaitingReturn(exact))
        let events = await f.authority.events
        XCTAssertEqual(events, ["open", "read-handoff"])
    }

    func testRetryCannotUseAnotherScopeOrTheOriginalAuthenticationAttempt() async throws {
        let f = try RepairFixture()
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        let reused = AccountRepair.Retry(operation: f.requirement.operation, scope: f.retry.scope,
            deadline: f.retry.deadline)
        let different = try AccountTeamScope(installationID: f.retry.scope.installationID,
            accountID: .init(UUID()), accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2))
        let foreign = AccountRepair.Retry(operation: f.retry.operation, scope: different, deadline: f.retry.deadline)
        for retry in [reused, foreign] {
            await expect(.staleGeneration, f) { _ = try await actor.resume(handoff, retry: retry, interaction: .foreground) }
        }
        let events = await f.authority.events
        XCTAssertEqual(events, ["open"])
    }

    func testFreshAuthenticationMayRequireAnotherFactorWithoutGrantingAccountAuthority() async throws {
        let f = try RepairFixture(mode: .codeRequired)
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        let result = try await actor.resume(handoff, retry: f.retry, interaction: .foreground)
        guard case .progress(let update) = result, case .waiting(let challenge) = update.progress else {
            return XCTFail("The fresh attempt still requires a second factor.")
        }
        XCTAssertEqual(challenge.operation, f.retry.operation)
        XCTAssertEqual(challenge.scope, f.retry.scope)
        XCTAssertEqual(challenge.permittedMethods, [.trustedDevice])
    }

    func testDefinitiveAuthenticationRefusalLeavesTheOriginalRepairState() async throws {
        let f = try RepairFixture(mode: .rejectedAuthentication)
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        await expect(.userRejected, f) { _ = try await actor.resume(handoff, retry: f.retry, interaction: .foreground) }
        let pending = await actor.pendingRetry()
        let current = try await f.authority.current()
        XCTAssertNil(pending)
        XCTAssertEqual(current, f.progress)
    }

    func testUnavailableReadbackAfterAuthenticationRetainsTheExactRetry() async throws {
        let f = try RepairFixture(mode: .unavailableAfterAuthentication)
        let actor = try f.workflow()
        let handoff = try await approvedHandoff(f, actor)
        await expect(.unknownOutcome, f) { _ = try await actor.resume(handoff, retry: f.retry, interaction: .foreground) }
        let pending = await actor.pendingRetry()
        XCTAssertEqual(pending, f.retry)
        await f.authority.restoreReadback()
        let result = try await actor.reconcileRetry(f.retry, deadline: f.retry.deadline)
        guard case .progress(let update) = result, case .repairRequired = update.progress else {
            return XCTFail("The reconciled attempt still requires repair.")
        }
        let events = await f.authority.events
        XCTAssertEqual(events, ["open", "authenticate", "read-retry"])
    }

    private func approvedHandoff(_ f: RepairFixture, _ actor: AccountRepair) async throws -> AccountRepair.Handoff {
        let result = try await actor.begin(interaction: .foreground, decisions: f.decisions)
        guard case .awaitingReturn(let handoff) = result else { throw RepairFixtureError.missingHandoff }
        return handoff
    }

    private func expect(_ code: FailureCode, _ f: RepairFixture, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected a typed repair failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, code, file: file, line: line)
            if let attempt = problem.attemptID { XCTAssertEqual(attempt, f.requirement.operation.attemptID) }
            assertRedacted(problem)
        } catch {
            XCTFail("An unclassified error left the repair boundary.", file: file, line: line)
        }
    }

    private func assertRedacted<Value>(_ value: Value) {
        XCTAssertFalse(String(describing: value).contains("private-repair-context"))
        XCTAssertFalse(String(reflecting: value).contains("private-repair-context"))
    }
}

private enum RepairFixtureError: Error { case missingHandoff }

private struct RepairFixture: Sendable {
    let clock = RepairClock()
    let requirement: AccountRepairRequirement
    let progress: AccountChallengeProgress
    let retry: AccountRepair.Retry
    let destination: URL?
    let authority: RepairAuthority
    let decisions = RepairDecisions()

    init(mode: RepairAuthority.Mode = .stillRequired, useFallback: Bool = false) throws {
        let scope = try AccountTeamScope(installationID: .init(UUID()), accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 3), sessionGeneration: .init(rawValue: 4))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 300))
        requirement = .init(id: UUID(), operation: operation, scope: scope, reason: .termsReview, deadline: deadline)
        progress = try AccountChallengeProgress(operation: operation, scope: scope, revision: 3,
            progress: .repairRequired(requirement))
        let replacement = try AccountTeamScope(installationID: scope.installationID, accountID: scope.accountID,
            accountGeneration: .init(rawValue: 3), sessionGeneration: .init(rawValue: 5))
        retry = .init(operation: .init(operationID: operation.operationID, attemptID: .init(UUID())), scope: replacement,
            deadline: .init(instant: .init(uptimeNanoseconds: 250)))
        destination = useFallback ? nil : URL(string: "https://developer.apple.com/account/terms?context=private-repair-context")
        authority = RepairAuthority(progress: progress, mode: mode)
    }

    func workflow(destinationOverride: URL? = nil, admittedHosts: Set<String> = ["developer.apple.com"]) throws -> AccountRepair {
        try AccountRepair(progress: progress, proposedDestination: destinationOverride ?? destination,
            admittedHosts: admittedHosts, clock: clock, current: { _ in try await authority.current() },
            openBrowser: { await authority.open($0) }, readHandoff: { handoff, _ in await authority.read(handoff) },
            authenticateAgain: { try await authority.authenticate($0) },
            readRetry: { retry, _ in await authority.read(retry) })
    }
}

private actor RepairAuthority {
    enum Mode: Equatable, Sendable { case stillRequired, resolved, unknownOpen, unavailableAfterAuthentication, codeRequired, rejectedAuthentication }

    private var progress: AccountChallengeProgress
    private let mode: Mode
    private var cannotRead = false
    private(set) var events: [String] = []

    init(progress: AccountChallengeProgress, mode: Mode) {
        self.progress = progress
        self.mode = mode
    }

    func current() throws -> AccountChallengeProgress {
        if cannotRead {
            throw Failure(classification: .init(domain: .authentication, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
        }
        return progress
    }

    func open(_ handoff: AccountRepair.Handoff) -> AccountRepair.HandoffReceipt {
        events.append("open")
        return .init(handoff: handoff, result: mode == .unknownOpen ? .unknown : .opened)
    }

    func read(_ handoff: AccountRepair.Handoff) -> AccountRepair.HandoffReceipt {
        events.append("read-handoff")
        return .init(handoff: handoff, result: .opened)
    }

    func authenticate(_ retry: AccountRepair.Retry) throws -> AccountChallengeProgress {
        events.append("authenticate")
        if mode == .rejectedAuthentication {
            throw Failure(classification: .init(domain: .authentication, code: .userRejected, phase: .validating,
                retry: .userAction, effectCertainty: .unavailable, recoveryAction: .reauthenticate))
        }
        let result: ChallengeProgress
        if mode == .codeRequired {
            result = .waiting(try ChallengeID(rawValue: UUID(), operation: retry.operation, scope: retry.scope,
                kind: .twoFactor, permittedMethods: [.trustedDevice], deadline: retry.deadline))
        } else if mode == .resolved {
            let reference = try AccountReference(accountID: retry.scope.accountID, revision: .init(rawValue: 1),
                generation: XCTUnwrap(retry.scope.generations.account))
            let claim = try AppleAccountIdentityClaim(realmID: .init(rawValue: "apple"), dsid: .init(rawValue: "private-repair-context"))
            result = .succeeded(try AccountSnapshot(reference: reference,
                emailLocator: AccountEmailLocator(rawValue: "private-repair-context@example.invalid"), displayName: nil,
                verifiedIdentity: VerifiedAppleAccountIdentity(claim: claim), status: .verified,
                selectedMembership: nil, memberships: []))
        } else {
            result = .repairRequired(.init(id: UUID(), operation: retry.operation, scope: retry.scope, reason: .termsReview,
                                         deadline: retry.deadline))
        }
        progress = try AccountChallengeProgress(operation: retry.operation, scope: retry.scope,
                                                revision: progress.revision + 1, progress: result)
        if mode == .unavailableAfterAuthentication { cannotRead = true }
        return progress
    }

    func read(_ retry: AccountRepair.Retry) -> AccountChallengeProgress? {
        events.append("read-retry")
        return progress.operation == retry.operation ? progress : nil
    }

    func advanceOriginal() throws {
        progress = try AccountChallengeProgress(operation: progress.operation, scope: progress.scope,
                                                revision: progress.revision + 1, progress: progress.progress)
    }

    func restoreReadback() { cannotRead = false }
}

private actor RepairDecisions: DecisionPort {
    private let choice: DecisionChoice
    private let wrongRequest: Bool
    private let afterPrompt: (@Sendable () async throws -> Void)?
    private(set) var requests: [DecisionRequest] = []

    init(choice: DecisionChoice = .continueOperation, wrongRequest: Bool = false,
         afterPrompt: (@Sendable () async throws -> Void)? = nil) {
        self.choice = choice
        self.wrongRequest = wrongRequest
        self.afterPrompt = afterPrompt
    }

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        requests.append(request)
        try await afterPrompt?()
        return DecisionAnswer(requestID: wrongRequest ? .init(rawValue: UUID()) : request.id,
            operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: choice)
    }
}

private final class RepairClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value = MonotonicInstant(uptimeNanoseconds: 100)
    func now() -> MonotonicInstant { lock.withLock { value } }
    func advance(to next: MonotonicInstant) { lock.withLock { value = next } }
}
