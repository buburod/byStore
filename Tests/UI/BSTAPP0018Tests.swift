import Foundation
import XCTest
import ByStoreDomain
@testable import ByStore
#if os(iOS)
import SwiftUI
import UIKit
#endif

@MainActor
final class BSTAPP0018Tests: XCTestCase {
    func testInspectionSeparatesPublicCertificateFromMissingPrivateKey() async throws {
        let fixture = IdentityPresentationFixture()
        let report = try fixture.report(keyAvailability: .missing, correspondence: .unknown)
        let owner = IdentityPresentationIdentitiesFake(report: report)
        let model = try fixture.model(owner: owner)

        await model.refresh()

        XCTAssertEqual(model.phase, .inspected)
        XCTAssertEqual(model.report, Optional(report))
        XCTAssertFalse(model.isCurrentReportSelectable)
        XCTAssertEqual(model.report?.certificate.subject?.rawValue, "CN=Public Synthetic")
        XCTAssertEqual(model.report?.keyAvailability, Optional(IdentityKeyAvailability.missing))
        XCTAssertEqual(model.report?.keyCorrespondence, Optional(IdentityKeyCorrespondence.unknown))
        XCTAssertFalse(model.statusMessage.contains(fixture.accountSentinel))
        XCTAssertFalse(model.statusMessage.contains(fixture.teamSentinel))
    }

    func testPagedInventoryPublishesOnlyAfterExactTerminalAttestation() async throws {
        let fixture = IdentityPresentationFixture()
        let first = try fixture.report()
        let second = try fixture.report(identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(90)), revision: 2)
        let owner = IdentityPresentationIdentitiesFake(report: first)
        await owner.setInventory([second, first], pageSize: 1)
        let model = try fixture.model(owner: owner)

        await model.refresh()

