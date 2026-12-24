import Foundation
import CryptoKit
import XCTest
@_spi(PortalTransport) import ByStoreDomain
import ByStoreWorkflows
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

@MainActor
extension BSTAPP0018Tests {
    func testEmptyInventoryAndRemovedSelectionRemainNonAuthoritative() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        XCTAssertTrue(fixture.model.isCurrentReport)
        await fixture.owner.setInventory([])
        await fixture.model.refresh()
        XCTAssertEqual(fixture.model.inventory, [])
        XCTAssertEqual(fixture.model.report, fixture.report)
        XCTAssertNil(fixture.model.selectedReference)
        XCTAssertFalse(fixture.model.canStart(.revoke))
        XCTAssertFalse(fixture.model.canStart(.export))
    }

    func testAuthenticatedRevocationAndUnavailableStatusHaveDistinctRemediationAndBlockSelection() async throws {
        let cases: [(CertificateRevocationStatus, CertificateStatusNextAction?)] = [
            (.good, nil), (.revoked, .replaceCertificate), (.unknown, .inspectIdentity), (.unavailable, .retryWhenAvailable)
        ]
        for (status, action) in cases {
            let fixture = try await IdentityOperationFixture.make(certificateStatus: status)
            await fixture.load()
            let evidence = try XCTUnwrap(fixture.model.currentCertificateStatus?.revocation)
            XCTAssertEqual(evidence.status, status)
            XCTAssertEqual(evidence.nextAction, action)
            XCTAssertEqual(evidence.identity, fixture.model.selectedReference)
            XCTAssertEqual(evidence.certificateID, fixture.report.certificate.certificateID)
            XCTAssertEqual(fixture.model.isCurrentReportSelectable, status == .good)
            fixture.model.selectionAction(for: fixture.report)()
            XCTAssertEqual(fixture.model.selectedIdentityCandidate != nil, status == .good)
            XCTAssertEqual(fixture.model.report?.certificate.revocation.status, .good)
        }
    }

    func testFreshStatusCanQualifyAnUnchangedIdentityWithUnknownStoredStatus() async throws {
        let fixture = try await IdentityOperationFixture.make(certificateStatus: .good, inventoryStatus: .unknown)
        await fixture.load()
        let status = try XCTUnwrap(fixture.model.currentCertificateStatus)
        XCTAssertEqual(status.revocation.status, .good)
        XCTAssertEqual(fixture.model.report?.certificate.revocation.status, .unknown)
        XCTAssertTrue(fixture.model.isCurrentReportSelectable)
        fixture.model.selectionAction(for: fixture.report)()
        XCTAssertEqual(fixture.model.selectedIdentityCandidate?.identityID, fixture.report.identityID)
        let mutations = await fixture.owner.mutationCallCount()
        XCTAssertEqual(mutations, 0)
    }

    func testStalePageCallbackCannotReadAfterScopeReplacement() async throws {
        let fixture = IdentityPresentationFixture()
        let owner = IdentityPresentationIdentitiesFake(report: try fixture.report())
        await owner.setInventory([try fixture.report(), try fixture.report(identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(16)))],
            pageSize: 1)
        let model = try fixture.model(owner: owner)
        await model.refresh()
        XCTAssertTrue(model.canLoadMore)
        let stalePage = model.paginationAction()
        model.replaceRequest(try fixture.request)
        stalePage()
        await Task.yield()
        let counts = await owner.enumerateCallCount()
        XCTAssertEqual(counts, 1)
        XCTAssertEqual(model.inventory, [])
    }

    func testRevocationAcceptsExactActiveAndRetainedCertificatesWithoutAKey() async throws {
        for lifecycle in [IdentityLifecycleStatus.active, .retainedLocalOnly] {
            let fixture = try await IdentityOperationFixture.make(lifecycle: lifecycle, key: .missing)
            await fixture.load()
            XCTAssertFalse(fixture.model.canStart(.export))
            fixture.model.actionHandler(.revoke)()
            let decision = try await fixture.decision()
            XCTAssertEqual(decision.identityDisclosure, .revocation(identityCertificateLabel(fixture.report.certificate.certificateID)))
            XCTAssertEqual(fixture.model.actionStatus, .awaitingAuthorization)
            let before = await fixture.owner.protectedCalls()
            XCTAssertEqual(before.revocations.count, 0)
            fixture.model.actionHandler(.revoke)()
            try await fixture.answer(decision, .approve)
            await fixture.expect(.revoked)
            let retired = await fixture.waitUntil { fixture.model.report?.lifecycleStatus == .revoked }
            XCTAssertTrue(retired)
            let calls = await fixture.owner.protectedCalls()
            let request = try XCTUnwrap(calls.revocations.only)
            XCTAssertEqual(request.operation.operationID, decision.request.operationID)
            XCTAssertEqual(request.operation.attemptID, decision.request.attemptID)
            XCTAssertEqual(request.certificateID, fixture.report.certificate.certificateID)
            XCTAssertEqual(request.owner, fixture.request.authority?.owner)
            XCTAssertEqual(fixture.model.report?.keyAvailability, .missing)
            XCTAssertFalse(fixture.model.canStart(.revoke))
            await fixture.expectStale(decision)
        }
    }

    func testPersistedLocalLifecycleCanStartRevocationPreflightWithoutSigningAuthority() async throws {
        let fixture = try await IdentityOperationFixture.make(lifecycle: .unknown, key: .missing)
        await fixture.owner.setPresentationLifecycle(.retainedLocalOnly)
        await fixture.load()
        XCTAssertEqual(fixture.model.report?.lifecycleStatus, .unknown)
        XCTAssertEqual(fixture.model.localIdentityLifecycle, .retainedLocalOnly)
        XCTAssertFalse(fixture.model.isCurrentReportSelectable)
        XCTAssertFalse(fixture.model.canStart(.export))
        fixture.model.actionHandler(.revoke)()
        let consent = try await fixture.decision()
        XCTAssertEqual(consent.identityDisclosure, .revocation(identityCertificateLabel(fixture.report.certificate.certificateID)))
        try await fixture.answer(consent, .reject)
        await fixture.expect(.refused)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.revocations.isEmpty)
    }

    func testMissingEligibilityAndIneligibleLifecycleDoNotRequestConsent() async throws {
        let unverified = try await IdentityOperationFixture.make(key: .missing)
        await unverified.owner.setRevocation(allowed: false)
        await unverified.load()
        unverified.model.actionHandler(.revoke)()
        await unverified.expect(.unavailable)
        XCTAssertEqual(unverified.scene.assignments.count, 0)
        let calls = await unverified.owner.protectedCalls()
        XCTAssertTrue(calls.revocations.isEmpty)
        let retired = try await IdentityOperationFixture.make(lifecycle: .revoked)
        await retired.load()
        retired.model.actionHandler(.revoke)()
        XCTAssertFalse(retired.model.canStart(.revoke))
        XCTAssertEqual(retired.scene.assignments.count, 0)
    }

    func testRevocationRefusalAndSceneDeactivationNeverDispatch() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        fixture.model.actionHandler(.revoke)()
        let refusal = try await fixture.decision()
        try await fixture.answer(refusal, .reject)
        await fixture.expect(.refused)
        fixture.model.actionHandler(.revoke)()
        let stale = try await fixture.decision(after: refusal)
        await fixture.scene.deactivate()
        await fixture.expect(.cancelled)
        await fixture.expectStale(stale)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertEqual(calls.revocations, [])
        XCTAssertEqual(fixture.model.report, fixture.report)
    }

    func testSelectionChangeCancelsConsentAndCannotPublishIntoNewDetail() async throws {
        let fixture = try await IdentityOperationFixture.make()
        let other = try fixture.values.report(identityID: IdentityID(rawValue: IdentityPresentationFixture.uuid(13)))
        await fixture.owner.setInventory([fixture.report, other])
        await fixture.load()
        fixture.model.actionHandler(.revoke)()
        let consent = try await fixture.decision()
        let reference = try XCTUnwrap(fixture.model.inventory.last)
        let inspect = try XCTUnwrap(fixture.model.inspectAction(for: reference)())
        await inspect.value
        await fixture.expectStale(consent)
        XCTAssertEqual(fixture.model.report, other)
        XCTAssertNil(fixture.model.actionStatus)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.revocations.isEmpty)
    }

    func testInvalidatedIdentityAssignmentRejectsAnswerBeforeTaskCancellation() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.owner.setImport(risks: [.missingMacData])
        let operation = IdentityPresentationIdentitiesFake.freshOperation()
        let deadline = try MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: fixture.clock)
        let request = fixture.request
        let material = fixture.inputs.token(purpose: .signingKey, operation: operation, scope: request.scope,
            generations: request.generations, deadline: deadline)
        let candidate = try await fixture.owner.importCandidate(ProtectedIdentityInput(operation: operation,
            scope: request.scope, generations: request.generations, material: material,
            format: .pkcs12, maximumByteCount: 4096, deadline: deadline))
        let consent = try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: request.generations, deadline: deadline, choices: [.approve, .reject])
        let prompt = try IdentityImportRiskPrompt(request: consent, candidate: candidate)
        let validity = IdentityDecisionValidity()
        let scene = try XCTUnwrap(fixture.scene.scene)
        let origin = IdentityDecisionOrigin(scene: scene, purpose: .importIdentity, operation: operation,
            scope: request.scope, target: .importIdentity, validity: validity, generations: request.generations,
            deadline: deadline, didAnswer: nil)
        let broker = fixture.scene.broker
        let ownerCall = Task {
            try await IdentityDecisionOrigin.$current.withValue(origin) {
                try await broker.request(prompt, interaction: .foreground)
            }
        }
        defer { ownerCall.cancel() }
        let assignment = try await fixture.decision()
        validity.invalidate()
        await fixture.expectStale(assignment)
        do {
            _ = try await ownerCall.value
            XCTFail("The owner received an answer for an invalidated identity presentation")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
        }
    }

    func testScopeChangeCancelsConsentAndRetainedCallbacksCannotStartInAnotherTeam() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        let revoke = fixture.model.actionHandler(.revoke)
        revoke()
        let consent = try await fixture.decision()
        let next = try Scope(installationID: fixture.values.installationID, accountID: fixture.values.accountID,
            teamID: AppleTeamID(rawValue: "OTHER-PRIVATE-TEAM"))
        fixture.model.replaceRequest(.init(scope: next, generations: fixture.values.generations, policy: try fixture.values.policy))
        revoke()
        await fixture.expectStale(consent)
        XCTAssertNil(fixture.model.actionStatus)
        XCTAssertNil(fixture.model.report)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.revocations.isEmpty)
    }

    func testRevocationPendingPartialAndUnknownRequireExactReconciliationWithoutRedispatch() async throws {
        for (remote, display) in [(IdentityCertificateRevocationResult.State.confirmedSuccessPendingOwner, IdentityActionStatus.localCompletionPending),
                                  (.partial, .partial), (.unknown, .recoveryRequired)] {
            let fixture = try await IdentityOperationFixture.make()
            await fixture.owner.setRevocation(state: remote)
            await fixture.load()
            fixture.model.actionHandler(.revoke)()
            try await fixture.answer(fixture.decision(), .approve)
            await fixture.expect(display)
            XCTAssertTrue(fixture.model.canReconcileRevocation)
            XCTAssertFalse(fixture.model.canStart(.revoke))
            XCTAssertEqual(fixture.model.report?.lifecycleStatus, .active)

            fixture.model.actionHandler(.revoke)()
            await fixture.owner.setRevocation()
            fixture.model.actionHandler(.reconcileRevocation)()
            await fixture.expect(.revoked)
            let calls = await fixture.owner.protectedCalls()
            XCTAssertEqual(calls.revocations.count, 1)
            XCTAssertEqual(calls.reconciliations, calls.revocations)
            XCTAssertFalse(fixture.model.canReconcileRevocation)
        }
    }

    func testRevocationNonDispatchAndRemoteRejectionAreDistinct() async throws {
        for (ownerState, display) in [(IdentityCertificateRevocationResult.State.notDispatched, IdentityActionStatus.notDispatched),
                                     (.confirmedRejection, .remoteRejection)] {
            let fixture = try await IdentityOperationFixture.make()
            await fixture.owner.setRevocation(state: ownerState)
            await fixture.load()
            fixture.model.actionHandler(.revoke)()
            try await fixture.answer(fixture.decision(), .approve)
            await fixture.expect(display)
            XCTAssertEqual(fixture.model.report, fixture.report)
            XCTAssertFalse(fixture.model.canReconcileRevocation)
        }
    }

    func testConfirmedOutcomeSurvivesSceneRemovalAndDoesNotRefreshAfterDisappearance() async throws {
        let fixture = try await IdentityOperationFixture.make()
        let latch = IdentityPresentationLatch()
        await fixture.owner.pauseRevocation(with: latch)
        await fixture.load()
        fixture.model.actionHandler(.revoke)()
        try await fixture.answer(fixture.decision(), .approve)
        await latch.waitForArrival()
        let counts = await fixture.owner.enumerateCallCount()
        await fixture.scene.remove()
        fixture.model.disappear()
        await latch.release()
        await fixture.expect(.revoked)
        let after = await fixture.owner.enumerateCallCount()
        XCTAssertEqual(after, counts)
    }

    func testLateUncertainRevocationRemainsGuardedAfterLeavingAndReturningToItsScope() async throws {
        let fixture = try await IdentityOperationFixture.make()
        let latch = IdentityPresentationLatch()
        await fixture.owner.setRevocation(state: .unknown)
        await fixture.owner.pauseRevocation(with: latch)
        await fixture.load()
        fixture.model.actionHandler(.revoke)()
        try await fixture.answer(fixture.decision(), .approve)
        await latch.waitForArrival()
        let otherScope = try Scope(installationID: fixture.values.installationID, accountID: fixture.values.accountID,
            teamID: AppleTeamID(rawValue: "OTHER-PRIVATE-TEAM"))
        fixture.model.replaceRequest(.init(scope: otherScope, generations: fixture.values.generations, policy: try fixture.values.policy))
        await latch.release()
        fixture.model.replaceRequest(fixture.request)
        await fixture.model.refresh()
        let recovery = await fixture.waitUntil { fixture.model.canReconcileRevocation }
        XCTAssertTrue(recovery)
        XCTAssertFalse(fixture.model.canStart(.revoke))
        XCTAssertNil(fixture.model.actionStatus)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertEqual(calls.revocations.count, 1)
    }

    func testImportReportsRiskRefusalAndCommitsOnlyAnOwnerConfirmedIdentity() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.owner.setImport(risks: [.missingMacData, .emptyPassword])
        await fixture.load()
        let initial = fixture.model.selectedReference
        let first = try await fixture.openInput(.importIdentity)
        fixture.model.submitImport(first, file: fixture.file, password: nil)
        let refused = try await fixture.decision()
        XCTAssertEqual(refused.identityDisclosure, .importRisks([.missingMacData, .emptyPassword]))
        try await fixture.answer(refused, .reject)
        await fixture.expect(.refused)
        XCTAssertEqual(fixture.model.selectedReference, initial)
        XCTAssertNil(fixture.model.inputPresentation)
        let next = try await fixture.openInput(.importIdentity)
        fixture.model.submitImport(next, file: fixture.file, password: nil)
        let approved = try await fixture.decision(after: refused)
        try await fixture.answer(approved, .approve)
        await fixture.expect(.imported)
        let updated = await fixture.waitUntil { fixture.model.inventory.count == 2 && fixture.model.isCurrentReport }
        XCTAssertTrue(updated)
        XCTAssertNotEqual(fixture.model.selectedReference?.identityID, initial?.identityID)
        XCTAssertEqual(fixture.model.selectedReference?.identityID.rawValue, IdentityPresentationFixture.uuid(90))
        XCTAssertNil(fixture.model.inputPresentation)
        let discarded = await fixture.waitUntil { fixture.inputs.discarded == 2 }
        XCTAssertTrue(discarded)
    }

    func testImportFailuresAreTypedRedactedAndPreserveLastGoodWithoutAutomaticRetry() async throws {
        for (code, state) in [(FailureCode.invalidInput, IdentityActionStatus.malformedInput),
                              (.integrityFailure, .verificationFailed), (.duplicateIdentity, .duplicate),
                              (.conflictingIdentity, .conflicting), (.persistenceFailure, .storageFailure),
                              (.unknownOutcome, .recoveryRequired)] {
            let fixture = try await IdentityOperationFixture.make()
            await fixture.owner.setImport(failure: code)
            await fixture.load()
            let initial = fixture.model.selectedReference
            let input = try await fixture.openInput(.importIdentity)
            fixture.model.submitImport(input, file: fixture.file, password: "PRIVATE-PASSWORD-SENTINEL")
            await fixture.expect(state)
            fixture.model.submitImport(input, file: fixture.file, password: "PRIVATE-PASSWORD-SENTINEL")
            XCTAssertEqual(fixture.model.selectedReference, initial)
            XCTAssertEqual(fixture.model.report, fixture.report)
            XCTAssertNil(fixture.model.inputPresentation)
            XCTAssertFalse(state.message.contains("PRIVATE-PASSWORD-SENTINEL"))
            XCTAssertFalse(state.message.contains(fixture.values.teamSentinel))
            let calls = await fixture.owner.protectedCalls()
            XCTAssertEqual(calls.imports.count, 1)
            if code == .unknownOutcome { XCTAssertFalse(fixture.model.canStart(.importIdentity)) }
            let discarded = await fixture.waitUntil { fixture.inputs.discarded == 1 }
            XCTAssertTrue(discarded)
        }
    }

    func testCancelInvalidFileAndStaleFileCallbacksCloseInputWithoutMakingSlots() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        let cancelled = try await fixture.openInput(.importIdentity)
        fixture.model.cancelInput(cancelled)
        await fixture.expect(.cancelled)
        let invalid = try await fixture.openInput(.importIdentity)
        fixture.model.rejectFileSelection(invalid)
        await fixture.expect(.malformedInput)
        let stale = try await fixture.openInput(.importIdentity)
        fixture.model.replaceRequest(fixture.request)
        fixture.model.submitImport(stale, file: fixture.file, password: "RETIRED-PRIVATE-PASSWORD")
        XCTAssertNil(fixture.model.inputPresentation)
        XCTAssertEqual(fixture.inputs.issued, 0)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.imports.isEmpty)
    }

    func testExportAndCopyHaveDistinctConsentAndExactlyBoundEncryptedHandoffs() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        let exporting = try await fixture.openInput(.export)
        fixture.model.submitTransfer(exporting, password: "PRIVATE-ENCRYPTION-PASSWORD")
        let export = try await fixture.decision()
        XCTAssertEqual(export.identityDisclosure, .export(.documentPicker))
        let before = await fixture.owner.protectedCalls()
        XCTAssertEqual(before.transfers, [])
        try await fixture.answer(export, .approve)
        await fixture.expect(.delivered)

        let copying = try await fixture.openInput(.keyCopy)
        fixture.model.submitTransfer(exporting, password: "STALE-PRIVATE-ENCRYPTION-PASSWORD")
        fixture.model.submitTransfer(copying, password: "PRIVATE-ENCRYPTION-PASSWORD")
        let copy = try await fixture.decision(after: export)
        XCTAssertEqual(copy.identityDisclosure, .keyCopy(.shareBridge))
        XCTAssertNotEqual(export.request.operationID, copy.request.operationID)
        await fixture.expectStale(export)
        try await fixture.answer(copy, .approve)
        await fixture.expect(.delivered)

        let calls = await fixture.owner.protectedCalls()
        XCTAssertEqual(calls.transfers.map(\.purpose), [.portableExport, .protectedKeyCopy])
        XCTAssertEqual(calls.transfers.map(\.recipientID), [IdentityPresentationFixture.uuid(34), IdentityPresentationFixture.uuid(35)])
        XCTAssertEqual(calls.transfers.map(\.format), [.pkcs12Identity, .pkcs12Identity])
        XCTAssertTrue(copy.identityDisclosure?.details.joined().contains("clipboard is not used") == true)
        XCTAssertFalse(String(reflecting: calls.transfers).contains(fixture.values.teamSentinel))
        XCTAssertEqual(fixture.inputs.issued, 2)
        let discarded = await fixture.waitUntil { fixture.inputs.discarded == 2 }
        XCTAssertTrue(discarded)
    }

    func testDestinationCancellationUnsupportedAndUncertainTransferNeverRetry() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        fixture.inputs.destinationMode = .cancel
        fixture.model.actionHandler(.keyCopy)()
        await fixture.expect(.cancelled)
        XCTAssertNil(fixture.model.inputPresentation)
        fixture.inputs.destinationMode = .normal
        await fixture.owner.setTransfer(destinationUnavailable: true)
        let denied = try await fixture.openInput(.keyCopy)
        fixture.model.submitTransfer(denied, password: "PRIVATE-ENCRYPTION-PASSWORD")
        await fixture.expect(.unavailable)
        XCTAssertEqual(fixture.scene.assignments.count, 0)

        await fixture.owner.setTransfer(failure: .unknownOutcome)
        let sent = try await fixture.openInput(.keyCopy)
        fixture.model.submitTransfer(sent, password: "PRIVATE-ENCRYPTION-PASSWORD")
        try await fixture.answer(fixture.decision(), .approve)
        await fixture.expect(.recoveryRequired)
        fixture.model.actionHandler(.keyCopy)()
        fixture.model.submitTransfer(sent, password: "PRIVATE-ENCRYPTION-PASSWORD")
        XCTAssertFalse(fixture.model.canStart(.keyCopy))
        let calls = await fixture.owner.protectedCalls()
        XCTAssertEqual(calls.transfers.count, 1)
    }

    func testExportPolicyIsSeparateAndIntrinsicCapabilityCannotBeOverridden() async throws {
        for (policy, state) in [(IdentityKeyExportability.unestablished, IdentityKeyTransferReport.KeyState.transferable),
                                (.nonExportable, .transferable), (.exportable, .intrinsicallyUnsupported),
                                (.exportable, .missing), (.exportable, .ineligibleLifecycle)] {
            let fixture = try await IdentityOperationFixture.make(key: state)
            await fixture.owner.setTransferReport(policy: policy, state: state)
            await fixture.load()
            XCTAssertFalse(fixture.model.canStart(.export))
            XCTAssertFalse(fixture.model.canStart(.keyCopy))
            XCTAssertEqual(fixture.model.canStart(.enableExport), state == .transferable)
        }
        let fixture = try await IdentityOperationFixture.make()
        await fixture.owner.setTransferReport(policy: .unestablished, state: .transferable)
        await fixture.load()
        fixture.model.actionHandler(.enableExport)()
        let grant = try await fixture.decision()
        XCTAssertEqual(grant.identityDisclosure, .exportPolicy(.exportable))
        try await fixture.answer(grant, .approve)
        await fixture.expect(.policyChanged)
        let granted = await fixture.waitUntil { fixture.model.canStart(.export) }
        XCTAssertTrue(granted)
        fixture.model.actionHandler(.disableExport)()
        let revoke = try await fixture.decision(after: grant)
        XCTAssertEqual(revoke.identityDisclosure, .exportPolicy(.nonExportable))
        try await fixture.answer(revoke, .approve)
        await fixture.expect(.policyChanged)
        let disabled = await fixture.waitUntil { fixture.model.keyTransfer?.policy == .nonExportable }
        XCTAssertTrue(disabled)
        XCTAssertFalse(fixture.model.canStart(.export))
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.transfers.isEmpty)
    }

    func testMismatchedRecipientConsentNeverReachesAViewOrHandoff() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.owner.substituteTransferRecipient()
        await fixture.load()
        let input = try await fixture.openInput(.export)
        fixture.model.submitTransfer(input, password: "PRIVATE-ENCRYPTION-PASSWORD")
        await fixture.expect(.stale)
        XCTAssertEqual(fixture.scene.assignments.count, 0)
        let calls = await fixture.owner.protectedCalls()
        XCTAssertTrue(calls.transfers.isEmpty)
    }

    func testPriorExportInputCannotCrossRefreshedIdentityRevisionOrExpiredDeadline() async throws {
        let fixture = try await IdentityOperationFixture.make()
        await fixture.load()
        let previous = try await fixture.openInput(.export)
        await fixture.owner.setReport(try fixture.values.report(revision: 2))
        await fixture.model.refresh()
        fixture.model.submitTransfer(previous, password: "PRIVATE-ENCRYPTION-PASSWORD")
        XCTAssertEqual(fixture.inputs.issued, 0)
        let newEvidence = await fixture.waitUntil { fixture.model.canStart(.export) }
        XCTAssertTrue(newEvidence)
        let expired = try await fixture.openInput(.export)
        fixture.clock.expire()
        fixture.model.submitTransfer(expired, password: "PRIVATE-ENCRYPTION-PASSWORD")
        await fixture.expect(.expired)
        XCTAssertEqual(fixture.inputs.issued, 0)
        XCTAssertEqual(fixture.scene.assignments.count, 0)
    }
}

