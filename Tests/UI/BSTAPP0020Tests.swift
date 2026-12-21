import Foundation
import XCTest
import ByStoreDomain
@testable import ByStore
#if os(iOS)
import SwiftUI
import UIKit
#endif

@MainActor
final class BSTAPP0020Tests: XCTestCase {
    func testBrowseKeepsIdenticalBundleIDsSeparateAndRendersOwnerCollectionsInOrder() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.snapshot?.applications.map(\.key), [f.app.key, f.second.key])
        XCTAssertEqual(f.app.key.originalBundleID, f.second.key.originalBundleID)
        XCTAssertEqual(model.snapshot?.featured, [f.second.key, f.app.key])
        XCTAssertEqual(model.snapshot?.recentlyUpdated, [f.second.key])
        await model.loadApplication(f.second.key)?.value
        XCTAssertEqual(model.selectedApplication, f.second)
        XCTAssertTrue(model.releases.allSatisfy { $0.key.sourceApplication == f.second.key })
        let queries = await owner.releaseQueries
        XCTAssertEqual(queries.first?.context.scope.sourceID, f.second.key.sourceID)
        XCTAssertEqual(queries.first?.context.scope.appID, .catalog(f.second.key))
        XCTAssertEqual(queries.first?.context.generations, f.context.generations)
    }

    func testSearchSourceCategoryAndSortReachTheOwnerWithExactCriteriaAndEmptyResults() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        let query = CatalogBrowseCriteria(search: try CatalogText("Fixture"), source: f.second.key.sourceID,
            category: f.category.id, sort: .developer)
        await model.query(query)?.value
        XCTAssertEqual(model.snapshot?.applications.map(\.key), [f.second.key])
        XCTAssertEqual(model.snapshot?.request.criteria, query)
        var empty = query
        empty.search = try CatalogText("no match")
        await model.query(empty)?.value
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.snapshot?.applications, [])
        let requests = await owner.browseRequests
        XCTAssertEqual(requests.map(\.criteria), [CatalogBrowseCriteria(), query, empty])
        XCTAssertTrue(requests.allSatisfy { $0.context == f.context })
        XCTAssertNotEqual(requests[1].operation, requests[2].operation)
    }

    func testFailedReloadAndOneOfflineSourcePreserveLastGoodAndOtherSources() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        let retained = model.releases
        let offline = f.failure(.transportFailure)
        await owner.failRead(offline)
        await model.reload()?.value
        XCTAssertEqual(model.phase, .failed(.offline))
        XCTAssertEqual(model.selectedApplication, f.app)
        XCTAssertEqual(model.releases, retained)
        XCTAssertEqual(model.restriction(for: f.release), .previousObservation)

        await owner.setSources([try f.source(f.app, failure: offline), try f.source(f.second)])
        await model.reload()?.value
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.snapshot?.source(f.app.key.sourceID)?.observation.freshness, .stale)
        XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])
        XCTAssertEqual(model.restriction(for: f.release), .previousObservation)
        await model.loadApplication(f.second.key)?.value
        XCTAssertNil(model.restriction(for: f.secondRelease))
    }

    func testMalformedReadAndOlderSourceRevisionNeverReplaceLastGood() async throws {
        let f = try CatalogScreenFixture(revision: 3)
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        let stale = try CatalogScreenFixture(revision: 2)
        await owner.setSources([try stale.source(stale.app)])
        await owner.setApplications([stale.app])
        await model.reload()?.value
        XCTAssertEqual(model.phase, .failed(.stale))
        XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])

        await owner.setSources([try f.source(f.app), try f.source(f.app)])
        await owner.setApplications([f.app])
        await model.reload()?.value
        XCTAssertEqual(model.phase, .failed(.invalid))
        XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])
    }

    func testUnavailableSourceCannotEraseItsPriorValidatedRevision() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        let unavailable = try f.source(f.app, failure: f.failure(.transportFailure), missingRevision: true)
        await owner.setSources([unavailable, try f.source(f.second)])
        await owner.setApplications([f.second])
        await model.reload()?.value
        XCTAssertEqual(model.phase, .failed(.incomplete))
        XCTAssertEqual(model.snapshot?.application(f.app.key), f.app)
    }

    func testForeignContextAndContradictoryReleaseResponseAreRejected() async throws {
        let f = try CatalogScreenFixture()
        let other = try CatalogScreenFixture(installation: 9)
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        await owner.wrongReadContext(other.context)
        await model.reload()?.value
        XCTAssertEqual(model.phase, .failed(.stale))
        XCTAssertEqual(model.snapshot?.request.context, f.context)
        await owner.wrongReadContext(nil)
        await model.reload()?.value
        await model.loadApplication(f.app.key)?.value
        let last = model.releases
        await owner.useWrongRelease()
        await model.loadApplication(f.app.key)?.value
        XCTAssertEqual(model.releasePhase, .failed(.invalid))
        XCTAssertEqual(model.releases, last)
    }

    func testReplacedQueryAndRetiredSceneRejectLateReadsAndActions() async throws {
        let f = try CatalogScreenFixture()
        let gate = CatalogTestLatch()
        let owner = CatalogOwnerFixture(f)
        await owner.pauseBrowse(2, gate: gate)
        let scene = CatalogTestScene()
        let model = f.model(owner, scene: scene)
        await model.appear(f.context)?.value
        let choose = model.applicationAction(f.app.key)
        let older = model.query(CatalogBrowseCriteria(search: try CatalogText("no match")))
        await gate.wait()
        var newQuery = CatalogBrowseCriteria()
        newQuery.source = f.second.key.sourceID
        await model.query(newQuery)?.value
        await gate.release()
        await older?.value
        XCTAssertEqual(model.snapshot?.request.criteria, newQuery)
        choose()
        XCTAssertNil(model.selected)

        let select = model.applicationAction(f.second.key)
        let reload = model.reloadAction()
        scene.advance()
        select()
        reload()
        XCTAssertNil(model.selected)
        let requests = await owner.browseRequests
        XCTAssertEqual(requests.count, 3)
    }

    func testContextChangesClearPriorDetailsAndPreventScopeABA() async throws {
        let f = try CatalogScreenFixture()
        let gate = CatalogTestLatch()
        let owner = CatalogOwnerFixture(f)
        await owner.pauseBrowse(2, gate: gate)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        let retained = model.applicationPresentation
        let pending = model.reload()
        await gate.wait()
        let other = try CatalogScreenFixture(configurationRevision: 4, registryGeneration: 8)
        await model.appear(other.context)?.value
        XCTAssertNil(model.selected)
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        let current = model.applicationPresentation
        if let retained { model.closeApplication(retained) }
        await gate.release()
        await pending?.value
        XCTAssertEqual(model.applicationPresentation, current)
        XCTAssertNotEqual(retained, current)
        XCTAssertEqual(model.snapshot?.request.context, f.context)
    }

    func testReadDeadlineAndDisappearanceSuppressLatePublication() async throws {
        let f = try CatalogScreenFixture()
        let clock = CatalogTestClock()
        let gate = CatalogTestLatch()
        let owner = CatalogOwnerFixture(f)
        await owner.pauseBrowse(2, gate: gate)
        let model = f.model(owner, clock: clock)
        await model.appear(f.context)?.value
        let refresh = model.reload()
        await gate.wait()
        clock.set(5_000)
        await gate.release()
        await refresh?.value
        XCTAssertEqual(model.phase, .failed(.expired))
        XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])

        let disappearing = CatalogTestLatch()
        clock.set(1_000)
        await owner.pauseBrowse(3, gate: disappearing)
        let read = model.reload()
        await disappearing.wait()
        model.disappear()
        await disappearing.release()
        await read?.value
        XCTAssertEqual(model.phase, .inactive)
        XCTAssertNil(model.selected)
    }

    func testTrackQueryUsesExactTargetAndIncompatibleOrMetadataOnlyReleasesCannotSelect() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        XCTAssertTrue(model.tracks.contains(f.beta.key.trackID))
        XCTAssertEqual(model.restriction(for: f.incompatible), .operatingSystem)
        XCTAssertEqual(model.restriction(for: f.wrongPlatform), .platform)
        XCTAssertEqual(model.restriction(for: f.httpRelease), .protectedOrigin)
        XCTAssertNil(model.selectAction(f.incompatible)())
        XCTAssertNil(model.selectAction(f.wrongPlatform)())
        XCTAssertNil(model.selectAction(f.httpRelease)())
        await model.loadApplication(f.app.key, track: f.beta.key.trackID)?.value
        XCTAssertEqual(model.releases, [f.beta])
        let queries = await owner.releaseQueries
        XCTAssertEqual(queries.last?.channel, f.beta.key.trackID)
        XCTAssertEqual(queries.last?.targetOS, f.context.operatingSystem)
        XCTAssertEqual(queries.last?.catalogRevision, f.app.revision)
        await owner.setSources([try f.source(f.app, trust: .metadataOnly), try f.source(f.second)])
        await model.reload()?.value
        XCTAssertEqual(model.restriction(for: f.beta), .sourceTrust)
        XCTAssertNil(model.selectAction(f.beta)())
        let selections = await owner.selections
        XCTAssertTrue(selections.isEmpty)
    }

    func testFrozenSelectionSurvivesScopedAddAndRemoveWithConcurrentObservation() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner, decide: f.approve())
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        let select = model.selectAction(f.release)
        let selecting = select()
        XCTAssertEqual(model.selectingRelease, f.release.id)
        XCTAssertNil(select())
        await selecting?.value
        XCTAssertNil(model.selectingRelease)
        let original = try XCTUnwrap(model.frozen)
        XCTAssertEqual(original.releaseID, f.release.id)
        XCTAssertEqual(original.source, .remote(f.release.artifactURL))
        XCTAssertEqual(original.expectedDigest, f.release.contentDigest)
        XCTAssertEqual(original.scope.appID, .catalog(f.app.key))
        let selections = await owner.selections
        XCTAssertEqual(selections.count, 1)
        XCTAssertEqual(original.download, selections.first?.download)

        await model.previewSource(f.sourceURL.absoluteString)?.value
        let candidate = try XCTUnwrap(model.preview)
        let add = model.addAction(candidate, trust: .metadataOnly)
        let adding = add()
        XCTAssertNil(add())
        await adding?.value
        XCTAssertEqual(model.actionStatus, .added(f.extra.key.sourceID))
        await model.reload()?.value
        let source = try XCTUnwrap(model.snapshot?.source(f.app.key.sourceID))
        let removeGate = CatalogTestLatch()
        await owner.pauseNextRemove(removeGate)
        let removal = model.removeAction(source)()
        await removeGate.wait()
        await model.reload()?.value
        XCTAssertEqual(model.frozen, original)
        await removeGate.release()
        await removal?.value
        await model.reload()?.value
        guard case .removed(let receipt) = model.actionStatus else { return XCTFail("Expected original removal receipt") }
        XCTAssertEqual(receipt.sourceID, source.id)
        XCTAssertTrue(receipt.sourceTombstonePreserved)
        XCTAssertEqual(receipt.retainedInstalledAssociations, 2)
        XCTAssertEqual(receipt.retainedLeases, 1)
        XCTAssertNil(model.snapshot?.application(f.app.key))
        XCTAssertEqual(model.frozen, original)
        XCTAssertEqual(model.snapshot?.source(f.extra.key.sourceID)?.trust, .metadataOnly)
        let counts = await owner.mutationCalls
        XCTAssertEqual(counts, [1, 1])
    }

    func testAnOwnerCannotSubstituteTheFrozenDownloadResult() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        await model.loadApplication(f.app.key)?.value
        await model.selectAction(f.release)()?.value
        let retained = model.frozen
        await owner.substituteSelection()
        await model.selectAction(f.beta)()?.value
        XCTAssertEqual(model.frozen, retained)
        XCTAssertEqual(model.releasePhase, .failed(.invalid))
    }

    func testSourcePreviewRedactsQueryAndRequiresTheExactCandidateAndDecision() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let refused = f.model(owner, decide: f.approve(choice: .reject))
        await refused.appear(f.context)?.value
        await refused.previewSource(f.sourceURL.absoluteString)?.value
        let candidate = try XCTUnwrap(refused.preview)
        let shown = try XCTUnwrap(CatalogPresentationModel.displayOrigin(candidate.finalIdentity))
        XCTAssertEqual(shown, "https://fixture.invalid")
        for text in [shown, String(describing: candidate), String(reflecting: candidate),
                     String(reflecting: refused.snapshot)] {
            XCTAssertFalse(text.contains("PRIVATE_QUERY_SENTINEL"))
        }
        await refused.addAction(candidate, trust: .metadataAndReleaseSelection)()?.value
        XCTAssertEqual(refused.actionStatus, .failed(.refused))
        let wrong = f.model(owner, decide: f.approve(mismatch: true))
        await wrong.appear(f.context)?.value
        await wrong.previewSource(f.sourceURL.absoluteString)?.value
        await wrong.addAction(try XCTUnwrap(wrong.preview), trust: .metadataOnly)()?.value
        XCTAssertEqual(wrong.actionStatus, .failed(.stale))
        let counts = await owner.mutationCalls
        XCTAssertEqual(counts, [0, 0])
    }

    func testReplacementOrExpiredConsentCannotBeReused() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let gate = CatalogTestLatch()
        let clock = CatalogTestClock()
        let model = f.model(owner, clock: clock, decide: f.approve(gate: gate))
        await model.appear(f.context)?.value
        await model.previewSource(f.sourceURL.absoluteString)?.value
        let candidate = try XCTUnwrap(model.preview)
        let add = model.addAction(candidate, trust: .metadataOnly)
        let pending = add()
        await gate.wait()
        model.clearPreview()
        await gate.release()
        await pending?.value
        XCTAssertNil(add())
        XCTAssertEqual(model.actionStatus, .idle)

        await model.previewSource(f.sourceURL.absoluteString)?.value
        let expired = try XCTUnwrap(model.preview)
        clock.set(5_000)
        await model.addAction(expired, trust: .metadataOnly)()?.value
        XCTAssertEqual(model.actionStatus, .failed(.expired))
        let counts = await owner.mutationCalls
        XCTAssertEqual(counts, [0, 0])
    }

    func testSourceRevisionChangeDuringRemovalDecisionBlocksTheOriginalConsent() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let gate = CatalogTestLatch()
        let model = f.model(owner, decide: f.approve(gate: gate))
        await model.appear(f.context)?.value
        let source = try XCTUnwrap(model.snapshot?.source(f.app.key.sourceID))
        let remove = model.removeAction(source)
        let pending = remove()
        await gate.wait()
        let newer = try CatalogScreenFixture(revision: 2)
        await owner.setSources([try newer.source(newer.app)])
        await owner.setApplications([newer.app])
        await model.reload()?.value
        await gate.release()
        await pending?.value
        XCTAssertEqual(model.actionStatus, .failed(.stale))
        XCTAssertNil(remove())
        let counts = await owner.mutationCalls
        XCTAssertEqual(counts, [0, 0])
    }

    func testReceiptAfterDisappearanceIsRetainedAndOlderListingCannotReviveRemoval() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let gate = CatalogTestLatch()
        await owner.pauseNextRemove(gate)
        let model = f.model(owner, decide: f.approve())
        await model.appear(f.context)?.value
        let source = try f.source(f.app)
        let removing = model.removeAction(source)()
        await gate.wait()
        model.disappear()
        await gate.release()
        await removing?.value
        guard case .removed = model.actionStatus else { return XCTFail("Expected retained owner receipt") }
        await owner.setSources([try f.source(f.app), try f.source(f.second)])
        await owner.setApplications([f.app, f.second])
        await model.appear(f.context)?.value
        XCTAssertEqual(model.phase, .failed(.stale))
        XCTAssertNil(model.removeAction(source)())
        guard case .removed = model.actionStatus else { return XCTFail("Read must preserve the removal receipt") }
    }

    func testUncertainMutationPreservesInventoryAndCannotAutomaticallyResubmit() async throws {
        let f = try CatalogScreenFixture()
        let outcomes: [(FailureCode, EffectCertainty, CatalogScreenIssue)] = [
            (.cancelled, .unknown, .cancelled),
            (.partialEffect, .partial, .incomplete)
        ]
        for (code, certainty, issue) in outcomes {
            let owner = CatalogOwnerFixture(f)
            let model = f.model(owner, decide: f.approve())
            await model.appear(f.context)?.value
            let source = try f.source(f.app)
            await owner.failRemove(f.failure(code, certainty: certainty))
            await model.removeAction(source)()?.value
            XCTAssertEqual(model.actionStatus, .reconcile(issue))
            await model.reload()?.value
            XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])
            XCTAssertEqual(model.actionStatus, .reconcile(issue))
            XCTAssertNil(model.removeAction(source)())
            let counts = await owner.mutationCalls
            XCTAssertEqual(counts, [0, 1])
        }
    }

    func testRefreshUsesExactPolicyAndReportsAStorageFailureWithoutDroppingRows() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let model = f.model(owner)
        await model.appear(f.context)?.value
        let source = try f.source(f.app)
        await owner.failRefresh(f.failure(.persistenceFailure))
        await model.refreshAction(source)()?.value
        XCTAssertEqual(model.actionStatus, .failed(.storage))
        XCTAssertEqual(model.phase, .failed(.storage))
        XCTAssertEqual(model.snapshot?.applications, [f.app, f.second])
        let requests = await owner.refreshPolicies
        XCTAssertEqual(requests.first?.context.scope.sourceID, source.id)
        XCTAssertEqual(requests.first?.expectedRevision, f.app.revision.revision)
        XCTAssertEqual(requests.first?.responseCachingDisabled, true)
    }

    func testCatalogPromptUsesTheExistingBrokerAndExactInitiatingScene() async throws {
        let f = try CatalogScreenFixture()
        let clock = CatalogTestClock()
        let b = SceneDecisionBroker(clock: clock, waitForDeadline: { _ in try await Task.sleep(nanoseconds: 30_000_000_000) })
        let scene = CatalogTestScene()
        let second = CatalogTestScene()
        let initiating = scene.current
        let streamResult = await b.registerScene(initiating.sceneID, identity: initiating.registration)
        let stream = try XCTUnwrap(streamResult)
        var updates = stream.makeAsyncIterator()
        let other = second.current
        _ = await b.registerScene(other.sceneID, identity: other.registration)
        await b.setScene(initiating.sceneID, identity: initiating.registration, transitionSequence: 1, active: true)
        await b.setScene(other.sceneID, identity: other.registration, transitionSequence: 1, active: true)
        let request = try f.decision()
        let validity = IdentityDecisionValidity()
        let disclosure = CatalogDecisionDisclosure.remove(try CatalogText("Fixture Source"))
        let requesting = Task {
            try await b.requestCatalog(request, disclosure: disclosure, scene: initiating, validity: validity)
        }
        guard case .assignment(let value)? = await updates.next(), let assignment = value else {
            requesting.cancel()
            return XCTFail("The initiating scene must receive the prompt")
        }
        XCTAssertEqual(assignment.sceneID, initiating.sceneID)
        XCTAssertEqual(assignment.catalogDisclosure, disclosure)
        XCTAssertTrue(disclosure.isDestructive)
        let answer = f.answer(request, choice: .approve)
        try await b.submitAnswer(assignment, answer: answer)
        let result = try await requesting.value
        XCTAssertEqual(result, answer)
        do {
            try await b.submitAnswer(assignment, answer: answer)
            XCTFail("A duplicate choice must be rejected")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
    }

    func testDeactivatedSceneCannotReassignOrSubmitCatalogConsent() async throws {
        let f = try CatalogScreenFixture()
        let b = SceneDecisionBroker(clock: CatalogTestClock(), waitForDeadline: { _ in try await Task.sleep(nanoseconds: 30_000_000_000) })
        let origin = CatalogTestScene().current
        let streamResult = await b.registerScene(origin.sceneID, identity: origin.registration)
        let stream = try XCTUnwrap(streamResult)
        var updates = stream.makeAsyncIterator()
        await b.setScene(origin.sceneID, identity: origin.registration, transitionSequence: 1, active: true)
        let request = try f.decision()
        let pending = Task {
            try await b.requestCatalog(request, disclosure: .add(origin: "https://fixture.invalid", trust: .metadataOnly),
                scene: origin, validity: IdentityDecisionValidity())
        }
        guard case .assignment(let value)? = await updates.next(), let assignment = value else {
            pending.cancel()
            return XCTFail("Expected scoped assignment")
        }
        await b.setScene(origin.sceneID, identity: origin.registration, transitionSequence: 2, active: false)
        do {
            try await b.submitAnswer(assignment, answer: f.answer(request, choice: .approve))
            XCTFail("Old presentation must fail closed")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        do {
            _ = try await pending.value
            XCTFail("Scene loss must cancel the pending source decision")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .cancelled) }
    }

    #if os(iOS)
    func testNativeCatalogRendersFixtureBrowseWithLargeText() async throws {
        let f = try CatalogScreenFixture()
        let owner = CatalogOwnerFixture(f)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let loaded = expectation(description: "catalog owner supplies the initial browse projection")
        let fixtureAccess = f.access(owner)
        let access = CatalogBrowseAccess(catalog: fixtureAccess.catalog, read: { query in
            let snapshot = try await fixtureAccess.read(query)
            loaded.fulfill()
            return snapshot
        }, downloadIdentity: fixtureAccess.downloadIdentity, clock: fixtureAccess.clock, deadline: fixtureAccess.deadline)
        let view = CatalogView(context: f.context, access: access, scene: { CatalogNativeScene.current })
        let host = UIHostingController(rootView: NavigationView {
            view.environment(\.sizeCategory, .accessibilityMedium).environment(\.scenePhase, .active)
        })
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        await fulfillment(of: [loaded], timeout: 5)
        await Task.yield()
        host.view.layoutIfNeeded()
        XCTAssertTrue(host.view.window === window)
        XCTAssertFalse(host.view.subviews.isEmpty)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Catalog fixture with large text"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif
}

@MainActor
private enum CatalogNativeScene {
    static let current = CatalogTestScene().current
}

@MainActor
private final class CatalogTestScene {
    private let id = ScenePresentationID()
    private let registration = SceneRegistrationIdentity(generation: 1)
    private var sequence: UInt64 = 1

    var current: IdentityDecisionScene {
        IdentityDecisionScene(sceneID: id, registration: registration, activitySequence: sequence)
    }

    func advance() { sequence += 1 }
}

private final class CatalogTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 1_000

    func set(_ tick: UInt64) { lock.withLock { self.tick = tick } }
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: tick) } }
}

