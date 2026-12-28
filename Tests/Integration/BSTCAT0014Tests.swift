@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0014Tests: XCTestCase {
    func testAdmittedHeaderDescriptionAndExactWebsiteSurviveReopen() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.add(first, payload: fixture.feed())
        try await first.store.close()

        let reopened = try await fixture.open()
        let context = try fixture.context(source: source.id)
        let before = try await reopened.catalog.revision(deadline: fixture.deadline)
        let detail = try await fixture.load(reopened, context)
        XCTAssertEqual(detail.metadata?.name.value, fixture.title)
        XCTAssertEqual(detail.metadata?.subtitle?.value, "Fixture subtitle")
        XCTAssertEqual(detail.header?.url.absoluteString, fixture.headerURL)
        XCTAssertEqual(detail.icon?.url.absoluteString, fixture.iconURL)
        let description = try XCTUnwrap(detail.descriptionText)
        XCTAssertEqual(String(description.characters), fixture.summary)
        XCTAssertTrue(description.runs.allSatisfy { $0.link == nil })
        let website = try await detail.websiteDestination(context: context, clock: fixture.clock) {
            try await fixture.load(reopened, $0)
        }
        let destination = try XCTUnwrap(website)
        XCTAssertEqual(destination.url.absoluteString, fixture.website)
        XCTAssertEqual(destination.origin, "https://web.example:8443")
        XCTAssertEqual(destination.presentation, .inApp)
        let outside = try await detail.websiteDestination(presentation: .systemBrowser, context: context,
            clock: fixture.clock) { try await fixture.load(reopened, $0) }
        XCTAssertEqual(outside?.url, destination.url)
        XCTAssertEqual(outside?.presentation, .systemBrowser)
        XCTAssertEqual(detail.revision, source.lastGood)
        let after = try await reopened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        for value in [String(describing: detail), String(reflecting: detail), String(reflecting: detail.metadata),
                      String(describing: destination), String(reflecting: destination)] {
            assertRedacted(value, [fixture.title, fixture.websiteSecret, fixture.artworkSecret, fixture.summary])
        }
        try await reopened.store.close()
    }

    func testPreviewOffersOnlyTheReviewedSourceAndLeavesStoreUnchanged() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let selected = ["example.G", "example.C", "example.Missing", "example.A"]
        let bytes = try fixture.feed(website: "http://web.example/about?choice=legacy#team", featured: selected)
        let (owner, addition) = try await fixture.preview(opened, payload: bytes)
        let context = addition.candidate.context
        let before = try await opened.catalog.revision(deadline: fixture.deadline)
        let detail = try await SourceDetailAndExternalLinks.preview(addition, context: context, owner: owner, clock: fixture.clock)
        XCTAssertEqual(detail.featuredApplications.map(\.key.originalBundleID.rawValue), ["example.G", "example.C", "example.A"])
        XCTAssertEqual(detail.applications.count, 7)
        XCTAssertNil(detail.trust)
        let website = try await detail.websiteDestination(context: context, clock: fixture.clock) {
            try await SourceDetailAndExternalLinks.preview(addition, context: $0, owner: owner, clock: fixture.clock)
        }
        XCTAssertEqual(website?.url.absoluteString, "http://web.example/about?choice=legacy#team")
        XCTAssertEqual(website?.origin, "http://web.example")
        let key = try XCTUnwrap(detail.applications.first?.key)
        await expect(.unavailable) {
            _ = try detail.detailQuery(for: key, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
                context: fixture.context(source: addition.sourceID, app: key), clock: fixture.clock)
        }
        let stored = try await opened.catalog.source(addition.sourceID, deadline: fixture.deadline)
        let after = try await opened.catalog.revision(deadline: fixture.deadline)
        XCTAssertNil(stored)
        XCTAssertEqual(after, before)
        try await opened.store.close()
    }

    func testMissingFieldsAndOlderSourceRowsKeepTheirFallbacks() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let modern = try await fixture.add(first, payload: fixture.feed(website: nil, featured: [], artwork: false))
        let legacy = try await fixture.add(first, payload: fixture.feed(website: nil, artwork: false),
            at: "https://old.example/feed", keepMetadata: false)
        try await first.store.close()
        let reopened = try await fixture.open()
        let context = try fixture.context(source: modern.id)
        let empty = try await fixture.load(reopened, context)
        XCTAssertNotNil(empty.metadata)
        XCTAssertEqual(empty.icon, empty.applications.first?.icon)
        XCTAssertEqual(empty.header, empty.icon)
        XCTAssertTrue(empty.featuredApplications.isEmpty)
        let website = try await empty.websiteDestination(context: context, clock: fixture.clock) { _ in
            XCTFail("An absent website does not request another read")
            throw SourceDetailFixtureError.unexpected
        }
        XCTAssertNil(website)
        let older = try await fixture.load(reopened, fixture.context(source: legacy.id))
        XCTAssertNil(older.metadata)
        XCTAssertNil(older.descriptionText)
        XCTAssertEqual(older.header, older.applications.first?.icon)
        XCTAssertEqual(older.featuredApplications.map(\.key), older.applications.prefix(5).map(\.key))
        try await reopened.store.close()
    }

    func testWebsiteChoiceRechecksTheExactPendingPreviewAfterRegistryChange() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let payload = try fixture.feed()
        let (owner, addition) = try await fixture.preview(opened, payload: payload)
        let context = addition.candidate.context
        let detail = try await SourceDetailAndExternalLinks.preview(addition, context: context, owner: owner, clock: fixture.clock)
        _ = try await fixture.add(opened, payload: payload, at: "https://another.example/feed")
        await expect(.staleGeneration, secrets: [fixture.websiteSecret]) {
            _ = try await detail.websiteDestination(context: context, clock: fixture.clock) {
                try await SourceDetailAndExternalLinks.preview(addition, context: $0, owner: owner, clock: fixture.clock)
            }
        }
        let saved = try await opened.catalog.source(addition.sourceID, deadline: fixture.deadline)
        XCTAssertNil(saved)
        try await opened.store.close()
    }

    func testUnsafeAndCredentialBearingWebsitesAreRejectedBeforeAdmission() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let before = try await opened.catalog.revision(deadline: fixture.deadline)
        let cases = ["file:///PRIVATE_WEBSITE_PATH", "custom:PRIVATE_WEBSITE_PATH", "https://PRIVATE_USER:PRIVATE_PASSWORD@web.example/",
                     "/PRIVATE_WEBSITE_PATH", "https://web.example/" + String(repeating: "x", count: 4_096)]
        for raw in cases {
            let payload = try fixture.feed(website: raw)
            await expect(.invalidInput, secrets: ["PRIVATE_USER", "PRIVATE_PASSWORD", "PRIVATE_WEBSITE_PATH", raw]) {
                _ = try await fixture.preview(opened, payload: payload)
            }
        }
        let after = try await opened.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        try await opened.store.close()
    }

    func testSelectedAppUsesTheExactSourceAndCommittedRevision() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(opened, payload: fixture.feed(featured: ["example.G"]))
        let other = try await fixture.add(opened, payload: fixture.feed(), at: "https://other.example/feed")
        let detail = try await fixture.load(opened, fixture.context(source: source.id))
        let first = try XCTUnwrap(detail.applications.first?.key)
        XCTAssertFalse(detail.featuredApplications.contains { $0.key == first })
        let wrong = SourceApplicationKey(sourceID: other.id, originalBundleID: first.originalBundleID)
        await expect(.unavailable) {
            _ = try detail.detailQuery(for: wrong, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
                context: fixture.context(source: other.id, app: wrong), clock: fixture.clock)
        }
        let action = try fixture.context(source: source.id, app: first)
        let query = try detail.detailQuery(for: first, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
            context: action, clock: fixture.clock)
        let selected = try await CatalogAppMetadata.load(query, clock: fixture.clock,
            readApplication: { try await opened.catalog.application($0, context: $1) },
            readReleases: { try await opened.catalog.releases($0) })
        XCTAssertEqual(selected?.application.key, first)
        XCTAssertEqual(selected?.query.catalogRevision, source.lastGood)
        XCTAssertEqual(selected?.compatibleReleases.count, 1)
        try await opened.store.close()
    }

    func testRefreshAndRemovalFencePriorWebsiteAndAppSelections() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let initial = try await fixture.add(opened, payload: fixture.feed())
        let context = try fixture.context(source: initial.id)
        let old = try await fixture.load(opened, context)
        let key = try XCTUnwrap(old.applications.first?.key)
        let action = try fixture.context(source: initial.id, app: key)
        let query = try old.detailQuery(for: key, operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"),
            context: action, clock: fixture.clock)
        let changed = "https://second.example/next"
        let feed = try fixture.feed(website: changed)
        let refreshed = try await fixture.refresh(initial, opened) { input in
            .feed(.init(data: feed, finalURL: input.input.url))
        }
        guard case .updated = refreshed.outcome else { return XCTFail("Expected committed refresh") }
        await expect(.staleGeneration) {
            _ = try await old.websiteDestination(context: context, clock: fixture.clock) { try await fixture.load(opened, $0) }
        }
        await expect(.staleGeneration) {
            _ = try await opened.catalog.releases(query)
        }
        let latest = try await fixture.load(opened, context)
        XCTAssertEqual(latest.metadata?.website?.absoluteString, changed)
        XCTAssertEqual(old.metadata?.website?.absoluteString, fixture.website)
        let currentValue = try await opened.catalog.source(initial.id, deadline: fixture.deadline)
        let current = try XCTUnwrap(currentValue)
        _ = try await opened.catalog.remove(current.id, context: context, expectedSourceRevision: current.revision,
            expected: opened.catalog.revision(deadline: fixture.deadline), batchID: UUID())
        await expect(.unavailable) {
            _ = try await latest.websiteDestination(context: context, clock: fixture.clock) { try await fixture.load(opened, $0) }
        }
        let tombstone = try await opened.catalog.source(initial.id, deadline: fixture.deadline)
        XCTAssertEqual(tombstone?.tombstoned, true)
        XCTAssertNil(tombstone?.metadata)
        try await opened.store.close()
    }

    func testRejectedRefreshAndInjectedWriteFailurePreserveLastGoodDetails() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let source = try await fixture.add(first, payload: fixture.feed())
        let rejected = try fixture.feed(website: "file:///PRIVATE_WEBSITE_PATH")
        let rejectedResult = try await fixture.refresh(source, first) { query in
            .feed(.init(data: rejected, finalURL: query.input.url))
        }
        guard case .failed(let reason, let retained) = rejectedResult.outcome else {
            return XCTFail("Expected rejected replacement")
        }
        XCTAssertEqual(reason.code, .invalidInput)
        XCTAssertEqual(retained, source.lastGood)
        let priorValue = try await first.catalog.source(source.id, deadline: fixture.deadline)
        let prior = try XCTUnwrap(priorValue)
        XCTAssertEqual(prior.metadata, source.metadata)
        let matching = try await fixture.refresh(prior, first) { input in
            XCTAssertEqual(input.validators, try fixture.validators())
            return .notModified(finalURL: input.input.url)
        }
        guard case .unchanged(let lastGood) = matching.outcome else { return XCTFail("Expected matched 304") }
        XCTAssertEqual(lastGood, source.lastGood)
        let currentValue = try await first.catalog.source(source.id, deadline: fixture.deadline)
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.metadata, source.metadata)
        try await first.store.close()
        let faulted = try await fixture.open(fault: .failAfterFirstMutation)
        let expected = try await faulted.catalog.revision(deadline: fixture.deadline)
        let replacement = try fixture.feed(website: "https://web.example/replacement")
        let failed = try await fixture.refresh(current, faulted) { input in
            .feed(.init(data: replacement, finalURL: input.input.url))
        }
        guard case .failed(let failure, let lastGood) = failed.outcome else {
            return XCTFail("Expected injected commit failure")
        }
        XCTAssertEqual(failure.code, .persistenceFailure)
        XCTAssertEqual(lastGood, source.lastGood)
        let stillCurrent = try await faulted.catalog.source(source.id, deadline: fixture.deadline)
        let retainedRevision = try await faulted.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(stillCurrent, current)
        XCTAssertEqual(retainedRevision, expected)
        try await faulted.store.close()
    }

    func testScopeGenerationAndReadbackMembershipAreCheckedIndependently() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(opened, payload: fixture.feed())
        let context = try fixture.context(source: source.id)
        let detail = try await fixture.load(opened, context)
        let stale = try fixture.context(source: source.id, generation: .init(rawValue: 9))
        let foreign = try fixture.context(source: source.id, installation: InstallationID(UUID()))
        let appScope = try fixture.context(source: source.id, app: XCTUnwrap(detail.applications.first?.key))
        for invalid in [stale, foreign, appScope] {
            await expect(.staleGeneration) { _ = try await fixture.load(opened, invalid) }
            await expect(.staleGeneration) {
                _ = try await detail.websiteDestination(context: invalid, clock: fixture.clock) { _ in
                    XCTFail("An invalid selection cannot reload a website")
                    return detail
                }
            }
        }
        await expect(.integrityFailure) {
            _ = try await SourceDetailAndExternalLinks.load(context, clock: fixture.clock) { _ in
                (source, Array(detail.applications.dropFirst()))
            }
        }
        await expect(.staleGeneration) {
            let anotherAttempt = try fixture.context(source: source.id)
            _ = try await detail.websiteDestination(context: anotherAttempt, clock: fixture.clock) { _ in detail }
        }
        try await opened.store.close()
    }

    func testCancellationAndDeadlinePreventDetailReadAndWebsiteHandoff() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(opened, payload: fixture.feed())
        let context = try fixture.context(source: source.id)
        let expired = try fixture.context(source: source.id, deadline: MonotonicDeadline(instant: fixture.clock.now()))
        await expect(.deadlineExceeded) {
            _ = try await SourceDetailAndExternalLinks.load(expired, clock: fixture.clock) { _ in
                XCTFail("An expired detail request must not read")
                throw SourceDetailFixtureError.unexpected
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SourceDetailAndExternalLinks.load(context, clock: fixture.clock) { _ in
                XCTFail("A cancelled detail request must not read")
                throw SourceDetailFixtureError.unexpected
            }
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        let detail = try await fixture.load(opened, context)
        let duringReload = Task {
            try await detail.websiteDestination(context: context, clock: fixture.clock) { action in
                let refreshed = try await fixture.load(opened, action)
                withUnsafeCurrentTask { $0?.cancel() }
                return refreshed
            }
        }
        await expect(.cancelled) { _ = try await duringReload.value }
        try await opened.store.close()
    }

    func testReadErrorsRedactPrivateSourceAndWebsiteInformation() async throws {
        let fixture = try SourceDetailFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let source = try await fixture.add(opened, payload: fixture.feed())
        let context = try fixture.context(source: source.id)
        let detail = try await fixture.load(opened, context)
        let secrets = [fixture.title, fixture.websiteSecret, fixture.artworkSecret, source.id.rawValue.uuidString]
        let error = SourceDetailFixtureError.privatePayload(secrets.joined(separator: " "))
        await expect(.persistenceFailure, secrets: secrets) {
            _ = try await SourceDetailAndExternalLinks.load(context, clock: fixture.clock) { _ in throw error }
        }
        await expect(.persistenceFailure, secrets: secrets) {
            _ = try await detail.websiteDestination(context: context, clock: fixture.clock) { _ in throw error }
        }
        try await opened.store.close()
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
            XCTAssertFalse(text.contains(secret), "Private detail was included in a diagnostic", file: file, line: line)
        }
    }
}