private struct IdentityPresentationStatusEvaluator: CertificateStatusEvaluationPort {
    let status: CertificateRevocationStatus

    func evaluateCertificateStatus(_ request: CertificateStatusEvaluationRequest) async throws -> CertificateStatusEvidence {
        let positive = status == .good || status == .revoked
        let nextAction: CertificateStatusNextAction?
        switch status {
        case .good: nextAction = nil
        case .revoked: nextAction = .replaceCertificate
        case .unknown: nextAction = .inspectIdentity
        case .unavailable: nextAction = .retryWhenAvailable
        }
        return try CertificateStatusEvidence(identity: request.material.identity, certificateID: request.material.certificateID,
            status: status, evidenceLevel: positive ? .cryptographicallyVerified : nil, observedAt: positive ? request.requestedAt : nil,
            platformValidUntil: positive ? request.requestedAt.addingTimeInterval(60) : nil, nextAction: nextAction)
    }
}

private struct IdentityPresentationOwnerClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private final class IdentityOperationClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false

    func expire() { lock.withLock { expired = true } }

    func now() -> MonotonicInstant {
        let now = IdentityPresentationOwnerClock().now()
        return lock.withLock {
            expired ? MonotonicInstant(uptimeNanoseconds: UInt64.max) : now
        }
    }
}

