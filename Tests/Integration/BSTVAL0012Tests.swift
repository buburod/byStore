import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTVAL0012Tests: XCTestCase {
    func testRepeatedChallengeAndAccountRepairNeverInheritAnEarlierAcceptedCode() async throws {
        let f = try T02Context()
        let first = try f.waiting(operation: f.operation, revision: 1)
        let next = try f.repair(operation: f.replacement, revision: 2)
        let owner = T02AttemptOwner(first)
        let offer = TwoFactorMethods.Offer(method: .pushedCode)
        let factors = try TwoFactorMethods(progress: first, offers: [offer], maximumResends: 0, maximumAnswers: 2,
            clock: f.clock, current: { _ in await owner.progress }, dispatch: { submission, _ in
                await owner.publish(next)
                return .init(submission: submission, result: .codeAccepted)
            }, reconcile: { submission, _ in .init(submission: submission, result: .codeAccepted) })

        let waiting = try await factors.select(offer, interaction: .foreground)
        XCTAssertEqual(waiting, .waitingForCode(.pushedCode))
        await expect(.unknownOutcome) {
            _ = try await factors.answer(f.code(operation: f.operation, scope: f.scope), for: offer, interaction: .foreground)
        }
        let staleSubmission = await factors.pendingRecovery()
        XCTAssertEqual(staleSubmission?.challenge.operation, f.operation)

        let laterRepair = try f.repair(operation: f.retryOperation, revision: 3)
        let repair = try AccountRepair(progress: next, proposedDestination: nil, admittedHosts: ["developer.apple.com"],
            clock: f.clock, current: { _ in await owner.progress }, openBrowser: {
                AccountRepair.HandoffReceipt(handoff: $0, result: .opened)
            }, readHandoff: { handoff, _ in .init(handoff: handoff, result: .opened) }, authenticateAgain: { retry in
                guard retry.operation == laterRepair.operation else { throw T02UnexpectedEffect() }
                await owner.publish(laterRepair)
                return laterRepair
            }, readRetry: { _, _ in nil })
        let initial = try await repair.begin(interaction: .foreground, decisions: T02Continue())
        guard case .awaitingReturn(let handoff) = initial else { return XCTFail("Browser is only a repair handoff.") }
        let retry = AccountRepair.Retry(operation: f.retryOperation, scope: f.scope, deadline: f.deadline)
        let result = try await repair.resume(handoff, retry: retry, interaction: .foreground)
        XCTAssertEqual(result, .progress(laterRepair))
        let final = await owner.progress
        guard case .repairRequired(let requirement) = final.progress else {
            return XCTFail("Still-required repair must stay active.")
        }
        XCTAssertEqual(requirement.operation, f.retryOperation)
        XCTAssertNotEqual(requirement.operation.attemptID, f.operation.attemptID)
    }

    func testAnAnswerFromAnotherTeamDoesNotDispatchEvenWithTheSameAccountAndAttempt() async throws {
        let f = try T02Context()
        let active = try f.waiting(operation: f.operation, revision: 1)
        let offer = TwoFactorMethods.Offer(method: .pushedCode)
        let witness = T02Effects()
        let factors = try TwoFactorMethods(progress: active, offers: [offer], maximumResends: 0, maximumAnswers: 1,
            clock: f.clock, current: { _ in active }, dispatch: { submission, _ in
                await witness.record("answer dispatched")
                return .init(submission: submission, result: .codeAccepted)
            }, reconcile: { _, _ in throw T02UnexpectedEffect() })
        _ = try await factors.select(offer, interaction: .foreground)
        await expect(.staleGeneration) {
            _ = try await factors.answer(f.code(operation: f.operation, scope: f.otherTeam), for: offer,
                                         interaction: .foreground)
        }
        let calls = await witness.events
        XCTAssertTrue(calls.isEmpty)
    }

    func testSessionProbeForAnotherTeamReleasesItsLeaseWithoutAdoptingOrRetiringTheToken() async throws {
        let f = try T02Context()
        let effects = T02Effects()
        let providerID = ProviderID(rawValue: "t02-provider")
        let provider = try ProviderPolicyReference(providerID: providerID, revision: .init(rawValue: 1))
        let providerScope = ProviderScope(installationID: f.scope.installationID, owner: .account(f.scope.accountID),
            revision: ProviderRevision(providerID: providerID, configurationRevision: provider.revision,
                generation: .init(rawValue: 1)))
        let reference = try SessionReference(sessionID: .init(rawValue: f.uuid(9)), accountID: f.scope.accountID,
            accountGeneration: XCTUnwrap(f.scope.generations.account), sessionGeneration: XCTUnwrap(f.scope.generations.session),
            providerPolicy: provider)
        let revision = try StoreRevision(schemaID: .init(rawValue: f.uuid(10)), schemaVersion: 14, scope: f.scope.scope,
            generations: f.scope.generations, value: 4)
        let claim = try AppleAccountIdentityClaim(realmID: .init(rawValue: "apple"), dsid: .init(rawValue: "test-t02-dsid"))
        let credential = try SecretRef(id: f.uuid(11), owner: .accounts, purpose: .accountCredential,
            scope: Scope(installationID: f.scope.installationID, accountID: f.scope.accountID),
            generations: ContextGenerations(account: f.scope.generations.account, session: f.scope.generations.session),
            protectionClass: .accountCredential)
        let session = try AuthenticationSessionRecord(reference: reference, verifiedIdentity: .init(claim: claim),
            credentialReference: credential, installationID: f.scope.installationID, acquiredAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastAcceptedAt: nil, expiryEvidence: .unknown)
        let stored = SessionRestoreAndExpiry.Stored(record: session, revision: revision, selectionRevision: 7)
        let workflow = SessionRestoreAndExpiry(anisette: T02Provider(scope: providerScope, clock: f.clock, effects: effects),
            clock: f.clock, wallTime: { Date(timeIntervalSince1970: 1_700_000_100) }, read: { _ in .stored(stored) },
            currentProvider: { _ in providerScope }, probe: { request, _, lease in
                await effects.record("probe")
                return .init(operation: request.operation, session: request.session, scope: f.otherTeam,
                    provider: providerScope, leaseID: lease.leaseID, result: .accepted(claim))
            }, adopt: { _, _, _ in await effects.record("adopt"); throw T02UnexpectedEffect() },
            invalidate: { _, _, _ in await effects.record("invalidate") })
        let request = SessionRestoreAndExpiry.Request(operation: f.operation, scope: f.scope, session: reference,
            purpose: .portalRead, interaction: .foreground, deadline: f.deadline)
        await expect(.staleGeneration) { _ = try await workflow.restore(request) }
        let recorded = await effects.events
        XCTAssertEqual(recorded, ["acquire", "probe", "release"])
    }

    private func expect(_ expected: FailureCode, _ operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected a scoped failure.", file: file, line: line)
        } catch let problem as Failure {
            XCTAssertEqual(problem.code, expected, file: file, line: line)
            XCTAssertFalse(String(reflecting: problem).contains("test-t02-dsid"), file: file, line: line)
        } catch {
            XCTFail("Unexpected authentication result.", file: file, line: line)
        }
    }
}