        XCTAssertEqual(model.phase, .moreAvailable)
        XCTAssertTrue(model.inventory.isEmpty)
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isCurrentReportSelectable)
        XCTAssertTrue(model.canLoadMore)
        await model.loadNextPage()

        let expectedIDs = [first.identityID, second.identityID].sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        XCTAssertEqual(model.inventory.map(\.identityID), expectedIDs)
        XCTAssertEqual(model.inventoryRevision?.rawValue, 2)
        XCTAssertEqual(model.phase, .inspected)
        XCTAssertEqual(model.selectedReference?.identityID, first.identityID)

        let secondReference = try XCTUnwrap(model.inventory.first(where: { $0.identityID == second.identityID }))
        let inspect = model.inspectAction(for: secondReference)
        let inspectTask = inspect()
        XCTAssertNotNil(inspectTask)
        await inspectTask?.value
        XCTAssertEqual(model.report?.identityID, second.identityID)
        XCTAssertEqual(model.report?.revision, second.revision)

        let enumerateCalls = await owner.enumerateCallCount()
        XCTAssertEqual(enumerateCalls, 2)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testIncompleteInventoryKeepsLastGoodStateButDisablesSelection() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let acceptedInventory = model.inventory
        let acceptedReport = model.report

        await owner.returnNextInventoryAsIncomplete(.partial)
        await model.refresh()

        XCTAssertEqual(model.phase, .partial)
        XCTAssertEqual(model.inventory, acceptedInventory)
        XCTAssertEqual(model.report, acceptedReport)
        XCTAssertFalse(model.isCurrentReportSelectable)
        XCTAssertNil(model.selectedIdentityCandidate)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testConflictingEqualInventoryRevisionCannotReplaceLastGoodInventory() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let acceptedInventory = model.inventory
        let acceptedReport = model.report

        let changed = try fixture.report(identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(91)), revision: 2)
        await owner.setInventory([changed], advanceRevision: false)
        await model.refresh()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.inventory, acceptedInventory)
        XCTAssertEqual(model.report, acceptedReport)
        XCTAssertFalse(model.isCurrentReportSelectable)
    }

    func testRevokedAndUnknownRevocationReportsRemainDistinctAndUnselectable() async throws {
        let fixture = IdentityPresentationFixture()
        let revoked = try fixture.report(
            keyAvailability: .available,
            revocationStatus: .revoked,
            lifecycleStatus: .revoked
        )
        let owner = IdentityPresentationIdentitiesFake(report: revoked)
        let model = try fixture.model(owner: owner)

        await model.refresh()

        XCTAssertEqual(model.report?.lifecycleStatus, Optional(IdentityLifecycleStatus.revoked))
        XCTAssertEqual(model.report?.certificate.revocation.status, Optional(CertificateRevocationStatus.revoked))
        XCTAssertFalse(model.isCurrentReportSelectable)

        let unknown = try fixture.report(revocationStatus: .unknown, revision: 2)
        await owner.setReport(unknown)
        await model.refresh()

        XCTAssertEqual(model.report?.certificate.revocation.status, Optional(CertificateRevocationStatus.unknown))
        XCTAssertEqual(model.report?.revision.rawValue, Optional(UInt64(2)))
        XCTAssertFalse(model.isCurrentReportSelectable)
    }

    func testExactEligibleSelectionIsLocalAndDoesNotCallOwnerMutation() async throws {
        let fixture = IdentityPresentationFixture()
        let report = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: report)
        let model = try fixture.model(owner: owner)

        await model.refresh()
        let action = model.selectionAction(for: report)
        action()

        XCTAssertEqual(model.selectedIdentityCandidate?.identityID, Optional(fixture.identityID))
        XCTAssertEqual(model.selectedIdentityCandidate?.signingKey, Optional(report.signingKey))
        XCTAssertTrue(model.selectionMessage?.contains("M06 must revalidate") == true)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testReportFromWrongScopeOrGenerationCannotReplaceLastGood() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        let wrongScope = try fixture.report(
            scope: Scope(
                installationID: InstallationID(rawValue: IdentityPresentationFixture.uuid(90)),
                accountID: fixture.accountID,
                teamID: fixture.teamID
            ),
            revision: 2
        )
        await owner.setReport(wrongScope)
        await model.refresh()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))

        let wrongGeneration = try fixture.report(
            generations: ContextGenerations(
                account: fixture.accountGeneration,
                team: TeamGeneration(rawValue: 99)
            ),
            revision: 3
        )
        await owner.setReport(wrongGeneration)
        await model.refresh()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))
    }

    func testReportFromWrongIdentityCannotReplaceLastGood() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        let wrongIdentity = try fixture.report(
            identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(93)),
            revision: 2
        )
        await owner.setReport(wrongIdentity)
        await model.refresh()

        // The owner now returns a complete inventory that no longer contains the previously
        // selected identity. Keep the last inspected report as historical display data, but do
        // not select the replacement identity or treat the old report as current authority.
        XCTAssertEqual(model.phase, .listed)
        XCTAssertEqual(model.inventory.map(\.identityID), [wrongIdentity.identityID])
        XCTAssertNil(model.selectedReference)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertNil(model.selectedIdentityCandidate)
        XCTAssertFalse(model.isCurrentReportSelectable)
    }

    func testFutureObservationCannotReplaceLastGood() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        let future = try fixture.report(revision: 2, observedAt: fixture.now.addingTimeInterval(1))
        await owner.setReport(future)
        await model.refresh()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))
    }

    func testRetainedSelectionCallbackCannotCrossIdentityRebinding() async throws {
        let fixture = IdentityPresentationFixture()
        let report = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: report)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let retained = model.selectionAction(for: report)

        let replacementID = IdentityID(rawValue: IdentityPresentationFixture.uuid(91))
        let replacementScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: IdentityPresentationFixture.uuid(92)),
            teamID: fixture.teamID
        )
        model.replaceRequest(IdentityPresentationRequest(
            identityID: replacementID,
            scope: replacementScope,
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 44),
                team: TeamGeneration(rawValue: 45)
            ),
            policy: try fixture.policy
        ))
        retained()

        XCTAssertNil(model.selectedIdentityCandidate)
        XCTAssertNil(model.report)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testOlderAndConflictingEqualRevisionReportsCannotReplaceLastGood() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report(revision: 4)
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        await owner.setReport(try fixture.report(revision: 3))
        await model.refresh()
        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))

        let equalRevisionConflict = try fixture.report(
            revision: 4,
            observedAt: fixture.now.addingTimeInterval(-30)
        )
        XCTAssertNotEqual(equalRevisionConflict, accepted)
        await owner.setReport(equalRevisionConflict)
        await model.refresh()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertFalse(model.isCurrentReportSelectable)
    }

    func testRetainedSelectionCallbackCannotAuthorizeReplacementReport() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report(revision: 8)
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let retained = model.selectionAction(for: accepted)

        let replacement = try fixture.report(
            revision: 8,
            observedAt: fixture.now.addingTimeInterval(-30)
        )
        await owner.setReport(replacement)
        await model.refresh()
        retained()

        XCTAssertEqual(model.phase, .stale)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertNil(model.selectedIdentityCandidate)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testRetainedSelectionCallbackCannotReviveAfterAnEqualReportRefresh() async throws {
        let fixture = IdentityPresentationFixture()
        let report = try fixture.report(revision: 8)
        let owner = IdentityPresentationIdentitiesFake(report: report)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let retained = model.selectionAction(for: report)

        await model.refresh()
        XCTAssertEqual(model.report, Optional(report))
        XCTAssertEqual(model.phase, .inspected)
        retained()

        XCTAssertNil(model.selectedIdentityCandidate)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testConfirmedSelectionSurvivesUnknownAndCancelledInspectionWithoutAuthority() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        model.selectionAction(for: accepted)()
        let confirmedSelection = model.selectedIdentityCandidate
        XCTAssertNotNil(confirmedSelection)

        await owner.failNextInspection(with: IdentityPresentationFixture.failure(
            code: .unknownOutcome,
            certainty: .unknown,
            scope: try fixture.scope
        ))
        await model.refresh()
        XCTAssertEqual(model.phase, .unknownOutcome)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertEqual(model.selectedIdentityCandidate, confirmedSelection)
        XCTAssertFalse(model.isCurrentReportSelectable)

        await owner.suspendNextInspection()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingInspection()
        XCTAssertTrue(model.isLoading)
        XCTAssertFalse(model.isCurrentReportSelectable)
        XCTAssertEqual(model.selectedIdentityCandidate, confirmedSelection)

        task.cancel()
        await owner.completePendingInspection(with: accepted)
        await task.value

        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertEqual(model.selectedIdentityCandidate, confirmedSelection)
        XCTAssertFalse(model.isCurrentReportSelectable)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testRefreshDispatchDoesNotReadReplacementRequest() async throws {
        let fixture = IdentityPresentationFixture()
        let owner = IdentityPresentationIdentitiesFake(report: try fixture.report())
        let model = try fixture.model(owner: owner)
        let refresh = model.refreshAction()
        let refreshTask = refresh()
        XCTAssertNotNil(refreshTask)
        let replacementID = IdentityID(rawValue: IdentityPresentationFixture.uuid(96))
        let replacementScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: IdentityPresentationFixture.uuid(97)),
            teamID: fixture.teamID
        )
        model.replaceRequest(IdentityPresentationRequest(
            identityID: replacementID,
            scope: replacementScope,
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 48),
                team: TeamGeneration(rawValue: 49)
            ),
            policy: try fixture.policy
        ))

        await refreshTask?.value
        let inspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(inspectCalls, 0)
        let inspectedIDs = await owner.inspectedIdentityIDs()
        XCTAssertTrue(inspectedIDs.isEmpty)
    }

    func testScopeAtoBtoACannotReauthorizeAnEarlierInspection() async throws {
        let fixture = IdentityPresentationFixture()
        let original = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: original)
        let model = try fixture.model(owner: owner)
        await owner.suspendNextInspection()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingInspection()

        let requestA = try fixture.request
        let requestB = IdentityPresentationRequest(
            identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(98)),
            scope: try Scope(
                installationID: fixture.installationID,
                accountID: AccountID(rawValue: IdentityPresentationFixture.uuid(99)),
                teamID: fixture.teamID
            ),
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 50),
                team: TeamGeneration(rawValue: 51)
            ),
            policy: try fixture.policy
        )
        model.replaceRequest(requestB)
        model.replaceRequest(requestA)
        await owner.completePendingInspection(with: original)
        await task.value

        XCTAssertEqual(model.phase, .idle)
        XCTAssertNil(model.report)
        XCTAssertFalse(model.isLoading)
        let inspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(inspectCalls, 1)
    }

    func testPerAuthorityRevisionOrderingSurvivesAtoBtoAContextSwitch() async throws {
        let fixture = IdentityPresentationFixture()
        let authorityA = try fixture.report(revision: 5)
        let owner = IdentityPresentationIdentitiesFake(report: authorityA)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        XCTAssertEqual(model.report, Optional(authorityA))

        let generationsB = ContextGenerations(
            account: AccountGeneration(rawValue: 50),
            team: TeamGeneration(rawValue: 51)
        )
        let requestB = IdentityPresentationRequest(
            identityID: fixture.identityID,
            scope: try fixture.scope,
            generations: generationsB,
            policy: try fixture.policy
        )
        model.replaceRequest(requestB)
        let authorityB = try fixture.report(generations: generationsB, revision: 10)
        await owner.setReport(authorityB)
        await model.refresh()
        XCTAssertEqual(model.report, Optional(authorityB))

        model.replaceRequest(try fixture.request)
        let regressiveA = try fixture.report(revision: 4)
        await owner.setReport(regressiveA)
        await model.refresh()
        XCTAssertEqual(model.phase, .stale)
        XCTAssertNil(model.report)

        let conflictingA = try fixture.report(
            revision: 5,
            observedAt: fixture.now.addingTimeInterval(-30)
        )
        await owner.setReport(conflictingA)
        await model.refresh()
        XCTAssertEqual(model.phase, .stale)
        XCTAssertNil(model.report)

        let newerA = try fixture.report(revision: 6)
        await owner.setReport(newerA)
        await model.refresh()
        XCTAssertEqual(model.phase, .inspected)
        XCTAssertEqual(model.report, Optional(newerA))
        XCTAssertTrue(model.isCurrentReportSelectable)
        model.selectionAction(for: newerA)()
        XCTAssertEqual(model.selectedIdentityCandidate?.identityID, Optional(fixture.identityID))
    }

    func testCancellationBeforeReadDoesNotCallOwner() async throws {
        let fixture = IdentityPresentationFixture()
        let owner = IdentityPresentationIdentitiesFake(report: try fixture.report())
        let model = try fixture.model(owner: owner)

        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await model.refresh()
        }
        await task.value

        XCTAssertEqual(model.phase, .cancelled)
        let enumerateCalls = await owner.enumerateCallCount()
        XCTAssertEqual(enumerateCalls, 0)
        let inspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(inspectCalls, 0)
        XCTAssertNil(model.report)
    }

    func testCancellationAfterReadBoundaryPreservesLastGoodReport() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report(revision: 1)
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        let replacement = try fixture.report(revision: 2)
        await owner.suspendNextInspection()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingInspection()
        task.cancel()
        await owner.completePendingInspection(with: replacement)
        await task.value

        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertEqual(model.report, Optional(accepted))
        XCTAssertNil(model.selectedIdentityCandidate)
    }

    func testCancellationAfterInventoryReadDoesNotPublishPartialProjection() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report(revision: 1)
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let acceptedInventory = model.inventory
        let acceptedReport = model.report

        let replacement = try fixture.report(revision: 2)
        await owner.setReport(replacement)
        await owner.suspendNextEnumeration()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingEnumeration()
        task.cancel()
        await owner.completePendingEnumeration()
        await task.value

        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertEqual(model.inventory, acceptedInventory)
        XCTAssertEqual(model.report, acceptedReport)
        XCTAssertFalse(model.isCurrentReportSelectable)
        let inspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(inspectCalls, 1)
    }

    func testLateInspectionCannotCrossIdentityRebinding() async throws {
        let fixture = IdentityPresentationFixture()
        let original = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: original)
        let model = try fixture.model(owner: owner)

        await owner.suspendNextInspection()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingInspection()

        let replacementID = IdentityID(rawValue: IdentityPresentationFixture.uuid(94))
        let replacementScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: IdentityPresentationFixture.uuid(95)),
            teamID: fixture.teamID
        )
        model.replaceRequest(IdentityPresentationRequest(
            identityID: replacementID,
            scope: replacementScope,
            generations: ContextGenerations(
                account: AccountGeneration(rawValue: 44),
                team: TeamGeneration(rawValue: 45)
            ),
            policy: try fixture.policy
        ))
        await owner.completePendingInspection(with: original)
        await task.value

        XCTAssertEqual(model.phase, .idle)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.report)
        XCTAssertNil(model.selectedIdentityCandidate)
        let mutationCalls = await owner.mutationCallCount()
        XCTAssertEqual(mutationCalls, 0)
    }

    func testPartialUnknownAndDeadlineFailuresRemainDistinctAndPreserveLastGood() async throws {
        let fixture = IdentityPresentationFixture()
        let accepted = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: accepted)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        await owner.failNextInspection(with: IdentityPresentationFixture.failure(
            code: .partialEffect,
            certainty: .partial,
            scope: try fixture.scope
        ))
        await model.refresh()
        XCTAssertEqual(model.phase, .partial)
        XCTAssertEqual(model.report, Optional(accepted))

        await owner.failNextInspection(with: IdentityPresentationFixture.failure(
            code: .unknownOutcome,
            certainty: .unknown,
            scope: try fixture.scope
        ))
        await model.refresh()
        XCTAssertEqual(model.phase, .unknownOutcome)
        XCTAssertEqual(model.report, Optional(accepted))

        await owner.failNextInspection(with: IdentityPresentationFixture.failure(
            code: .deadlineExceeded,
            certainty: .unavailable,
            scope: try fixture.scope
        ))
        await model.refresh()
        XCTAssertEqual(model.phase, .deadlineExceeded)
        XCTAssertTrue(model.statusMessage.contains("deadline"))
        XCTAssertEqual(model.report, Optional(accepted))
    }

    func testFailurePresentationRedactsPrivateScopeIdentifiers() async throws {
        let fixture = IdentityPresentationFixture()
        let owner = IdentityPresentationIdentitiesFake(report: try fixture.report())
        await owner.failNextInspection(
            with: IdentityPresentationFixture.unavailableFailure(scope: try fixture.scope)
        )
        let model = try fixture.model(owner: owner)

        await model.refresh()

        XCTAssertEqual(model.phase, .unavailable)
        XCTAssertFalse(model.statusMessage.contains(fixture.accountSentinel))
        XCTAssertFalse(model.statusMessage.contains(fixture.teamSentinel))
        XCTAssertFalse(model.statusMessage.contains(fixture.identitySentinel))
    }

    func testDismissalInvalidatesRetainedRefreshAction() async throws {
        let fixture = IdentityPresentationFixture()
        let report = try fixture.report()
        let owner = IdentityPresentationIdentitiesFake(report: report)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        let select = model.selectionAction(for: report)
        let refresh = model.refreshAction()

        model.disappear()
        select()
        XCTAssertNil(refresh())
        let inactiveSelection = model.selectionAction(for: report)
        inactiveSelection()
        XCTAssertNil(model.selectedIdentityCandidate)
        await model.refresh()

        let inspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(inspectCalls, 1)
        XCTAssertNil(model.selectedIdentityCandidate)
        XCTAssertFalse(model.isCurrentReportSelectable)

        await model.appear()
        XCTAssertEqual(model.phase, .inspected)
        inactiveSelection()
        XCTAssertNil(model.selectedIdentityCandidate)
        let reopenedSelection = model.selectionAction(for: report)
        reopenedSelection()
        XCTAssertEqual(model.selectedIdentityCandidate?.identityID, Optional(fixture.identityID))
        let reopenedInspectCalls = await owner.inspectCallCount()
        XCTAssertEqual(reopenedInspectCalls, 2)
    }

    func testLateInspectionAfterDisappearIsIgnoredAndReopenStartsNewLifetime() async throws {
        let fixture = IdentityPresentationFixture()
        let lastGood = try fixture.report(revision: 1)
        let owner = IdentityPresentationIdentitiesFake(report: lastGood)
        let model = try fixture.model(owner: owner)
        await model.refresh()

        let late = try fixture.report(revision: 2)
        await owner.suspendNextInspection()
        let task = Task { @MainActor in await model.refresh() }
        await owner.waitForPendingInspection()

        model.disappear()
        await owner.completePendingInspection(with: late)
        await task.value

        XCTAssertEqual(model.phase, .cancelled)
        XCTAssertEqual(model.report, Optional(lastGood))
        XCTAssertNil(model.selectedIdentityCandidate)
        XCTAssertFalse(model.isCurrentReportSelectable)

        await owner.setReport(late)
        await model.appear()
        XCTAssertEqual(model.phase, .inspected)
        XCTAssertEqual(model.report, Optional(late))
    }

    #if os(iOS)
    @MainActor
    func testIdentityScreenCanRenderInAnAppHostedWindow() throws {
        let fixture = IdentityPresentationFixture()
        let owner = IdentityPresentationIdentitiesFake(report: try fixture.report())
        let view = IdentityView(
            dependencies: IdentityPresentationDependencies(identities: owner, now: { fixture.now }),
            request: try fixture.request
        )
        let host = UIHostingController(rootView: view)
        host.loadViewIfNeeded()

        XCTAssertNotNil(host.view)
    }
    #endif
}