private actor IdentityPresentationLatch {
    private var arrived = false
    private var released = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func waitForArrival() async {
        if !arrived { await withCheckedContinuation { arrival = $0 } }
    }

    func pause() async {
        arrived = true
        arrival?.resume()
        arrival = nil
        if !released { await withCheckedContinuation { continuation = $0 } }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class IdentityOperationInputs {
    enum DestinationMode { case normal, cancel }

    var destinationMode = DestinationMode.normal
    var issued = 0
    var discarded = 0

    func discard() -> @Sendable () -> Void {
        { [weak self] in Task { @MainActor in self?.discarded += 1 } }
    }

    func token(purpose: ProtectedValuePurpose, operation: OperationIdentity, scope: Scope,
               generations: ContextGenerations, deadline: MonotonicDeadline) -> SecretInput {
        SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: purpose, operation: operation, scope: scope, generations: generations, deadline: deadline)
    }
}

@MainActor
private final class IdentityOperationScene {
    let broker: SceneDecisionBroker
    let sceneID = ScenePresentationID()
    let registration = SceneRegistrationIdentity(generation: 1)
    var scene: IdentityDecisionScene?
    var assignments: [SceneDecisionAssignment] = []
    private var observer: Task<Void, Never>?

    init(broker: SceneDecisionBroker) { self.broker = broker }

    deinit { observer?.cancel() }

    func activate() async throws {
        let registered = await broker.registerScene(sceneID, identity: registration)
        let updates = try XCTUnwrap(registered)
        observer = Task { @MainActor [weak self] in
            for await event in updates {
                if case .assignment(let value?) = event { self?.assignments.append(value) }
            }
        }
        await broker.setScene(sceneID, identity: registration, transitionSequence: 1, active: true)
        scene = IdentityDecisionScene(sceneID: sceneID, registration: registration, activitySequence: 1)
    }

    func deactivate() async {
        scene = nil
        await broker.setScene(sceneID, identity: registration, transitionSequence: 2, active: false)
    }

    func remove() async {
        scene = nil
        await broker.unregisterScene(sceneID, stoppedAt: 2)
    }
}

@MainActor
private struct IdentityOperationFixture {
    let values: IdentityPresentationFixture
    let report: IdentityReport
    let request: IdentityPresentationRequest
    let model: IdentityPresentationModel
    let owner: IdentityPresentationIdentitiesFake
    let scene: IdentityOperationScene
    let clock: IdentityOperationClock
    let inputs: IdentityOperationInputs
    let file = URL(fileURLWithPath: "/synthetic-private-upload.p12")

    static func make(lifecycle: IdentityLifecycleStatus = .active, key: IdentityKeyTransferReport.KeyState = .transferable,
                     certificateStatus: CertificateRevocationStatus = .good,
                     inventoryStatus: CertificateRevocationStatus = .good) async throws -> Self {
        let values = IdentityPresentationFixture()
        let report = try values.report(keyAvailability: key == .missing ? .missing : .available,
            correspondence: key == .missing ? .unknown : .verified, revocationStatus: inventoryStatus,
            lifecycleStatus: lifecycle)
        let clock = IdentityOperationClock()
        let scene = IdentityOperationScene(broker: SceneDecisionBroker())
        try await scene.activate()
        let inputs = IdentityOperationInputs()
        let owner = IdentityPresentationIdentitiesFake(report: report, decisions: scene.broker)
        await owner.setTransferReport(policy: .exportable, state: key)
        let scope = try values.scope
        let accountTeam = try AccountTeamScope(installationID: values.installationID, accountID: values.accountID,
            accountGeneration: values.accountGeneration, sessionGeneration: SessionGeneration(rawValue: 5),
            teamID: values.teamID, teamGeneration: values.teamGeneration)
        let authority = IdentityPresentationAuthority(owner: accountTeam,
            configurationScope: try SettingScope(identity: Scope(installationID: values.installationID)),
            configurationRevision: ConfigurationRevision(rawValue: 1))
        let request = IdentityPresentationRequest(identityID: report.identityID, scope: scope, generations: report.generations,
            policy: try values.policy, authority: authority)
        let source = IdentityPresentationImport(workflow: P12IdentityImport(identities: owner, clock: clock), issue: { invocation, _, password in
            inputs.issued += 1
            let material = inputs.token(purpose: .signingKey, operation: invocation.operation, scope: invocation.scope,
                generations: invocation.generations, deadline: invocation.deadline)
            let passphrase = password.map { _ in
                inputs.token(purpose: .identityImportPassword, operation: invocation.operation, scope: invocation.scope,
                    generations: invocation.generations, deadline: invocation.deadline)
            }
            return (try ProtectedIdentityInput(operation: invocation.operation, scope: invocation.scope, generations: invocation.generations,
                material: material, password: passphrase, format: .pkcs12, maximumByteCount: 4096, deadline: invocation.deadline), inputs.discard())
        })
        let transfer = IdentityPresentationTransfer(select: { invocation, identity, purpose in
            guard inputs.destinationMode == .normal else { return nil }
            let isExport = purpose == .portableExport
            return try IdentityProtectedDestinationRequest(identity: identity, operation: invocation.operation, purpose: purpose,
                destination: isExport ? .documentPicker : .shareBridge,
                recipientID: IdentityPresentationFixture.uuid(isExport ? 34 : 35), deadline: invocation.deadline)
        }, issueProtection: { proposal, _ in
            inputs.issued += 1
            let passphrase = inputs.token(purpose: .exportPassphrase, operation: proposal.operation, scope: proposal.identity.scope,
                generations: proposal.identity.generations, deadline: proposal.deadline)
            return (ExportProtection(owner: .identities, purpose: proposal.purpose.protectionPurpose,
                recipientID: proposal.recipientID, destination: proposal.destination, format: .pkcs12Identity, mode: .encrypted,
                explicitConsent: true, requiresPassphrase: true, passphrase: passphrase), inputs.discard())
        })
        let statusService = CertificateExpirationStatusService(identities: owner,
            evaluator: IdentityPresentationStatusEvaluator(status: certificateStatus), monotonicNow: { clock.now() }, wallNow: { values.now })
        let operations = IdentityPresentationOperations(clock: clock,
            deadline: { MonotonicDeadline(instant: try clock.now().advanced(byNanoseconds: 20_000_000_000)) },
            scene: { scene.scene }, inspection: owner, certificateStatus: statusService, discover: nil,
            makeRevocationRequest: { invocation, identity, certificate, current in
                let team = AccountTeamKey(accountID: current.owner.accountID, appleTeamID: values.teamID)
                let resource = try PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: "fixture-remote-cert")
                let intent = EffectIntent(operationID: invocation.operation.operationID, effectID: EffectID(rawValue: UUID()),
                    attemptID: invocation.operation.attemptID, planVersion: OperationPlanVersion(revision: 1, digest: certificate.digest),
                    kind: .portalMutation, scope: identity.scope, generations: current.owner.generations,
                    subjectIDs: [.team(team), .certificate(certificate)], desiredDigest: certificate.digest, priorDigest: certificate.digest,
                    deadline: invocation.deadline, requiresObservation: true)
                return try IdentityCertificateRevocationRequest(identity: identity, certificateID: certificate,
                    resource: resource, owner: current.owner, configurationScope: current.configurationScope,
                    configurationRevision: current.configurationRevision, intent: intent)
            }, protectedImport: source, protectedTransfer: transfer)
        let model = IdentityPresentationModel(dependencies: .init(identities: owner, now: { values.now }, operations: operations), request: request)
        return Self(values: values, report: report, request: request, model: model, owner: owner, scene: scene, clock: clock, inputs: inputs)
    }

    func load(file: StaticString = #filePath, line: UInt = #line) async {
        await model.refresh()
        let loaded = await waitUntil { model.keyTransfer != nil }
        XCTAssertTrue(loaded, "Expected current owner evidence", file: file, line: line)
    }

    func openInput(_ action: IdentityAction, file: StaticString = #filePath, line: UInt = #line) async throws -> IdentityInputPresentation {
        model.actionHandler(action)()
        _ = await waitUntil { model.inputPresentation != nil }
        return try XCTUnwrap(model.inputPresentation, "No input for \(action) in \(String(describing: model.actionStatus))", file: file, line: line)
    }

    func decision(after previous: SceneDecisionAssignment? = nil, file: StaticString = #filePath,
                  line: UInt = #line) async throws -> SceneDecisionAssignment {
        _ = await waitUntil { scene.assignments.last != nil && scene.assignments.last != previous }
        let assigned = try XCTUnwrap(scene.assignments.last, "No decision in \(String(describing: model.actionStatus))", file: file, line: line)
        XCTAssertNotEqual(assigned, previous, file: file, line: line)
        XCTAssertEqual(assigned.sceneID, scene.sceneID, file: file, line: line)
        return assigned
    }

    func answer(_ decision: SceneDecisionAssignment, _ choice: DecisionChoice) async throws {
        try await scene.broker.submitAnswer(decision, answer: Self.makeAnswer(decision, choice))
    }

    func expectStale(_ decision: SceneDecisionAssignment, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await answer(decision, .approve)
            XCTFail("An expired assignment was accepted", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration, file: file, line: line)
        }
    }

    func expect(_ status: IdentityActionStatus, file: StaticString = #filePath, line: UInt = #line) async {
        _ = await waitUntil { model.actionStatus == status }
        XCTAssertEqual(model.actionStatus, status, file: file, line: line)
    }

    func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<4_096 {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    private static func makeAnswer(_ decision: SceneDecisionAssignment, _ choice: DecisionChoice) -> DecisionAnswer {
        let request = decision.request
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: choice)
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}

