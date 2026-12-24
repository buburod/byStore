import Foundation
import XCTest
import ByStoreDomain
#if os(iOS)
import SwiftUI
import UIKit
#endif
@testable import ByStore

@MainActor
final class BSTAPP0016Tests: XCTestCase {
    func testOwnerSnapshotsCoverZeroOneAndMultipleTeamsWithoutExposingEmail() throws {
        let fixture = AccountPresentationFixture()
        let emptyTeams = try fixture.snapshot(account: fixture.ids.account(1), generation: 4)
        let first = try fixture.membership(account: fixture.ids.account(1), membership: 11, team: 21, name: "Personal Team")
        let second = try fixture.membership(account: fixture.ids.account(1), membership: 12, team: 22, name: "Studio Team")
        let oneTeam = try fixture.snapshot(
            account: fixture.ids.account(1),
            generation: 5,
            memberships: [first],
            selectedMembership: first.reference
        )
        let multipleTeams = try fixture.snapshot(
            account: fixture.ids.account(1),
            generation: 5,
            memberships: [first, second],
            selectedMembership: first.reference
        )
        let port = AccountPortSpy(result: .success(emptyTeams))
        let model = try fixture.model(snapshots: [emptyTeams], active: emptyTeams.reference.accountID, port: port)

        XCTAssertEqual(model.currentAccount?.memberships.count, 0)
        model.updateOwnerState(
            accountSnapshots: [oneTeam],
            activeAccountID: oneTeam.reference.accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: oneTeam.reference.accountID, generation: 5)
        )
        XCTAssertEqual(model.currentAccount?.memberships.map(\.displayName), ["Personal Team"])
        model.updateOwnerState(
            accountSnapshots: [multipleTeams],
            activeAccountID: multipleTeams.reference.accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: multipleTeams.reference.accountID, generation: 5)
        )
        XCTAssertEqual(model.currentAccount?.memberships.map(\.displayName), ["Personal Team", "Studio Team"])
        XCTAssertEqual(model.currentAccount?.selectedMembership, first.reference)
        XCTAssertFalse(model.description.contains("private-account@example.invalid"))
        XCTAssertFalse(model.debugDescription.contains("private-account@example.invalid"))
    }

    func testLoginForwardsExactAttemptAndExistingDecisionPortAndPublishesOwnerSnapshot() async throws {
        let fixture = AccountPresentationFixture()
        let snapshot = try fixture.snapshot(account: fixture.ids.account(2), generation: 7)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let decisions = RecordingDecisionPort()
        var observedPassword: String?
        let model = try fixture.model(
            snapshots: [],
            active: nil,
            port: accountPort,
            decisions: decisions,
            loginScope: try fixture.loginScope(account: snapshot.reference.accountID, generation: 7),
            loginFactory: { operation, scope, email, password in
                observedPassword = password
                return try fixture.loginInput(operation: operation, scope: scope, email: email, password: password)
            }
        )

        let presentationID = openSignIn(model)
        model.submitLogin(email: "private-account@example.invalid", password: "password-sentinel-16", presentationID: presentationID)
        observedPassword = nil
        await model.waitForPendingRequest()

        let input = await accountPort.lastLoginInput()
        XCTAssertNotNil(input)
        XCTAssertEqual(input?.scope, try fixture.loginScope(account: snapshot.reference.accountID, generation: 7))
        XCTAssertEqual(input?.password.purpose, .accountCredential)
        XCTAssertEqual(model.activeAccountID, snapshot.reference.accountID)
        XCTAssertEqual(model.accountSnapshots, [snapshot])
        XCTAssertEqual(model.screen, .accounts)
        let requests = await decisions.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.attemptID, input?.operation.attemptID)
        let loginCount = await accountPort.loginCount()
        XCTAssertEqual(loginCount, 1)
        XCTAssertNil(observedPassword)
        XCTAssertFalse(model.description.contains("password-sentinel-16"))
    }

    func testLoginRejectsSnapshotFromDifferentAccountGeneration() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(2)
        let staleResult = try fixture.snapshot(account: accountID, generation: 8)
        let accountPort = AccountPortSpy(result: .success(staleResult))
        let model = try fixture.model(
            snapshots: [],
            active: nil,
            port: accountPort,
            loginScope: try fixture.loginScope(account: accountID, generation: 7)
        )

        model.submitLogin(email: "private-account@example.invalid", password: "one-use-secret", presentationID: openSignIn(model))
        await model.waitForPendingRequest()

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertTrue(model.accountSnapshots.isEmpty)
        XCTAssertNil(model.activeAccountID)
    }

    func testLateLoginSnapshotCannotReplaceNewerOwnerRevision() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(2)
        let current = try fixture.snapshot(account: accountID, generation: 7, revision: 2)
        let staleResult = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let accountPort = AccountPortSpy(result: .success(staleResult))
        let model = try fixture.model(
            snapshots: [current],
            active: accountID,
            port: accountPort,
            loginScope: try fixture.loginScope(account: accountID, generation: 7)
        )

        model.submitLogin(email: "private-account@example.invalid", password: "one-use-secret", presentationID: openSignIn(model))
        await model.waitForPendingRequest()

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.currentAccount?.reference.revision, current.reference.revision)
    }

    func testNewerChallengeProgressSupersedesSuspendedLoginCompletion() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(41)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let current = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let late = try fixture.snapshot(account: accountID, generation: 7, revision: 2)
        let port = AccountPortSpy(result: .success(late), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [current], active: accountID, port: port, loginScope: scope
        )

        let signInID = openSignIn(model)
        model.submitLogin(email: "account@example.invalid", password: "one-use-secret", presentationID: signInID)
        await port.waitUntilLoginStarts()
        let capturedInput = await port.lastLoginInput()
        let loginInput = try XCTUnwrap(capturedInput)
        let challenge = try fixture.challenge(operation: loginInput.operation, scope: scope, ordinal: 71)
        let progress = try fixture.progress(.waiting(challenge), revision: 1)

        model.updateOwnerState(
            accountSnapshots: [current], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )
        XCTAssertEqual(model.screen, .challenge)

        await port.completeSuspendedLogin(with: late)
        await port.waitUntilLoginReturns()
        await model.waitForPendingRequest()

        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, challenge)
        XCTAssertEqual(model.challengeProgress, progress)
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertFalse(model.isWorking)
    }

    func testNewerRepairProgressCannotBeReplacedByLateLoginFailure() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(42)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let current = try fixture.snapshot(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(current), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [current], active: accountID, port: port, loginScope: scope
        )

        let signInID = openSignIn(model)
        model.submitLogin(email: "account@example.invalid", password: "one-use-secret", presentationID: signInID)
        await port.waitUntilLoginStarts()
        let capturedInput = await port.lastLoginInput()
        let loginInput = try XCTUnwrap(capturedInput)
        let repair = fixture.repair(operation: loginInput.operation, scope: scope, ordinal: 72)
        let progress = try fixture.progress(.repairRequired(repair), revision: 1)

        model.updateOwnerState(
            accountSnapshots: [current], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )
        XCTAssertEqual(model.status, .recoveryRequired)

        await port.failSuspendedLogin(with: fixture.failure(.backendFailure, scope: scope.scope))
        await port.waitUntilLoginReturns()
        await model.waitForPendingRequest()

        XCTAssertEqual(model.screen, .repair)
        XCTAssertEqual(model.currentRepair, repair)
        XCTAssertEqual(model.challengeProgress, progress)
        XCTAssertEqual(model.status, .recoveryRequired)
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertFalse(model.isWorking)
    }

    func testNewerRepairProgressCannotBeReplacedByLateLoginCancellation() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(48)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let current = try fixture.snapshot(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(current), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [current], active: accountID, port: port, loginScope: scope
        )

        let signInID = openSignIn(model)
        model.submitLogin(email: "account@example.invalid", password: "one-use-secret", presentationID: signInID)
        await port.waitUntilLoginStarts()
        let capturedInput = await port.lastLoginInput()
        let loginInput = try XCTUnwrap(capturedInput)
        let repair = fixture.repair(operation: loginInput.operation, scope: scope, ordinal: 73)
        let progress = try fixture.progress(.repairRequired(repair), revision: 1)

        model.updateOwnerState(
            accountSnapshots: [current], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )
        await port.failSuspendedLogin(with: fixture.failure(.cancelled, scope: scope.scope))
        await port.waitUntilLoginReturns()
        await Task.yield()

        XCTAssertEqual(model.screen, .repair)
        XCTAssertEqual(model.currentRepair, repair)
        XCTAssertEqual(model.challengeProgress, progress)
        XCTAssertEqual(model.status, .recoveryRequired)
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertFalse(model.isWorking)
    }

    func testNewerAuthenticatedProgressSupersedesSuspendedLoginCompletion() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(49)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let original = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let authenticated = try fixture.snapshot(account: accountID, generation: 7, revision: 2)
        let late = try fixture.snapshot(account: accountID, generation: 7, revision: 3)
        let port = AccountPortSpy(result: .success(late), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [original], active: accountID, port: port, loginScope: scope
        )

        let signInID = openSignIn(model)
        model.submitLogin(email: "account@example.invalid", password: "one-use-secret", presentationID: signInID)
        await port.waitUntilLoginStarts()
        let capturedInput = await port.lastLoginInput()
        let loginInput = try XCTUnwrap(capturedInput)
        let progress = try AccountChallengeProgress(
            operation: loginInput.operation,
            scope: scope,
            revision: 1,
            progress: .succeeded(authenticated)
        )

        model.updateOwnerState(
            accountSnapshots: [authenticated], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )
        await port.completeSuspendedLogin(with: late)
        await port.waitUntilLoginReturns()
        await Task.yield()

        XCTAssertEqual(model.screen, .accounts)
        XCTAssertEqual(model.challengeProgress, progress)
        XCTAssertEqual(model.accountSnapshots, [authenticated])
        XCTAssertEqual(model.currentAccount?.reference, authenticated.reference)
        XCTAssertFalse(model.isWorking)
    }

    func testLateLoginCompletionCannotClearNewerChallengeResponseWorkingState() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(50)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let current = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let late = try fixture.snapshot(account: accountID, generation: 7, revision: 2)
        let port = AccountPortSpy(
            result: .success(late), suspendLogin: true, suspendChallenge: true
        )
        let model = try fixture.model(
            snapshots: [current], active: accountID, port: port, loginScope: scope
        )

        let signInID = openSignIn(model)
        model.submitLogin(email: "account@example.invalid", password: "one-use-secret", presentationID: signInID)
        await port.waitUntilLoginStarts()
        let capturedInput = await port.lastLoginInput()
        let loginInput = try XCTUnwrap(capturedInput)
        let first = try fixture.challenge(operation: loginInput.operation, scope: scope, ordinal: 74)
        let replacement = try fixture.challenge(operation: loginInput.operation, scope: scope, ordinal: 75)
        model.updateOwnerState(
            accountSnapshots: [current], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(first), revision: 1), loginScope: scope
        )

        let challengePresentationID = try XCTUnwrap(model.challengePresentationID)
        let actions = accountChallengePresentationActions(
            model: model,
            presentationID: challengePresentationID,
            presentationLifetimeID: model.presentationLifetimeID
        )
        actions.verify("current-challenge-secret")
        await port.waitUntilChallengeStarts()
        XCTAssertTrue(model.isWorking)

        await port.completeSuspendedLogin(with: late)
        await port.waitUntilLoginReturns()
        await Task.yield()

        XCTAssertTrue(model.isWorking, "The detached login completion must not clear the newer challenge request")
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, first)
        XCTAssertEqual(model.accountSnapshots, [current])

        await port.completeSuspendedChallenge(with: try fixture.progress(.waiting(replacement), revision: 2))
        await port.waitUntilChallengeReturns()
        await model.waitForPendingRequest()

        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, replacement)
        XCTAssertEqual(model.challengeProgress?.progress, .waiting(replacement))
        XCTAssertEqual(model.accountSnapshots, [current])
    }

    func testDismissedChallengeCallbackCannotReachReactivatedChallengeOrInput() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(51)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let challenge = try fixture.challenge(operation: fixture.operation(76), scope: scope, ordinal: 76)
        let port = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .waiting(challenge),
            port: port, loginScope: scope
        )
        let oldLifetimeID = model.presentationLifetimeID
        let oldPresentationID = try XCTUnwrap(model.challengePresentationID)
        let retainedActions = accountChallengePresentationActions(
            model: model,
            presentationID: oldPresentationID,
            presentationLifetimeID: oldLifetimeID
        )
        model.setChallengeAnswer("old-challenge-sentinel", presentationID: oldPresentationID)

        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        model.activatePresentationLifetime()

        let currentPresentationID = try XCTUnwrap(model.challengePresentationID)
        XCTAssertNotEqual(currentPresentationID, oldPresentationID)
        model.setChallengeAnswer("current-challenge-sentinel", presentationID: currentPresentationID)
        retainedActions.verify("old-callback-answer")
        retainedActions.cancel()

        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, challenge)
        XCTAssertEqual(model.challengeAnswerValue(for: currentPresentationID), "current-challenge-sentinel")
        XCTAssertEqual(model.challengeProgress?.progress, .waiting(challenge))
    }

    func testDismissedRepairCallbackCannotDismissReactivatedRepair() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(52)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let repair = fixture.repair(operation: fixture.operation(77), scope: scope, ordinal: 77)
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .repairRequired(repair),
            port: AccountPortSpy(result: .success(snapshot)), loginScope: scope
        )
        let oldLifetimeID = model.presentationLifetimeID
        let oldPresentationID = try XCTUnwrap(model.repairPresentationID)
        let retainedActions = accountRepairPresentationActions(
            model: model,
            presentationID: oldPresentationID,
            presentationLifetimeID: oldLifetimeID
        )

        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        model.activatePresentationLifetime()

        let currentPresentationID = try XCTUnwrap(model.repairPresentationID)
        XCTAssertNotEqual(currentPresentationID, oldPresentationID)
        retainedActions.dismiss()

        XCTAssertEqual(model.screen, .repair)
        XCTAssertEqual(model.currentRepair, repair)
        XCTAssertEqual(model.challengeProgress?.progress, .repairRequired(repair))
    }

    func testProgressRevisionFenceSurvivesAccountScopeReentry() throws {
        let fixture = AccountPresentationFixture()
        let accountA = fixture.ids.account(43)
        let accountB = fixture.ids.account(44)
        let snapshotA = try fixture.snapshot(account: accountA, generation: 7)
        let snapshotB = try fixture.snapshot(account: accountB, generation: 3)
        let scopeA = try fixture.loginScope(account: accountA, generation: 7)
        let scopeB = try fixture.loginScope(account: accountB, generation: 3)
        let operation = fixture.operation(73)
        let currentChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 73)
        let delayedChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 74)
        let model = try fixture.model(
            snapshots: [snapshotA, snapshotB], active: accountA,
            port: AccountPortSpy(result: .success(snapshotA)), loginScope: scopeA
        )

        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: try fixture.progress(.waiting(currentChallenge), revision: 10),
            loginScope: scopeA
        )
        XCTAssertEqual(model.currentChallenge, currentChallenge)

        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountB,
            challengeProgress: nil, loginScope: scopeB
        )
        XCTAssertEqual(model.screen, .accounts)

        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: try fixture.progress(.waiting(delayedChallenge), revision: 7),
            loginScope: scopeA
        )

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
    }

    func testTemporaryAccountSnapshotAbsenceDoesNotRetireDismissedProgressFence() throws {
        let fixture = AccountPresentationFixture()
        let accountA = fixture.ids.account(45)
        let accountB = fixture.ids.account(46)
        let snapshotA = try fixture.snapshot(account: accountA, generation: 7)
        let snapshotB = try fixture.snapshot(account: accountB, generation: 3)
        let scopeA = try fixture.loginScope(account: accountA, generation: 7)
        let scopeB = try fixture.loginScope(account: accountB, generation: 3)
        let operation = fixture.operation(75)
        let currentChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 75)
        let delayedChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 76)
        let model = try fixture.model(
            snapshots: [snapshotA, snapshotB], active: accountA,
            port: AccountPortSpy(result: .success(snapshotA)), loginScope: scopeA
        )

        let currentProgress = try fixture.progress(.waiting(currentChallenge), revision: 10)
        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: currentProgress, loginScope: scopeA
        )
        let dismissedPresentationID = try XCTUnwrap(model.challengePresentationID)
        model.dismissChallenge(presentationID: dismissedPresentationID)
        XCTAssertNil(model.currentChallenge)

        // A missing account snapshot is not an authoritative account-retirement event.
        model.updateOwnerState(
            accountSnapshots: [snapshotB], activeAccountID: accountB,
            challengeProgress: nil, loginScope: scopeB
        )
        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: nil, loginScope: scopeA
        )

        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: try fixture.progress(.waiting(delayedChallenge), revision: 7),
            loginScope: scopeA
        )

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
    }

    func testTemporaryTeamMembershipAbsenceDoesNotRetireProgressFence() throws {
        let fixture = AccountPresentationFixture()
        let accountA = fixture.ids.account(47)
        let accountB = fixture.ids.account(48)
        let membership = try fixture.membership(account: accountA, membership: 17, team: 27, name: "Temporary Team")
        let snapshotA = try fixture.snapshot(account: accountA, generation: 7, memberships: [membership])
        let snapshotAWithoutMembership = try fixture.snapshot(account: accountA, generation: 7, revision: 2)
        let snapshotAWithMembershipAgain = try fixture.snapshot(
            account: accountA, generation: 7, revision: 3, memberships: [membership]
        )
        let snapshotB = try fixture.snapshot(account: accountB, generation: 3)
        let accountScopeA = try fixture.loginScope(account: accountA, generation: 7)
        let scopeA = try AccountTeamScope(
            scope: Scope(
                installationID: accountScopeA.installationID,
                accountID: accountA,
                teamID: membership.reference.accountTeam.appleTeamID
            ),
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 7),
                session: SessionGeneration(rawValue: 5),
                team: TeamGeneration(rawValue: 4)
            )
        )
        let scopeB = try fixture.loginScope(account: accountB, generation: 3)
        let operation = fixture.operation(77)
        let currentChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 77)
        let delayedChallenge = try fixture.challenge(operation: operation, scope: scopeA, ordinal: 78)
        let model = try fixture.model(
            snapshots: [snapshotA, snapshotB], active: accountA,
            port: AccountPortSpy(result: .success(snapshotA)), loginScope: scopeA
        )

        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountA,
            challengeProgress: try fixture.progress(.waiting(currentChallenge), revision: 10),
            loginScope: scopeA
        )
        model.updateOwnerState(
            accountSnapshots: [snapshotAWithoutMembership, snapshotB], activeAccountID: accountB,
            challengeProgress: nil, loginScope: scopeB
        )
        model.updateOwnerState(
            accountSnapshots: [snapshotAWithMembershipAgain, snapshotB], activeAccountID: accountA,
            challengeProgress: nil, loginScope: scopeA
        )
        model.updateOwnerState(
            accountSnapshots: [snapshotAWithMembershipAgain, snapshotB], activeAccountID: accountA,
            challengeProgress: try fixture.progress(.waiting(delayedChallenge), revision: 7),
            loginScope: scopeA
        )

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
    }

    func testNewAccountGenerationReleasesOnlyTheObsoleteProgressFence() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(49)
        let oldSnapshot = try fixture.snapshot(account: accountID, generation: 7)
        let renewedSnapshot = try fixture.snapshot(account: accountID, generation: 8, revision: 2)
        let oldScope = try fixture.loginScope(account: accountID, generation: 7)
        let renewedScope = try fixture.loginScope(account: accountID, generation: 8)
        let oldOperation = fixture.operation(79)
        let oldChallenge = try fixture.challenge(operation: oldOperation, scope: oldScope, ordinal: 79)
        let renewedOperation = fixture.operation(80)
        let renewedChallenge = try fixture.challenge(operation: renewedOperation, scope: renewedScope, ordinal: 80)
        let model = try fixture.model(
            snapshots: [oldSnapshot], active: accountID,
            port: AccountPortSpy(result: .success(oldSnapshot)), loginScope: oldScope
        )

        model.updateOwnerState(
            accountSnapshots: [oldSnapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(oldChallenge), revision: 10),
            loginScope: oldScope
        )
        model.updateOwnerState(
            accountSnapshots: [renewedSnapshot], activeAccountID: accountID,
            challengeProgress: nil, loginScope: renewedScope
        )
        model.updateOwnerState(
            accountSnapshots: [renewedSnapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(renewedChallenge), revision: 1),
            loginScope: renewedScope
        )

        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, renewedChallenge)
        XCTAssertEqual(model.challengeProgress?.revision, 1)
        XCTAssertEqual(model.challengeProgress?.scope, renewedScope)
    }

    func testOlderGenerationCannotReturnAfterRenewalAndTemporarySnapshotAbsence() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(50)
        let generation7 = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let generation8 = try fixture.snapshot(account: accountID, generation: 8, revision: 2)
        let generation9 = try fixture.snapshot(account: accountID, generation: 9, revision: 3)
        let scope7 = try fixture.loginScope(account: accountID, generation: 7)
        let scope8 = try fixture.loginScope(account: accountID, generation: 8)
        let scope9 = try fixture.loginScope(account: accountID, generation: 9)
        let oldOperation = fixture.operation(81)
        let oldChallenge = try fixture.challenge(operation: oldOperation, scope: scope7, ordinal: 81)
        let oldProgress = try fixture.progress(.waiting(oldChallenge), revision: 10)
        let model = try fixture.model(
            snapshots: [generation7], active: accountID,
            port: AccountPortSpy(result: .success(generation7)), loginScope: scope7
        )

        model.updateOwnerState(
            accountSnapshots: [generation7], activeAccountID: accountID,
            challengeProgress: oldProgress, loginScope: scope7
        )
        XCTAssertEqual(model.currentChallenge, oldChallenge)

        // A newer owner generation makes generation 7's challenge revision fence obsolete.
        model.updateOwnerState(
            accountSnapshots: [generation8], activeAccountID: accountID,
            challengeProgress: nil, loginScope: scope8
        )
        XCTAssertNil(model.currentChallenge)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)
        XCTAssertEqual(model.retainedChallengeProgressFenceCount, 0)

        // An incomplete observation omits account 50; it does not retire generation 8.
        model.updateOwnerState(
            accountSnapshots: [], activeAccountID: nil,
            challengeProgress: nil, loginScope: nil
        )
        XCTAssertTrue(model.accountSnapshots.isEmpty)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)

        // The ordering fence survives a presentation-lifetime replacement.
        model.dismissView()
        model.activatePresentationLifetime()

        // A delayed generation 7 snapshot and its old challenge must not regain authority.
        model.updateOwnerState(
            accountSnapshots: [generation7], activeAccountID: accountID,
            challengeProgress: oldProgress, loginScope: scope7
        )
        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertTrue(model.accountSnapshots.isEmpty)
        XCTAssertNil(model.currentChallenge)
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)

        // The current generation can still progress after the stale observation is rejected.
        let currentOperation = fixture.operation(82)
        let currentChallenge = try fixture.challenge(operation: currentOperation, scope: scope9, ordinal: 82)
        model.updateOwnerState(
            accountSnapshots: [generation9], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(currentChallenge), revision: 1),
            loginScope: scope9
        )
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, currentChallenge)
        XCTAssertEqual(model.challengeProgress?.scope, scope9)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)
        XCTAssertEqual(model.retainedChallengeProgressFenceCount, 1)
    }

    func testRepeatedGenerationAdvancementKeepsOneBoundedAccountOrderingFence() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(51)
        let model = try fixture.model(
            snapshots: [try fixture.snapshot(account: accountID, generation: 1)],
            active: accountID,
            port: AccountPortSpy(result: .success(try fixture.snapshot(account: accountID, generation: 1))),
            loginScope: try fixture.loginScope(account: accountID, generation: 1)
        )

        for generation in 1...32 {
            let snapshot = try fixture.snapshot(
                account: accountID,
                generation: UInt64(generation),
                revision: UInt64(generation)
            )
            let scope = try fixture.loginScope(account: accountID, generation: UInt64(generation))
            let operation = fixture.operation(UInt32(100 + generation))
            let challenge = try fixture.challenge(
                operation: operation,
                scope: scope,
                ordinal: UInt32(100 + generation)
            )
            model.updateOwnerState(
                accountSnapshots: [snapshot],
                activeAccountID: accountID,
                challengeProgress: try fixture.progress(.waiting(challenge), revision: 1),
                loginScope: scope
            )
            XCTAssertEqual(model.currentChallenge, challenge)
            XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)
            XCTAssertEqual(model.retainedChallengeProgressFenceCount, 1)
        }

        model.updateOwnerState(
            accountSnapshots: [],
            activeAccountID: nil,
            challengeProgress: nil,
            loginScope: nil
        )
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)
        model.updateOwnerState(
            accountSnapshots: [try fixture.snapshot(account: accountID, generation: 31, revision: 31)],
            activeAccountID: accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: accountID, generation: 31)
        )
        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertTrue(model.accountSnapshots.isEmpty)

        let currentScope = try fixture.loginScope(account: accountID, generation: 33)
        let currentChallenge = try fixture.challenge(
            operation: fixture.operation(133), scope: currentScope, ordinal: 133
        )
        model.updateOwnerState(
            accountSnapshots: [try fixture.snapshot(account: accountID, generation: 33, revision: 33)],
            activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(currentChallenge), revision: 1),
            loginScope: currentScope
        )
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, currentChallenge)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, 1)
        XCTAssertEqual(model.retainedChallengeProgressFenceCount, 1)
    }

    func testRestoredSnapshotRejectsDelayedGenerationFromPriorObservationLifetime() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(52)
        let generation7 = try fixture.snapshot(account: accountID, generation: 7, revision: 1)
        let generation8 = try fixture.snapshot(account: accountID, generation: 8, revision: 2)
        let scope8 = try fixture.loginScope(account: accountID, generation: 8)
        let previousObservation = try fixture.model(
            snapshots: [generation8], active: accountID,
            port: AccountPortSpy(result: .success(generation8)), loginScope: scope8
        )
        previousObservation.dismissView()

        // A replacement presentation is seeded from the restored owner snapshot.
        let replacementObservation = try fixture.model(
            snapshots: [generation8], active: accountID,
            port: AccountPortSpy(result: .success(generation8)), loginScope: scope8
        )
        replacementObservation.updateOwnerState(
            accountSnapshots: [generation7], activeAccountID: accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: accountID, generation: 7)
        )

        XCTAssertEqual(replacementObservation.status, .failure(.staleGeneration))
        XCTAssertEqual(replacementObservation.accountSnapshots, [generation8])
        XCTAssertEqual(replacementObservation.currentAccount?.reference.generation, generation8.reference.generation)
    }

    func testSnapshotAbsenceCannotRelieveOrderingFenceCapacity() throws {
        let fixture = AccountPresentationFixture()
        let first = try fixture.snapshot(account: fixture.ids.account(1), generation: 1)
        let model = try fixture.model(
            snapshots: [first], active: first.reference.accountID,
            port: AccountPortSpy(result: .success(first)),
            loginScope: try fixture.loginScope(account: first.reference.accountID, generation: 1)
        )
        var current = first
        for index in 2...AccountPresentationModel.maximumAccountOrderingFenceCount + 1 {
            current = try fixture.snapshot(account: fixture.ids.account(UInt32(index)), generation: 1)
            model.updateOwnerState(
                accountSnapshots: [current],
                activeAccountID: current.reference.accountID,
                challengeProgress: nil,
                loginScope: nil
            )
            XCTAssertEqual(model.retainedAccountOrderingFenceCount, index - 1)
        }

        model.updateOwnerState(
            accountSnapshots: [], activeAccountID: nil,
            challengeProgress: nil, loginScope: nil
        )
        XCTAssertEqual(model.status, .failure(.unavailable))
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.activeAccountID, current.reference.accountID)
        XCTAssertEqual(model.retainedAccountOrderingFenceCount, AccountPresentationModel.maximumAccountOrderingFenceCount)
    }

    func testProgressFenceCapacityFailsClosedWithoutEvictingOlderScopes() throws {
        let fixture = AccountPresentationFixture()
        let capacity = AccountPresentationModel.maximumChallengeProgressFenceCount
        let firstAccountID = fixture.ids.account(1)
        let firstSnapshot = try fixture.snapshot(account: firstAccountID, generation: 7)
        let firstScope = try fixture.loginScope(account: firstAccountID, generation: 7)
        let firstOperation = fixture.operation(1)
        let firstChallenge = try fixture.challenge(operation: firstOperation, scope: firstScope, ordinal: 1)
        let model = try fixture.model(
            snapshots: [firstSnapshot], active: firstAccountID,
            port: AccountPortSpy(result: .success(firstSnapshot)), loginScope: firstScope
        )

        model.updateOwnerState(
            accountSnapshots: [firstSnapshot], activeAccountID: firstAccountID,
            challengeProgress: try fixture.progress(.waiting(firstChallenge), revision: 10),
            loginScope: firstScope
        )

        var lastAcceptedChallenge = firstChallenge
        for index in 2...capacity {
            let ordinal = UInt32(index)
            let accountID = fixture.ids.account(ordinal)
            let snapshot = try fixture.snapshot(account: accountID, generation: 7)
            let scope = try fixture.loginScope(account: accountID, generation: 7)
            let operation = fixture.operation(ordinal)
            let challenge = try fixture.challenge(operation: operation, scope: scope, ordinal: ordinal)
            model.updateOwnerState(
                accountSnapshots: [snapshot], activeAccountID: accountID,
                challengeProgress: try fixture.progress(.waiting(challenge), revision: 1),
                loginScope: scope
            )
            XCTAssertEqual(model.currentChallenge, challenge)
            lastAcceptedChallenge = challenge
        }

        let overflowOrdinal = UInt32(capacity + 1)
        let overflowAccountID = fixture.ids.account(overflowOrdinal)
        let overflowSnapshot = try fixture.snapshot(account: overflowAccountID, generation: 7)
        let overflowScope = try fixture.loginScope(account: overflowAccountID, generation: 7)
        let overflowOperation = fixture.operation(overflowOrdinal)
        let overflowChallenge = try fixture.challenge(
            operation: overflowOperation, scope: overflowScope, ordinal: overflowOrdinal
        )
        model.updateOwnerState(
            accountSnapshots: [overflowSnapshot], activeAccountID: overflowAccountID,
            challengeProgress: try fixture.progress(.waiting(overflowChallenge), revision: 1),
            loginScope: overflowScope
        )
        XCTAssertEqual(model.status, .failure(.unavailable))
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.currentChallenge, lastAcceptedChallenge)
        XCTAssertEqual(model.accountSnapshots.first?.reference.accountID, fixture.ids.account(UInt32(capacity)))

        let delayedChallenge = try fixture.challenge(operation: firstOperation, scope: firstScope, ordinal: 1001)
        model.updateOwnerState(
            accountSnapshots: [firstSnapshot], activeAccountID: firstAccountID,
            challengeProgress: try fixture.progress(.waiting(delayedChallenge), revision: 9),
            loginScope: firstScope
        )
        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
    }

    func testAccountRootCallbackRetainedAcrossDismissalCannotStartAnOperation() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(45)
        let targetID = fixture.ids.account(46)
        let membership = try fixture.membership(account: accountID, membership: 75, team: 76, name: "Team")
        let current = try fixture.snapshot(account: accountID, generation: 7, memberships: [membership])
        let target = try fixture.snapshot(account: targetID, generation: 3)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(current))
        let model = try fixture.model(
            snapshots: [current, target], active: accountID, port: port, loginScope: scope
        )
        let oldLifetimeID = model.presentationLifetimeID
        let retainedRootActions = accountRootPresentationActions(
            model: model,
            presentationLifetimeID: oldLifetimeID
        )

        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        retainedRootActions.signIn()
        retainedRootActions.restore()
        retainedRootActions.selectTeam(membership.reference)
        retainedRootActions.switchAccount()
        retainedRootActions.logout()
        await model.waitForPendingRequest()

        let loginCalls = await port.loginCount()
        let mutationCalls = await port.mutationCount()
        XCTAssertEqual(loginCalls, 0)
        XCTAssertEqual(mutationCalls, 0)
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.signInPresentation)
        XCTAssertNil(model.logoutPresentation)
        XCTAssertNil(model.switchPresentationID)

        model.activatePresentationLifetime()
        let currentLifetimeID = model.presentationLifetimeID
        XCTAssertNotEqual(currentLifetimeID, oldLifetimeID)
        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        XCTAssertTrue(model.isPresentationActive, "An older dismissal must not end the reopened view lifetime")

        let currentRootActions = accountRootPresentationActions(
            model: model,
            presentationLifetimeID: currentLifetimeID
        )
        currentRootActions.signIn()
        XCTAssertEqual(model.screen, .signIn)
        let presentation = try XCTUnwrap(model.signInPresentation)
        let signInActions = accountSignInPresentationActions(
            model: model,
            presentation: presentation,
            presentationLifetimeID: currentLifetimeID
        )
        model.setLoginEmail("current@example.invalid", presentationID: presentation.id)
        model.setLoginPassword("current-secret", presentationID: presentation.id)
        signInActions.submit()
        await model.waitForPendingRequest()

        let reopenedLoginCalls = await port.loginCount()
        XCTAssertEqual(reopenedLoginCalls, 1, "Fresh callbacks should be admitted after reopening")
    }

    func testDismissedSignInCallbackCannotReadOrConsumeReopenedCredentials() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(48)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(snapshot))
        var receivedCredentials: [(String, String)] = []
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, port: port, loginScope: scope,
            loginFactory: { operation, scope, email, password in
                receivedCredentials.append((email, password))
                return try fixture.loginInput(operation: operation, scope: scope, email: email, password: password)
            }
        )

        let oldLifetimeID = model.presentationLifetimeID
        let oldPresentationID = openSignIn(model)
        let oldPresentation = try XCTUnwrap(model.signInPresentation)
        model.setLoginEmail("old@example.invalid", presentationID: oldPresentationID)
        model.setLoginPassword("old-private-sentinel", presentationID: oldPresentationID)
        let retainedActions = accountSignInPresentationActions(
            model: model,
            presentation: oldPresentation,
            presentationLifetimeID: oldLifetimeID
        )

        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        XCTAssertNil(model.loginValues(for: oldPresentationID))
        model.activatePresentationLifetime()

        let currentLifetimeID = model.presentationLifetimeID
        let currentPresentationID = openSignIn(model)
        model.setLoginEmail("current@example.invalid", presentationID: currentPresentationID)
        model.setLoginPassword("current-private-sentinel", presentationID: currentPresentationID)

        retainedActions.submit()
        retainedActions.cancel()

        XCTAssertEqual(model.screen, .signIn)
        XCTAssertEqual(model.loginValues(for: currentPresentationID)?.email, "current@example.invalid")
        XCTAssertEqual(model.loginValues(for: currentPresentationID)?.password, "current-private-sentinel")
        XCTAssertTrue(receivedCredentials.isEmpty, "The expired callback must not read or submit current credentials")
        XCTAssertFalse(model.isWorking)

        let currentPresentation = try XCTUnwrap(model.signInPresentation)
        accountSignInPresentationActions(
            model: model,
            presentation: currentPresentation,
            presentationLifetimeID: currentLifetimeID
        ).submit()
        await model.waitForPendingRequest()

        XCTAssertEqual(receivedCredentials.count, 1)
        XCTAssertEqual(receivedCredentials.first?.0, "current@example.invalid")
        XCTAssertEqual(receivedCredentials.first?.1, "current-private-sentinel")
        let loginCalls = await port.loginCount()
        XCTAssertEqual(loginCalls, 1)
    }

    func testDismissedLogoutConfirmationCannotReachReopenedPresentation() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(49)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, port: port, loginScope: scope
        )
        let retention = LogoutRetention(
            signingIdentities: .remove,
            providerState: .retainWithinOwnerScope,
            anisetteHeaders: .remove,
            sideSignHeaders: .retainWithinOwnerScope
        )

        let oldLifetimeID = model.presentationLifetimeID
        let oldPresentationContext = await model.openLogoutForTesting()
        let oldPresentation = try XCTUnwrap(oldPresentationContext)

        let retainedActions = accountLogoutPresentationActions(
            model: model,
            presentation: oldPresentation,
            presentationLifetimeID: oldLifetimeID
        )

        model.dismissView(expectedPresentationLifetimeID: oldLifetimeID)
        model.activatePresentationLifetime()

        let currentLifetimeID = model.presentationLifetimeID
        let currentPresentationContext = await model.openLogoutForTesting()
        let currentPresentation = try XCTUnwrap(currentPresentationContext)

        XCTAssertNotEqual(currentPresentation.id, oldPresentation.id)
        retainedActions.confirm(retention)
        await model.waitForPendingRequest()

        XCTAssertEqual(model.screen, .logout)
        XCTAssertEqual(model.logoutPresentation, currentPresentation)
        XCTAssertEqual(model.activeAccountID, accountID)
        XCTAssertFalse(model.isWorking)
        let mutationCalls = await port.mutationCount()
        XCTAssertEqual(mutationCalls, 0, "The expired confirmation must not dispatch logout")
        XCTAssertEqual(model.presentationLifetimeID, currentLifetimeID)
    }

    func testSignInSubmissionReadsLatestFormInputAtCallbackInvocation() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(47)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let port = AccountPortSpy(result: .success(snapshot))
        var receivedCredentials: [(String, String)] = []
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, port: port, loginScope: scope,
            loginFactory: { operation, scope, email, password in
                receivedCredentials.append((email, password))
                return try fixture.loginInput(operation: operation, scope: scope, email: email, password: password)
            }
        )

        let presentationID = openSignIn(model)
        model.setLoginEmail("old@example.invalid", presentationID: presentationID)
        model.setLoginPassword("old-secret-sentinel", presentationID: presentationID)
        let presentation = try XCTUnwrap(model.signInPresentation)
        let actions = accountSignInPresentationActions(
            model: model, presentation: presentation,
            presentationLifetimeID: model.presentationLifetimeID
        )

        model.setLoginEmail("current@example.invalid", presentationID: presentationID)
        model.setLoginPassword("current-secret-sentinel", presentationID: presentationID)
        actions.submit()
        await model.waitForPendingRequest()

        XCTAssertEqual(receivedCredentials.count, 1)
        XCTAssertEqual(receivedCredentials.first?.0, "current@example.invalid")
        XCTAssertEqual(receivedCredentials.first?.1, "current-secret-sentinel")

        let nextPresentationID = openSignIn(model)
        model.setLoginEmail("next@example.invalid", presentationID: nextPresentationID)
        model.setLoginPassword("next-secret-sentinel", presentationID: nextPresentationID)
        actions.submit()
        XCTAssertEqual(
            model.loginValues(for: nextPresentationID)?.password,
            "next-secret-sentinel",
            "A stale submission callback must not read or clear the newer form"
        )
        let nextPresentation = try XCTUnwrap(model.signInPresentation)
        accountSignInPresentationActions(
            model: model,
            presentation: nextPresentation,
            presentationLifetimeID: model.presentationLifetimeID
        ).submit()
        await model.waitForPendingRequest()

        XCTAssertEqual(receivedCredentials.count, 2, "Duplicate or stale actions must not consume input twice")
        XCTAssertEqual(receivedCredentials.last?.0, "next@example.invalid")
        XCTAssertEqual(receivedCredentials.last?.1, "next-secret-sentinel")
    }

    func testOutOfOrderOwnerSnapshotDoesNotReplaceCurrentRevision() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let current = try fixture.snapshot(account: accountID, generation: 4, revision: 2)
        let stale = try fixture.snapshot(account: accountID, generation: 4, revision: 1)
        let model = try fixture.model(
            snapshots: [current],
            active: accountID,
            port: AccountPortSpy(result: .success(current))
        )

        model.updateOwnerState(
            accountSnapshots: [stale],
            activeAccountID: accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: accountID, generation: 4)
        )

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.activeAccountID, accountID)
    }

    func testAccountScopeChangeDetachesOldChallengePresentation() throws {
        let fixture = AccountPresentationFixture()
        let oldAccountID = fixture.ids.account(1)
        let newAccountID = fixture.ids.account(2)
        let oldScope = try fixture.loginScope(account: oldAccountID, generation: 4)
        let newScope = try fixture.loginScope(account: newAccountID, generation: 2)
        let oldSnapshot = try fixture.snapshot(account: oldAccountID, generation: 4)
        let newSnapshot = try fixture.snapshot(account: newAccountID, generation: 2)
        let challenge = try fixture.challenge(operation: fixture.operation(180), scope: oldScope, ordinal: 18)
        let model = try fixture.model(
            snapshots: [oldSnapshot],
            active: oldAccountID,
            progress: .waiting(challenge),
            port: AccountPortSpy(result: .success(oldSnapshot)),
            loginScope: oldScope
        )

        model.updateOwnerState(
            accountSnapshots: [oldSnapshot, newSnapshot],
            activeAccountID: newAccountID,
            challengeProgress: try fixture.progress(.waiting(challenge), revision: 1),
            loginScope: newScope
        )

        XCTAssertEqual(model.activeAccountID, newAccountID)
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
        XCTAssertNil(model.repairPresentationID)
    }

    func testAccountRecordRevisionChangeDoesNotResurrectConsumedChallengeUpdate() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 4)
        let first = try fixture.snapshot(account: accountID, generation: 4, revision: 1)
        let newer = try fixture.snapshot(account: accountID, generation: 4, revision: 2)
        let challenge = try fixture.challenge(operation: fixture.operation(189), scope: scope, ordinal: 31)
        let progress = try fixture.progress(.waiting(challenge), revision: 1)
        let model = try fixture.model(
            snapshots: [first], active: accountID, progress: .waiting(challenge),
            port: AccountPortSpy(result: .success(newer)), loginScope: scope
        )

        model.updateOwnerState(
            accountSnapshots: [newer], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )
        model.updateOwnerState(
            accountSnapshots: [newer], activeAccountID: accountID,
            challengeProgress: progress, loginScope: scope
        )

        XCTAssertEqual(model.accountSnapshots, [newer])
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
    }

    func testDuplicateOwnerSnapshotIdentityFailsClosedAtConstruction() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let snapshot = try fixture.snapshot(account: accountID, generation: 4)
        let model = AccountPresentationModel(
            accountSnapshots: [snapshot, snapshot],
            activeAccountID: accountID,
            challengeProgress: nil,
            loginScope: try fixture.loginScope(account: accountID, generation: 4),
            accountsPort: AccountPortSpy(result: .success(snapshot)),
            decisionPort: RecordingDecisionPort(),
            makeLoginInput: { operation, scope, email, password in
                try fixture.loginInput(operation: operation, scope: scope, email: email, password: password)
            },
            makeChallengeInput: { challenge, _ in
                fixture.secretInput(
                    operation: challenge.operation,
                    scope: challenge.scope,
                    purpose: .accountChallenge
                )
            }
        )

        XCTAssertEqual(model.status, .failure(.integrityFailure))
        XCTAssertTrue(model.accountSnapshots.isEmpty)
        XCTAssertNil(model.activeAccountID)
    }

    func testDuplicateLoginSubmissionDoesNotReplaceActiveStatusOrDispatchTwice() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(2)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [],
            active: nil,
            port: accountPort,
            loginScope: try fixture.loginScope(account: accountID, generation: 7)
        )

        let presentationID = openSignIn(model)
        model.submitLogin(email: "private-account@example.invalid", password: "first-secret", presentationID: presentationID)
        model.submitLogin(email: "private-account@example.invalid", password: "duplicate-secret", presentationID: presentationID)

        XCTAssertEqual(model.status, .working)
        await model.waitForPendingRequest()
        let loginCount = await accountPort.loginCount()
        XCTAssertEqual(loginCount, 1)
        XCTAssertEqual(model.activeAccountID, accountID)
    }

    func testMalformedLoginInputIsRejectedBeforeOwnerCallAndPreservesLastGoodSnapshot() async throws {
        let fixture = AccountPresentationFixture()
        let current = try fixture.snapshot(account: fixture.ids.account(1), generation: 3)
        let returned = try fixture.snapshot(account: fixture.ids.account(2), generation: 3)
        let accountPort = AccountPortSpy(result: .success(returned))
        let model = try fixture.model(
            snapshots: [current],
            active: current.reference.accountID,
            port: accountPort,
            loginFactory: { operation, scope, email, password in
                try fixture.loginInput(
                    operation: operation,
                    scope: scope,
                    email: email,
                    password: password,
                    passwordPurpose: .accountChallenge
                )
            }
        )

        model.submitLogin(email: "private-account@example.invalid", password: "private-password", presentationID: openSignIn(model))
        await model.waitForPendingRequest()

        XCTAssertEqual(model.status, .failure(.invalidInput))
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.activeAccountID, current.reference.accountID)
        let loginCount = await accountPort.loginCount()
        XCTAssertEqual(loginCount, 0)
    }

    func testRepeatedChallengesMintIndependentPresentationsAndRejectStaleCallbacks() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(41)
        let first = try fixture.challenge(operation: operation, scope: scope, ordinal: 1)
        let second = try fixture.challenge(operation: operation, scope: scope, ordinal: 2)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot), challengeResult: .waiting(second))
        var observedAnswer: String?
        let model = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            progress: .waiting(first),
            port: accountPort,
            loginScope: scope,
            challengeFactory: { challenge, answer in
                observedAnswer = answer
                return fixture.secretInput(
                    operation: challenge.operation,
                    scope: challenge.scope,
                    purpose: .accountChallenge
                )
            }
        )
        let oldPresentation = try XCTUnwrap(model.challengePresentationID)

        model.submitChallenge(answer: "code-sentinel-16", presentationID: oldPresentation)
        observedAnswer = nil
        await model.waitForPendingRequest()

        XCTAssertEqual(model.currentChallenge, second)
        XCTAssertNotEqual(model.challengePresentationID, oldPresentation)
        XCTAssertEqual(model.challengeProgress?.progress, .waiting(second))
        XCTAssertNil(observedAnswer)
        let firstChallengeCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(firstChallengeCount, 1)
        model.submitChallenge(answer: "stale-code", presentationID: oldPresentation)
        XCTAssertEqual(model.status, .failure(.staleGeneration))
        let finalChallengeCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(finalChallengeCount, 1)
    }

    func testDismissedChallengePresentationCannotSubmitAStaleAnswer() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let challenge = try fixture.challenge(operation: fixture.operation(181), scope: scope, ordinal: 19)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            progress: .waiting(challenge),
            port: accountPort,
            loginScope: scope
        )
        let presentationID = try XCTUnwrap(model.challengePresentationID)

        model.dismissChallenge(presentationID: presentationID)
        model.submitChallenge(answer: "dismissed-challenge-secret", presentationID: presentationID)
        await model.waitForPendingRequest()

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
        let challengeCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(challengeCount, 0)
    }

    func testReplacingChallengeScreenInvalidatesPreviousPresentationCallback() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let challenge = try fixture.challenge(operation: fixture.operation(182), scope: scope, ordinal: 20)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            progress: .waiting(challenge),
            port: accountPort,
            loginScope: scope
        )
        let presentationID = try XCTUnwrap(model.challengePresentationID)

        _ = openSignIn(model)
        model.submitChallenge(answer: "replaced-challenge-secret", presentationID: presentationID)
        await model.waitForPendingRequest()

        XCTAssertEqual(model.screen, .signIn)
        XCTAssertNil(model.currentChallenge)
        XCTAssertNil(model.challengePresentationID)
        let challengeCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(challengeCount, 0)
    }

    func testStaleChallengeUICallbackCannotDismissReplacement() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(183)
        let first = try fixture.challenge(operation: operation, scope: scope, ordinal: 21)
        let replacement = try fixture.challenge(operation: operation, scope: scope, ordinal: 22)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .waiting(first),
            port: accountPort, loginScope: scope
        )

        let callbackFromFirstPresentation = accountChallengePresentationActions(
            model: model,
            presentationID: try XCTUnwrap(model.challengePresentationID),
            presentationLifetimeID: model.presentationLifetimeID
        )
        let firstPresentation = try XCTUnwrap(model.challengePresentationID)
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(replacement), revision: 2), loginScope: scope
        )
        let replacementPresentation = try XCTUnwrap(model.challengePresentationID)
        model.setChallengeAnswer("replacement-code-sentinel", presentationID: replacementPresentation)
        callbackFromFirstPresentation.cancel()
        callbackFromFirstPresentation.verify("stale-code-sentinel")

        XCTAssertEqual(model.currentChallenge, replacement, "A's stale callback dismissed B")
        XCTAssertEqual(model.screen, .challenge)
        XCTAssertEqual(model.challengeAnswerValue(for: replacementPresentation), "replacement-code-sentinel")
        XCTAssertNotEqual(firstPresentation, replacementPresentation)
        let challengeCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(challengeCount, 0)
    }

    func testCurrentChallengeUICallbackSubmitsOnceAndAdvancesOwnerRevision() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(186)
        let challengeA = try fixture.challenge(operation: operation, scope: scope, ordinal: 27)
        let challengeB = try fixture.challenge(operation: operation, scope: scope, ordinal: 28)
        let challengeC = try fixture.challenge(operation: operation, scope: scope, ordinal: 29)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let port = AccountPortSpy(
            result: .success(snapshot),
            challengeResult: .waiting(challengeC),
            challengeResultRevision: 3
        )
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .waiting(challengeA),
            port: port, loginScope: scope
        )
        let staleID = try XCTUnwrap(model.challengePresentationID)
        let staleActions = accountChallengePresentationActions(
            model: model, presentationID: staleID,
            presentationLifetimeID: model.presentationLifetimeID
        )
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(challengeB), revision: 2), loginScope: scope
        )
        let currentID = try XCTUnwrap(model.challengePresentationID)
        model.setChallengeAnswer("current-challenge-answer", presentationID: currentID)
        staleActions.verify("stale-challenge-answer")
        staleActions.cancel()
        XCTAssertEqual(model.challengeAnswerValue(for: currentID), "current-challenge-answer")
        let staleAnswerCount = await port.challengeAnswerCount()
        XCTAssertEqual(staleAnswerCount, 0)

        let currentActions = accountChallengePresentationActions(
            model: model, presentationID: currentID,
            presentationLifetimeID: model.presentationLifetimeID
        )
        let answer = model.challengeAnswerValue(for: currentID)
        currentActions.verify(answer)
        currentActions.verify(answer)
        await model.waitForPendingRequest()

        let submittedAnswerCount = await port.challengeAnswerCount()
        XCTAssertEqual(submittedAnswerCount, 1)
        XCTAssertEqual(model.currentChallenge, challengeC)
        XCTAssertEqual(model.challengeProgress?.revision, 3)
        XCTAssertEqual(model.challengeProgress?.progress, .waiting(challengeC))
        XCTAssertEqual(model.challengeAnswerValue(for: currentID), "")
    }

    func testDismissedChallengeDoesNotReappearAfterReplacementProgress() throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(184)
        let first = try fixture.challenge(operation: operation, scope: scope, ordinal: 23)
        let second = try fixture.challenge(operation: operation, scope: scope, ordinal: 24)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .waiting(first),
            port: AccountPortSpy(result: .success(snapshot)), loginScope: scope
        )

        let firstPresentation = try XCTUnwrap(model.challengePresentationID)
        model.dismissChallenge(presentationID: firstPresentation)
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(second), revision: 2), loginScope: scope
        )
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(first), revision: 1), loginScope: scope
        )

        XCTAssertEqual(model.currentChallenge, second, "A delayed update replaced newer challenge B")
        XCTAssertEqual(model.screen, .challenge)
    }

    func testCurrentRepairCanBeRepeatedAndOldRepairCallbackCannotDismissIt() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 7)
        let operation = fixture.operation(187)
        let first = fixture.repair(operation: operation, scope: scope, ordinal: 3)
        let second = fixture.repair(operation: operation, scope: scope, ordinal: 4)
        let third = fixture.repair(operation: operation, scope: scope, ordinal: 5)
        let snapshot = try fixture.snapshot(account: accountID, generation: 7)
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .repairRequired(first),
            port: AccountPortSpy(result: .success(snapshot)), loginScope: scope
        )
        let firstID = try XCTUnwrap(model.repairPresentationID)
        let firstActions = accountRepairPresentationActions(model: model, presentationID: firstID)
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.repairRequired(second), revision: 2), loginScope: scope
        )
        firstActions.dismiss()
        XCTAssertEqual(model.currentRepair, second)

        let secondID = try XCTUnwrap(model.repairPresentationID)
        accountRepairPresentationActions(model: model, presentationID: secondID).dismiss()
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.repairRequired(third), revision: 3), loginScope: scope
        )
        XCTAssertEqual(model.currentRepair, third, "A newly issued repair requirement must remain presentable")
        XCTAssertEqual(model.screen, .repair)
    }

    func testCredentialCollectedInOneScopeCannotBeSubmittedUnderAnotherScope() async throws {
        let fixture = AccountPresentationFixture()
        let accountA = fixture.ids.account(1)
        let accountB = fixture.ids.account(2)
        let snapshotA = try fixture.snapshot(account: accountA, generation: 4)
        let snapshotB = try fixture.snapshot(account: accountB, generation: 2)
        let scopeA = try fixture.loginScope(account: accountA, generation: 4)
        let scopeB = try fixture.loginScope(account: accountB, generation: 2)
        let accountPort = AccountPortSpy(result: .success(snapshotB))
        var factoryCalls: [(AccountTeamScope, String)] = []
        let model = try fixture.model(
            snapshots: [snapshotA], active: accountA, port: accountPort, loginScope: scopeA,
            loginFactory: { operation, scope, email, password in
                factoryCalls.append((scope, password))
                return try fixture.loginInput(operation: operation, scope: scope, email: email, password: password)
            }
        )

        let signInID = openSignIn(model)
        model.setLoginEmail("a@example.invalid", presentationID: signInID)
        model.setLoginPassword("account-A-password-sentinel", presentationID: signInID)
        // The text/password came from the A form before the owner context changes.
        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountB,
            challengeProgress: nil, loginScope: scopeB
        )
        XCTAssertNil(model.loginValues(for: signInID), "A's form values remained readable after switching to B")
        model.submitLogin(email: "a@example.invalid", password: "account-A-password-sentinel", presentationID: signInID)
        await model.waitForPendingRequest()

        XCTAssertTrue(factoryCalls.isEmpty, "A's credential reached the input factory under B's scope")
        let loginCount = await accountPort.loginCount()
        XCTAssertEqual(loginCount, 0)
    }

    func testChallengeReplacementDetachesSuspendedEarlierResponse() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(185)
        let first = try fixture.challenge(operation: operation, scope: scope, ordinal: 25)
        let replacement = try fixture.challenge(operation: operation, scope: scope, ordinal: 26)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot), suspendChallenge: true)
        let model = try fixture.model(
            snapshots: [snapshot], active: accountID, progress: .waiting(first),
            port: accountPort, loginScope: scope
        )

        let firstPresentation = try XCTUnwrap(model.challengePresentationID)
        model.submitChallenge(answer: "first-answer-sentinel", presentationID: firstPresentation)
        await accountPort.waitUntilChallengeStarts()
        model.updateOwnerState(
            accountSnapshots: [snapshot], activeAccountID: accountID,
            challengeProgress: try fixture.progress(.waiting(replacement), revision: 2), loginScope: scope
        )
        await accountPort.completeSuspendedChallenge(with: try fixture.progress(.waiting(first), revision: 1))
        await model.waitForPendingRequest()

        XCTAssertEqual(model.currentChallenge, replacement, "A's completion replaced authoritative challenge B")
        XCTAssertEqual(model.challengeProgress?.progress, .waiting(replacement))
    }

    func testLateChallengeSuccessRepairFailureAndWithdrawalCannotRegressNewProgress() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)

        for outcome in 0..<4 {
            let operation = fixture.operation(200 + UInt32(outcome))
            let first = try fixture.challenge(operation: operation, scope: scope, ordinal: 30 + UInt32(outcome) * 2)
            let replacement = try fixture.challenge(operation: operation, scope: scope, ordinal: 31 + UInt32(outcome) * 2)
            let port = AccountPortSpy(result: .success(snapshot), suspendChallenge: true)
            let model = try fixture.model(
                snapshots: [snapshot], active: accountID, progress: .waiting(first),
                port: port, loginScope: scope
            )

            model.submitChallenge(answer: "late-answer-sentinel", presentationID: try XCTUnwrap(model.challengePresentationID))
            await port.waitUntilChallengeStarts()

            if outcome == 3 {
                model.updateOwnerState(
                    accountSnapshots: [snapshot], activeAccountID: accountID,
                    challengeProgress: nil, loginScope: scope
                )
            } else {
                model.updateOwnerState(
                    accountSnapshots: [snapshot], activeAccountID: accountID,
                    challengeProgress: try fixture.progress(.waiting(replacement), revision: 2),
                    loginScope: scope
                )
            }

            switch outcome {
            case 0:
                await port.completeSuspendedChallenge(with: try AccountChallengeProgress(
                    operation: operation,
                    scope: scope,
                    revision: 3,
                    progress: .succeeded(snapshot)
                ))
            case 1:
                let repair = fixture.repair(operation: operation, scope: scope, ordinal: 90)
                await port.completeSuspendedChallenge(with: try fixture.progress(.repairRequired(repair), revision: 3))
            case 2:
                await port.failSuspendedChallenge(with: fixture.failure(.backendFailure, scope: scope.scope))
            default:
                await port.completeSuspendedChallenge(with: try fixture.progress(.waiting(first), revision: 1))
            }
            await port.waitUntilChallengeReturns()
            await model.waitForPendingRequest()

            if outcome == 3 {
                XCTAssertNil(model.currentChallenge, "A completion restored progress after owner withdrawal")
                XCTAssertNil(model.challengePresentationID)
                XCTAssertEqual(model.screen, .accounts)
            } else {
                XCTAssertEqual(model.currentChallenge, replacement, "A's completion regressed newer owner progress")
                XCTAssertEqual(model.challengeProgress?.progress, .waiting(replacement))
                XCTAssertEqual(model.screen, .challenge)
            }
            XCTAssertEqual(model.accountSnapshots, [snapshot])
        }
    }

    func testStaleLogoutConfirmationCannotFollowSelectedAccount() async throws {
        let fixture = AccountPresentationFixture()
        let accountA = fixture.ids.account(1)
        let accountB = fixture.ids.account(2)
        let snapshotA = try fixture.snapshot(account: accountA, generation: 4)
        let snapshotB = try fixture.snapshot(account: accountB, generation: 2)
        let scopeA = try fixture.loginScope(account: accountA, generation: 4)
        let scopeB = try fixture.loginScope(account: accountB, generation: 2)
        let accountPort = AccountPortSpy(result: .success(snapshotB))
        let model = try fixture.model(
            snapshots: [snapshotA, snapshotB], active: accountA,
            port: accountPort, loginScope: scopeA
        )
        let retention = LogoutRetention(
            signingIdentities: .remove,
            providerState: .retainWithinOwnerScope,
            anisetteHeaders: .remove,
            sideSignHeaders: .retainWithinOwnerScope
        )

        let logoutPresentationContext = await model.openLogoutForTesting()
        let logoutPresentation = try XCTUnwrap(logoutPresentationContext)

        let delayedConfirmation = accountLogoutPresentationActions(model: model, presentation: logoutPresentation)
        model.updateOwnerState(
            accountSnapshots: [snapshotA, snapshotB], activeAccountID: accountB,
            challengeProgress: nil, loginScope: scopeB
        )
        delayedConfirmation.confirm(retention)
        await model.waitForPendingRequest()

        let mutationCount = await accountPort.mutationCount()
        XCTAssertEqual(mutationCount, 0, "A's confirmation logged out the newly selected account")
        XCTAssertNil(model.logoutRetentionValue(for: logoutPresentation.id), "Retention choices survived their invalidated account context")
        XCTAssertEqual(model.activeAccountID, accountB)
    }

    func testChallengeInputFromDifferentAttemptIsRejectedBeforeOwnerCall() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let challenge = try fixture.challenge(operation: fixture.operation(63), scope: scope, ordinal: 5)
        let snapshot = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            progress: .waiting(challenge),
            port: accountPort,
            loginScope: scope,
            challengeFactory: { _, _ in
                fixture.secretInput(
                    operation: fixture.operation(64),
                    scope: scope,
                    purpose: .accountChallenge
                )
            }
        )
        let presentationID = try XCTUnwrap(model.challengePresentationID)

        model.submitChallenge(answer: "wrong-attempt-code", presentationID: presentationID)

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        let answerCount = await accountPort.challengeAnswerCount()
        XCTAssertEqual(answerCount, 0)
        XCTAssertEqual(model.accountSnapshots, [snapshot])
    }

    func testChallengeSuccessRejectsDifferentAccountGeneration() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let operation = fixture.operation(61)
        let challenge = try fixture.challenge(operation: operation, scope: scope, ordinal: 3)
        let current = try fixture.snapshot(account: accountID, generation: 9)
        let staleResult = try fixture.snapshot(account: accountID, generation: 10)
        let accountPort = AccountPortSpy(result: .success(current), challengeResult: .succeeded(staleResult))
        let model = try fixture.model(
            snapshots: [current],
            active: accountID,
            progress: .waiting(challenge),
            port: accountPort,
            loginScope: scope
        )
        let presentationID = try XCTUnwrap(model.challengePresentationID)

        model.submitChallenge(answer: "challenge-secret", presentationID: presentationID)
        await model.waitForPendingRequest()

        XCTAssertEqual(model.status, .failure(.staleGeneration))
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.activeAccountID, accountID)
        XCTAssertEqual(model.currentChallenge, challenge)
    }

    func testCurrentChallengeSuccessPublishesMatchingOwnerSnapshot() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let scope = try fixture.loginScope(account: accountID, generation: 9)
        let challenge = try fixture.challenge(operation: fixture.operation(62), scope: scope, ordinal: 4)
        let current = try fixture.snapshot(account: accountID, generation: 9)
        let accepted = try fixture.snapshot(account: accountID, generation: 9)
        let accountPort = AccountPortSpy(result: .success(current), challengeResult: .succeeded(accepted))
        let model = try fixture.model(
            snapshots: [current],
            active: accountID,
            progress: .waiting(challenge),
            port: accountPort,
            loginScope: scope
        )
        let presentationID = try XCTUnwrap(model.challengePresentationID)

        model.submitChallenge(answer: "one-use-code", presentationID: presentationID)
        await model.waitForPendingRequest()

        XCTAssertEqual(model.accountSnapshots, [accepted])
        XCTAssertEqual(model.activeAccountID, accountID)
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertEqual(model.status, .idle)
    }

    func testRepairRequirementsArePresentedWithoutInventingAnOwnerMutation() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let accountScope = try fixture.loginScope(account: accountID, generation: 12)
        let first = fixture.repair(operation: fixture.operation(51), scope: accountScope, ordinal: 1)
        let second = fixture.repair(operation: fixture.operation(52), scope: accountScope, ordinal: 2)
        let snapshot = try fixture.snapshot(account: accountID, generation: 12)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            progress: .repairRequired(first),
            port: accountPort,
            loginScope: accountScope
        )
        let oldPresentation = try XCTUnwrap(model.repairPresentationID)

        model.updateOwnerState(
            accountSnapshots: [snapshot],
            activeAccountID: accountID,
            challengeProgress: try fixture.progress(.repairRequired(second), revision: 2),
            loginScope: accountScope
        )

        XCTAssertEqual(model.screen, .repair)
        XCTAssertEqual(model.currentRepair, second)
        XCTAssertNotEqual(model.repairPresentationID, oldPresentation)
        let currentPresentation = try XCTUnwrap(model.repairPresentationID)
        let oldActions = accountRepairPresentationActions(model: model, presentationID: oldPresentation)
        let currentActions = accountRepairPresentationActions(model: model, presentationID: currentPresentation)
        oldActions.dismiss()
        XCTAssertEqual(model.screen, .repair)
        XCTAssertEqual(model.currentRepair, second)
        currentActions.dismiss()
        XCTAssertEqual(model.screen, .accounts)
        XCTAssertNil(model.currentRepair)
        XCTAssertNil(model.repairPresentationID)
        let mutationCount = await accountPort.mutationCount()
        XCTAssertEqual(mutationCount, 0)
    }

    func testTeamSelectionUsesSnapshotGenerationAndWaitsForOwnerReadback() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let membership = try fixture.membership(account: accountID, membership: 61, team: 62, name: "Team")
        let snapshot = try fixture.snapshot(
            account: accountID,
            generation: 18,
            memberships: [membership]
        )
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(snapshots: [snapshot], active: accountID, port: accountPort)

        model.selectTeam(membership.reference.membershipID)
        await model.waitForPendingRequest()

        let selectedMembership = await accountPort.lastSelectedMembership()
        let selectedGeneration = await accountPort.lastExpectedGeneration()
        XCTAssertEqual(selectedMembership, membership.reference.membershipID)
        XCTAssertEqual(selectedGeneration, 18)
        XCTAssertEqual(model.status, .waitingForOwnerState)
        XCTAssertNil(model.currentAccount?.selectedMembership)
    }

    func testSwitchDuringSuspendedLoginCannotPublishLateAccountResult() async throws {
        let fixture = AccountPresentationFixture()
        let currentID = fixture.ids.account(1)
        let switchTargetID = fixture.ids.account(2)
        let loginResultID = fixture.ids.account(3)
        let current = try fixture.snapshot(account: currentID, generation: 2)
        let switchTarget = try fixture.snapshot(account: switchTargetID, generation: 2)
        let lateLoginResult = try fixture.snapshot(account: loginResultID, generation: 2)
        let accountPort = AccountPortSpy(result: .success(lateLoginResult), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [current, switchTarget],
            active: currentID,
            port: accountPort,
            loginScope: try fixture.loginScope(account: loginResultID, generation: 2)
        )

        _ = openSignIn(model)
        model.submitLogin(email: "private@example.invalid", password: "temporary-password")
        await accountPort.waitUntilLoginStarts()
        model.showSwitchAccount()
        model.switchAccount(to: switchTargetID, policy: .requireExplicitReplan)
        await model.waitForPendingRequest()
        await accountPort.completeSuspendedLogin(with: lateLoginResult)
        await accountPort.waitUntilLoginReturns()

        let switchedAccount = await accountPort.lastSwitchedAccount()
        let drainPolicy = await accountPort.lastDrainPolicy()
        XCTAssertEqual(switchedAccount, switchTargetID)
        XCTAssertEqual(drainPolicy, .requireExplicitReplan)
        XCTAssertFalse(model.accountSnapshots.contains(where: { $0.reference.accountID == loginResultID }))
        XCTAssertEqual(model.activeAccountID, currentID)
        XCTAssertEqual(model.status, .waitingForOwnerState)
    }

    func testLogoutForwardsAllRetentionChoicesAndUsesOwnerReceipt() async throws {
        let fixture = AccountPresentationFixture()
        let snapshot = try fixture.snapshot(account: fixture.ids.account(1), generation: 2)
        let accountPort = AccountPortSpy(result: .success(snapshot))
        let model = try fixture.model(snapshots: [snapshot], active: snapshot.reference.accountID, port: accountPort)
        let retention = LogoutRetention(
            signingIdentities: .remove,
            providerState: .retainWithinOwnerScope,
            anisetteHeaders: .remove,
            sideSignHeaders: .retainWithinOwnerScope
        )

        let logoutPresentationContext = await model.openLogoutForTesting()
        let logoutPresentation = try XCTUnwrap(logoutPresentationContext)

        model.setSigningIdentityRetention(retention.signingIdentities, presentationID: logoutPresentation.id)
        model.setProviderStateRetention(retention.providerState, presentationID: logoutPresentation.id)
        model.setAnisetteHeaderRetention(retention.anisetteHeaders, presentationID: logoutPresentation.id)
        model.setSideSignHeaderRetention(retention.sideSignHeaders, presentationID: logoutPresentation.id)
        let boundRetention = try XCTUnwrap(model.logoutRetentionValue(for: logoutPresentation.id))
        let actions = accountLogoutPresentationActions(model: model, presentation: logoutPresentation)
        actions.confirm(boundRetention)
        actions.confirm(boundRetention)
        await model.waitForPendingRequest()

        let storedRetention = await accountPort.lastLogoutRetention()
        let receipt = await accountPort.lastLogoutReceipt()
        XCTAssertEqual(storedRetention, retention)
        XCTAssertTrue(receipt?.accountCredentialsRemoved ?? false)
        XCTAssertNil(model.activeAccountID)
        XCTAssertEqual(model.status, .signedOut)
        XCTAssertEqual(model.accountSnapshots, [snapshot])
    }

    func testRejectedAndUnknownOutcomesPreserveLastGoodStateAndRedactErrors() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let snapshot = try fixture.snapshot(account: accountID, generation: 5)
        let currentScope = try fixture.loginScope(account: accountID, generation: 5)
        let rejectedPort = AccountPortSpy(result: .failure(fixture.failure(.backendFailure, scope: currentScope.scope)))
        let rejected = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            port: rejectedPort,
            loginScope: currentScope
        )
        rejected.submitLogin(email: "private-account@example.invalid", password: "secret-sentinel")
        await rejected.waitForPendingRequest()
        XCTAssertEqual(rejected.status, .failure(.backendFailure))
        XCTAssertEqual(rejected.accountSnapshots, [snapshot])
        XCTAssertFalse(String(reflecting: rejected).contains("secret-sentinel"))
        XCTAssertFalse(String(describing: fixture.failure(.backendFailure, scope: currentScope.scope)).contains("private-account"))

        let uncertainPort = AccountPortSpy(result: .failure(fixture.failure(.unknownOutcome, scope: nil)))
        let uncertain = try fixture.model(
            snapshots: [snapshot],
            active: accountID,
            port: uncertainPort,
            loginScope: currentScope
        )
        uncertain.submitLogin(email: "private-account@example.invalid", password: "another-secret")
        await uncertain.waitForPendingRequest()
        XCTAssertEqual(uncertain.status, .recoveryRequired)
        XCTAssertEqual(uncertain.accountSnapshots, [snapshot])
        let loginCount = await uncertainPort.loginCount()
        XCTAssertEqual(loginCount, 1)
    }

    func testRejectedExpiredStorageAndPartialOutcomesPreserveLastGoodState() async throws {
        let fixture = AccountPresentationFixture()
        let accountID = fixture.ids.account(1)
        let snapshot = try fixture.snapshot(account: accountID, generation: 6)
        let scope = try fixture.loginScope(account: accountID, generation: 6)
        let cases: [(FailureCode, AccountPresentationStatus)] = [
            (.userRejected, .failure(.userRejected)),
            (.deadlineExceeded, .failure(.deadlineExceeded)),
            (.persistenceFailure, .failure(.persistenceFailure)),
            (.partialEffect, .recoveryRequired)
        ]

        for (index, testCase) in cases.enumerated() {
            let port = AccountPortSpy(
                result: .failure(fixture.failure(testCase.0, scope: scope.scope))
            )
            let model = try fixture.model(
                snapshots: [snapshot],
                active: accountID,
                port: port,
                loginScope: scope
            )

            model.submitLogin(email: "private-account@example.invalid", password: "transient-\(index)")
            await model.waitForPendingRequest()

            XCTAssertEqual(model.status, testCase.1)
            XCTAssertEqual(model.accountSnapshots, [snapshot])
            XCTAssertEqual(model.activeAccountID, accountID)
            let loginCount = await port.loginCount()
            XCTAssertEqual(loginCount, 1)
        }
    }

    func testDismissalCancelsPresentationTaskAndIgnoresLateOwnerCompletion() async throws {
        let fixture = AccountPresentationFixture()
        let currentID = fixture.ids.account(1)
        let lateID = fixture.ids.account(2)
        let current = try fixture.snapshot(account: currentID, generation: 1)
        let late = try fixture.snapshot(account: lateID, generation: 1)
        let accountPort = AccountPortSpy(result: .success(late), suspendLogin: true)
        let model = try fixture.model(
            snapshots: [current],
            active: currentID,
            port: accountPort,
            loginScope: try fixture.loginScope(account: lateID, generation: 1)
        )

        model.showSignIn()
        model.submitLogin(email: "private@example.invalid", password: "one-use-secret")
        await accountPort.waitUntilLoginStarts()
        model.dismissView()
        await accountPort.completeSuspendedLogin(with: late)
        await accountPort.waitUntilLoginReturns()

        XCTAssertEqual(model.status, .cancelled)
        XCTAssertEqual(model.accountSnapshots, [current])
        XCTAssertEqual(model.activeAccountID, currentID)
    }

    func testTypedOwnerProjectionAndInputContractsAreSendableAndRedacted() throws {
        requireSendable(AccountSnapshot.self)
        requireSendable(AccountTeamScope.self)
        requireSendable(ChallengeProgress.self)
        requireSendable(LogoutRetention.self)
        let fixture = AccountPresentationFixture()
        let snapshot = try fixture.snapshot(account: fixture.ids.account(1), generation: 1)
        XCTAssertEqual(snapshot.description, "AccountSnapshot(<redacted>)")
        XCTAssertEqual(snapshot.debugDescription, snapshot.description)
#if os(iOS)
        XCTAssertTrue(AccountView.accessibilityContract.contains("account.password"))
        XCTAssertTrue(AccountView.accessibilityContract.contains("account.challenge.answer"))
        XCTAssertTrue(AccountView.accessibilityContract.contains("account.logout.confirm"))
#endif
    }

