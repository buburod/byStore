@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStore

@MainActor
final class BSTAPP0040Tests: XCTestCase {
    func testBrowseUsesCommittedMetadataAndTheOwnersScopedFilters() async throws {
        let run = try await CatalogCompositionFixture.make()
        defer { run.fixture.cleanup() }
        let first = try await run.add("https://first.example/feed")
        let second = try await run.add("https://second.example/feed")
        let complete = try await run.owner.read(run.request())
        XCTAssertEqual(Set(complete.sources.map(\.id)), [first.id, second.id])
        XCTAssertEqual(complete.applications.count, 14)
        XCTAssertEqual(Set(complete.applications.filter { $0.key.originalBundleID == .init("example.A") }
            .map(\.key.sourceID)), [first.id, second.id])
        XCTAssertFalse(complete.featured.isEmpty)
        let category = try XCTUnwrap(complete.categories.first?.id)
        let query = CatalogBrowseCriteria(search: try CatalogText("Fixture"), source: second.id, category: category, sort: .name)
        let filtered = try await run.owner.read(run.request(query))
        XCTAssertEqual(filtered.applications.map(\.name.value), ["A", "B", "C", "D", "E", "F", "G"])
        XCTAssertTrue(filtered.applications.allSatisfy { $0.key.sourceID == second.id && $0.revision == second.lastGood })
        XCTAssertFalse(filtered.categories.isEmpty)
        try await run.opened.store.close()
    }