private struct IdentityPresentationFixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let teamID = AppleTeamID(rawValue: "TEAM-SYNTHETIC")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let teamGeneration = TeamGeneration(rawValue: 7)
    let identityID = IdentityID(rawValue: Self.uuid(4))
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var accountSentinel: String { accountID.rawValue.uuidString }
    var teamSentinel: String { teamID.rawValue }
    var identitySentinel: String { identityID.rawValue.uuidString }

    var scope: Scope {
        get throws { try Scope(installationID: installationID, accountID: accountID, teamID: teamID) }
    }

    var generations: ContextGenerations {
        ContextGenerations(account: accountGeneration, team: teamGeneration)
    }

    var policy: IdentityPolicy {
        get throws {
            try IdentityPolicy(
                use: .appleService,
            requiresTrustedIssuer: true,
            requiresPositiveRevocationEvidence: true,
            maximumRevocationEvidenceAgeSeconds: 86_400
            )
        }
    }

    var request: IdentityPresentationRequest {
        get throws {
            IdentityPresentationRequest(
                identityID: identityID,
                scope: try scope,
                generations: generations,
                policy: try policy
            )
        }
    }

    @MainActor
    func model(owner: any IdentitiesPort) throws -> IdentityPresentationModel {
        IdentityPresentationModel(
            dependencies: IdentityPresentationDependencies(identities: owner, now: { now }),
            request: try request
        )
    }

    func report(
        identityID: IdentityID? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        keyAvailability: IdentityKeyAvailability = .available,
        correspondence: IdentityKeyCorrespondence = .verified,
        issuerTrust: IdentityIssuerTrust = .trusted,
        revocationStatus: CertificateRevocationStatus = .good,
        lifecycleStatus: IdentityLifecycleStatus = .active,
        revision: UInt64 = 1,
        observedAt: Date? = nil
    ) throws -> IdentityReport {
        let digest = try SHA256Digest(hex: String(repeating: "a", count: 64))
        let fingerprint = PublicKeyFingerprint(digest: digest)
        let key = SigningIdentityKey(
            certificateID: CertificateID(digest: digest),
            keyID: KeyID(rawValue: Self.uuid(5)),
            publicKeyFingerprint: fingerprint,
            accountTeam: AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        )
        let actualObservedAt = observedAt ?? now.addingTimeInterval(-60)
        let evidence = try CertificateRevocationEvidence(
            status: revocationStatus,
            evidenceLevel: (revocationStatus == .good || revocationStatus == .revoked) ? .serviceAcknowledged : nil,
            observedAt: (revocationStatus == .good || revocationStatus == .revoked) ? actualObservedAt : nil
        )
        let validity = try CertificateValidity(
            notBefore: now.addingTimeInterval(-10_000),
            notAfter: now.addingTimeInterval(10_000)
        )
        let certificate = try CertificateMetadata(
            certificateID: key.certificateID,
            publicKeyFingerprint: key.publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=Public Synthetic"),
            issuer: try CertificateDistinguishedName(rawValue: "CN=Issuer Synthetic"),
            teamClaim: key.accountTeam,
            remoteCertificateID: AppleResourceID(rawValue: "synthetic-certificate"),
            validity: validity,
            issuerTrust: issuerTrust,
            revocation: evidence
        )
        let actualScope = try scope ?? self.scope
        return try IdentityReport(
            identityID: identityID ?? self.identityID,
            signingKey: key,
            keyOwner: .team(AccountTeamKey(accountID: accountID, appleTeamID: teamID)),
            scope: actualScope,
            generations: generations ?? self.generations,
            revision: try IdentityRevision(rawValue: revision),
            lifecycleStatus: lifecycleStatus,
            keyAvailability: keyAvailability,
            keyCorrespondence: correspondence,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: actualObservedAt
        )
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x51, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }

    static func unavailableFailure(scope: Scope? = nil) -> Failure {
        failure(code: .unavailable, certainty: .unavailable, scope: scope)
    }

    static func failure(
        code: FailureCode,
        certainty: EffectCertainty,
        scope: Scope? = nil
    ) -> Failure {
        Failure(classification: FailureClassification(
            domain: .security,
            code: code,
            phase: .observing,
            retry: .newAttempt,
            effectCertainty: certainty,
            recoveryAction: .none
        ), scope: scope)
    }
}