private actor CatalogTestLatch {
    private var entered = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            paused = continuation
            entered = true
            waiting?.resume()
            waiting = nil
        }
    }

    func wait() async {
        if entered { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        paused?.resume()
        paused = nil
    }
}

private actor CatalogOwnerFixture: CatalogPort {
    private let fixture: CatalogScreenFixture
    private var sources: [CatalogBrowseSource]
    private var apps: [SourceApplication]
    private var readError: Failure?
    private var removeError: Failure?
    private var refreshError: Failure?
    private var wrongContext: CatalogBrowseContext?
    private var wrongRelease = false
    private var wrongSelection = false
    private var browsePause: (count: Int, gate: CatalogTestLatch)?
    private var beforeRemove: CatalogTestLatch?
    private(set) var browseRequests: [CatalogBrowseRequest] = []
    private(set) var releaseQueries: [ReleaseQuery] = []
    private(set) var selections: [TargetCompatibility] = []
    private(set) var refreshPolicies: [FetchPolicy] = []
    private var added = 0
    private var removed = 0

    init(_ fixture: CatalogScreenFixture) {
        self.fixture = fixture
        sources = fixture.initialSources
        apps = [fixture.app, fixture.second]
    }

    var mutationCalls: [Int] { [added, removed] }

    func failRead(_ failure: Failure) { readError = failure }
    func failRemove(_ failure: Failure) { removeError = failure }
    func failRefresh(_ failure: Failure) { refreshError = failure }
    func setSources(_ values: [CatalogBrowseSource]) { sources = values }
    func setApplications(_ values: [SourceApplication]) { apps = values }
    func wrongReadContext(_ context: CatalogBrowseContext?) { wrongContext = context }
    func useWrongRelease() { wrongRelease = true }
    func substituteSelection() { wrongSelection = true }
    func pauseBrowse(_ count: Int, gate: CatalogTestLatch) { browsePause = (count, gate) }
    func pauseNextRemove(_ gate: CatalogTestLatch) { beforeRemove = gate }

    func browse(_ query: CatalogBrowseRequest) async throws -> CatalogBrowseSnapshot {
        browseRequests.append(query)
        if let error = readError { readError = nil; throw error }
        let result = CatalogBrowseRequest(context: wrongContext ?? query.context, criteria: query.criteria,
            operation: query.operation, deadline: query.deadline)
        let visible = query.criteria.search?.value == "no match" ? [] : apps.filter {
            query.criteria.source == nil || $0.key.sourceID == query.criteria.source
        }
        let sorted = query.criteria.sort == .developer ? Array(visible.reversed()) : visible
        let output = try CatalogBrowseSnapshot(request: result, sources: sources, categories: [fixture.category],
            applications: sorted, featured: visible.reversed().map(\.key), recentlyUpdated: visible.suffix(1).map(\.key))
        if let pause = browsePause, pause.count == browseRequests.count { await pause.gate.pause() }
        return output
    }

    nonisolated func normalize(_ input: URL) throws -> SourceURLIdentity {
        try SourceURLIdentity(normalizing: input)
    }

    func preview(_ input: SourceInput) async throws -> SourceCandidate {
        try fixture.candidate(input)
    }

    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID {
        added += 1
        try consent.validate(for: candidate, currentScope: fixture.context.scope,
            currentGenerations: fixture.context.generations, currentSourceGeneration: fixture.context.registryGeneration,
            at: MonotonicInstant(uptimeNanoseconds: 1_000))
        guard candidate.requestIdentity.requestURL == fixture.sourceURL else { throw fixture.failure(.invalidInput) }
        sources.append(try fixture.source(fixture.extra, trust: consent.trustChoice))
        apps.append(fixture.extra)
        return fixture.extra.key.sourceID
    }

    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision {
        refreshPolicies.append(policy)
        if let error = refreshError { throw error }
        try policy.validate(sourceID: id, at: MonotonicInstant(uptimeNanoseconds: 1_000))
        guard let revision = sources.first(where: { $0.id == id })?.observation.lastGoodRevision,
              revision.revision == policy.expectedRevision else { throw fixture.failure(.staleGeneration) }
        return revision
    }

    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] {
        releaseQueries.append(query)
        if wrongRelease { return [fixture.secondRelease] }
        let returned = query.sourceApplication == fixture.second.key ? [fixture.secondRelease]
            : [fixture.release, fixture.beta, fixture.incompatible, fixture.wrongPlatform, fixture.httpRelease]
        return returned.filter { query.channel == nil || $0.key.trackID == query.channel }
    }

    func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec {
        selections.append(target)
        guard let descriptor = [fixture.release, fixture.secondRelease, fixture.beta].first(where: { $0.id == release }),
              sources.contains(where: {
                  $0.id == descriptor.key.sourceApplication.sourceID && $0.trust == .metadataAndReleaseSelection
                      && $0.observation.lastGoodRevision == target.catalogRevision
              }) else { throw fixture.failure(.staleGeneration) }
        if wrongSelection { return try fixture.release.select(for: target, at: MonotonicInstant(uptimeNanoseconds: 1_000)) }
        return try descriptor.select(for: target, at: MonotonicInstant(uptimeNanoseconds: 1_000))
    }

    func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt {
        removed += 1
        if let gate = beforeRemove {
            beforeRemove = nil
            await gate.pause()
        }
        if let error = removeError { throw error }
        guard let revision = sources.first(where: { $0.id == id })?.observation.lastGoodRevision,
              revision.revision == expectedRevision else { throw fixture.failure(.staleGeneration) }
        sources.removeAll { $0.id == id }
        apps.removeAll { $0.key.sourceID == id }
        return try SourceRemovalReceipt(sourceID: id, previousRevision: expectedRevision,
            removalRevision: expectedRevision + 1, retainedInstalledAssociations: 2, retainedLeases: 1,
            releasedUnleasedCacheEntries: 0, sourceTombstonePreserved: true)
    }
}