    func testOfflineAndDuplicateAliasLeaveTheAlreadySelectedReleasePinnedThroughRemovalAndReopen() async throws {
        let run = try await CatalogCompositionFixture.make()
        defer { run.fixture.cleanup() }
        let source = try await run.add("https://source.example/feed")
        let initial = try await run.owner.read(run.request())
        let app = try XCTUnwrap(initial.applications.first)
        let revision = try XCTUnwrap(source.lastGood)
        let selected = try await run.selection(app: app, revision: revision)
        XCTAssertNotNil(selected.releaseID)
        XCTAssertEqual(selected.expectedByteCount, 20)

        await run.transport.setOffline()
        let context = try run.request().context.request(source: revision, operation: run.newOperation(), deadline: run.fixture.deadline)
        let refresh = try FetchPolicy(context: context, expectedRevision: source.revision)
        do {
            _ = try await run.owner.refresh(source.id, policy: refresh)
            XCTFail("Offline refresh cannot commit an empty replacement")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .transportFailure)
        }
        let offline = try await run.owner.read(run.request())
        XCTAssertEqual(offline.source(source.id)?.observation.freshness, .stale)
        XCTAssertEqual(offline.application(app.key), app)
        let attempts = await run.transport.previewCount
        do {
            _ = try await run.owner.preview(run.input("https://SOURCE.example/path/../feed"))
            XCTFail("A normalized alias already owned by this source cannot be added as a second source")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .duplicateIdentity) }
        let observedAttempts = await run.transport.previewCount
        XCTAssertEqual(observedAttempts, attempts)

        let current = try XCTUnwrap(offline.source(source.id)?.sourceRevision)
        let removal = try await run.owner.prepareRemoval(context, revision: current)
        let receipt = try await removal.finish(run.approval(removal.decision))
        XCTAssertEqual(receipt.sourceID, source.id)
        XCTAssertEqual(receipt.previousRevision, current)
        let after = try await run.owner.read(run.request())
        XCTAssertNil(after.source(source.id))
        XCTAssertNil(after.application(app.key))
        let frozenBeforeClose = try await run.opened.catalog.historicalSelection(operation: selected.operation,
                                                                                  deadline: run.fixture.deadline)
        XCTAssertEqual(frozenBeforeClose?.id, selected.releaseID)
        XCTAssertEqual(frozenBeforeClose?.contentDigest, selected.expectedDigest)
        XCTAssertEqual(frozenBeforeClose?.catalogRevision, revision)
        try await run.opened.store.close()
        let reopened = try await run.fixture.open()
        let frozenAfterClose = try await reopened.catalog.historicalSelection(operation: selected.operation,
                                                                                deadline: run.fixture.deadline)
        XCTAssertEqual(frozenAfterClose, frozenBeforeClose)
        try await reopened.store.close()
    }

    func testIndependentNewsReadsUnlinkedStoriesAndRevalidatesLinksAndOfflineData() async throws {
        let run = try await CatalogCompositionFixture.make()
        defer { run.fixture.cleanup() }
        let source = try await run.add("https://source.example/feed")
        let request = try run.fixture.context()
        let news = try await run.owner.news(request)
        XCTAssertEqual(Set(news.entries.map(\.item.identifier.value)), ["plain", "web", "linked"])
        let plain = try XCTUnwrap(news.entries.first { $0.item.identifier.value == "plain" })
        XCTAssertNil(plain.linkedApplication)
        let web = try XCTUnwrap(news.entries.first { $0.item.identifier.value == "web" })
        let action = try run.fixture.context(source: source.id, generation: source.generation)
        let valid = try await run.owner.article(web, from: news, request: action)
        guard case .website(let site) = valid else { return XCTFail("Expected a checked website destination") }
        XCTAssertEqual(site.origin, "https://news.example")
        XCTAssertFalse(String(reflecting: site).contains("PRIVATE_ARTICLE"))
        let linked = try XCTUnwrap(news.entries.first { $0.item.identifier.value == "linked" })
        let details = try await run.owner.linkedApplication(linked, from: news, request: action)
        XCTAssertEqual(details?.sourceApplication.originalBundleID, .init("example.A"))
        XCTAssertEqual(details?.catalogRevision, linked.revision)

        await run.transport.setOffline()
        do {
            _ = try await run.owner.refresh(source.id, policy: FetchPolicy(context: action, expectedRevision: source.revision))
            XCTFail("Expected offline")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .transportFailure) }
        let offline = try await run.owner.news(run.fixture.context())
        XCTAssertEqual(offline.entries.map(\.item), news.entries.map(\.item))
        XCTAssertTrue(offline.entries.allSatisfy { $0.freshness == .stale })
        do {
            _ = try await run.owner.article(web, from: news, request: action)
            XCTFail("A changed observation must not reuse the original approval")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        try await run.opened.store.close()
    }

    func testRefusesUntrustedLinksForeignScopesAndUnconfirmedRemoval() async throws {
        let run = try await CatalogCompositionFixture.make()
        defer { run.fixture.cleanup() }
        let foreign = try run.fixture.context(installation: .init(UUID()))
        do {
            _ = try await run.owner.news(foreign)
            XCTFail("A foreign scene cannot borrow this catalog")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .staleGeneration) }
        for link in ["javascript:alert(1)", "https://person:PRIVATE_CREDENTIAL@example.org/"] {
            let code = try XCTUnwrap(URL(string: link))
            XCTAssertThrowsError(try run.owner.normalize(code)) {
                XCTAssertNotNil($0 as? Failure)
                XCTAssertFalse(String(reflecting: $0).contains("PRIVATE_CREDENTIAL"))
            }
        }
        let source = try await run.add("https://source.example/feed")
        let action = try run.fixture.context(source: source.id, generation: source.generation)
        let removal = try await run.owner.prepareRemoval(action, revision: source.revision)
        do {
            _ = try await removal.finish(run.approval(removal.decision, choice: .reject))
            XCTFail("Declined removal was dispatched")
        } catch let failure as Failure { XCTAssertEqual(failure.code, .userRejected) }
        let retained = try await run.opened.catalog.source(source.id, deadline: run.fixture.deadline)
        XCTAssertEqual(retained, source)
        try await run.opened.store.close()
    }

    func testPresentationDiscardsAnOlderRepositoryReadAfterTheSearchChanges() async throws {
        let run = try await CatalogCompositionFixture.make()
        defer { run.fixture.cleanup() }
        _ = try await run.add("https://source.example/feed")
        let gate = CatalogReadGate()
        let normal = run.owner.access
        let delayed = CatalogBrowseAccess(catalog: run.owner, read: { request in
            let observed = try await normal.read(request)
            if request.criteria.search == nil { await gate.wait() }
            return observed
        }, downloadIdentity: normal.downloadIdentity, clock: normal.clock, deadline: normal.deadline)
        let scene = IdentityDecisionScene(sceneID: .init(UUID()), registration: .init(generation: 1), activitySequence: 1)
        let model = CatalogPresentationModel(access: delayed, scene: { scene }, decide: nil)
        let first = model.appear(run.owner.context)
        await gate.entered()
        let second = model.query(CatalogBrowseCriteria(search: try CatalogText("NO_MATCH")))
        await second?.value
        await gate.release()
        await first?.value
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.snapshot?.request.criteria.search?.value, "NO_MATCH")
        XCTAssertEqual(model.snapshot?.applications.count, 0)
        try await run.opened.store.close()
    }
}

private struct CatalogCompositionFixture {
    let fixture: SourceDetailFixture
    let opened: SourceDetailFixture.Opened
    let owner: CatalogComposition
    let transport: CatalogFixtureTransport