#if os(iOS)
    func testRenderedSignInAndChallengeFieldsUseSecureInput() async throws {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            throw XCTSkip("A foreground application scene is required for hosted accessibility inspection")
        }
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.emailField], "Apple Account email")
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.passwordField], "Password")
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.signInSubmit], "Continue with Apple Account")
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.challengeSubmit], "Verify account")
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.challengeDismiss], "Cancel verification")
        XCTAssertEqual(AccountControlAccessibility.labels[AccountControlAccessibility.logoutConfirm], "Confirm sign out")

        let signInWindow = UIWindow(windowScene: scene)
        signInWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let signInHost = UIHostingController(rootView: AccountSignInAccessibilityHost())
        signInWindow.rootViewController = signInHost
        signInWindow.makeKeyAndVisible()
        defer { signInWindow.isHidden = true }
        signInHost.view.layoutIfNeeded()
        await Task.yield()
        let signInViews = allDescendants(of: signInHost.view)
        let signInFields = signInViews.compactMap { $0 as? UITextField }
        let inventory = signInFields.map {
            "secure=\($0.isSecureTextEntry),contentType=\($0.textContentType?.rawValue ?? "-")"
        }.joined(separator: ";")
        XCTAssertGreaterThanOrEqual(signInFields.count, 2, "Expected rendered username/password UIKit fields; inventory=\(inventory)")
        let email = try XCTUnwrap(signInFields.first { $0.textContentType == .username }, inventory)
        XCTAssertFalse(email.accessibilityValue?.contains("email-accessibility-sentinel") ?? false)
        let password = try XCTUnwrap(signInFields.first { $0.isSecureTextEntry }, inventory)
        XCTAssertTrue(password.isSecureTextEntry)
        XCTAssertFalse(password.accessibilityValue?.contains("password-accessibility-sentinel") ?? false)
        signInWindow.isHidden = true

        let challengeWindow = UIWindow(windowScene: scene)
        challengeWindow.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let challengeHost = UIHostingController(rootView: AccountChallengeAccessibilityHost())
        challengeWindow.rootViewController = challengeHost
        challengeWindow.makeKeyAndVisible()
        defer { challengeWindow.isHidden = true }
        challengeHost.view.layoutIfNeeded()
        await Task.yield()

        let challengeViews = allDescendants(of: challengeHost.view)
        let answer = try XCTUnwrap(challengeViews
            .compactMap { $0 as? UITextField }
            .first { $0.isSecureTextEntry })
        XCTAssertTrue(answer.isSecureTextEntry)
        XCTAssertFalse(answer.accessibilityValue?.contains("challenge-accessibility-sentinel") ?? false)

        challengeWindow.isHidden = true
    }