private struct CatalogScreenFixture: Sendable {
    let context: CatalogBrowseContext
    let app: SourceApplication
    let second: SourceApplication
    let extra: SourceApplication
    let category: CatalogCategory
    let initialSources: [CatalogBrowseSource]
    let release: ReleaseDescriptor
    let secondRelease: ReleaseDescriptor
    let beta: ReleaseDescriptor
    let incompatible: ReleaseDescriptor
    let wrongPlatform: ReleaseDescriptor
    let httpRelease: ReleaseDescriptor
    let sourceURL: URL
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 5_000))

    init(revision: UInt64 = 1, installation: UInt8 = 1, configurationRevision: UInt64 = 3, registryGeneration: UInt64 = 5) throws {
        let install = InstallationID(rawValue: Self.id(installation))
        let scope = try Scope(installationID: install)
        context = try CatalogBrowseContext(scope: scope, generations: ContextGenerations(),
            configuration: ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: configurationRevision)),
            registryGeneration: SourceGeneration(rawValue: registryGeneration), operatingSystem: CatalogOSVersion("17.0"),
            platform: ReleasePlatformID(rawValue: "ios"))
        app = try Self.app(11, name: "Fixture Editor", revision: revision)
        second = try Self.app(12, name: "Fixture Studio", revision: revision)
        extra = try Self.app(13, name: "Fixture Notes", revision: 1)
        initialSources = [try Self.source(app, trust: .metadataAndReleaseSelection),
                          try Self.source(second, trust: .metadataAndReleaseSelection)]
        category = CatalogCategory(id: try CatalogText("utilities"), name: try CatalogText("Utilities"))
        release = try Self.release(31, app: app)
        secondRelease = try Self.release(32, app: second)
        beta = try Self.release(33, app: app, track: "beta")
        incompatible = try Self.release(34, app: app, minimum: "18.0")
        wrongPlatform = try Self.release(35, app: app, platform: "tvos")
        httpRelease = try Self.release(36, app: app, scheme: "http")
        sourceURL = try XCTUnwrap(URL(string: "https://fixture.invalid/feed.json?token=PRIVATE_QUERY_SENTINEL"))
    }

    static func id(_ value: UInt8) -> UUID { UUID(uuid: (0, 97, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value)) }

    static func digest(_ value: UInt8) throws -> SHA256Digest {
        try SHA256Digest(bytes: Data(repeating: value, count: 32))
    }

    private static func app(_ value: UInt8, name: String, revision: UInt64) throws -> SourceApplication {
        let id = SourceID(rawValue: Self.id(value))
        let key = SourceApplicationKey(sourceID: id, originalBundleID: OriginalBundleID(rawValue: "org.example.fixture"))
        return try SourceApplication(id: SourceAppID(rawValue: Self.id(value + 30)), key: key,
            revision: CatalogRevision(sourceID: id, revision: revision, sourceGeneration: SourceGeneration(rawValue: 1),
                corpusDigest: digest(UInt8(revision))), name: CatalogText(name), developer: CatalogText("Fixture Developer"))
    }

    private static func release(_ id: UInt8, app: SourceApplication, track: String = "stable", platform: String = "ios",
                                minimum: String = "15.0", scheme: String = "https") throws -> ReleaseDescriptor {
        try ReleaseDescriptor(id: ReleaseID(rawValue: Self.id(id)), sourceAppID: app.id, sourceApplication: app.key,
            track: ReleaseTrackID(rawValue: track), version: ReleaseVersion(rawValue: "1.\(id)"), build: nil,
            platform: ReleasePlatformID(rawValue: platform), descriptorDigest: ArtifactDescriptorDigest(digest: digest(id)),
            catalogRevision: app.revision, artifactURL: XCTUnwrap(URL(string: "\(scheme)://fixture.invalid/application.ipa")),
            contentDigest: ArtifactContentDigest(digest: digest(id + 1)), expectedByteCount: 512,
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion(minimum)), feedOrder: UInt32(id))
    }

    func source(_ app: SourceApplication, trust: SourceTrustChoice = .metadataAndReleaseSelection,
                failure: Failure? = nil, missingRevision: Bool = false) throws -> CatalogBrowseSource {
        try Self.source(app, trust: trust, failure: failure, missingRevision: missingRevision)
    }

    private static func source(_ app: SourceApplication, trust: SourceTrustChoice,
                               failure: Failure? = nil, missingRevision: Bool = false) throws -> CatalogBrowseSource {
        try CatalogBrowseSource(name: CatalogText("Source for \(app.name.value)"), trust: trust,
            observation: CatalogObservation(sourceID: app.key.sourceID,
                lastGoodRevision: missingRevision ? nil : app.revision,
                freshness: missingRevision ? .unavailable : (failure == nil ? .current : .stale), lastFailure: failure),
            responseCachingDisabled: true)
    }

    func candidate(_ input: SourceInput) throws -> SourceCandidate {
        let identity = try SourceURLIdentity(normalizing: input.url)
        return try SourceCandidate(id: Self.id(71), revision: Self.digest(4), requestIdentity: identity,
            finalIdentity: identity, redirects: [], schemaDigest: Self.digest(5), declaredGroupID: nil,
            validation: SourceValidationReport(issues: []), context: input.context)
    }

    func decision() throws -> DecisionRequest {
        try DecisionRequest(id: DecisionID(rawValue: Self.id(21)), operationID: OperationID(rawValue: Self.id(22)),
            attemptID: AttemptID(rawValue: Self.id(23)), generations: context.generations, deadline: deadline,
            choices: [.approve, .reject])
    }

    func answer(_ request: DecisionRequest, choice: DecisionChoice, mismatch: Bool = false) -> DecisionAnswer {
        DecisionAnswer(requestID: mismatch ? DecisionID(rawValue: Self.id(24)) : request.id,
            operationID: request.operationID, attemptID: request.attemptID, generations: request.generations, choice: choice)
    }

    func failure(_ code: FailureCode, certainty: EffectCertainty = .unavailable) -> Failure {
        Failure(classification: FailureClassification(domain: .application, code: code, phase: .acquiring,
            retry: .never, effectCertainty: certainty, recoveryAction: .none), scope: context.scope)
    }

    func access(_ owner: CatalogOwnerFixture, clock: CatalogTestClock = CatalogTestClock()) -> CatalogBrowseAccess {
        CatalogBrowseAccess(catalog: owner, read: { try await owner.browse($0) },
            downloadIdentity: { _, request in
                try DownloadIdentity(downloadID: DownloadID(rawValue: request.operation.attemptID.rawValue),
                    requestFingerprint: DownloadRequestFingerprint(digest: Self.digest(77)))
            }, clock: clock, deadline: { deadline })
    }

    @MainActor
    func model(_ owner: CatalogOwnerFixture, scene: CatalogTestScene = CatalogTestScene(),
               clock: CatalogTestClock = CatalogTestClock(), decide: CatalogDecisionRequest? = nil) -> CatalogPresentationModel {
        CatalogPresentationModel(access: access(owner, clock: clock), scene: { scene.current }, decide: decide)
    }

    func approve(choice: DecisionChoice = .approve, mismatch: Bool = false, gate: CatalogTestLatch? = nil) -> CatalogDecisionRequest {
        { request, _, _, _ in
            await gate?.pause()
            return answer(request, choice: choice, mismatch: mismatch)
        }
    }
}
