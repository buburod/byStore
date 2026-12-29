@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

#if os(iOS) && !SWIFT_PACKAGE
@testable import ByStore
import SwiftUI
import UIKit
#endif

@MainActor final class BSTVAL0020Tests: XCTestCase {
    func testReopenedCatalogSelectsTheExactSourceAndRetainsAConditionalRefresh() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let feed = try checkpointFeed(f)
        let first = try await f.add(opened, payload: feed)
        let second = try await f.add(opened, payload: feed, at: "https://second.example/feed")
        let keyA = try XCTUnwrap(first.applications.first)
        let keyB = try XCTUnwrap(second.applications.first)
        XCTAssertEqual(keyA.originalBundleID, keyB.originalBundleID)
        XCTAssertNotEqual(keyA, keyB)
        try await opened.store.close()

        let reopened = try await f.open()
        let a = try await f.load(reopened, f.context(source: first.id))
        let b = try await f.load(reopened, f.context(source: second.id))
        XCTAssertEqual(a.applications.map(\.key), first.applications)
        XCTAssertEqual(b.applications.map(\.key), second.applications)
        XCTAssertNotEqual(a.applications.first?.id, b.applications.first?.id)
        let validator = try f.validators()
        let owner = CheckpointCatalogOwner(fixture: f, catalog: reopened.catalog, cachingDisabled: false) { input in
            XCTAssertEqual(input.input.context.scope.sourceID, second.id)
            XCTAssertEqual(input.policy.expectedRevision, second.revision)
            XCTAssertEqual(input.validators, validator)
            return .notModified(finalURL: input.input.url)
        }
        let before = try await reopened.catalog.revision(deadline: f.deadline)
        #if os(iOS) && !SWIFT_PACKAGE
        let route = try await selectedRoute(owner, source: second.id, hostView: true)
        let selected = try XCTUnwrap(route.snapshot?.source(second.id))
        XCTAssertEqual(route.snapshot?.applications.map(\.key), second.applications)
        XCTAssertFalse(selected.responseCachingDisabled)
        let refresh = try XCTUnwrap(route.refreshAction(selected)())
        await refresh.value
        XCTAssertEqual(route.actionStatus, .refreshed(b.revision))
        await route.reload()?.value
        XCTAssertEqual(route.snapshot?.source(second.id)?.observation.lastGoodRevision, b.revision)
        route.disappear()
        #else
        let result = try await owner.run(second, policy: owner.policy(second))
        guard case .unchanged(let retained) = result.outcome else { return XCTFail("Expected conditional readback") }
        XCTAssertEqual(retained, b.revision)
        XCTAssertNil(result.receipt)
        #endif
        let after = try await reopened.catalog.revision(deadline: f.deadline)
        XCTAssertEqual(after, before)
        let afterA = try await f.load(reopened, f.context(source: first.id))
        let afterB = try await f.load(reopened, f.context(source: second.id))
        XCTAssertEqual(afterA.applications, a.applications)
        XCTAssertEqual(afterB.applications, b.applications)
        try await reopened.store.close()
    }

    func testDisabledResponseCachingRefusesUnsolicited304AndCommitsFreshBytes() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let prior = try await f.add(opened, payload: checkpointFeed(f))
        let disabled = CheckpointCatalogOwner(fixture: f, catalog: opened.catalog, cachingDisabled: true) { input in
            XCTAssertTrue(input.policy.responseCachingDisabled)
            XCTAssertNil(input.validators)
            return .notModified(finalURL: input.input.url)
        }
        #if os(iOS) && !SWIFT_PACKAGE
        let route = try await selectedRoute(disabled, source: prior.id)
        let source = try XCTUnwrap(route.snapshot?.source(prior.id))
        XCTAssertTrue(source.responseCachingDisabled)
        let refresh = try XCTUnwrap(route.refreshAction(source)())
        await refresh.value
        XCTAssertEqual(route.actionStatus, .failed(.invalid))
        XCTAssertEqual(route.snapshot?.source(prior.id)?.observation.lastGoodRevision, prior.lastGood)
        route.disappear()
        #else
        let refused = try await disabled.run(prior, policy: disabled.policy(prior))
        guard case .failed(let reason, let retained) = refused.outcome else {
            return XCTFail("A disabled conditional request cannot accept a 304")
        }
        XCTAssertEqual(reason.code, .invalidInput)
        XCTAssertEqual(retained, prior.lastGood)
        #endif
        let saved = try await opened.catalog.source(prior.id, deadline: f.deadline)
        let afterRefusal = try XCTUnwrap(saved)
        XCTAssertEqual(afterRefusal.lastGood, prior.lastGood)
        XCTAssertEqual(afterRefusal.applications, prior.applications)

        let newBytes = try checkpointFeed(f, version: "2.0")
        let tag = try f.validators()
        let replacement = CheckpointCatalogOwner(fixture: f, catalog: opened.catalog, cachingDisabled: true) { input in
            XCTAssertTrue(input.policy.responseCachingDisabled)
            XCTAssertNil(input.validators)
            return .feed(.init(data: newBytes, finalURL: input.input.url, validators: tag))
        }
        let result = try await replacement.run(afterRefusal, policy: replacement.policy(afterRefusal))
        guard case .updated(let committed) = result.outcome else { return XCTFail("Expected a complete fresh refresh") }
        XCTAssertNotNil(result.receipt)
        XCTAssertNotEqual(committed, prior.lastGood)
        try await opened.store.close()

        let reopened = try await f.open()
        let persisted = try await reopened.catalog.source(prior.id, deadline: f.deadline)
        XCTAssertEqual(persisted?.lastGood, committed)
        XCTAssertNil(persisted?.validators)
        let key = try XCTUnwrap(prior.applications.first)
        let detail = try await f.load(reopened, f.context(source: prior.id))
        XCTAssertEqual(detail.revision, committed)
        let query = try detail.detailQuery(for: key, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
                                           context: f.context(source: prior.id, app: key), clock: f.clock)
        let releases = try await reopened.catalog.releases(query)
        XCTAssertEqual(releases.map(\.key.version.rawValue), ["2.0"])
        try await reopened.store.close()
    }

    func testMixedRefreshKeepsTheOfflineProjectionAndScopesStandaloneDeletedAndSilentNews() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let initial = try checkpointFeed(f, news: [story("linked", app: "example.A")])
        let first = try await f.add(opened, payload: initial)
        let offline = try await f.add(opened, payload: initial, at: "https://offline.example/feed")
        let replacement = try checkpointFeed(f, news: [story("linked", app: "example.A"), story("standalone")], includeApps: false)
        let results = try await f.refresh([first, offline], opened) { input in
            if input.input.context.scope.sourceID == offline.id { throw CheckpointFixtureError.transport }
            return .feed(.init(data: replacement, finalURL: input.input.url))
        }
        XCTAssertEqual(results.map(\.sourceID), [first.id, offline.id])
        guard case .updated(let update) = results[0].outcome,
              case .failed(let failure, let retained) = results[1].outcome else {
            return XCTFail("The refresh must classify the two committed sources independently")
        }
        XCTAssertEqual(failure.code, .transportFailure)
        XCTAssertEqual(retained, offline.lastGood)
        try await opened.store.close()

        let reopened = try await f.open()
        let all = try await news(f, reopened, context: f.context())
        XCTAssertEqual(all.entries.count, 3)
        let specificContext = try f.context(source: first.id)
        let specific = try await news(f, reopened, context: specificContext)
        XCTAssertEqual(specific.entries.count, 2)
        XCTAssertEqual(Set(specific.entries.map(\.key.sourceID)), [first.id])
        let deleted = try XCTUnwrap(specific.entries.first { $0.key.identifier.value == "linked" })
        let standalone = try XCTUnwrap(specific.entries.first { $0.key.identifier.value == "standalone" })
        XCTAssertNil(deleted.linkedApplication)
        XCTAssertNil(standalone.linkedApplication)
        XCTAssertTrue(standalone.isSilent)
        let noApplication = try await specific.articleDestination(for: deleted.key, operatingSystem: CatalogOSVersion("15.0"),
            platform: .init("ios"), context: specificContext, clock: f.clock,
            readSource: { try await reopened.catalog.newsSource($0, context: $1) })
        XCTAssertNil(noApplication)
        let offlineNews = try XCTUnwrap(all.entries.first { $0.key.sourceID == offline.id })
        XCTAssertEqual(offlineNews.freshness, .stale)
        XCTAssertEqual(offlineNews.linkedApplication?.sourceID, offline.id)
        XCTAssertEqual(offlineNews.revision, retained)
        let observed = try await reopened.catalog.source(first.id, deadline: f.deadline)
        let current = try XCTUnwrap(observed)
        XCTAssertEqual(current.lastGood, update)
        XCTAssertTrue(try NewsAndLinkedInstallation.notificationCandidates(previous: first, current: current,
            context: specificContext, clock: f.clock).isEmpty)
        let offlineDetail = try await f.load(reopened, f.context(source: offline.id))
        XCTAssertEqual(offlineDetail.applications.map(\.key), offline.applications)
        let persistedOffline = try await reopened.catalog.source(offline.id, deadline: f.deadline)
        let offlineRow = try XCTUnwrap(persistedOffline)
        XCTAssertGreaterThan(offlineRow.revision, offlineDetail.revision.revision)
        let owner = CheckpointCatalogOwner(fixture: f, catalog: reopened.catalog, cachingDisabled: false) { _ in
            XCTFail("An offline read or stale refresh must not dispatch")
            throw CheckpointFixtureError.transport
        }
        let stalePolicy = try FetchPolicy(context: f.context(source: offline.id), expectedRevision: offlineDetail.revision.revision)
        let stale = try await owner.run(offlineRow, policy: stalePolicy)
        guard case .failed(let rejected, _) = stale.outcome else { return XCTFail("The corpus revision cannot admit a stale refresh") }
        XCTAssertEqual(rejected.code, .staleGeneration)
        XCTAssertNil(stale.receipt)
        #if os(iOS) && !SWIFT_PACKAGE
        let route = try await selectedRoute(owner, source: offline.id)
        XCTAssertEqual(route.snapshot?.source(offline.id)?.observation.freshness, .stale)
        XCTAssertEqual(route.snapshot?.source(offline.id)?.observation.lastGoodRevision, retained)
        XCTAssertEqual(route.snapshot?.applications, offlineDetail.applications)
        XCTAssertEqual(route.snapshot?.source(first.id)?.observation.lastGoodRevision, update)
        let offlineSource = try XCTUnwrap(route.snapshot?.source(offline.id))
        let staleAction = try XCTUnwrap(route.refreshAction(offlineSource)())
        await staleAction.value
        XCTAssertEqual(route.actionStatus, .failed(.stale))
        XCTAssertEqual(route.snapshot?.applications, offlineDetail.applications)
        route.disappear()
        #endif
        try await reopened.store.close()
    }

    func testDeniedArticleNavigationLeavesTheExactCommittedSourceUntouched() async throws {
        let f = try SourceDetailFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let payload = try checkpointFeed(f, news: [story("link", app: "example.A", url: f.website)])
        let source = try await f.add(opened, payload: payload)
        let context = try f.context(source: source.id)
        let before = try await opened.catalog.revision(deadline: f.deadline)
        let articles = try await news(f, opened, context: context)
        let article = try XCTUnwrap(articles.entries.first)
        let destination = try await articles.articleDestination(for: article.key, operatingSystem: CatalogOSVersion("15.0"),
            platform: .init("ios"), context: context, clock: f.clock,
            readSource: { try await opened.catalog.newsSource($0, context: $1) })
        guard case .website(let website)? = destination else { return XCTFail("Expected owner-scoped website choice") }
        XCTAssertFalse(String(reflecting: website).contains(f.websiteSecret))
        let foreign = try f.context(source: source.id, installation: InstallationID(UUID()))
        do {
            _ = try await articles.articleDestination(for: article.key, operatingSystem: CatalogOSVersion("15.0"),
                platform: .init("ios"), context: foreign, clock: f.clock,
                readSource: { _, _ in XCTFail("Foreign selection reached the owner"); throw CheckpointFixtureError.unavailable })
            XCTFail("Foreign article selection must fail")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertFalse(String(reflecting: failure).contains(f.websiteSecret))
        }

        #if os(iOS) && !SWIFT_PACKAGE
        let owner = CheckpointCatalogOwner(fixture: f, catalog: opened.catalog, cachingDisabled: false) { _ in
            XCTFail("Declined navigation cannot issue a catalog fetch")
            throw CheckpointFixtureError.transport
        }
        let catalogContext = try owner.browseContext()
        let detail = try await f.load(opened, context)
        let app = try XCTUnwrap(detail.applications.first)
        let item = try XCTUnwrap(app.news.first)
        XCTAssertEqual(item, article.item)
        let presentation = AppMediaPresentation(id: UUID(), scene: scene(), context: catalogContext,
            application: app, releases: [], trust: source.trust, isCurrent: true)
        let media = AppMediaAccess(read: {
            AppMediaReadResult(request: $0, notes: [],
                news: [.init(item: item, image: nil, linkedApplication: nil, action: nil)], freshness: .current)
        }, readImage: { _ in throw CheckpointFixtureError.unavailable },
        handoff: nil, openWebsite: { _ in XCTFail("A declined link must never be opened"); return false })
        let model = AppMediaModel(catalog: owner.access, access: media, decide: { request, disclosure, origin, _ in
            XCTAssertEqual(disclosure, .visitExternal(origin: "https://web.example:8443"))
            XCTAssertEqual(origin, presentation.scene)
            return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                  generations: request.generations, choice: .reject)
        }, current: { presentation })
        await model.synchronize()?.value
        model.selectDocument(.news(item.identifier))
        let matchingLink = model.documentLinks().first { $0.url == item.link }
        let link = try XCTUnwrap(matchingLink)
        let decision = try XCTUnwrap(model.reviewWebsite(link, document: .news(item.identifier)))
        await decision.value
        XCTAssertEqual(model.actionStatus, .failed(.refused))
        model.disappear()
        #endif
        let after = try await opened.catalog.revision(deadline: f.deadline)
        XCTAssertEqual(after, before)
        try await opened.store.close()
    }

    private func news(_ fixture: SourceDetailFixture, _ opened: SourceDetailFixture.Opened, context: CatalogRequestContext)
        async throws -> NewsAndLinkedInstallation {
        try await NewsAndLinkedInstallation.load(context, limit: 16, clock: fixture.clock,
            readRegistry: { try await opened.catalog.sourceAdmissionSnapshot(context: $0) },
            readSource: { try await opened.catalog.newsSource($0, context: $1) })
    }

    private func story(_ identifier: String, app: String? = nil, url: String? = nil) -> [String: Any] {
        var story: [String: Any] = ["identifier": identifier, "title": identifier, "caption": "Checkpoint article",
                                    "date": "2025-01-02", "notify": false]
        story["appID"] = app
        story["url"] = url
        return story
    }

    #if os(iOS) && !SWIFT_PACKAGE
    private func scene() -> IdentityDecisionScene {
        IdentityDecisionScene(sceneID: .init(), registration: .init(generation: 1), activitySequence: 1)
    }

    private func selectedRoute(_ owner: CheckpointCatalogOwner, source: SourceID, hostView: Bool = false)
        async throws -> CatalogPresentationModel {
        let context = try owner.browseContext()
        let origin = scene()
        if hostView {
            // Use the same native CatalogView presented by the existing app-hosted route fixture.
            let hosted = UIHostingController(rootView: NavigationView {
                CatalogView(context: context, access: owner.access, scene: { origin })
            })
            hosted.loadViewIfNeeded()
            hosted.view.layoutIfNeeded()
        }
        let route = CatalogPresentationModel(access: owner.access, scene: { origin }, decide: nil)
        await route.appear(context)?.value
        XCTAssertEqual(route.phase, .ready)
        let selection = try XCTUnwrap(route.query(.init(source: source)))
        await selection.value
        XCTAssertEqual(route.phase, .ready)
        XCTAssertEqual(route.criteria.source, source)
        return route
    }
    #endif
}