#endif
}

private struct AccountPresentationFixture {
    let ids = DeterministicTestIdentifiers(namespace: 16)

    func loginScope(account: AccountID, generation: UInt64) throws -> AccountTeamScope {
        try AccountTeamScope(
            installationID: ids.installation(),
            accountID: account,
            accountGeneration: AccountGeneration(rawValue: generation)
        )
    }

    func operation(_ ordinal: UInt32) -> OperationIdentity {
        OperationIdentity(operationID: ids.operation(ordinal), attemptID: ids.attempt(ordinal))
    }

    func loginInput(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        email: String,
        password: String,
        passwordPurpose: ProtectedValuePurpose = .accountCredential
    ) throws -> LoginInput {
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        let secret = SecretInput(
            id: ids.account(101).rawValue,
            issuer: .appPresentation,
            intendedConsumer: .accounts,
            purpose: passwordPurpose,
            operation: operation,
            scope: scope.scope,
            generations: scope.generations,
            deadline: deadline
        )
        return LoginInput(
            operation: operation,
            scope: scope,
            emailLocator: try AccountEmailLocator(rawValue: email),
            password: secret,
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "fixture-provider"),
                revision: ProviderConfigurationRevision(rawValue: 1)
            ),
            deadline: deadline,
            interactionPolicy: .foreground
        )
    }

    func secretInput(
        operation: OperationIdentity,
        scope: AccountTeamScope,
        purpose: ProtectedValuePurpose
    ) -> SecretInput {
        SecretInput(
            id: ids.account(102).rawValue,
            issuer: .appPresentation,
            intendedConsumer: .accounts,
            purpose: purpose,
            operation: operation,
            scope: scope.scope,
            generations: scope.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        )
    }

    func challenge(operation: OperationIdentity, scope: AccountTeamScope, ordinal: UInt32) throws -> ChallengeID {
        try ChallengeID(
            rawValue: ids.account(200 + ordinal).rawValue,
            operation: operation,
            scope: scope,
            kind: .twoFactor,
            permittedMethods: [.sms, .trustedDevice],
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        )
    }

    func progress(_ progress: ChallengeProgress, revision: UInt64) throws -> AccountChallengeProgress {
        switch progress {
        case .waiting(let challenge):
            try AccountChallengeProgress(
                operation: challenge.operation, scope: challenge.scope,
                revision: revision, progress: progress
            )
        case .repairRequired(let requirement):
            try AccountChallengeProgress(
                operation: requirement.operation, scope: requirement.scope,
                revision: revision, progress: progress
            )
        case .succeeded:
            throw Failure(classification: FailureClassification(
                domain: .authentication, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none
            ))
        }
    }

    func repair(operation: OperationIdentity, scope: AccountTeamScope, ordinal: UInt32) -> AccountRepairRequirement {
        AccountRepairRequirement(
            id: ids.account(300 + ordinal).rawValue,
            operation: operation,
            scope: scope,
            reason: .verificationRequired,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100_000))
        )
    }

    func membership(account: AccountID, membership: UInt32, team: UInt32, name: String) throws -> TeamMembershipSnapshot {
        let reference = TeamMembershipReference(
            membershipID: TeamMembershipID(rawValue: ids.account(membership).rawValue),
            accountTeam: AccountTeamKey(accountID: account, appleTeamID: AppleTeamID(rawValue: "TEAM\(team)")),
            revision: TeamMembershipRevision(rawValue: 1)
        )
        return try TeamMembershipSnapshot(
            reference: reference,
            displayName: name,
            kind: .organization,
            program: .paid,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_016)
        )
    }

    func snapshot(
        account: AccountID,
        generation: UInt64,
        revision: UInt64 = 1,
        memberships: [TeamMembershipSnapshot] = [],
        selectedMembership: TeamMembershipReference? = nil
    ) throws -> AccountSnapshot {
        try AccountSnapshot(
            reference: AccountReference(
                accountID: account,
                revision: AccountRecordRevision(rawValue: revision),
                generation: AccountGeneration(rawValue: generation)
            ),
            emailLocator: AccountEmailLocator(rawValue: "private-account@example.invalid"),
            displayName: "Test Account",
            verifiedIdentity: nil,
            status: .signedOut,
            selectedMembership: selectedMembership,
            memberships: memberships
        )
    }

    @MainActor
    func model(
        snapshots: [AccountSnapshot],
        active: AccountID?,
        progress: ChallengeProgress? = nil,
        port: AccountPortSpy,
        decisions: any DecisionPort = RecordingDecisionPort(),
        loginScope: AccountTeamScope? = nil,
        loginFactory: @escaping AccountLoginInputFactory = { operation, scope, email, password in
            try AccountPresentationFixture().loginInput(operation: operation, scope: scope, email: email, password: password)
        },
        challengeFactory: @escaping AccountChallengeInputFactory = { challenge, _ in
            AccountPresentationFixture().secretInput(
                operation: challenge.operation,
                scope: challenge.scope,
                purpose: .accountChallenge
            )
        }
    ) throws -> AccountPresentationModel {
        var resolvedLoginScope = loginScope
        if resolvedLoginScope == nil,
           let active,
           let snapshot = snapshots.first(where: { $0.reference.accountID == active }) {
            resolvedLoginScope = try self.loginScope(
                account: active,
                generation: snapshot.reference.generation.rawValue
            )
        }
        return AccountPresentationModel(
            accountSnapshots: snapshots,
            activeAccountID: active,
            challengeProgress: try progress.map { try self.progress($0, revision: 1) },
            loginScope: resolvedLoginScope,
            accountsPort: port,
            decisionPort: decisions,
            makeLoginInput: loginFactory,
            makeChallengeInput: challengeFactory
        )
    }

    func failure(_ code: FailureCode, scope: Scope?) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .authentication,
                code: code,
                phase: .awaitingDecision,
                retry: code == .unknownOutcome ? .afterReconciliation : .newAttempt,
                effectCertainty: code == .unknownOutcome ? .unknown : .unavailable,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .startNewAttempt
            ),
            scope: scope
        )
    }
}