private actor IdentityPresentationIdentitiesFake: IdentitiesPort {
    private var report: IdentityReport
    private var inventoryReports: [IdentityReport]
    private var inventoryRevision: UInt64 = 1
    private var inventoryPageSize = IdentityInventoryPage.capacity
    private var nextInventoryIssue: IdentityInventoryIssue?
    private var suspendEnumeration = false
    private var pendingPage: IdentityInventoryPage?
    private var pendingEnumerationContinuation: CheckedContinuation<IdentityInventoryPage, any Error>?
    private var pendingContinuation: CheckedContinuation<IdentityReport, any Error>?
    private var suspendInspection = false
    private var nextFailure: Failure?
    private var enumerateCalls = 0
    private var inspectCalls = 0
    private var inspectedIDs: [IdentityID] = []
    private var mutationCalls = 0

    init(report: IdentityReport) {
        self.report = report
        inventoryReports = [report]
    }

    func enumerate(_ request: IdentityInventoryRequest) async throws -> IdentityInventoryPage {
        enumerateCalls += 1
        let page = try makePage(request)
        guard suspendEnumeration else { return page }
        suspendEnumeration = false
        return try await withCheckedThrowingContinuation { continuation in
            pendingPage = page
            pendingEnumerationContinuation = continuation
        }
    }

    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        inspectCalls += 1
        inspectedIDs.append(reference.identityID)
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        if suspendInspection {
            suspendInspection = false
            return try await withCheckedThrowingContinuation { continuation in
                pendingContinuation = continuation
            }
        }
        guard reference.inventoryRevision.rawValue == inventoryRevision,
              let current = inventoryReports.first(where: { $0.identityID == reference.identityID }),
              reference.scope == current.scope,
              reference.generations == current.generations,
              reference.identityRevision == current.revision else {
            throw IdentityPresentationFixture.failure(code: .staleGeneration, certainty: .unavailable, scope: reference.scope)
        }
        return current
    }

    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport {
        inspectCalls += 1
        inspectedIDs.append(id)
        if let nextFailure {
            self.nextFailure = nil
            throw nextFailure
        }
        if suspendInspection {
            suspendInspection = false
            return try await withCheckedThrowingContinuation { continuation in
                pendingContinuation = continuation
            }
        }
        return report
    }

    func setReport(_ report: IdentityReport) {
        self.report = report
        inventoryReports = [report]
        advanceInventoryRevision()
    }

    func setInventory(_ reports: [IdentityReport], pageSize: Int = IdentityInventoryPage.capacity, advanceRevision: Bool = true) {
        inventoryReports = reports
        if let first = reports.first { report = first }
        inventoryPageSize = min(max(pageSize, 1), IdentityInventoryPage.capacity)
        if advanceRevision { advanceInventoryRevision() }
    }

    func failNextInspection(with failure: Failure) { nextFailure = failure }
    func suspendNextInspection() { suspendInspection = true }
    func suspendNextEnumeration() { suspendEnumeration = true }

    func returnNextInventoryAsIncomplete(_ issue: IdentityInventoryIssue) {
        nextInventoryIssue = issue
    }

    func waitForPendingEnumeration() async {
        while pendingEnumerationContinuation == nil { await Task.yield() }
    }

    func completePendingEnumeration() {
        guard let continuation = pendingEnumerationContinuation else { return }
        pendingEnumerationContinuation = nil
        if let pendingPage {
            self.pendingPage = nil
            continuation.resume(returning: pendingPage)
        } else {
            continuation.resume(throwing: IdentityPresentationFixture.unavailableFailure(scope: report.scope))
        }
    }

    func waitForPendingInspection() async {
        while pendingContinuation == nil { await Task.yield() }
    }

    func completePendingInspection(with report: IdentityReport) {
        let continuation = pendingContinuation
        pendingContinuation = nil
        continuation?.resume(returning: report)
    }

    func inspectCallCount() -> Int { inspectCalls }
    func enumerateCallCount() -> Int { enumerateCalls }

    func inspectedIdentityIDs() -> [IdentityID] { inspectedIDs }

    func waitForInspectionCallCount(_ expected: Int) async {
        while inspectCalls < expected { await Task.yield() }
    }

    func mutationCallCount() -> Int { mutationCalls }

    private func advanceInventoryRevision() {
        if inventoryRevision < UInt64.max { inventoryRevision += 1 }
    }

    private func makePage(_ request: IdentityInventoryRequest) throws -> IdentityInventoryPage {
        let revision = try IdentityInventoryRevision(rawValue: inventoryRevision)
        let ordered = inventoryReports.sorted {
            $0.identityID.rawValue.uuidString < $1.identityID.rawValue.uuidString
        }
        let scannedBefore = request.after?.scannedCount ?? 0
        guard scannedBefore <= UInt64(Int.max) else {
            throw IdentityPresentationFixture.failure(code: .staleGeneration, certainty: .unavailable, scope: request.scope)
        }
        let start = Int(scannedBefore)
        guard start <= ordered.count,
              request.after.map({ $0.inventoryRevision == revision }) ?? true,
              request.after.map({ start > 0 && ordered[start - 1].identityID == $0.lastIdentityID }) ?? true else {
            throw IdentityPresentationFixture.failure(code: .staleGeneration, certainty: .unavailable, scope: request.scope)
        }
        let (unboundedEnd, overflow) = start.addingReportingOverflow(inventoryPageSize)
        let endIndex = min(overflow ? ordered.count : unboundedEnd, ordered.count)
        let references = try ordered[start..<endIndex].map { item in
            try IdentityReference(
                identityID: item.identityID,
                scope: item.scope,
                generations: item.generations,
                inventoryRevision: revision,
                identityRevision: item.revision
            )
        }
        let end: IdentityInventoryPageEnd
        if endIndex < ordered.count, let last = references.last {
            end = .next(try IdentityInventoryCursor(
                id: IdentityPresentationFixture.uuid(UInt8(min(100 + endIndex, 250))),
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: revision,
                scannedCount: UInt64(endIndex),
                lastIdentityID: last.identityID
            ))
        } else if let issue = nextInventoryIssue {
            nextInventoryIssue = nil
            end = .incomplete(issue)
        } else {
            end = .complete(IdentityInventoryAttestation(
                id: IdentityPresentationFixture.uuid(120),
                scope: request.scope,
                generations: request.generations,
                inventoryRevision: revision,
                scannedCount: UInt64(endIndex)
            ))
        }
        return try IdentityInventoryPage(
            request: request,
            inventoryRevision: revision,
            entries: references,
            end: end
        )
    }

    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }

    func export(_ id: IdentityID, protection: ExportProtection) async throws -> ExportLease {
        mutationCalls += 1
        throw IdentityPresentationFixture.unavailableFailure()
    }
}
