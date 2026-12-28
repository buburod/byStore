@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0015Tests: XCTestCase {
    func testStandaloneNewsAndItsPresentationMetadataSurviveReopen() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let original = try await fixture.open()
        let source = try await fixture.add(original, payload: feed(fixture, [
            story("standalone", date: "2025-01-03", image: "https://art.example/PRIVATE_NEWS_IMAGE",
                  url: "https://news.example/read?ref=PRIVATE_ARTICLE_QUERY#story", notify: true),
            story("linked", app: "example.A"),
        ]))
        try await original.store.close()
        let reopened = try await fixture.open()
        let context = try fixture.context(source: source.id)
        let read = try await load(fixture, reopened, context)
        XCTAssertEqual(read.entries.map(\.key.identifier.value), ["standalone", "linked"])
        let first = try XCTUnwrap(read.entries.first)
        XCTAssertNil(first.linkedApplication)
        XCTAssertFalse(first.isSilent)
        XCTAssertEqual(first.artwork?.url.absoluteString, "https://art.example/PRIVATE_NEWS_IMAGE")
        XCTAssertEqual(first.item.link?.absoluteString, "https://news.example/read?ref=PRIVATE_ARTICLE_QUERY#story")
        XCTAssertEqual(String(first.caption.characters), "Literal [text](https://unused.example) for standalone")
        XCTAssertTrue(first.caption.runs.allSatisfy { $0.link == nil })
        XCTAssertEqual(first.revision, source.lastGood)
        XCTAssertTrue(read.entries.last?.isSilent == true)
        XCTAssertEqual(read.entries.last?.linkedApplication?.originalBundleID.rawValue, "example.A")
        assertRedacted(String(describing: first), ["PRIVATE_NEWS_IMAGE", "PRIVATE_ARTICLE_QUERY"])
        assertRedacted(String(reflecting: read), ["PRIVATE_NEWS_IMAGE", "PRIVATE_ARTICLE_QUERY"])
        try await reopened.store.close()
    }

    func testGlobalAndSelectedFeedsUseStableDateFeedOrderAndSourceIdentity() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let first = try await fixture.add(opened, payload: feed(fixture, [
            story("shared", date: "2025-01-02"), story("later", date: "2025-01-04"),
            story("tie", date: "2025-01-02"),
        ]))
        let second = try await fixture.add(opened, payload: feed(fixture, [
            story("shared", date: "2025-01-02"), story("older", date: "2025-01-01"),
        ]), at: "https://second.example/feed")
        let all = try await load(fixture, opened, fixture.context(), limit: 4)
        let ids = [first.id, second.id].sorted { $0.rawValue.uuidString < $1.rawValue.uuidString }
        XCTAssertEqual(all.entries.map(\.key.identifier.value), ["later", "shared", "shared", "tie"])
        XCTAssertEqual(Array(all.entries[1...2]).map(\.key.sourceID), ids)
        let one = try await load(fixture, opened, fixture.context(source: first.id))
        XCTAssertEqual(one.entries.map(\.key.identifier.value), ["later", "shared", "tie"])
        XCTAssertTrue(one.entries.allSatisfy { $0.key.sourceID == first.id })
        try await opened.store.close()
    }

    func testOlderAppNewsIsReadConservativelyWithoutInventingArtworkOrNotifications() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let legacy = try await fixture.add(first, payload: feed(fixture, [
            story("standalone"), story("known", app: "example.A", image: "https://art.example/image", notify: true),
        ]), keepMetadata: false)
        try await first.store.close()
        let reopened = try await fixture.open()
        let context = try fixture.context(source: legacy.id)
        let read = try await load(fixture, reopened, context)
        XCTAssertEqual(read.entries.map(\.key.identifier.value), ["known"])
        XCTAssertEqual(read.entries.first?.linkedApplication?.originalBundleID.rawValue, "example.A")
        XCTAssertNil(read.entries.first?.artwork)
        XCTAssertTrue(read.entries.allSatisfy(\.isSilent))
        try await reopened.store.close()
    }

    func testArticlePrefersItsWebsiteAndUsesExactAppDetailsWithoutOne() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let url = "https://news.example:8443/path?ref=PRIVATE_ARTICLE_QUERY#post"
        let source = try await fixture.add(opened, payload: feed(fixture, [
            story("website", app: "example.A", url: url), story("details", app: "example.B"), story("plain"),
        ]))
        let context = try fixture.context(source: source.id)
        let reader = sourceReader(opened)
        let news = try await load(fixture, opened, context)
        let web = try key("website", in: source.id)
        let selected = try await news.articleDestination(for: web, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
            context: context, clock: fixture.clock, readSource: reader)
        guard case .website(let destination) = selected else { return XCTFail("Expected selected website") }
        XCTAssertEqual(destination.url.absoluteString, url)
        XCTAssertEqual(destination.origin, "https://news.example:8443")
        XCTAssertEqual(destination.presentation, .inApp)
        assertRedacted(String(reflecting: destination), ["PRIVATE_ARTICLE_QUERY"])
        let exactApp = try await news.articleDestination(for: key("details", in: source.id),
            operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"), context: context, clock: fixture.clock, readSource: reader)
        guard case .application(let query) = exactApp else { return XCTFail("Expected selected app details") }
        XCTAssertEqual(query.sourceApplication.originalBundleID.rawValue, "example.B")
        XCTAssertEqual(query.catalogRevision, source.lastGood)
        let plain = try await news.articleDestination(for: key("plain", in: source.id),
            operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"), context: context, clock: fixture.clock, readSource: reader)
        XCTAssertNil(plain)
        try await opened.store.close()
    }

    func testOnlyNewNonsilentStoriesFromCommittedRefreshAreNotificationCandidates() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let previous = try await fixture.add(opened, payload: feed(fixture, [story("existing", notify: false)]))
        let payload = try feed(fixture, [story("existing", notify: true), story("defaultSilent"),
                                         story("explicitSilent", notify: false), story("eligible", notify: true)])
        let outcome = try await fixture.refresh(previous, opened) { input in
            .feed(.init(data: payload, finalURL: input.input.url))
        }
        guard case .updated = outcome.outcome else { return XCTFail("Expected committed refresh") }
        let observed = try await opened.catalog.source(previous.id, deadline: fixture.deadline)
        let current = try XCTUnwrap(observed)
        let context = try fixture.context(source: current.id)
        let candidates = try NewsAndLinkedInstallation.notificationCandidates(previous: previous, current: current,
            context: context, clock: fixture.clock)
        XCTAssertEqual(candidates.map(\.key.identifier.value), ["eligible"])
        XCTAssertEqual(candidates.first?.revision, current.lastGood)
        XCTAssertTrue(try NewsAndLinkedInstallation.notificationCandidates(previous: current, current: current,
            context: context, clock: fixture.clock).isEmpty)
        try await opened.store.close()
    }

    func testMixedRefreshKeepsOfflineNewsAndNeverRebindsADeletedLinkedApp() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let primary = try await fixture.add(opened, payload: feed(fixture, [story("same", app: "example.A")]))
        let other = try await fixture.add(opened, payload: feed(fixture, [story("same", app: "example.A")]),
            at: "https://second.example/feed")
        let initial = try await load(fixture, opened, fixture.context())
        let article = try key("same", in: primary.id)
        XCTAssertEqual(initial.entries.first(where: { $0.key == article })?.linkedApplication?.sourceID, primary.id)
        let replacement = try feed(fixture, [story("same", app: "example.A")], includeApps: false)
        let otherID = other.id
        let outcomes = try await fixture.refresh([primary, other], opened) { input in
            if input.input.context.scope.sourceID == otherID { throw NewsFixtureError.transport }
            return .feed(.init(data: replacement, finalURL: input.input.url))
        }
        XCTAssertEqual(outcomes.count, 2)
        guard case .updated = outcomes[0].outcome, case .failed(let reason, let retained) = outcomes[1].outcome else {
            return XCTFail("Expected independent refresh outcomes")
        }
        XCTAssertEqual(reason.code, .transportFailure)
        XCTAssertEqual(retained, other.lastGood)
        let current = try await load(fixture, opened, fixture.context())
        XCTAssertEqual(current.entries.count, 2)
        let deleted = try XCTUnwrap(current.entries.first(where: { $0.key == article }))
        XCTAssertNil(deleted.linkedApplication)
        let offline = try XCTUnwrap(current.entries.first(where: { $0.key.sourceID == otherID }))
        XCTAssertEqual(offline.linkedApplication?.sourceID, otherID)
        XCTAssertEqual(offline.freshness, .stale)
        let action = try fixture.context(source: primary.id)
        await expect(.staleGeneration) {
            _ = try await initial.articleDestination(for: article, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
                context: action, clock: fixture.clock, readSource: sourceReader(opened))
        }
        try await opened.store.close()
    }

    func testLinkedBannerUsesCurrentInstallUpdateAndOpenOffers() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let device = DeviceID(UUID())
        let generation = ContextGenerations(device: DeviceGeneration(rawValue: 1))
        let opened = try await fixture.open(generations: NewsFixtureFence(device: device, generations: generation))
        let source = try await fixture.add(opened, payload: feed(fixture, [
            story("banner", app: "example.A", url: "https://news.example/article"),
        ]))
        let action = try fixture.context(source: source.id, device: device, generations: generation)
        let news = try await load(fixture, opened, action)
        let article = try key("banner", in: source.id)
        for choice in [OfferChoice.install, .update, .open] {
            let result = try await linked(news, article, in: opened, action: action, fixture: fixture) { app in
                try Self.offer(choice, for: app)
            }
            let selected = try XCTUnwrap(result)
            XCTAssertEqual(selected.article, article)
            XCTAssertEqual(selected.application.application.key.sourceID, source.id)
            switch (choice, selected.offer) {
            case (.install, .install(let release, let state)):
                XCTAssertEqual(release.catalogRevision, source.lastGood)
                XCTAssertEqual(state.presence, .absent)
            case (.update, .update(let release, let state)):
                XCTAssertEqual(release.catalogRevision, source.lastGood)
                XCTAssertEqual(state.currentRecord?.originalMainBundleID.rawValue, "example.A")
            case (.open, .open(let state)):
                XCTAssertEqual(state.currentRecord?.activity, .active)
            default:
                XCTFail("The selected banner changed the owning offer")
            }
        }
        try await opened.store.close()
    }

    func testUnknownAndForeignInstalledObservationsCannotBecomeLinkedActions() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let device = DeviceID(UUID())
        let generation = ContextGenerations(device: DeviceGeneration(rawValue: 1))
        let opened = try await fixture.open(generations: NewsFixtureFence(device: device, generations: generation))
        let source = try await fixture.add(opened, payload: feed(fixture, [story("banner", app: "example.A")]))
        let action = try fixture.context(source: source.id, device: device, generations: generation)
        let news = try await load(fixture, opened, action)
        let article = try key("banner", in: source.id)
        let foreign = SourceID(UUID())
        await expect(.staleGeneration, secrets: [foreign.rawValue.uuidString, device.rawValue.uuidString]) {
            _ = try await linked(news, article, in: opened, action: action, fixture: fixture) {
                try Self.offer(.open, for: $0, source: foreign)
            }
        }
        await expect(.unavailable, secrets: [device.rawValue.uuidString]) {
            _ = try await linked(news, article, in: opened, action: action, fixture: fixture) {
                try Self.offer(.install, for: $0, unknown: true)
            }
        }
        let none = try await linked(news, article, in: opened, action: action, fixture: fixture) { _ in nil }
        XCTAssertNil(none)
        let changed = try feed(fixture, [story("banner", date: "2025-01-03", app: "example.A")])
        await expect(.staleGeneration) {
            _ = try await linked(news, article, in: opened, action: action, fixture: fixture) { application in
                let result = try await fixture.refresh(source, opened) { input in
                    .feed(.init(data: changed, finalURL: input.input.url))
                }
                guard case .updated = result.outcome else { throw NewsFixtureError.transport }
                return try Self.offer(.open, for: application)
            }
        }
        try await opened.store.close()
    }

    func testScopedGlobalReadRejectsRevisionChangeAndCancellation() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let data = try feed(fixture, [story("one")])
        _ = try await fixture.add(opened, payload: data)
        let root = try fixture.context()
        await expect(.staleGeneration) {
            _ = try await NewsAndLinkedInstallation.load(root, clock: fixture.clock,
                readRegistry: registryReader(opened), readSource: { id, context in
                    let result = try await opened.catalog.newsSource(id, context: context)
                    _ = try await fixture.add(opened, payload: data, at: "https://interleaved.example/feed")
                    return result
                })
        }
        let cancelled = Task {
            try await NewsAndLinkedInstallation.load(root, clock: fixture.clock,
                readRegistry: { context in
                    let result = try await opened.catalog.sourceAdmissionSnapshot(context: context)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return result
                }, readSource: { _, _ in
                    XCTFail("Cancelled feed must stop before source reads")
                    return nil
                })
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        let expired = try fixture.context(deadline: MonotonicDeadline(instant: fixture.clock.now()))
        await expect(.deadlineExceeded) { _ = try await load(fixture, opened, expired) }
        try await opened.store.close()
    }

    func testMalformedDuplicateAndOverLimitStoriesNeverReplaceLastGood() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let items = (0..<SourceApplication.maximumNewsItems).map { story("story-\($0)") }
        let source = try await fixture.add(opened, payload: feed(fixture, items, includeApps: false))
        let context = try fixture.context(source: source.id)
        let read = try await load(fixture, opened, context)
        XCTAssertEqual(read.entries.count, SourceApplication.maximumNewsItems)
        let before = try await opened.catalog.revision(deadline: fixture.deadline)
        let malformed = try feed(fixture, [story("unsafe", url: "file:///PRIVATE_NEWS_PATH")])
        let duplicate = try feed(fixture, [story("duplicate"), story("duplicate")])
        let oversized = try feed(fixture, items + [story("one-too-many")])
        for (code, payload) in [(FailureCode.invalidInput, malformed), (.duplicateIdentity, duplicate), (.invalidInput, oversized)] {
            await expect(code, secrets: ["PRIVATE_NEWS_PATH"]) {
                _ = try await fixture.preview(opened, payload: payload, at: "https://rejected.example/feed")
            }
        }
        await expect(.invalidInput) { _ = try await load(fixture, opened, context, limit: SourceApplication.maximumNewsItems + 1) }
        let after = try await opened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        let largeItems = items.map { item in
            var large = item
            large["caption"] = String(repeating: "x", count: 5_000)
            return large
        }
        let large = try feed(fixture, largeItems, includeApps: false)
        let refused = try await fixture.refresh(source, opened) { input in
            .feed(.init(data: large, finalURL: input.input.url))
        }
        guard case .failed(let reason, let retained) = refused.outcome else {
            return XCTFail("Expected the existing protected row limit to reject the aggregate")
        }
        XCTAssertEqual(reason.code, .invalidInput)
        XCTAssertEqual(retained, source.lastGood)
        let stillVisible = try await load(fixture, opened, context)
        XCTAssertEqual(stillVisible.entries.map(\.item), read.entries.map(\.item))
        try await opened.store.close()
    }

    func testInjectedWriteFailurePreservesStoriesAndReadErrorsRedact() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let original = try await fixture.open()
        let source = try await fixture.add(original, payload: feed(fixture, [story("PRIVATE_NEWS_TITLE", notify: true)]))
        try await original.store.close()
        let faulted = try await fixture.open(fault: .failAfterFirstMutation)
        let replacement = try feed(fixture, [story("replacement", notify: true)])
        let expected = try await faulted.catalog.revision(deadline: fixture.deadline)
        let result = try await fixture.refresh(source, faulted) { input in
            .feed(.init(data: replacement, finalURL: input.input.url))
        }
        guard case .failed(let reason, let retained) = result.outcome else { return XCTFail("Expected M17 rollback") }
        XCTAssertEqual(reason.code, .persistenceFailure)
        XCTAssertEqual(retained, source.lastGood)
        let context = try fixture.context(source: source.id)
        let kept = try await load(fixture, faulted, context)
        XCTAssertEqual(kept.entries.map(\.key.identifier.value), ["PRIVATE_NEWS_TITLE"])
        let unchanged = try await faulted.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(unchanged, expected)
        let details = "PRIVATE_NEWS_TITLE"
        await expect(.persistenceFailure, secrets: [details]) {
            _ = try await NewsAndLinkedInstallation.load(context, clock: fixture.clock,
                readRegistry: registryReader(faulted), readSource: { _, _ in throw NewsFixtureError.privateFailure(details) })
        }
        try await faulted.store.close()
    }

    private func key(_ value: String, in source: SourceID) throws -> NewsAndLinkedInstallation.Key {
        try .init(sourceID: source, identifier: CatalogText(value))
    }

    private func load(_ fixture: SourceDetailFixture, _ opened: SourceDetailFixture.Opened, _ context: CatalogRequestContext,
                      limit: Int = SourceApplication.maximumNewsItems) async throws -> NewsAndLinkedInstallation {
        try await NewsAndLinkedInstallation.load(context, limit: limit, clock: fixture.clock,
            readRegistry: registryReader(opened), readSource: sourceReader(opened))
    }

    private func registryReader(_ opened: SourceDetailFixture.Opened) -> NewsAndLinkedInstallation.ReadRegistry {
        { try await opened.catalog.sourceAdmissionSnapshot(context: $0) }
    }

    private func sourceReader(_ opened: SourceDetailFixture.Opened) -> NewsAndLinkedInstallation.ReadSource {
        { try await opened.catalog.newsSource($0, context: $1) }
    }

    private func linked(_ news: NewsAndLinkedInstallation, _ article: NewsAndLinkedInstallation.Key,
                        in opened: SourceDetailFixture.Opened, action: CatalogRequestContext, fixture: SourceDetailFixture,
                        readOffer: NewsAndLinkedInstallation.ReadLinkedOffer) async throws -> NewsAndLinkedInstallation.LinkedSelection? {
        try await news.linkedSelection(for: article, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
            context: action, clock: fixture.clock, readSource: sourceReader(opened),
            readApplication: { try await opened.catalog.application($0, context: $1) },
            readReleases: { try await opened.catalog.releases($0) }, readOffer: readOffer)
    }

    private enum OfferChoice: Equatable, Sendable { case install, update, open }

    private nonisolated static func offer(_ choice: OfferChoice, for metadata: CatalogAppMetadata,
                                          source: SourceID? = nil, unknown: Bool = false) throws -> NewsAndLinkedInstallation.LinkedOffer {
        let context = metadata.query.context
        let device = try XCTUnwrap(context.scope.deviceID)
        let key = InstalledApplicationKey(deviceID: device, effectiveBundleID: .init("example.A.effective"))
        let observedScope = try Scope(installationID: context.scope.installationID, deviceID: device,
            appID: choice == .install ? .catalog(metadata.application.key) : .installed(key),
            sourceID: source ?? metadata.application.key.sourceID)
        let present = choice != .install
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let evidence = RedactedEvidence(level: .independentlyObserved)
        let record = present ? try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: key,
            revision: .init(rawValue: 1), scope: observedScope, mainBundlePath: .init(rawValue: "Payload/Fixture.app"),
            originalMainBundleID: metadata.application.key.originalBundleID, extensions: [], profileBindings: [],
            version: "1.0", installedAt: date, activity: .active, evidence: evidence) : nil
        let snapshot = try AppInstalledStateSnapshot(operationID: context.operation.operationID,
            scope: observedScope, generations: context.generations, key: key,
            presence: present ? .present : unknown ? .unknown : .absent,
            currentRecord: record, lastKnownGoodRecord: record, observedAt: date, evidence: evidence)
        switch choice {
        case .install: return .install(try XCTUnwrap(metadata.compatibleReleases.first), snapshot)
        case .update: return .update(try XCTUnwrap(metadata.compatibleReleases.first), snapshot)
        case .open: return .open(snapshot)
        }
    }

    private func story(_ id: String, date: String = "2025-01-02", app: String? = nil,
                       image: String? = nil, url: String? = nil, notify: Bool? = nil) -> [String: Any] {
        var fields: [String: Any] = ["identifier": id, "title": id, "caption": "Literal [text](https://unused.example) for \(id)", "date": date]
        fields["appID"] = app
        fields["imageURL"] = image
        fields["url"] = url
        fields["notify"] = notify
        return fields
    }

    private func feed(_ fixture: SourceDetailFixture, _ news: [[String: Any]], includeApps: Bool = true) throws -> Data {
        let base = try fixture.feed()
        var fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: base) as? [String: Any])
        fields["news"] = news
        if !includeApps { fields["apps"] = [] }
        return try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    private func expect(_ code: FailureCode, secrets: [String] = [], file: StaticString = #filePath,
                        line: UInt = #line, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            assertRedacted(String(describing: error), secrets, file: file, line: line)
            assertRedacted(String(reflecting: error), secrets, file: file, line: line)
        }
    }

    private func assertRedacted(_ text: String, _ secrets: [String], file: StaticString = #filePath, line: UInt = #line) {
        for secret in secrets {
            XCTAssertFalse(text.contains(secret), "Private news or installed identity was included in a diagnostic", file: file, line: line)
        }
    }
}

private enum NewsFixtureError: Error { case transport, privateFailure(String), unexpectedMutation }

private struct NewsFixtureFence: ConfigurationGenerationFence {
    let device: DeviceID
    let generations: ContextGenerations

    func currentGenerations(for scope: Scope) async throws -> ContextGenerations {
        scope.deviceID == device ? generations : .init()
    }

    func withExclusiveMutation(scope: Scope, expected: ContextGenerations, operation: OperationIdentity,
                               deadline: MonotonicDeadline,
                               body: @escaping @Sendable () async throws -> CommitReceipt) async throws -> CommitReceipt {
        throw NewsFixtureError.unexpectedMutation
    }
}