private actor RecordingDecisionPort: DecisionPort {
    private(set) var requests: [DecisionRequest] = []

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        requests.append(request)
        return DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: request.attemptID,
            generations: request.generations,
            choice: .approve
        )
    }
}

private actor AccountPortSpy: AccountsPort {
    private let result: Result<AccountSnapshot, Failure>
    private let challengeResult: ChallengeProgress?
    private let challengeResultRevision: UInt64
    private let suspendLogin: Bool
    private let suspendChallenge: Bool
    private var loginInput: LoginInput?
    private var loginCalls = 0
    private var challengeCalls = 0
    private var mutationCalls = 0
    private var selectedMembership: TeamMembershipID?
    private var selectedGeneration: UInt64?
    private var switchedAccount: AccountID?
    private var drainPolicy: DrainPolicy?
    private var logoutRetention: LogoutRetention?
    private var logoutReceipt: LogoutReceipt?
    private var loginStarted = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var loginContinuation: CheckedContinuation<AccountSnapshot, any Error>?
    private var returnedLoginWaiters: [CheckedContinuation<Void, Never>] = []
    private var loginReturned = false
    private var challengeStarted = false
    private var challengeStartWaiter: CheckedContinuation<Void, Never>?
    private var challengeContinuation: CheckedContinuation<AccountChallengeProgress, any Error>?
    private var challengeReturned = false
    private var challengeReturnWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        result: Result<AccountSnapshot, Failure>,
        challengeResult: ChallengeProgress? = nil,
        challengeResultRevision: UInt64 = 2,
        suspendLogin: Bool = false,
        suspendChallenge: Bool = false
    ) {
        self.result = result
        self.challengeResult = challengeResult
        self.challengeResultRevision = challengeResultRevision
        self.suspendLogin = suspendLogin
        self.suspendChallenge = suspendChallenge
    }

    func login(_ input: LoginInput, decisions: DecisionPort) async throws -> AccountSnapshot {
        loginCalls += 1
        loginInput = input
        defer {
            loginReturned = true
            returnedLoginWaiters.forEach { $0.resume() }
            returnedLoginWaiters.removeAll()
        }
        let request = try DecisionRequest(
            id: DecisionID(rawValue: input.password.id),
            operationID: input.operation.operationID,
            attemptID: input.operation.attemptID,
            generations: input.scope.generations,
            deadline: input.deadline,
            choices: [.approve, .reject]
        )
        _ = try await decisions.request(request, interaction: input.interactionPolicy)

        let value: AccountSnapshot
        if suspendLogin {
            loginStarted = true
            startWaiter?.resume()
            startWaiter = nil
            value = try await withCheckedThrowingContinuation { loginContinuation = $0 }
        } else {
            value = try result.get()
        }
        return value
    }

    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress {
        challengeCalls += 1
        if suspendChallenge {
            challengeStarted = true
            challengeStartWaiter?.resume()
            challengeStartWaiter = nil
            defer {
                challengeReturned = true
                challengeReturnWaiters.forEach { $0.resume() }
                challengeReturnWaiters.removeAll()
            }
            return try await withCheckedThrowingContinuation { challengeContinuation = $0 }
        }
        return try AccountChallengeProgress(
            operation: challenge.operation,
            scope: challenge.scope,
            revision: challengeResultRevision,
            progress: challengeResult ?? .waiting(challenge)
        )
    }

    func restore(_ account: AccountID) async throws -> SessionStatus {
        .invalidated(SessionReference(
            sessionID: SessionID(rawValue: UUID()),
            accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1),
            sessionGeneration: SessionGeneration(rawValue: 1),
            providerPolicy: try ProviderPolicyReference(
                providerID: ProviderID(rawValue: "fixture-provider"),
                revision: ProviderConfigurationRevision(rawValue: 1)
            )
        ))
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        throw Failure(classification: FailureClassification(
            domain: .authentication,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }

    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws {
        mutationCalls += 1
        selectedMembership = membership
        selectedGeneration = expectedGeneration
    }

    func invalidate(_ account: AccountID, reason: SessionInvalidation) async {}

    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws {
        mutationCalls += 1
        switchedAccount = account
        drainPolicy = policy
    }

    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch {
        throw Failure(classification: FailureClassification(
            domain: .authentication,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }

    func prepareLogout(_ account: AccountReference, operation: OperationIdentity) async throws -> AccountLogoutContext {
        let scope = try AccountPresentationFixture().loginScope(account: account.accountID, generation: account.generation.rawValue)
        return try AccountLogoutContext(account: account, scope: scope, selectionRevision: 7, operation: operation,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)))
    }

    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt {
        mutationCalls += 1
        logoutRetention = request.retention
        let receipt = try LogoutReceipt(request: request,
            accountGeneration: request.context.account.generation.successor(),
            sessionGeneration: request.context.scope.generations.session?.successor())
        logoutReceipt = receipt
        return receipt
    }

    func waitUntilLoginStarts() async {
        guard !loginStarted else { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func waitUntilChallengeStarts() async {
        guard !challengeStarted else { return }
        await withCheckedContinuation { challengeStartWaiter = $0 }
    }

    func completeSuspendedChallenge(with progress: AccountChallengeProgress) {
        challengeContinuation?.resume(returning: progress)
        challengeContinuation = nil
    }

    func failSuspendedChallenge(with failure: Failure) {
        challengeContinuation?.resume(throwing: failure)
        challengeContinuation = nil
    }

    func waitUntilChallengeReturns() async {
        guard !challengeReturned else { return }
        await withCheckedContinuation { challengeReturnWaiters.append($0) }
    }

    func completeSuspendedLogin(with snapshot: AccountSnapshot) {
        loginContinuation?.resume(returning: snapshot)
        loginContinuation = nil
    }

    func failSuspendedLogin(with failure: Failure) {
        loginContinuation?.resume(throwing: failure)
        loginContinuation = nil
    }

    func waitUntilLoginReturns() async {
        guard !loginReturned else { return }
        await withCheckedContinuation { returnedLoginWaiters.append($0) }
    }

    func lastLoginInput() -> LoginInput? { loginInput }
    func loginCount() -> Int { loginCalls }
    func challengeAnswerCount() -> Int { challengeCalls }
    func mutationCount() -> Int { mutationCalls }
    func lastSelectedMembership() -> TeamMembershipID? { selectedMembership }
    func lastExpectedGeneration() -> UInt64? { selectedGeneration }
    func lastSwitchedAccount() -> AccountID? { switchedAccount }
    func lastDrainPolicy() -> DrainPolicy? { drainPolicy }
    func lastLogoutRetention() -> LogoutRetention? { logoutRetention }
    func lastLogoutReceipt() -> LogoutReceipt? { logoutReceipt }
}

@MainActor
private extension AccountPresentationModel {
    func showSignIn() {
        showSignIn(expectedAccount: currentAccount?.reference, expectedScope: loginScope)
    }

    func submitLogin(email: String, password: String) {
        if signInPresentation == nil {
            showSignIn(expectedAccount: currentAccount?.reference, expectedScope: loginScope)
        }
        guard let presentationID = signInPresentation?.id else { return }
        submitLogin(email: email, password: password, presentationID: presentationID)
    }

    func openLogoutForTesting() async -> AccountLogoutPresentation? {
        guard let account = currentAccount?.reference else { return nil }
        showLogout(expectedAccount: account)
        await waitForPendingRequest()
        return logoutPresentation
    }

    func logoutCurrentAccount(retention: LogoutRetention) {
        guard let presentation = logoutPresentation else { return }
        logoutCurrentAccount(retention: retention, presentation: presentation)
    }

    func selectTeam(_ membershipID: TeamMembershipID) {
        guard let account = currentAccount,
              let membership = account.memberships.first(where: { $0.reference.membershipID == membershipID }) else { return }
        selectTeam(membership.reference, expectedAccount: account.reference)
    }

    func showSwitchAccount() {
        showSwitchAccount(expectedSource: currentAccount?.reference)
    }

    func switchAccount(to accountID: AccountID, policy: DrainPolicy) {
        guard let target = switchableAccounts.first(where: { $0.reference.accountID == accountID }),
              let presentationID = switchPresentationID,
              let source = switchSource(for: presentationID) else { return }
        switchAccount(to: target.reference, from: source, presentationID: presentationID, policy: policy)
    }
}

@MainActor
private func openSignIn(_ model: AccountPresentationModel) -> UUID {
    model.showSignIn()
    guard let presentationID = model.signInPresentation?.id else {
        XCTFail("A sign-in presentation should be created for the current context")
        return UUID()
    }
    return presentationID
}

private func requireSendable<Value: Sendable>(_ type: Value.Type) {}

#if os(iOS)
@MainActor
private func allDescendants(of view: UIView) -> [UIView] {
    [view] + view.subviews.flatMap(allDescendants)
}
#endif

#if os(iOS)
private struct AccountSignInAccessibilityHost: View {
    @State private var email = "email-accessibility-sentinel@example.invalid"
    @State private var password = "password-accessibility-sentinel"

    var body: some View {
        Form {
            AccountSignInFields(email: $email, password: $password, isWorking: false, onSubmit: {})
        }
    }
}

private struct AccountChallengeAccessibilityHost: View {
    @State private var answer = "challenge-accessibility-sentinel"

    var body: some View {
        Form {
            AccountChallengeFields(
                description: "Verify the account",
                methods: "One-time code",
                answer: $answer,
                isWorking: false,
                canVerify: !answer.isEmpty,
                onVerify: { _ in },
                onDismiss: {}
            )
        }
    }
}
#endif