    static func make() async throws -> Self {
        let fixture = try SourceDetailFixture()
        do {
            let opened = try await fixture.open()
            let scope = try Scope(installationID: fixture.installation)
            let settings = try SettingScope(identity: scope)
            let fence = ConfigurationGenerationFenceCoordinator(initial: [scope: .init()], clock: fixture.clock)
            let configuration = ConfigurationRepository(store: opened.store, schema: fixture.schema,
                settingSchema: try M09Settings.configurationSchema(), currentGenerations: .init(), clock: fixture.clock,
                generationFence: fence)
            let snapshot = try await configuration.snapshot(settings)
            let browse = try CatalogBrowseContext(scope: scope, generations: .init(), configuration: snapshot.id,
                registryGeneration: .init(rawValue: 1), operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"))
            let bytes = try fixture.feed(featured: ["example.A"])
            var body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            body["news"] = [
                ["identifier": "plain", "title": "Plain article", "caption": "Retained body", "date": "2025-01-03"],
                ["identifier": "web", "title": "External article", "caption": "Article body", "date": "2025-01-03",
                 "url": "https://news.example/details?article=PRIVATE_ARTICLE"],
                ["identifier": "linked", "title": "App article", "caption": "Release story", "date": "2025-01-03", "appID": "example.A"],
            ]
            let transport = CatalogFixtureTransport(data: try JSONSerialization.data(withJSONObject: body, options: .sortedKeys))
            let repository = opened.catalog
            let owner = try CatalogComposition(context: browse, clock: fixture.clock, configuration: configuration,
                repository: repository, sourceConfiguration: { _, request in
                    let exact = try SettingScope(identity: request.scope)
                    try await fence.replace(.init(), for: exact.identity)
                    let config = try await configuration.snapshot(exact)
                    return try await M09Settings.loadSourceOverrides(from: configuration, expectedScope: exact, expectedRevision: config.revision)
                }, fetchPreview: { input, _ in await transport.preview(input) },
                fetchRefresh: { try await transport.refresh($0) })
            return Self(fixture: fixture, opened: opened, owner: owner, transport: transport)
        } catch {
            fixture.cleanup()
            throw error
        }
    }

    func input(_ url: String) throws -> SourceInput {
        try .init(url: XCTUnwrap(URL(string: url)), context: fixture.context())
    }

    func add(_ url: String) async throws -> CatalogSourceRecord {
        let candidate = try await owner.preview(input(url))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: candidate, trustChoice: .metadataAndReleaseSelection,
                                        context: candidate.context, expiresAt: candidate.context.deadline)
        let id = try await owner.add(candidate, consent: consent)
        let source = try await opened.catalog.source(id, deadline: fixture.deadline)
        return try XCTUnwrap(source)
    }

    func newOperation() -> OperationIdentity {
        .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }

    func request(_ criteria: CatalogBrowseCriteria = .init()) -> CatalogBrowseRequest {
        .init(context: owner.context, criteria: criteria, operation: newOperation(), deadline: fixture.deadline)
    }

    func approval(_ request: DecisionRequest, choice: DecisionChoice = .approve) -> DecisionAnswer {
        .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
              generations: request.generations, choice: choice)
    }

    func selection(app: SourceApplication, revision: CatalogRevision) async throws -> AcquisitionSpec {
        let operation = try fixture.context(source: app.key.sourceID, app: app.key, generation: revision.sourceGeneration)
        let query = try ReleaseQuery(sourceApplication: app.key, targetOS: owner.context.operatingSystem, platform: owner.context.platform,
                                     catalogRevision: revision, context: operation)
        let releases = try await owner.releases(query)
        let release = try XCTUnwrap(releases.first)
        let target = try TargetCompatibility(sourceApplication: app.key, operatingSystem: query.targetOS, platform: query.platform,
            catalogRevision: revision, context: operation, download: owner.access.downloadIdentity(release, operation))
        return try await owner.select(release.id, target: target)
    }
}

private actor CatalogFixtureTransport {
    let data: Data
    private var offline = false
    private(set) var previewCount = 0

    init(data: Data) { self.data = data }

    func preview(_ input: SourceInput) -> SourceFeedResponse {
        previewCount += 1
        return .init(data: data, finalURL: input.url)
    }

    func setOffline() { offline = true }

    func refresh(_ input: SourceRefreshFetchRequest) throws -> SourceRefreshResponse {
        if offline { throw composedCatalogFailure(.transportFailure, input.policy.context) }
        return .feed(.init(data: data, finalURL: input.input.url))
    }
}

private actor CatalogReadGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var observed: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation {
            waiter = $0
            observed?.resume()
            observed = nil
        }
    }

    func entered() async {
        if waiter != nil { return }
        await withCheckedContinuation { observed = $0 }
    }

    func release() {
        waiter?.resume()
        waiter = nil
    }
}