private struct T02UnexpectedEffect: Error {}

private struct T02Context: Sendable {
    private struct Clock: MonotonicClock {
        func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20) }
    }

    let clock: any MonotonicClock = Clock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 80))
    let scope: AccountTeamScope
    let otherTeam: AccountTeamScope
    let operation: OperationIdentity
    let replacement: OperationIdentity
    let retryOperation: OperationIdentity

    init() throws {
        let installation = InstallationID(rawValue: Self.id(1))
        let account = AccountID(rawValue: Self.id(2))
        scope = try AccountTeamScope(installationID: installation, accountID: account,
            accountGeneration: .init(rawValue: 5), sessionGeneration: .init(rawValue: 8),
            teamID: .init(rawValue: "T02TEAM-A"), teamGeneration: .init(rawValue: 2))
        otherTeam = try AccountTeamScope(installationID: installation, accountID: account,
            accountGeneration: .init(rawValue: 5), sessionGeneration: .init(rawValue: 8),
            teamID: .init(rawValue: "T02TEAM-B"), teamGeneration: .init(rawValue: 2))
        let id = OperationID(rawValue: Self.id(3))
        operation = .init(operationID: id, attemptID: .init(rawValue: Self.id(4)))
        replacement = .init(operationID: id, attemptID: .init(rawValue: Self.id(5)))
        retryOperation = .init(operationID: id, attemptID: .init(rawValue: Self.id(6)))
    }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,value))
    }

    func uuid(_ value: UInt8) -> UUID { Self.id(value) }

    func waiting(operation: OperationIdentity, revision: UInt64) throws -> AccountChallengeProgress {
        let challenge = try ChallengeID(rawValue: Self.id(UInt8(revision + 20)), operation: operation, scope: scope,
            kind: .twoFactor, permittedMethods: [.pushedCode], deadline: deadline)
        return try AccountChallengeProgress(operation: operation, scope: scope, revision: revision, progress: .waiting(challenge))
    }

    func repair(operation: OperationIdentity, revision: UInt64) throws -> AccountChallengeProgress {
        let requirement = AccountRepairRequirement(id: Self.id(UInt8(revision + 40)), operation: operation, scope: scope,
            reason: .termsReview, deadline: deadline)
        return try AccountChallengeProgress(operation: operation, scope: scope, revision: revision,
                                            progress: .repairRequired(requirement))
    }

    func code(operation: OperationIdentity, scope: AccountTeamScope) -> SecretInput {
        SecretInput(id: Self.id(7), issuer: .appPresentation, intendedConsumer: .accounts, purpose: .accountChallenge,
            operation: operation, scope: scope.scope, generations: scope.generations, deadline: deadline)
    }
}

private actor T02AttemptOwner {
    private(set) var progress: AccountChallengeProgress
    init(_ progress: AccountChallengeProgress) { self.progress = progress }
    func publish(_ progress: AccountChallengeProgress) { self.progress = progress }
}

private actor T02Effects {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

private struct T02Continue: DecisionPort {
    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
              generations: request.generations, choice: .continueOperation)
    }
}

private struct T02Provider: AnisettePort {
    let scope: ProviderScope
    let clock: any MonotonicClock
    let effects: T02Effects

    func acquire(_ request: AnisetteRequest) async throws -> AnisetteLease {
        try request.validate(currentScope: scope, at: clock.now())
        await effects.record("acquire")
        return try AnisetteLease(request: request, headers: .init(), acquiredAt: clock.now())
    }

    func release(_ lease: AnisetteLease) async throws {
        guard lease.scope == scope else { throw T02UnexpectedEffect() }
        await effects.record("release")
    }

    func configure(_ candidate: ProviderConfiguration) async throws -> ProviderRevision { throw T02UnexpectedEffect() }
    func invalidate(_ scope: ProviderScope, reason: ProviderInvalidation) async {}
    func stageTransfer(_ candidate: AnisetteTransferCandidate) async throws -> OwnerApprovedProviderBatch {
        throw T02UnexpectedEffect()
    }
    func reset(_ scope: ProviderScope, retention: ADIRetention) async throws { throw T02UnexpectedEffect() }
}