private struct IdentityPresentationFixture {
    let installationID = InstallationID(rawValue: Self.uuid(1))
    let accountID = AccountID(rawValue: Self.uuid(2))
    let teamID = AppleTeamID(rawValue: "TEAM-SYNTHETIC")
    let accountGeneration = AccountGeneration(rawValue: 3)
    let teamGeneration = TeamGeneration(rawValue: 7)
    let identityID = IdentityID(rawValue: Self.uuid(4))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let leaf = Data([0x30, 0x03, 0x02, 0x01, 0x2a])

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
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Self.leaf)))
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

private actor IdentityPresentationIdentitiesFake: IdentitiesPort, IdentityPresentationInspectionPort, IdentityImportPort {
    private let decisions: SceneDecisionBroker?
    private var keyState: IdentityKeyTransferReport.KeyState = .transferable
    private var exportPolicy: IdentityKeyExportability = .exportable
    private var presentationLifecycle: IdentityLifecycleStatus?
    private var revocationAllowed = true
    private var revocationState: IdentityCertificateRevocationResult.State = .revoked
    private var importFailure: FailureCode?
    private var importRisks: Set<IdentityImportRisk> = []
    private var transferFailure: FailureCode?
    private var destinationUnavailable = false
    private var changeRecipient = false
    private var revocationLatch: IdentityPresentationLatch?
    private var submittedRevocations: [IdentityCertificateRevocationRequest] = []
    private var reconciledRevocations: [IdentityCertificateRevocationRequest] = []
    private var transfers: [IdentityProtectedDestinationRequest] = []
    private var imports: [OperationIdentity] = []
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

    init(report: IdentityReport, decisions: SceneDecisionBroker? = nil) {
        self.report = report
        self.decisions = decisions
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
        guard decisions != nil else { throw IdentityPresentationFixture.unavailableFailure() }
        imports.append(input.operation)
        if let importFailure {
            let certainty: EffectCertainty = importFailure == .unknownOutcome ? .unknown : .unavailable
            throw IdentityPresentationFixture.failure(code: importFailure, certainty: certainty)
        }
        let reference = SecretRef(id: UUID(), owner: .identities, purpose: .signingKey, scope: input.scope,
            generations: input.generations, protectionClass: .signingKey)
        let certificate = SecretRef(id: UUID(), owner: .identities, purpose: .identityCertificateMaterial, scope: input.scope,
            generations: input.generations, protectionClass: .identityCertificateMaterial)
        return try IdentityCandidate(id: UUID(), revision: IdentityCandidateRevision(rawValue: 1),
            operation: input.operation, scope: input.scope, generations: input.generations, signingKey: report.signingKey,
            stagedKey: reference, stagedCertificateMaterial: certificate,
            importEvidence: IdentityImportEvidence(inputDigest: report.certificate.certificateID.digest, risks: importRisks),
            validity: report.certificate.validity, origin: .imported, deadline: input.deadline)
    }

    func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID {
        if let decisions, !importRisks.isEmpty {
            let prompt = try IdentityImportRiskPrompt(request: approval(candidate.operation, candidate.generations, candidate.deadline),
                                                      candidate: candidate)
            try await requireApproval(decisions.request(prompt, interaction: interaction))
        }
        let next = IdentityID(rawValue: IdentityPresentationFixture.uuid(90))
        let imported = try IdentityPresentationFixture().report(identityID: next)
        inventoryReports.append(imported)
        advanceInventoryRevision()
        return next
    }

    func readCertificateMaterial(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityCertificateMaterialRead {
        let report = try await inspect(request.identity)
        return try IdentityCertificateMaterialRead(identity: request.identity, certificateID: report.certificate.certificateID,
            leafDER: IdentityPresentationFixture.leaf, issuerDER: nil)
    }

    func inspectKeyTransfer(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityKeyTransferReport {
        let current = try await inspect(request.identity)
        return IdentityKeyTransferReport(identity: request.identity,
            localLifecycle: presentationLifecycle ?? current.lifecycleStatus, policy: exportPolicy, keyState: keyState)
    }

    func inspectCertificateRevocation(_ request: IdentityCertificateRevocationRequest) async throws {
        let current = try await inspect(request.identity)
        guard revocationAllowed, (presentationLifecycle ?? current.lifecycleStatus).admitsNewCertificateRevocation,
              current.certificate.certificateID == request.certificateID else {
            throw IdentityPresentationFixture.unavailableFailure(scope: request.identity.scope)
        }
    }

    func revokeCertificate(_ request: IdentityCertificateRevocationRequest,
                           interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult {
        try await inspectCertificateRevocation(request)
        if let decisions {
            let prompt = try revocationPrompt(request)
            try await requireApproval(decisions.request(prompt, interaction: interaction))
        }
        guard !Task.isCancelled else { throw CancellationError() }
        submittedRevocations.append(request)
        if let revocationLatch { await revocationLatch.pause() }
        return try revocationResult(request)
    }

    func reconcileCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                        resolution: IdentityCertificateRevocationResolution) async throws
    -> IdentityCertificateRevocationResult {
        guard submittedRevocations.contains(request), resolution.owner.scope == request.identity.scope else {
            throw IdentityPresentationFixture.unavailableFailure(scope: request.identity.scope)
        }
        reconciledRevocations.append(request)
        return try revocationResult(request)
    }

    private func revocationResult(_ request: IdentityCertificateRevocationRequest) throws -> IdentityCertificateRevocationResult {
        var identity = request.identity
        if revocationState == .revoked {
            let retired = try IdentityPresentationFixture().report(identityID: identity.identityID,
                keyAvailability: report.keyAvailability, correspondence: report.keyCorrespondence,
                revocationStatus: .revoked, lifecycleStatus: .revoked, revision: report.revision.rawValue + 1)
            setReport(retired)
            identity = try IdentityReference(identityID: identity.identityID, scope: identity.scope, generations: identity.generations,
                inventoryRevision: IdentityInventoryRevision(rawValue: inventoryRevision), identityRevision: retired.revision)
        }
        return IdentityCertificateRevocationResult(operation: request.operation, identity: identity, state: revocationState,
            portalOperation: nil, portalEffect: nil, claimID: nil)
    }

    func admitProtectedDestination(_ request: IdentityProtectedDestinationRequest) async throws -> IdentityProtectedDestinationAdmission {
        guard !destinationUnavailable else { throw IdentityPresentationFixture.unavailableFailure() }
        return IdentityProtectedDestinationAdmission(id: UUID(), request: request)
    }

    func authorizeProtectedTransfer(_ admission: IdentityProtectedDestinationAdmission, protection: ExportProtection,
        interaction: InteractionPolicy) async throws -> IdentityProtectedTransferRequest {
        let request = admission.request
        let decision = try approval(request.operation, request.identity.generations, request.deadline)
        if changeRecipient, let decisions {
            let alternate = UUID()
            let proposal = try IdentityProtectedDestinationRequest(identity: request.identity, operation: request.operation,
                purpose: request.purpose, destination: request.destination, recipientID: alternate, deadline: request.deadline)
            let altered = IdentityProtectedDestinationAdmission(id: admission.id, request: proposal)
            let options = ExportProtection(owner: protection.owner, purpose: protection.purpose, recipientID: alternate,
                destination: protection.destination, format: protection.format, mode: protection.mode,
                explicitConsent: protection.explicitConsent, requiresPassphrase: protection.requiresPassphrase, passphrase: protection.passphrase)
            let prompt = try IdentityExportConsentPrompt(request: decision, admission: altered, protection: options)
            _ = try await decisions.request(prompt, interaction: interaction)
            throw IdentityPresentationFixture.unavailableFailure()
        }
        guard let decisions else { throw IdentityPresentationFixture.unavailableFailure() }
        let answer: DecisionAnswer
        switch request.purpose {
        case .portableExport:
            let prompt = try IdentityExportConsentPrompt(request: decision, admission: admission, protection: protection)
            answer = try await decisions.request(prompt, interaction: interaction)
        case .protectedKeyCopy:
            let policy = try IdentityKeyExportPolicy(state: .exportable, revision: 1, identity: report,
                keyReference: fakeKeyReference())
            let prompt = try IdentityKeyCopyConsentPrompt(request: decision, admission: admission, protection: protection, keyPolicy: policy)
            answer = try await decisions.request(prompt, interaction: interaction)
        }
        return try IdentityProtectedTransferRequest(
            approval: IdentityProtectedTransferApproval(admission: admission, decisionRequest: decision, answer: answer),
            protection: protection)
    }

    func transferProtectedIdentity(_ request: IdentityProtectedTransferRequest) async throws -> IdentityProtectedHandoffReceipt {
        transfers.append(request.destinationAdmission.request)
        if let transferFailure {
            throw IdentityPresentationFixture.failure(code: transferFailure, certainty: .unknown)
        }
        return IdentityProtectedHandoffReceipt(id: UUID(), request: request, exportLeaseID: UUID(),
            completedAt: IdentityPresentationOwnerClock().now())
    }

    func changeKeyExportability(_ change: IdentityExportabilityChange, interaction: InteractionPolicy) async throws -> IdentityReference {
        guard let decisions else { throw IdentityPresentationFixture.unavailableFailure() }
        let prompt = try IdentityExportabilityConsentPrompt(
            request: approval(change.operation, change.ownerScope.generations, change.deadline), change: change,
            keyReference: fakeKeyReference(), priorPolicyRevision: 1)
        try await requireApproval(decisions.request(prompt, interaction: interaction))
        let updated = try report.revised(to: IdentityRevision(rawValue: report.revision.rawValue + 1))
        setReport(updated)
        exportPolicy = change.state
        return try IdentityReference(identityID: updated.identityID, scope: updated.scope, generations: updated.generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: inventoryRevision), identityRevision: updated.revision)
    }

    private func approval(_ operation: OperationIdentity, _ generations: ContextGenerations,
                          _ deadline: MonotonicDeadline) throws -> DecisionRequest {
        try DecisionRequest(id: DecisionID(UUID()), operationID: operation.operationID, attemptID: operation.attemptID,
            generations: generations, deadline: deadline, choices: [.approve, .reject])
    }

    private func requireApproval(_ answer: DecisionAnswer) throws {
        guard answer.choice == .approve else {
            throw IdentityPresentationFixture.failure(code: .userRejected, certainty: .unavailable)
        }
    }

    private func fakeKeyReference() -> SecretRef {
        SecretRef(id: IdentityPresentationFixture.uuid(21), owner: .identities, purpose: .signingKey,
            scope: report.scope, generations: report.generations, protectionClass: .signingKey)
    }

    private func revocationPrompt(_ selection: IdentityCertificateRevocationRequest) throws -> IdentityCertificateRevocationPrompt {
        let effect = selection.intent
        let owner = selection.owner
        let now = IdentityPresentationOwnerClock().now()
        let intent = try IdentityEffectPrecondition(operation: selection.operation, effectID: effect.effectID,
            identityID: selection.identity.identityID, signingKey: report.signingKey, scope: owner,
            revision: selection.identity.identityRevision, priorStateDigest: XCTUnwrap(effect.priorDigest),
            desiredStateDigest: XCTUnwrap(effect.desiredDigest), deadline: effect.deadline)
        let reference = SessionReference(sessionID: SessionID(rawValue: UUID()), accountID: owner.accountID,
            accountGeneration: try XCTUnwrap(owner.generations.account), sessionGeneration: try XCTUnwrap(owner.generations.session),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                                                        revision: ProviderConfigurationRevision(rawValue: 1)))
        let credential = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: owner.installationID, accountID: owner.accountID),
            generations: ContextGenerations(account: owner.generations.account, session: owner.generations.session),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose) throws -> SessionLease {
            try SessionLease(leaseID: UUID(), reference: reference, scope: owner, purpose: purpose,
                credentialReference: credential, deadline: effect.deadline, issuedAt: now)
        }
        let signing = try lease(.signingIdentity)
        let portal = try lease(.portalMutation)
        let binding = try PortalCertificateRevocationBinding(intent: intent, identityEffect: effect, identity: selection.identity,
            configurationRevision: selection.configurationRevision, operation: Self.freshOperation(), effectID: EffectID(rawValue: UUID()),
            route: .developerPortal, signingSession: signing, portalSession: portal, at: now)
        let leaf = IdentityPresentationFixture.leaf
        let material = try IdentityCertificateMaterialRead(identity: selection.identity,
            certificateID: selection.certificateID, leafDER: leaf, issuerDER: nil)
        let row = try PortalCertificateListRow(resource: selection.resource, leafDER: leaf, status: .active)
        let observation = try PortalCertificateObservation(binding: binding, resource: selection.resource, material: material,
            rows: [row], completeness: .complete, route: .developerPortal, requestID: RequestID(rawValue: UUID()),
            startedAt: now, completedAt: now, session: portal, at: now)
        return try IdentityCertificateRevocationPrompt(request: approval(selection.operation, owner.generations, effect.deadline),
            selection: selection, observation: observation)
    }

    static func freshOperation() -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
    }

    func pauseRevocation(with latch: IdentityPresentationLatch) { revocationLatch = latch }

    func substituteTransferRecipient() { changeRecipient = true }

    func setPresentationLifecycle(_ status: IdentityLifecycleStatus) { presentationLifecycle = status }

    func setTransferReport(policy: IdentityKeyExportability, state: IdentityKeyTransferReport.KeyState) {
        exportPolicy = policy
        keyState = state
    }

    func setRevocation(allowed: Bool = true, state: IdentityCertificateRevocationResult.State = .revoked) {
        revocationAllowed = allowed
        revocationState = state
    }

    func setImport(failure: FailureCode? = nil, risks: Set<IdentityImportRisk> = []) {
        importFailure = failure
        importRisks = risks
    }

    func setTransfer(failure: FailureCode? = nil, destinationUnavailable: Bool = false) {
        transferFailure = failure
        self.destinationUnavailable = destinationUnavailable
    }

    func protectedCalls() -> (revocations: [IdentityCertificateRevocationRequest],
        reconciliations: [IdentityCertificateRevocationRequest], transfers: [IdentityProtectedDestinationRequest], imports: [OperationIdentity]) {
        (submittedRevocations, reconciledRevocations, transfers, imports)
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
