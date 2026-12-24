import Foundation
import XCTest
@testable import ByStore
#if os(iOS)
@_spi(PortalTransport) import ByStoreDomain
import SwiftUI
import UIKit
@testable import ByStoreInfrastructure
#else
import ByStoreDomain
#endif

@MainActor
final class BSTAPP0019Tests: XCTestCase {
    func testContextRequiresTheVerifiedSelectedTeamAndCompatibleConfiguration() throws {
        let f = try PortalPresentationFixture()
        let otherTeam = try PortalPresentationFixture(teamName: "FIXTURE-OTHER-TEAM")
        let otherInstallation = try PortalPresentationFixture(installationNumber: 20)
        let newer = try PortalPresentationFixture(accountGeneration: 2)
        XCTAssertEqual(f.context.membership.program, .free)
        XCTAssertEqual(f.context.membership.quotaEvidence.first?.limit, 5)
        for owner in [otherTeam.context.owner, newer.context.owner] {
            XCTAssertThrowsError(try PortalResourcesContext(account: f.account, owner: owner,
                configuration: f.context.configuration)) { XCTAssertEqual($0 as? PortalScreenIssue, .stale) }
        }
        let wrongSchema = ConfigSnapshotID(scope: f.context.configuration.scope,
            schemaVersion: 999, revision: f.context.configuration.revision)
        for config in [otherInstallation.context.configuration, wrongSchema] {
            XCTAssertThrowsError(try PortalResourcesContext(account: f.account, owner: f.context.owner,
                configuration: config)) { XCTAssertEqual($0 as? PortalScreenIssue, .stale) }
        }
        let unverified = try AccountSnapshot(reference: f.account.reference, emailLocator: f.account.emailLocator,
            displayName: nil, verifiedIdentity: nil, status: .unverified, selectedMembership: nil, memberships: [])
        XCTAssertThrowsError(try PortalResourcesContext(account: unverified, owner: f.context.owner,
            configuration: f.context.configuration)) { XCTAssertEqual($0 as? PortalScreenIssue, .stale) }
    }

    func testMissingContextAndUnavailableReadAuthorityStayDistinguishableFromEmptyInventory() async throws {
        let f = try PortalPresentationFixture()
        let scene = PortalPanelScene()
        let noAccess = PortalResourcesPresentationModel(access: nil, scene: { scene.current })
        XCTAssertNil(noAccess.appear(nil))
        XCTAssertNil(noAccess.context)
        XCTAssertEqual(noAccess.phase, .unavailable)
        XCTAssertNil(noAccess.appear(f.context))
        XCTAssertEqual(noAccess.phase, .unavailable)
        XCTAssertFalse(noAccess.canSelect)
        XCTAssertNil(noAccess.inventory)

        let portal = PortalPanelStub([.success(try f.page(.device, []))])
        let model = f.model(portal: portal, scene: scene)
        await model.appear(f.context)?.value
        XCTAssertEqual(model.phase, .current)
        XCTAssertEqual(model.inventory?.resources, [])
        XCTAssertTrue(model.canSelect)
    }