struct SourceDetailFixture: Sendable {
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let root: URL
    let clock: any MonotonicClock = SourceDetailClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))
    let title = "PRIVATE_CATALOG_TITLE"
    let summary = "Literal [rich text](https://unselected.example) <strong>is inert</strong>"
    let websiteSecret = "PRIVATE_SITE_QUERY"
    let artworkSecret = "PRIVATE_ARTWORK_PATH"
    var website: String { "https://web.example:8443/docs?article=\(websiteSecret)#details" }
    var headerURL: String { "https://assets.example/\(artworkSecret)/header.png" }
    var iconURL: String { "https://assets.example/\(artworkSecret)/icon.png" }

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0014-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
    }

    struct Opened: Sendable {
        let store: PrivateStore
        let catalog: CatalogRepository
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open(fault: PrivateStoreFault = .none, generations: (any ConfigurationGenerationFence)? = nil) async throws -> Opened {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation,
            clock: clock, fault: fault)
        guard case .ready = try await store.open(schema) else { throw SourceDetailFixtureError.unexpected }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: SourceDetailFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return .init(store: store, catalog: try CatalogRepository(store: store, schema: schema,
            installationID: installation, artifacts: artifacts, clock: clock, generations: generations))
    }

    func context(source: SourceID? = nil, app: SourceApplicationKey? = nil,
                 generation: SourceGeneration = .init(rawValue: 1), installation: InstallationID? = nil,
                 deadline: MonotonicDeadline? = nil, device: DeviceID? = nil,
                 generations: ContextGenerations = .init()) throws -> CatalogRequestContext {
        let scope = try Scope(installationID: installation ?? self.installation, deviceID: device, appID: app.map(ApplicationScopeID.catalog),
                              sourceID: source)
        return .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope, generations: generations, sourceGeneration: generation, deadline: deadline ?? self.deadline)
    }

    func feed(website: String? = "https://web.example:8443/docs?article=PRIVATE_SITE_QUERY#details",
              featured: [String]? = nil, artwork: Bool = true) throws -> Data {
        let apps: [[String: Any]] = ["A", "B", "C", "D", "E", "F", "G"].map { name in
            ["name": name, "bundleIdentifier": "example.\(name)", "developerName": "Fixture",
             "localizedDescription": "Fixture application", "iconURL": "https://assets.example/\(name).png",
             "versions": [["version": "1.0", "date": "2025-01-03", "size": 20,
                           "downloadURL": "https://assets.example/\(name).ipa"]]]
        }
        var body: [String: Any] = ["name": title, "subtitle": "Fixture subtitle", "description": summary, "apps": apps]
        if let website { body["website"] = website }
        if let featured { body["featuredApps"] = featured }
        if artwork {
            body["headerURL"] = headerURL
            body["iconURL"] = iconURL
        }
        return try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    }

    func validators() throws -> CatalogHTTPValidators { try .init(entityTag: "\"detail-fixture\"") }

    func preview(_ opened: Opened, payload: Data, at url: String = "https://source.example/feed",
                 keepMetadata: Bool = true) async throws -> (SourceAddValidation, ValidatedSourceAddition) {
        let context = try context()
        let input = try SourceInput(url: XCTUnwrap(URL(string: url)), context: context)
        let policy = try FetchPolicy(context: context, expectedRevision: 0)
        let validators = try validators()
        let owner = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await opened.catalog.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in .init(data: payload, finalURL: input.url, validators: validators) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                let initial = keepMetadata ? corpus : try CatalogCorpus(revision: corpus.revision, schemaDigest: corpus.schemaDigest,
                    applications: corpus.applications, releases: corpus.releases, validators: corpus.validators)
                return try await opened.catalog.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: initial)
            })
        return (owner, try await owner.preview(input, policy: policy))
    }

    func add(_ opened: Opened, payload: Data, at url: String = "https://source.example/feed",
             keepMetadata: Bool = true) async throws -> CatalogSourceRecord {
        let (owner, addition) = try await preview(opened, payload: payload, at: url, keepMetadata: keepMetadata)
        let candidate = addition.candidate
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: candidate,
            trustChoice: .metadataOnly, context: candidate.context, expiresAt: deadline)
        let result = try await owner.add(addition, consent: consent, batchID: UUID())
        let source = try await opened.catalog.source(XCTUnwrap(result.admittedSourceID), deadline: deadline)
        return try XCTUnwrap(source)
    }

    func load(_ opened: Opened, _ context: CatalogRequestContext) async throws -> SourceDetailAndExternalLinks {
        try await SourceDetailAndExternalLinks.load(context, clock: clock) { try await opened.catalog.sourceDetails($0) }
    }

    func refresh(_ source: CatalogSourceRecord, _ opened: Opened,
                 fetch: @escaping SourceRefreshAndPerSourceErrors.Fetch) async throws -> SourceRefreshResult {
        let results = try await refresh([source], opened, fetch: fetch)
        return try XCTUnwrap(results.first)
    }

    func refresh(_ sources: [CatalogSourceRecord], _ opened: Opened,
                 fetch: @escaping SourceRefreshAndPerSourceErrors.Fetch) async throws -> [SourceRefreshResult] {
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let revision = ConfigurationRevision(rawValue: 1)
        func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
            try .init(id: .init(scope: scope.identity, schemaVersion: SettingSchema.v1Version, revision: revision),
                      scope: scope, settings: [])
        }
        let schema = try M09Settings.configurationSchema()
        var requests: [SourceRefreshRequest] = []
        for source in sources {
            let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: source.id))
            let config = try SourceDetailConfiguration(snapshots: [globalScope: snapshot(globalScope), sourceScope: snapshot(sourceScope)],
                schema: schema)
            let global = try await M09Settings.loadGlobalConfiguration(from: config, expectedScope: globalScope, expectedRevision: revision)
            let scoped = try await M09Settings.loadSourceOverrides(from: config, expectedScope: sourceScope, expectedRevision: revision)
            let policy = try FetchPolicy(context: context(source: source.id, generation: source.generation), expectedRevision: source.revision)
            requests.append(try SourceRefreshRequest(policy: policy, configuration: .init(global: global, source: scoped)))
        }
        let owner = SourceRefreshAndPerSourceErrors(installation: installation, clock: clock,
            observe: { try await opened.catalog.refreshBaseline($0) }, fetch: fetch,
            merge: { try await opened.catalog.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await opened.catalog.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await opened.catalog.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        return try await owner.refresh(requests)
    }
}

private struct SourceDetailClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private struct SourceDetailFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw SourceDetailFixtureError.unexpected
    }
}

private enum SourceDetailFixtureError: Error { case unexpected, privatePayload(String) }

private struct SourceDetailConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let value = snapshots[scope], schema.validateSnapshot(value).isEmpty else {
            throw SourceDetailFixtureError.unexpected
        }
        return value
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan {
        throw SourceDetailFixtureError.unexpected
    }

    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw SourceDetailFixtureError.unexpected }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan {
        throw SourceDetailFixtureError.unexpected
    }
}