private enum CheckpointFixtureError: Error { case transport, unavailable }

/// A deterministic projection fixture delivers only schema-validated M02 values.
private struct CheckpointConfigurationRead: ConfigurationPort {
    let schema: SettingSchema
    let values: [SettingScope: ConfigSnapshot]

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let value = values[scope], schema.validateSnapshot(value).isEmpty else {
            throw CheckpointFixtureError.unavailable
        }
        return value
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw CheckpointFixtureError.unavailable }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw CheckpointFixtureError.unavailable }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw CheckpointFixtureError.unavailable }
}

private struct CheckpointCatalogOwner: Sendable {
    let fixture: SourceDetailFixture
    let catalog: CatalogRepository
    let cachingDisabled: Bool
    let fetch: SourceRefreshAndPerSourceErrors.Fetch
    private let configRevision = ConfigurationRevision(rawValue: 1)

    func policy(_ source: CatalogSourceRecord) throws -> FetchPolicy {
        try .init(context: fixture.context(source: source.id, generation: source.generation), expectedRevision: source.revision,
                  responseCachingDisabled: cachingDisabled)
    }

    func run(_ source: CatalogSourceRecord, policy: FetchPolicy) async throws -> SourceRefreshResult {
        let globalScope = try SettingScope(identity: Scope(installationID: fixture.installation))
        let sourceScope = try SettingScope(identity: Scope(installationID: fixture.installation, sourceID: source.id))
        let setting = ConfigurationSetting(identity: .init(id: try SettingID(M09Settings.set088), scope: sourceScope),
                                           value: .init(boolean: cachingDisabled), businessOwner: .sourcesAndCatalog)
        func snapshot(_ scope: SettingScope, settings: [ConfigurationSetting]) throws -> ConfigSnapshot {
            try .init(id: .init(scope: scope.identity, schemaVersion: SettingSchema.v1Version, revision: configRevision),
                      scope: scope, settings: settings)
        }
        let config = try CheckpointConfigurationRead(schema: M09Settings.configurationSchema(),
            values: [globalScope: snapshot(globalScope, settings: []), sourceScope: snapshot(sourceScope, settings: [setting])])
        let global = try await M09Settings.loadGlobalConfiguration(from: config, expectedScope: globalScope, expectedRevision: configRevision)
        let local = try await M09Settings.loadSourceOverrides(from: config, expectedScope: sourceScope, expectedRevision: configRevision)
        let request = try SourceRefreshRequest(policy: policy, configuration: M09ResolvedSourceConfiguration(global: global, source: local))
        let owner = SourceRefreshAndPerSourceErrors(installation: fixture.installation, clock: fixture.clock,
            observe: { try await catalog.refreshBaseline($0) }, fetch: fetch,
            merge: { try await catalog.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await catalog.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await catalog.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        let results = try await owner.refresh([request])
        return try XCTUnwrap(results.first)
    }

    #if os(iOS) && !SWIFT_PACKAGE
    func browseContext() throws -> CatalogBrowseContext {
        let scope = try Scope(installationID: fixture.installation)
        return try CatalogBrowseContext(scope: scope, generations: .init(),
            configuration: .init(scope: scope, schemaVersion: SettingSchema.v1Version, revision: configRevision),
            registryGeneration: .init(rawValue: 1), operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"))
    }

    var access: CatalogBrowseAccess {
        CatalogBrowseAccess(catalog: self, read: { try await read($0) },
            downloadIdentity: { _, _ in throw CheckpointFixtureError.unavailable },
            clock: fixture.clock, deadline: { fixture.deadline })
    }

    private func read(_ request: CatalogBrowseRequest) async throws -> CatalogBrowseSnapshot {
        guard try request.context == browseContext(), request.criteria.search == nil, request.criteria.category == nil,
              request.criteria.sort == .feed else { throw CatalogScreenIssue.stale }
        let context = try request.context.request(operation: request.operation, deadline: request.deadline)
        let baseline = try await catalog.sourceAdmissionSnapshot(context: context)
        var sources: [CatalogBrowseSource] = []
        var applications: [SourceApplication] = []
        for entry in baseline.registry.entries {
            guard let source = try await catalog.source(entry.sourceID, deadline: request.deadline),
                  let committed = source.lastGood else { throw CatalogScreenIssue.unverified }
            let failure = source.lastFailure.map { Failure(classification: $0) }
            let observation = try CatalogObservation(sourceID: source.id, lastGoodRevision: committed,
                freshness: failure == nil ? .current : .stale, lastFailure: failure)
            sources.append(.init(name: try XCTUnwrap(source.metadata?.name), trust: source.trust, observation: observation,
                                 responseCachingDisabled: cachingDisabled))
            if request.criteria.source == nil || request.criteria.source == source.id {
                let scoped = try request.context.request(source: committed, operation: request.operation, deadline: request.deadline)
                let stored = try await catalog.sourceDetails(scoped)
                guard stored.source == source else { throw CatalogScreenIssue.stale }
                applications.append(contentsOf: stored.applications)
            }
        }
        guard try await catalog.revision(deadline: request.deadline) == baseline.revision else { throw CatalogScreenIssue.stale }
        return try CatalogBrowseSnapshot(request: request, sources: sources, categories: [], applications: applications)
    }
    #endif
}

#if os(iOS) && !SWIFT_PACKAGE
extension CheckpointCatalogOwner: CatalogPort {
    func normalize(_ input: URL) throws -> SourceURLIdentity { try SourceURLIdentity(normalizing: input) }

    func preview(_ input: SourceInput) async throws -> SourceCandidate { throw CheckpointFixtureError.unavailable }
    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID { throw CheckpointFixtureError.unavailable }
    func select(_ release: ReleaseID, target: TargetCompatibility) async throws -> AcquisitionSpec { throw CheckpointFixtureError.unavailable }
    func remove(_ id: SourceID, expectedRevision: UInt64) async throws -> SourceRemovalReceipt { throw CheckpointFixtureError.unavailable }
    func releases(_ query: ReleaseQuery) async throws -> [ReleaseDescriptor] { try await catalog.releases(query) }

    func refresh(_ id: SourceID, policy: FetchPolicy) async throws -> CatalogRevision {
        guard policy.context.scope.sourceID == id,
              let source = try await catalog.source(id, deadline: policy.context.deadline) else { throw CatalogScreenIssue.stale }
        let result = try await run(source, policy: policy)
        switch result.outcome {
        case .updated(let revision), .unchanged(let revision): return revision
        case .failed(let failure, _): throw failure
        }
    }
}
#endif