    func testAllFourPanelsUseExactAuthorityAndKeepDuplicateDisplayNamesIndependent() async throws {
        let f = try PortalPresentationFixture()
        let first = try f.resource(.device, id: "DEV-FIRST")
        let second = try f.resource(.device, id: "DEV-SECOND")
        let app = try f.resource(.appID, id: "APP-1")
        let group = try f.resource(.appGroup, id: "GROUP-1")
        let profile = try f.resource(.profile, id: "PROFILE-1")
        let portal = PortalPanelStub([
            .success(try f.page(.device, [first, second])),
            .success(try f.page(.appID, [app])),
            .success(try f.page(.appGroup, [group])),
            .success(try f.page(.profile, [profile]))
        ])
        let accounts = PortalAccountStub(f.lease)
        let model = f.model(portal: portal, accounts: accounts, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        model.selectionAction(second)()
        XCTAssertEqual(model.selected?.key, second.key)
        for resource in [app, group, profile] {
            await model.collectionAction()(resource.kind)?.value
            XCTAssertEqual(model.inventory?.resources, [resource])
            XCTAssertNil(model.selected)
            model.selectionAction(resource)()
            XCTAssertEqual(model.selected, resource)
            model.previewAction(.edit)()
            XCTAssertEqual(model.preview?.resource, resource)
            XCTAssertTrue(model.preview?.availability.contains("unavailable") == true)
        }
        XCTAssertNil(model.show(.certificate))
        let requests = await portal.queries
        let leases = await accounts.admissions
        XCTAssertEqual(requests.map(\.kind), PortalResourcesPresentationModel.kinds)
        XCTAssertEqual(requests.map(\.scope), Array(repeating: f.context.owner, count: 4))
        XCTAssertEqual(leases, Array(repeating: .portalRead, count: 4))
        let prohibited = await portal.unexpectedOperations
        XCTAssertEqual(prohibited, 0)
    }

    func testPaginationKeepsOneLeaseAndPublishesOnlyAfterTheTerminalPage() async throws {
        let f = try PortalPresentationFixture()
        let first = try f.resource(.device, id: "DEV-FIRST")
        let second = try f.resource(.device, id: "DEV-SECOND")
        let portal = PortalPanelStub([.success(try f.page(.device, [first], more: true)),
            .success(try f.page(.device, [second], offset: 1))])
        let accounts = PortalAccountStub(f.lease)
        let model = f.model(portal: portal, accounts: accounts, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        XCTAssertEqual(model.phase, .more)
        XCTAssertEqual(model.stagedResources, [first])
        XCTAssertNil(model.inventory)
        model.selectionAction(first)()
        XCTAssertNil(model.selected)
        let load = model.paginationAction()
        let next = load()
        XCTAssertNil(load())
        await next?.value
        XCTAssertEqual(model.phase, .current)
        XCTAssertEqual(model.inventory?.resources, [first, second])
        XCTAssertEqual(model.stagedResources, [])
        XCTAssertNil(load())
        let leases = await portal.leases
        let admissions = await accounts.admissions
        let requests = await portal.queries
        XCTAssertEqual(requests.map(\.page.offset), [0, 1])
        XCTAssertEqual(leases.map(\.leaseID), [f.lease.leaseID, f.lease.leaseID])
        XCTAssertEqual(admissions, [.portalRead])
    }

    func testIncompleteRefreshAndRejectedTerminalPageKeepTheCompleteInventory() async throws {
        let f = try PortalPresentationFixture()
        let a = try f.resource(.device, id: "DEVICE-A")
        let b = try f.resource(.device, id: "DEVICE-B")
        let portal = PortalPanelStub([.success(try f.page(.device, [a, b])),
            .success(try f.page(.device, [a], revision: 2, more: true)),
            .failure(try f.failure(.partialEffect))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        model.selectionAction(b)()
        let previous = model.inventory
        await model.refreshAction()()?.value
        XCTAssertEqual(model.phase, .more)
        XCTAssertEqual(model.inventory, previous)
        XCTAssertEqual(model.stagedResources, [])
        XCTAssertEqual(model.selected, b)
        model.previewAction(.remove)()
        XCTAssertNil(model.preview)
        await model.paginationAction()()?.value
        XCTAssertEqual(model.phase, .failed(.incomplete))
        XCTAssertEqual(model.inventory, previous)
        XCTAssertEqual(model.selected, b)
        XCTAssertFalse(model.canSelect)
    }

    func testDuplicateKeysAndDifferentRevisionOrTimestampAcrossPagesFailClosed() async throws {
        let f = try PortalPresentationFixture()
        let a = try f.resource(.device, id: "DEVICE-A")
        let b = try f.resource(.device, id: "DEVICE-B")
        let terminal: [(PortalSnapshot, PortalScreenIssue)] = [
            (try f.page(.device, [a], offset: 1), .invalid),
            (try f.page(.device, [b], revision: 2, offset: 1), .stale),
            (try f.page(.device, [b], offset: 1, fetchedAt: Date(timeIntervalSince1970: 101)), .stale),
            (try f.page(.device, [b], offset: 2), .stale)
        ]
        for (page, issue) in terminal {
            let portal = PortalPanelStub([.success(try f.page(.device, [a], more: true)), .success(page)])
            let model = f.model(portal: portal, scene: PortalPanelScene())
            await model.appear(f.context)?.value
            await model.paginationAction()()?.value
            XCTAssertEqual(model.phase, .failed(issue))
            XCTAssertNil(model.inventory)
            XCTAssertEqual(model.stagedResources, [])
        }
    }

    func testOlderSnapshotsAndContradictoryRevisionsNeverReplaceLastGood() async throws {
        let f = try PortalPresentationFixture()
        let first = try f.resource(.device, id: "DEVICE-A")
        let second = try f.resource(.device, id: "DEVICE-B")
        let good = try f.page(.device, [first], revision: 3)
        let portal = PortalPanelStub([.success(good), .success(try f.page(.device, [second], revision: 2)),
            .success(try f.page(.device, [second], revision: 3)), .success(good),
            .success(try f.page(.device, [second], revision: 4))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        model.selectionAction(first)()
        let last = model.inventory
        for issue in [PortalScreenIssue.stale, .invalid] {
            await model.refresh()?.value
            XCTAssertEqual(model.phase, .failed(issue))
            XCTAssertEqual(model.inventory, last)
            XCTAssertEqual(model.selected, first)
        }
        await model.refresh()?.value
        XCTAssertEqual(model.phase, .current)
        XCTAssertEqual(model.inventory, last)
        await model.refresh()?.value
        XCTAssertEqual(model.inventory?.resources, [second])
        XCTAssertNil(model.selected)
        XCTAssertNil(model.history)
    }

    func testWrongTeamKindGenerationAndNonfiniteTimeCannotBecomeVisible() async throws {
        let f = try PortalPresentationFixture()
        let foreign = try PortalPresentationFixture(teamName: "FOREIGN-TEAM")
        let wrongGeneration = try PortalPresentationFixture(teamGeneration: 4)
        let a = try f.resource(.device, id: "DEVICE-A")
        let testCases: [(PortalSnapshot, PortalScreenIssue)] = [
            (try foreign.page(.device, []), .stale),
            (try wrongGeneration.page(.device, []), .stale),
            (try f.page(.profile, []), .stale),
            (try f.page(.device, [], fetchedAt: Date(timeIntervalSince1970: .infinity)), .invalid)
        ]
        for (page, issue) in testCases {
            let model = f.model(portal: PortalPanelStub([.success(try f.page(.device, [a])), .success(page)]),
                scene: PortalPanelScene())
            await model.appear(f.context)?.value
            await model.refresh()?.value
            XCTAssertEqual(model.phase, .failed(issue))
            XCTAssertEqual(model.inventory?.resources, [a])
        }
    }

    func testWrongPurposeAndReauthenticationNeverReachThePortal() async throws {
        let f = try PortalPresentationFixture()
        let portal = PortalPanelStub([])
        let wrongPurpose = try f.makeLease(.portalMutation)
        let mismatch = f.model(portal: portal, accounts: PortalAccountStub(wrongPurpose), scene: PortalPanelScene())
        await mismatch.appear(f.context)?.value
        XCTAssertEqual(mismatch.phase, .failed(.stale))
        let reauthenticate = try f.failure(.unavailable, recovery: .reauthenticate)
        let expired = f.model(portal: portal, accounts: PortalAccountStub(f.lease, error: reauthenticate),
            scene: PortalPanelScene())
        await expired.appear(f.context)?.value
        XCTAssertEqual(expired.phase, .failed(.reauthenticate))
        let reads = await portal.queries
        XCTAssertTrue(reads.isEmpty)
    }

    func testDeadlineWhileAwaitingTheOwnerPreservesLastGood() async throws {
        let f = try PortalPresentationFixture()
        let a = try f.resource(.device, id: "DEVICE-A")
        let gate = PortalPanelGate()
        let clock = PortalPanelClock()
        let portal = PortalPanelStub([.success(try f.page(.device, [a])),
            .success(try f.page(.device, [], revision: 2))], pauseOn: 2, gate: gate)
        let model = f.model(portal: portal, scene: PortalPanelScene(), clock: clock)
        await model.appear(f.context)?.value
        let previous = model.inventory
        let pending = model.refresh()
        await gate.wait()
        clock.set(5_000)
        await gate.release()
        await pending?.value
        XCTAssertEqual(model.phase, .failed(.expired))
        XCTAssertEqual(model.inventory, previous)
        XCTAssertFalse(model.canSelect)
    }

    func testScopeChangeOrLogoutDiscardsLateReadsAndPriorSelections() async throws {
        let f = try PortalPresentationFixture()
        let b = try PortalPresentationFixture(configurationRevision: 4, teamGeneration: 4)
        let first = try f.resource(.device, id: "ORIGINAL-DEVICE")
        let second = try b.resource(.device, id: "REPLACEMENT-DEVICE")
        let gate = PortalPanelGate()
        let portal = PortalPanelStub([.success(try f.page(.device, [first])),
            .success(try f.page(.device, [first], revision: 2)),
            .success(try b.page(.device, [second]))], pauseOn: 2, gate: gate)
        let accounts = PortalAccountStub(f.lease, additional: [b.lease])
        let model = f.model(portal: portal, accounts: accounts, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        let select = model.selectionAction(first)
        select()
        let stalePreview = model.previewAction(.remove)
        let pending = model.refresh()
        await gate.wait()
        await model.appear(b.context)?.value
        await gate.release()
        await pending?.value
        select()
        stalePreview()
        XCTAssertNil(model.selected)
        XCTAssertNil(model.preview)
        XCTAssertEqual(model.inventory?.resources, [second])
        _ = model.appear(nil)
        XCTAssertNil(model.inventory)
        XCTAssertNil(model.selected)
        XCTAssertNil(model.context)
    }

    func testSceneEpochInvalidatesCapturedRefreshSelectionPreviewAndPagination() async throws {
        let f = try PortalPresentationFixture()
        let a = try f.resource(.device, id: "DEVICE-A")
        let scene = PortalPanelScene()
        let portal = PortalPanelStub([.success(try f.page(.device, [a])),
            .success(try f.page(.device, [a], revision: 2, more: true))])
        let model = f.model(portal: portal, scene: scene)
        await model.appear(f.context)?.value
        let choose = model.selectionAction(a)
        let preview = model.previewAction(.create)
        let refresh = model.refreshAction()
        let show = model.collectionAction()
        scene.advance()
        choose()
        preview()
        XCTAssertNil(refresh())
        XCTAssertNil(show(.profile))
        XCTAssertNil(model.selected)
        XCTAssertNil(model.preview)
        XCTAssertFalse(model.canSelect)
        await model.appear(f.context)?.value
        let next = model.paginationAction()
        scene.advance()
        XCTAssertNil(next())
        let queries = await portal.queries
        XCTAssertEqual(queries.count, 2)
    }

    func testDisappearanceBeforeReadAndCancellationAfterSuspensionPublishNothing() async throws {
        let f = try PortalPresentationFixture()
        let a = try f.resource(.device, id: "DEVICE-A")
        let scene = PortalPanelScene()
        let gate = PortalPanelGate()
        let portal = PortalPanelStub([.success(try f.page(.device, [a]))], pauseOn: 1, gate: gate)
        let model = f.model(portal: portal, scene: scene)
        let before = model.appear(f.context)
        model.disappear()
        await before?.value
        let prior = await portal.queries
        XCTAssertEqual(prior.count, 0)
        let after = model.appear(f.context)
        await gate.wait()
        after?.cancel()
        await gate.release()
        await after?.value
        XCTAssertEqual(model.phase, .failed(.cancelled))
        XCTAssertNil(model.inventory)
        XCTAssertNil(model.selected)
        XCTAssertNil(model.preview)
    }

    func testGroupPreviewUsesOnlyObservedExactGroupAndIgnoresRetiredCallbacks() async throws {
        let f = try PortalPresentationFixture()
        let group = try f.resource(.appGroup, id: "GROUP-OBSERVED").key
        let other = try f.resource(.appGroup, id: "GROUP-OTHER").key
        let a = try f.resource(.appID, id: "APP-A", groups: [group])
        let b = try f.resource(.appID, id: "APP-B")
        let portal = PortalPanelStub([.success(try f.page(.device, [])), .success(try f.page(.appID, [a, b]))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        await model.show(.appID)?.value
        model.selectionAction(a)()
        model.previewAction(.dissociate(other))()
        XCTAssertNil(model.preview)
        let unlink = model.previewAction(.dissociate(group))
        unlink()
        let old = try XCTUnwrap(model.preview)
        XCTAssertTrue(old.warnsAboutLastObservedGroup)
        XCTAssertEqual(old.action, .dissociate(group))
        XCTAssertEqual(old.resource?.key, a.key)
        XCTAssertEqual(old.revision, model.inventory?.revision)
        model.selectionAction(b)()
        unlink()
        XCTAssertNil(model.preview)
        model.previewAction(.associate)()
        let association = try XCTUnwrap(model.preview)
        model.dismissPreview(old)
        XCTAssertEqual(model.preview, association)
        XCTAssertFalse(association.warnsAboutLastObservedGroup)
        let prohibited = await portal.unexpectedOperations
        XCTAssertEqual(prohibited, 0)
    }

    func testAssociationPreviewBindsTheExactObservedAppAndUnlinkedGroup() async throws {
        let f = try PortalPresentationFixture()
        let linked = try f.resource(.appGroup, id: "GROUP-LINKED")
        let unlinked = try f.resource(.appGroup, id: "GROUP-UNLINKED")
        let app = try f.resource(.appID, id: "APP-1", groups: [linked.key])
        let portal = PortalPanelStub([.success(try f.page(.device, [])),
            .success(try f.page(.appGroup, [linked, unlinked], revision: 2)),
            .success(try f.page(.appID, [app], revision: 3))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        await model.show(.appGroup)?.value
        await model.show(.appID)?.value
        model.selectionAction(app)()
        XCTAssertEqual(model.observedAssociationGroups.map(\.key), [unlinked.key])
        model.previewAction(.associateGroup(linked.key))()
        XCTAssertNil(model.preview)
        model.previewAction(.associateGroup(unlinked.key))()
        XCTAssertEqual(model.preview?.action, .associateGroup(unlinked.key))
        XCTAssertEqual(model.preview?.resource, app)
        XCTAssertEqual(model.preview?.revision.rawValue, 3)
        XCTAssertEqual(model.preview?.groupRevision?.rawValue, 2)
        XCTAssertEqual(model.inventory?.resources, [app])
        let prohibited = await portal.unexpectedOperations
        XCTAssertEqual(prohibited, 0)
    }

    func testStorageFailureReportsRecoveryWithoutClearingLastGood() async throws {
        let f = try PortalPresentationFixture()
        let resource = try f.resource(.device, id: "DEVICE-A")
        let portal = PortalPanelStub([.success(try f.page(.device, [resource])),
            .failure(try f.failure(.persistenceFailure))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        model.selectionAction(resource)()
        await model.refresh()?.value
        XCTAssertEqual(model.phase, .failed(.storage))
        XCTAssertEqual(model.inventory?.resources, [resource])
        XCTAssertEqual(model.selected, resource)
        XCTAssertFalse(model.canSelect)
    }

    func testReadErrorsAreTypedAndRedacted() throws {
        let f = try PortalPresentationFixture()
        let mapping: [(FailureCode, PortalScreenIssue)] = [
            (.invalidInput, .invalid), (.unknownOutcome, .unverified), (.cancelled, .cancelled),
            (.transportFailure, .connection), (.persistenceFailure, .storage),
            (.deadlineExceeded, .expired), (.staleGeneration, .stale), (.unavailable, .unavailable)
        ]
        for (code, expected) in mapping {
            let issue = PortalScreenIssue(try f.failure(code))
            XCTAssertEqual(issue, expected)
            XCTAssertFalse(issue.message.contains("PRIVATE"))
        }
        XCTAssertFalse(String(describing: f.context).contains("PRIVATE"))
        XCTAssertFalse(String(reflecting: f.context).contains("PRIVATE"))
    }

    func testPerItemReceiptsNeverChangeInventoryOrProveUnreportedOutcomes() async throws {
        let f = try PortalPresentationFixture()
        let profile = try f.resource(.profile, id: "PRIVATE-PROFILE")
        let app = try f.resource(.appID, id: "PRIVATE-APP")
        let group = try f.resource(.appGroup, id: "PRIVATE-GROUP")
        let portal = PortalPanelStub([.success(try f.page(.device, [])), .success(try f.page(.profile, [profile])),
            .success(try f.page(.profile, [], revision: 2))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        await model.show(.profile)?.value
        model.selectionAction(profile)()
        model.previewAction(.removeAllProfiles)()
        XCTAssertEqual(model.preview?.affectedCount, 1)
        let partial = try f.history(.removeProfile(key: profile.key), .partial, [profile.key: .absent])
        model.applyHistory(partial)
        XCTAssertEqual(model.history?.itemStates, [profile.key: .absent])
        XCTAssertEqual(model.inventory?.resources, [profile])
        XCTAssertEqual(model.selected, profile)
        XCTAssertTrue(partial.message.contains("partial"))
        XCTAssertFalse(String(reflecting: partial).contains("PRIVATE-PROFILE"))

        let omitted = try f.history(.dissociateAppGroup(appID: app.key, appGroup: group.key), .partial,
            [app.key: .absent])
        model.applyHistory(omitted)
        XCTAssertEqual(model.history?.itemStates, [app.key: .absent, group.key: .unknown])
        let unknown = try f.history(.removeProfile(key: profile.key), .unknown, [:])
        model.applyHistory(unknown)
        await model.refresh()?.value
        XCTAssertEqual(model.inventory?.resources, [])
        XCTAssertEqual(model.history?.itemStates, [profile.key: .unknown])

        let confirmed = try f.history(.removeProfile(key: profile.key), .confirmed, [profile.key: .absent])
        model.applyHistory(confirmed)
        model.disappear()
        model.applyHistory(nil)
        XCTAssertEqual(model.history, confirmed)
        let foreign = try PortalPresentationFixture(teamName: "FOREIGN-TEAM")
        let foreignProfile = try foreign.resource(.profile, id: "OTHER-PROFILE")
        model.applyHistory(try foreign.history(.removeProfile(key: foreignProfile.key), .unknown, [:]))
        XCTAssertEqual(model.history, confirmed)
        let newer = try PortalPresentationFixture(configurationRevision: 4)
        _ = model.appear(newer.context)
        XCTAssertNil(model.history)
        model.applyHistory(confirmed)
        XCTAssertNil(model.history)
        model.disappear()
        let prohibited = await portal.unexpectedOperations
        XCTAssertEqual(prohibited, 0)
    }

    func testConfirmedOwnerEvidenceSurvivesOlderCallbacksForTheSameEffect() async throws {
        let f = try PortalPresentationFixture()
        let profile = try f.resource(.profile, id: "PROFILE-EXACT")
        let portal = PortalPanelStub([.success(try f.page(.device, []))])
        let model = f.model(portal: portal, scene: PortalPanelScene())
        await model.appear(f.context)?.value
        let remove = PortalMutation.removeProfile(key: profile.key)
        let settled = try f.history(remove, .confirmed, [profile.key: .absent])
        let older = try f.history(remove, .unknown, [:], recordedAt: 99)
        XCTAssertEqual(settled.receipt.effectID, older.receipt.effectID)
        model.applyHistory(settled)
        model.disappear()
        model.applyHistory(older)
        XCTAssertEqual(model.history, settled)
    }

    #if os(iOS)
    func testAppHostedPanelsUseThePinnedReadAdapterWithSyntheticWireOnly() async throws {
        let f = try PortalPresentationFixture()
        let wire = PortalFixtureWire()
        wire.respond { request in
            let path = request.url.path
            if path.hasSuffix("listDevices.action") {
                return .json(#"{"devices":[{"deviceId":"DEV-1","deviceNumber":"FIXTURE-UDID1","name":"Fixture","status":"d"}]}"#)
            }
            if path.hasSuffix("listAppIds.action") {
                return .json(#"{"appIds":[{"appIdId":"APP-1","identifier":"org.example.one","name":"Fixture","features":{"APPLE_FEATURE":true}}]}"#)
            }
            if path.hasSuffix("listApplicationGroups.action") {
                return .json(#"{"applicationGroupList":[{"applicationGroup":"GRP-1","identifier":"group.org.example.one","name":"Fixture"}]}"#)
            }
            if path.hasSuffix("listProvisioningProfiles.action") {
                return .json(#"{"provisioningProfiles":[{"provisioningProfileId":"PRO-1","UUID":"01000000-0000-0000-0000-000000000001","dateExpire":"2030-01-01T00:00:00Z","appId":{"identifier":"org.example.one"},"deviceIds":["DEV-1"]}]}"#)
            }
            return .interrupted
        }
        let clock = PortalPanelClock()
        let configuration = f.context.configuration.revision
        let adapter = SideSignPortalAdapter(transport: wire,
            readAuthority: { PortalReadAuthority(lease: $0, configuration: configuration, program: .free) },
            clock: clock, wallTime: { Date(timeIntervalSince1970: 100) },
            recordID: { _ in PortalAppIDRecordID(rawValue: PortalPresentationFixture.id(29)) })
        let model = f.model(portal: adapter, scene: PortalPanelScene(), clock: clock)
        await model.appear(f.context)?.value
        guard case .device(let device) = try XCTUnwrap(model.inventory?.resources.first) else {
            return XCTFail("Expected device observation")
        }
        XCTAssertEqual(device.version, .unversioned)
        XCTAssertEqual(device.status, .disabled)
        await model.show(.appID)?.value
        guard case .appID(let appID) = try XCTUnwrap(model.inventory?.resources.first) else {
            return XCTFail("Expected App ID observation")
        }
        XCTAssertEqual(appID.capabilities.count, 1)
        XCTAssertEqual(appID.appGroupKeys, [])
        await model.show(.appGroup)?.value
        XCTAssertEqual(model.inventory?.resources.first?.key.resourceID.rawValue, "GRP-1")
        await model.show(.profile)?.value
        guard case .profile(let profile) = try XCTUnwrap(model.inventory?.resources.first) else {
            return XCTFail("Expected profile observation")
        }
        XCTAssertEqual(profile.deviceKeys, [device.key])
        XCTAssertEqual(profile.certificateKeys, [])
        XCTAssertEqual(profile.version, .unversioned)
        XCTAssertEqual(wire.requests.count, 4)
        XCTAssertTrue(wire.submissions.isEmpty)
    }

    func testNativeUnavailableScreenLaysOutInTheAppHost() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = UIWindow(windowScene: scene)
        let hosting = UIHostingController(rootView: NavigationView {
            PortalResourcesView(context: nil, access: nil, scene: { nil })
        })
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await Task.yield()
        hosting.view.layoutIfNeeded()
        XCTAssertTrue(hosting.view.window === window)
        XCTAssertFalse(hosting.view.subviews.isEmpty)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let screenshot = XCTAttachment(image: image)
        screenshot.name = "Portal without an authorized account"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
    #endif
}

@MainActor
private final class PortalPanelScene {
    private let sceneID = ScenePresentationID()
    private let registration = SceneRegistrationIdentity(generation: 1)
    private var activity: UInt64 = 1

    var current: IdentityDecisionScene {
        IdentityDecisionScene(sceneID: sceneID, registration: registration, activitySequence: activity)
    }

    func advance() { activity += 1 }
}

private final class PortalPanelClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 1_000

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: tick) } }
    func set(_ value: UInt64) { lock.withLock { tick = value } }
}

private actor PortalPanelGate {
    private var entered = false
    private var ready: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            pending = continuation
            entered = true
            ready?.resume()
            ready = nil
        }
    }

    func wait() async {
        if entered { return }
        await withCheckedContinuation { ready = $0 }
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

private enum UnexpectedPortalAction: Error { case used }

private actor PortalPanelStub: PortalPort {
    private var queued: [Result<PortalSnapshot, Failure>]
    private let pauseOn: Int?
    private let gate: PortalPanelGate?
    private(set) var queries: [PortalQuery] = []
    private(set) var leases: [SessionLease] = []
    private(set) var unexpectedOperations = 0

    init(_ queued: [Result<PortalSnapshot, Failure>], pauseOn: Int? = nil, gate: PortalPanelGate? = nil) {
        self.queued = queued
        self.pauseOn = pauseOn
        self.gate = gate
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        queries.append(query)
        leases.append(session)
        guard !queued.isEmpty else { throw UnexpectedPortalAction.used }
        let reply = queued.removeFirst()
        if queries.count == pauseOn { await gate?.pause() }
        return try reply.get()
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        unexpectedOperations += 1
        throw UnexpectedPortalAction.used
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        unexpectedOperations += 1
        throw UnexpectedPortalAction.used
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        unexpectedOperations += 1
        throw UnexpectedPortalAction.used
    }
}

private actor PortalAccountStub: AccountsPort {
    private let leases: [SessionLease]
    private let error: Failure?
    private(set) var admissions: [ApplePurpose] = []

    init(_ lease: SessionLease, additional: [SessionLease] = [], error: Failure? = nil) {
        leases = [lease] + additional
        self.error = error
    }

    func lease(_ scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        admissions.append(purpose)
        if let error { throw error }
        guard let exact = leases.first(where: { $0.scope == scope }) else { throw UnexpectedPortalAction.used }
        return exact
    }

    func login(_ input: LoginInput, decisions: DecisionPort) async throws -> AccountSnapshot { throw UnexpectedPortalAction.used }
    func answerChallenge(_ challenge: ChallengeID, answer: SecretInput) async throws -> AccountChallengeProgress { throw UnexpectedPortalAction.used }
    func restore(_ account: AccountID) async throws -> SessionStatus { throw UnexpectedPortalAction.used }
    func selectTeam(_ membership: TeamMembershipID, expectedGeneration: UInt64) async throws { throw UnexpectedPortalAction.used }
    func invalidate(_ account: AccountID, reason: SessionInvalidation) async {}
    func switchAccount(_ account: AccountID, policy: DrainPolicy) async throws { throw UnexpectedPortalAction.used }
    func stageTransfer(_ candidate: AccountTransferCandidate) async throws -> OwnerApprovedAccountBatch { throw UnexpectedPortalAction.used }
    func logout(_ request: AccountLogoutRequest, decisions: any DecisionPort) async throws -> LogoutReceipt { throw UnexpectedPortalAction.used }
}

private struct PortalPresentationFixture {
    let account: AccountSnapshot
    let context: PortalResourcesContext
    let lease: SessionLease
    let team: AccountTeamKey
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 5_000))

    init(teamName: String = "PRIVATE-TEAM", installationNumber: UInt8 = 10,
         accountGeneration: UInt64 = 1, configurationRevision: UInt64 = 3, teamGeneration: UInt64 = 3) throws {
        let installation = InstallationID(rawValue: Self.id(installationNumber))
        let accountID = AccountID(rawValue: Self.id(11))
        let teamID = AppleTeamID(rawValue: teamName)
        let owner = try AccountTeamScope(installationID: installation, accountID: accountID,
            accountGeneration: AccountGeneration(rawValue: accountGeneration),
            sessionGeneration: SessionGeneration(rawValue: 2), teamID: teamID, teamGeneration: TeamGeneration(rawValue: teamGeneration))
        team = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let selected = TeamMembershipReference(membershipID: TeamMembershipID(rawValue: Self.id(12)),
            accountTeam: team, revision: TeamMembershipRevision(rawValue: 1))
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "FIXTURE_QUOTA"), observedValue: 3, limit: 5,
            evidenceLevel: .serviceAcknowledged, observedAt: Date(timeIntervalSince1970: 100))
        let membership = try TeamMembershipSnapshot(reference: selected, displayName: "PRIVATE-TEAM-NAME",
            kind: .individual, program: .free, quotaEvidence: [quota], fetchedAt: Date(timeIntervalSince1970: 100))
        account = try AccountSnapshot(reference: AccountReference(accountID: accountID,
            revision: AccountRecordRevision(rawValue: 1), generation: AccountGeneration(rawValue: accountGeneration)),
            emailLocator: AccountEmailLocator(rawValue: "private@example.invalid"), displayName: "PRIVATE-ACCOUNT",
            verifiedIdentity: VerifiedAppleAccountIdentity(claim: AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: "FIXTURE-REALM"), dsid: AppleDSID(rawValue: "PRIVATE-DSID"))),
            status: .verified, selectedMembership: selected, memberships: [membership])
        let configuration = ConfigSnapshotID(scope: try Scope(installationID: installation),
            schemaVersion: SettingSchema.v1Version, revision: ConfigurationRevision(rawValue: configurationRevision))
        context = try PortalResourcesContext(account: account, owner: owner, configuration: configuration)
        lease = try Self.lease(scope: owner, purpose: .portalRead, deadline: deadline)
    }

    static func id(_ value: UInt8) -> UUID { UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value)) }

    func makeLease(_ purpose: ApplePurpose) throws -> SessionLease {
        try Self.lease(scope: context.owner, purpose: purpose, deadline: deadline)
    }

    private static func lease(scope: AccountTeamScope, purpose: ApplePurpose, deadline: MonotonicDeadline) throws -> SessionLease {
        let account = scope.accountID
        let accountGen = try XCTUnwrap(scope.generations.account)
        let sessionGen = try XCTUnwrap(scope.generations.session)
        let provider = try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
            revision: ProviderConfigurationRevision(rawValue: 1))
        let reference = SessionReference(sessionID: SessionID(rawValue: id(13)), accountID: account,
            accountGeneration: accountGen, sessionGeneration: sessionGen, providerPolicy: provider)
        let credential = SecretRef(id: id(14), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: scope.installationID, accountID: account),
            generations: ContextGenerations(account: accountGen, session: sessionGen), protectionClass: .accountCredential)
        return try SessionLease(leaseID: id(15), reference: reference, scope: scope, purpose: purpose,
            credentialReference: credential, deadline: deadline, issuedAt: MonotonicInstant(uptimeNanoseconds: 1))
    }

    func resource(_ kind: PortalResourceKind, id: String, groups: [PortalResourceKey] = []) throws -> PortalResource {
        let identityKind = try XCTUnwrap(AccountTeamResourceKind(rawValue: kind.rawValue))
        let key = try PortalResourceKey(accountTeam: team, kind: identityKind, resourceID: id)
        let name = try PortalDisplayName(rawValue: "Same visible name")
        switch kind {
        case .device:
            return .device(try PortalDeviceDescriptor(key: key, identifier: PortalDeviceIdentifier(rawValue: id),
                displayName: name, status: .enabled, version: .unversioned))
        case .appID:
            return .appID(try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: Self.id(16)), key: key,
                bundleIdentifier: PortalBundleIdentifier(rawValue: "org.example.fixture"), displayName: name,
                capabilities: [], appGroupKeys: groups, version: .unversioned))
        case .appGroup:
            return .appGroup(try PortalAppGroupDescriptor(key: key, identifier: PortalGroupIdentifier(rawValue: "group.org.example.fixture"),
                displayName: name, version: .unversioned))
        case .profile:
            return .profile(try PortalProfileDescriptor(key: key, profileID: nil, profileUUID: Self.id(17),
                bundleIdentifier: PortalBundleIdentifier(rawValue: "org.example.fixture"), certificateIDs: [],
                certificateKeys: [], deviceKeys: [], appGroupKeys: groups, version: .unversioned, expiresAt: nil))
        case .certificate:
            throw UnexpectedPortalAction.used
        }
    }

    func page(_ kind: PortalResourceKind, _ resources: [PortalResource], revision: UInt64 = 1,
              offset: UInt32 = 0, more: Bool = false,
              fetchedAt: Date = Date(timeIntervalSince1970: 100)) throws -> PortalSnapshot {
        try PortalSnapshot(scope: context.owner, kind: kind, revision: PortalSnapshotRevision(rawValue: revision),
            page: PortalPageRequest(offset: offset), resources: resources,
            nextPage: more ? PortalPageRequest(offset: offset + UInt32(resources.count)) : nil, fetchedAt: fetchedAt)
    }

    func failure(_ code: FailureCode, recovery: RecoveryAction? = nil) throws -> Failure {
        Failure(classification: FailureClassification(domain: .transport, code: code, phase: .acquiring,
            retry: .never, effectCertainty: .unavailable, recoveryAction: recovery ?? .none),
            scope: context.owner.scope)
    }

    func history(_ mutation: PortalMutation, _ certainty: EffectCertainty,
                 _ states: [PortalResourceKey: PortalResourceState], recordedAt: TimeInterval = 100) throws -> PortalResourceHistory {
        let keys: [PortalResourceKey]
        switch mutation {
        case .removeProfile(let profile): keys = [profile]
        case .dissociateAppGroup(let app, let group): keys = [app, group]
        default: throw UnexpectedPortalAction.used
        }
        let next = try SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let prior = try SHA256Digest(bytes: Data(repeating: 4, count: 32))
        let op = OperationIdentity(operationID: OperationID(rawValue: Self.id(21)), attemptID: AttemptID(rawValue: Self.id(22)))
        let effectID = EffectID(rawValue: Self.id(23))
        let revision = try PortalResourceRevision(rawValue: "FIXTURE-SERVER-REVISION")
        let command = try PortalCommand(scope: context.owner, operation: op, effectID: effectID, mutation: mutation,
            preconditions: keys.map { PortalResourcePrecondition(key: $0, expectedRevision: revision) },
            expectedPriorStateDigest: prior, desiredStateDigest: next)
        let subjects = [.team(team)] + keys.map(\.evidenceSubject)
        let effect = EffectIntent(operationID: op.operationID, effectID: effectID, attemptID: op.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: next), kind: .portalMutation, scope: context.owner.scope,
            generations: context.owner.generations, subjectIDs: subjects, desiredDigest: next,
            priorDigest: prior, deadline: deadline, requiresObservation: true)
        let proof = EffectReceipt(operationID: op.operationID, effectID: effectID, scope: context.owner.scope,
            generations: context.owner.generations, subjectIDs: subjects, recordedAt: Date(timeIntervalSince1970: recordedAt),
            certainty: certainty, evidence: RedactedEvidence(level: .serviceAcknowledged, expectedDigest: next,
                actualDigest: certainty == .confirmed ? next : nil))
        return PortalResourceHistory(configuration: context.configuration, receipt: try PortalReceipt(
            command: command, effect: effect, effectReceipt: proof,
            resourceResults: states.map { PortalResourceResult(key: $0.key, state: $0.value) }))
    }

    @MainActor
    func model(portal: any PortalPort, accounts: PortalAccountStub? = nil, scene: PortalPanelScene,
               clock: PortalPanelClock = PortalPanelClock()) -> PortalResourcesPresentationModel {
        let limit = deadline
        return PortalResourcesPresentationModel(access: PortalResourcesAccess(
            accounts: accounts ?? PortalAccountStub(lease), portal: portal, clock: clock, deadline: { limit }),
            scene: { scene.current })
    }
}
