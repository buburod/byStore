@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0013Tests: XCTestCase {
    func testOrderedFeaturedReferencesAreSourceLocalAndSurviveReopen() async throws {
        let fixture = try FeaturedFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let input = try fixture.feed(featured: ["example.Bravo", "example.Missing", "example.Alfa", "example.Bravo"])
        let expected = ["example.Bravo", "example.Alfa"]
        let (source, decoded) = try await fixture.add(first, payload: input)
        XCTAssertEqual(decoded.featuredApps?.map(\.rawValue), expected)
        XCTAssertEqual(source.featuredApps?.map(\.rawValue), expected)
        try await first.store.close()

        let reopened = try await fixture.open()
        let restored = try await reopened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertEqual(restored?.featuredApps?.map(\.rawValue), expected)
        XCTAssertEqual(restored?.lastGood, source.lastGood)
        try await reopened.store.close()
    }

    func testOmittedAndExplicitEmptySelectionsStayDistinctAcrossReopen() async throws {
        let fixture = try FeaturedFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let (omitted, _) = try await fixture.add(first, payload: fixture.feed())
        let (empty, _) = try await fixture.add(first, payload: fixture.feed(featured: []), url: "https://empty.example/feed")
        try await first.store.close()

        let reopened = try await fixture.open()
        let omittedRead = try await reopened.catalog.source(omitted.id, deadline: fixture.deadline)
        let emptyRead = try await reopened.catalog.source(empty.id, deadline: fixture.deadline)
        XCTAssertNil(omittedRead?.featuredApps)
        XCTAssertEqual(emptyRead?.featuredApps, [])
        let context = try fixture.context(Scope(installationID: fixture.installation))
        let inputs = try await [fixture.projected(omitted, in: reopened, under: context),
                                fixture.projected(empty, in: reopened, under: context)]
        let result = try fixture.project(inputs, context: context)
        let omittedSection = try XCTUnwrap(result.featured.first(where: { $0.sourceID == omitted.id }))
        let emptySection = try XCTUnwrap(result.featured.first(where: { $0.sourceID == empty.id }))
        XCTAssertNil(omittedSection.publisherSelection)
        XCTAssertEqual(emptySection.publisherSelection, [])
        XCTAssertEqual(omittedSection.applications, omitted.applications)
        XCTAssertEqual(emptySection.applications, empty.applications)
        try await reopened.store.close()
    }

    func testRefreshUpdatesFeaturedWithTheCorpusAndPreservesItOnFailureAndMatching304() async throws {
        let fixture = try FeaturedFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let (original, _) = try await fixture.add(first, payload: fixture.feed(featured: ["example.Charlie"]))
        let payload = try fixture.feed(featured: ["example.Bravo", "example.Alfa"], version: "2.0.0")
        let updated = try await fixture.refresh(original, in: first) { query in
            .feed(.init(data: payload, finalURL: query.input.url, validators: try fixture.validators()))
        }
        guard case .updated = updated.outcome else { return XCTFail("Expected a complete replacement") }
        let currentValue = try await first.catalog.source(original.id, deadline: fixture.deadline)
        let current = try XCTUnwrap(currentValue)
        XCTAssertEqual(current.featuredApps?.map(\.rawValue), ["example.Bravo", "example.Alfa"])

        let failed = try await fixture.refresh(current, in: first) { query in
            .feed(.init(data: Data("{\"featuredApps\":[false],\"apps\":[],\"name\":\"Fixture\"}".utf8), finalURL: query.input.url))
        }
        guard case .failed(let failure, let retained) = failed.outcome else {
            return XCTFail("Malformed featured entries must fail the candidate")
        }
        XCTAssertEqual(failure.code, .invalidInput)
        XCTAssertEqual(retained, current.lastGood)
        let staleValue = try await first.catalog.source(current.id, deadline: fixture.deadline)
        let stale = try XCTUnwrap(staleValue)
        XCTAssertEqual(stale.featuredApps, current.featuredApps)
        XCTAssertEqual(stale.lastGood, current.lastGood)

        let matching = try await fixture.refresh(stale, in: first) { query in
            XCTAssertEqual(query.validators, try fixture.validators())
            return .notModified(finalURL: query.input.url)
        }
        guard case .unchanged(let lastGood) = matching.outcome else { return XCTFail("Expected validated 304") }
        XCTAssertEqual(lastGood, current.lastGood)
        try await first.store.close()

        let reopened = try await fixture.open()
        let retainedValue = try await reopened.catalog.source(current.id, deadline: fixture.deadline)
        let source = try XCTUnwrap(retainedValue)
        XCTAssertEqual(source.featuredApps, current.featuredApps)
        XCTAssertEqual(source.lastGood, current.lastGood)
        XCTAssertNil(source.lastFailure)
        let context = try fixture.context(Scope(installationID: fixture.installation, sourceID: source.id))
        _ = try await reopened.catalog.remove(source.id, context: context, expectedSourceRevision: source.revision,
            expected: reopened.catalog.revision(deadline: fixture.deadline), batchID: UUID())
        let removed = try await reopened.catalog.source(source.id, deadline: fixture.deadline)
        XCTAssertEqual(removed?.tombstoned, true)
        XCTAssertNil(removed?.featuredApps)
        XCTAssertEqual(removed?.lastGood, current.lastGood)
        try await reopened.store.close()
    }

    func testFeaturedUsesPublisherOrderWithinUninstalledTierAndLimitsEachSource() throws {
        let fixture = try FeaturedProjectionFixture()
        let available = try fixture.source(2, names: ["A", "B", "C", "D", "E", "F", "G"],
            featured: ["G", "D", "C", "A"], installed: ["A", "G"])
        let installed = try fixture.source(1, names: ["A", "B", "C"], featured: ["C", "A"], installed: ["A", "B", "C"])
        let blocked = try fixture.source(3, names: ["A"], featured: ["A"], trust: .blocked)
        let first = try fixture.project([blocked.value, installed.value, available.value])
        let reversed = try fixture.project([available.value, installed.value, blocked.value])
        XCTAssertEqual(first.featured, reversed.featured)
        XCTAssertEqual(first.featured.map(\.sourceID), [available.id, installed.id])
        let section = try XCTUnwrap(first.featured.first)
        XCTAssertEqual(section.applications.map(\.originalBundleID.rawValue),
                       ["example.D", "example.C", "example.B", "example.E", "example.F"])
        XCTAssertEqual(section.publisherSelection?.map(\.originalBundleID.rawValue),
                       ["example.G", "example.D", "example.C", "example.A"])
        XCTAssertEqual(first.featured.last?.applications.map(\.originalBundleID.rawValue),
                       ["example.C", "example.A", "example.B"])
        XCTAssertFalse(first.recentlyUpdated.contains { $0.sourceID == blocked.id })
        XCTAssertEqual(first.recentlyUpdated, reversed.recentlyUpdated)
    }

    func testRecentLimitAndTieOrderingUseCompatibleReleaseObservations() throws {
        let fixture = try FeaturedProjectionFixture()
        let names = (0...10).map { String(format: "App%02d", $0) }
        let dates = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.element, Double($0.offset + 10)) })
        let first = try fixture.source(1, names: names, dates: dates)
        let second = try fixture.source(2, names: ["App10", "Undated"], dates: ["App10": 20])
        let result = try fixture.project([second.value, first.value])
        let expected = [first.keys["App10"], second.keys["App10"]] + stride(from: 9, through: 2, by: -1).map {
            first.keys[String(format: "App%02d", $0)]
        }
        XCTAssertEqual(result.recentlyUpdated, try expected.map { try XCTUnwrap($0) })
        XCTAssertEqual(result.recentlyUpdated.count, 10)
        XCTAssertEqual(try fixture.project([first.value, second.value]).recentlyUpdated, result.recentlyUpdated)
    }

    func testCategoryRepresentativesRetainExactIdentityAndOtherComesLast() throws {
        let fixture = try FeaturedProjectionFixture()
        let first = try fixture.source(1, names: ["Z", "C", "A", "B"],
            categories: ["Z":"games", "C":"developer", "A":"games"])
        let second = try fixture.source(2, names: ["A", "Q", "Z"],
            categories: ["A":"games", "Q":"photo-video", "Z":"unrecognized-category"], trust: .metadataOnly)
        let result = try fixture.project([second.value, first.value])
        XCTAssertEqual(result.categories.map(\.category), [.developer, .games, .photoVideo, .other])
        XCTAssertEqual(result.categories.map(\.representative),
                       try [first.keys["C"], first.keys["A"], second.keys["Q"], first.keys["B"]].map { try XCTUnwrap($0) })
        XCTAssertEqual(try fixture.project([first.value, second.value]).categories, result.categories)
    }

    func testMissingDisplayMemberCannotResolveToTheSameBundleInAnotherSource() throws {
        let fixture = try FeaturedProjectionFixture()
        let first = try fixture.source(1, names: ["A", "B", "C"], featured: ["B", "C"], missingDisplay: ["B"])
        let second = try fixture.source(2, names: ["B"], featured: ["B"])
        let result = try fixture.project([first.value, second.value])
        let section = try XCTUnwrap(result.featured.first(where: { $0.sourceID == first.id }))
        XCTAssertEqual(section.publisherSelection, [try XCTUnwrap(first.keys["C"])])
        XCTAssertTrue(section.applications.allSatisfy { $0.sourceID == first.id })
        let missing = try XCTUnwrap(first.keys["B"])
        let context = try fixture.action(for: missing)
        assertFailure(.unavailable, try result.detailQuery(for: missing, context: context, clock: fixture.clock))
        let live = try XCTUnwrap(second.keys["B"])
        let liveAction = try fixture.action(for: live)
        let query = try result.detailQuery(for: live, context: liveAction, clock: fixture.clock)
        XCTAssertEqual(query.sourceApplication, live)
        XCTAssertEqual(query.context, liveAction)
    }

    func testDetailQueryReusesOwnerReadsAndFencesRevisionAndCrossSourceActions() async throws {
        let fixture = try FeaturedFixture()
        defer { fixture.cleanup() }
        let opened = try await fixture.open()
        let (first, _) = try await fixture.add(opened, payload: fixture.feed(featured: ["example.Alfa"]))
        let (second, _) = try await fixture.add(opened, payload: fixture.feed(featured: ["example.Alfa"]), url: "https://sibling.example/catalog")
        let context = try fixture.context(Scope(installationID: fixture.installation))
        let inputs = try await [fixture.projected(first, in: opened, under: context),
                                fixture.projected(second, in: opened, under: context)]
        let view = try fixture.project(inputs, context: context)
        let firstApp = try XCTUnwrap(first.applications.first)
        let sameBundle = try XCTUnwrap(second.applications.first)
        XCTAssertEqual(firstApp.originalBundleID, sameBundle.originalBundleID)
        let wrong = try fixture.action(for: sameBundle, generation: second.generation)
        assertFailure(.staleGeneration, try view.detailQuery(for: firstApp, context: wrong, clock: fixture.clock))

        let action = try fixture.action(for: firstApp, generation: first.generation)
        XCTAssertNotEqual(context.operation, action.operation)
        let query = try view.detailQuery(for: firstApp, context: action, clock: fixture.clock)
        let details = try await fixture.metadata(query, in: opened)
        XCTAssertEqual(details?.application.key, firstApp)
        let release = try XCTUnwrap(details?.compatibleReleases.first)
        XCTAssertEqual(release.key.sourceApplication, firstApp)
        XCTAssertEqual(release.catalogRevision, first.lastGood)

        let update = try fixture.feed(featured: ["example.Bravo"], version: "2.0.0")
        let refreshed = try await fixture.refresh(first, in: opened) { request in
            .feed(.init(data: update, finalURL: request.input.url))
        }
        guard case .updated = refreshed.outcome else { return XCTFail("Expected an independently applied catalog update") }
        do {
            _ = try await fixture.metadata(query, in: opened)
            XCTFail("An earlier featured card must not read another corpus")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .staleGeneration)
        }
        try await opened.store.close()
    }

    func testExpiredCancelledAndForeignInputsProduceRedactedFailures() async throws {
        let fixture = try FeaturedProjectionFixture()
        let source = try fixture.source(1, names: ["PrivateTitle"], dates: ["PrivateTitle": 12])
        let view = try fixture.project([source.value])
        let key = try XCTUnwrap(source.keys["PrivateTitle"])
        let foreign = try fixture.action(for: key, installation: .init(UUID()))
        assertFailure(.staleGeneration, try view.detailQuery(for: key, context: foreign, clock: fixture.clock))
        let stale = try fixture.action(for: key, generation: .init(rawValue: 9))
        assertFailure(.staleGeneration, try view.detailQuery(for: key, context: stale, clock: fixture.clock))
        let expired = try fixture.action(for: key, deadline: .init(instant: fixture.clock.now()))
        assertFailure(.deadlineExceeded, try view.detailQuery(for: key, context: expired, clock: fixture.clock))
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try fixture.project([source.value])
        }
        do {
            _ = try await stopped.value
            XCTFail("Cancelled work returned a projection")
        } catch {
            XCTAssertEqual((error as? Failure)?.code, .cancelled)
            XCTAssertFalse(String(reflecting: error).contains(key.sourceID.rawValue.uuidString))
        }
        let texts = [String(describing: view), String(reflecting: view), String(reflecting: view.featured)]
        for text in texts {
            XCTAssertFalse(text.contains("PrivateTitle"))
            XCTAssertFalse(text.contains(key.sourceID.rawValue.uuidString))
            XCTAssertFalse(text.contains("private-fixture"))
        }
        assertFailure(.integrityFailure, try fixture.project([source.value, source.value]))
    }

    func testSourceScopedProjectionCannotIncludeAnotherSourcesCatalog() throws {
        let fixture = try FeaturedProjectionFixture()
        let current = try fixture.source(1, names: ["A", "B"], featured: ["B"])
        let foreign = try fixture.source(2, names: ["B"])
        let scope = try Scope(installationID: fixture.installation, sourceID: current.id)
        let scoped = CatalogRequestContext(operation: fixture.operation, scope: scope, generations: .init(),
            sourceGeneration: .init(rawValue: 3), deadline: fixture.deadline)
        let os = try CatalogOSVersion("15.0")
        let locale = Locale(identifier: "en-US")
        let accepted = try FeaturedAndRecentlyUpdated.project([current.value], context: scoped, operatingSystem: os,
            platform: .init("ios"), locale: locale, clock: fixture.clock)
        XCTAssertEqual(accepted.featured.map(\.sourceID), [current.id])
        assertFailure(.staleGeneration, try FeaturedAndRecentlyUpdated.project([current.value, foreign.value],
            context: scoped, operatingSystem: os, platform: .init("ios"), locale: locale, clock: fixture.clock))
    }

    func testFailedCorpusSavePreservesFeaturedMembershipAndRevision() async throws {
        let fixture = try FeaturedFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let (source, _) = try await fixture.add(first, payload: fixture.feed(featured: ["example.Charlie"]))
        try await first.store.close()

        let faulted = try await fixture.open(fault: .failAfterFirstMutation)
        let expected = try await faulted.catalog.revision(deadline: fixture.deadline)
        let payload = try fixture.feed(featured: ["example.Alfa"], version: "2.0.0")
        let result = try await fixture.refresh(source, in: faulted) { query in
            .feed(.init(data: payload, finalURL: query.input.url))
        }
        guard case .failed(let failure, let retained) = result.outcome else { return XCTFail("Expected M17 rollback") }
        XCTAssertEqual(failure.code, .persistenceFailure)
        XCTAssertEqual(retained, source.lastGood)
        let after = try await faulted.catalog.source(source.id, deadline: fixture.deadline)
        let observed = try await faulted.catalog.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, source)
        XCTAssertEqual(observed, expected)
        try await faulted.store.close()
    }

    private func assertFailure<T>(_ code: FailureCode, _ action: @autoclosure () throws -> T,
                                  file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) {
            XCTAssertEqual(($0 as? Failure)?.code, code, file: file, line: line)
        }
    }
}

private struct FeaturedFixture: Sendable {
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let root: URL
    let clock = FeaturedClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))

    private let appNames = ["Alfa", "Bravo", "Charlie"]

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0013-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
    }

    struct Opened {
        let store: PrivateStore
        let catalog: CatalogRepository
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open(fault: PrivateStoreFault = .none) async throws -> Opened {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation,
            clock: clock, fault: fault)
        guard case .ready = try await store.open(schema) else { throw FeaturedFixtureError.unavailable }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: FeaturedFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return .init(store: store, catalog: try CatalogRepository(store: store, schema: schema,
            installationID: installation, artifacts: artifacts, clock: clock))
    }

    func context(_ scope: Scope, generation: SourceGeneration = .init(rawValue: 1),
                 deadline: MonotonicDeadline? = nil, operation: OperationIdentity? = nil) -> CatalogRequestContext {
        .init(operation: operation ?? .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope, generations: .init(), sourceGeneration: generation, deadline: deadline ?? self.deadline)
    }

    func feed(featured: [String]? = nil, version: String = "1.0.0") throws -> Data {
        let apps: [[String: Any]] = appNames.map { name in
            ["name": name, "bundleIdentifier": "example.\(name)", "developerName": "Fixture",
             "localizedDescription": "Synthetic source entry", "iconURL": "https://assets.example/icon.png",
             "versions": [["version": version, "date": "2025-01-03", "size": 20,
                           "downloadURL": "https://assets.example/\(name).ipa"]]]
        }
        var body: [String: Any] = ["name": "Private Featured Feed", "apps": apps]
        if let featured { body["featuredApps"] = featured }
        return try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    }

    func add(_ opened: Opened, payload: Data, url: String = "https://first.example/private-featured") async throws
        -> (CatalogSourceRecord, DecodedCatalogSource) {
        let ctx = try context(Scope(installationID: installation))
        let input = try SourceInput(url: XCTUnwrap(URL(string: url)), context: ctx)
        let options = try FetchPolicy(context: ctx, expectedRevision: 0)
        let wire = try LegacyAndModernSourceFormats.decode(payload, input: input, policy: options, clock: clock)
        let validators = try CatalogHTTPValidators(entityTag: "\"private-featured-validator\"")
        let workflow = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await opened.catalog.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in .init(data: payload, finalURL: input.url, validators: validators) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await opened.catalog.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let addition = try await workflow.preview(input, policy: options)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: addition.candidate,
            trustChoice: .metadataAndReleaseSelection, context: ctx, expiresAt: deadline)
        let result = try await workflow.add(addition, consent: consent, batchID: UUID())
        let source = try await opened.catalog.source(XCTUnwrap(result.admittedSourceID), deadline: deadline)
        return (try XCTUnwrap(source), wire)
    }

    func action(for key: SourceApplicationKey, generation: SourceGeneration) throws -> CatalogRequestContext {
        let scope = try Scope(installationID: installation, appID: .catalog(key), sourceID: key.sourceID)
        return context(scope, generation: generation)
    }

    func validators() throws -> CatalogHTTPValidators {
        try .init(entityTag: "\"private-featured-validator\"")
    }

    func projected(_ source: CatalogSourceRecord, in opened: Opened, under root: CatalogRequestContext) async throws
        -> FeaturedAndRecentlyUpdated.Source {
        let scope = try Scope(installationID: installation, sourceID: source.id)
        let current = context(scope, generation: source.generation, operation: root.operation)
        var apps: [SourceApplication] = []
        var releases: [SourceApplicationKey: ReleaseDescriptor] = [:]
        for key in source.applications {
            let item = try await opened.catalog.application(key, context: current)
            apps.append(try XCTUnwrap(item))
            let query = try ReleaseQuery(sourceApplication: key, targetOS: CatalogOSVersion("15.0"), platform: .init("ios"),
                catalogRevision: XCTUnwrap(source.lastGood), context: action(for: key, generation: source.generation))
            releases[key] = try await opened.catalog.releases(query).first
        }
        return try .init(record: source, context: current, applications: apps, latestSupported: releases, installed: [])
    }

    func project(_ sources: [FeaturedAndRecentlyUpdated.Source], context: CatalogRequestContext) throws -> FeaturedAndRecentlyUpdated {
        try FeaturedAndRecentlyUpdated.project(sources, context: context, operatingSystem: CatalogOSVersion("15.0"),
            platform: .init("ios"), locale: Locale(identifier: "en-US"), clock: clock)
    }

    func metadata(_ query: ReleaseQuery, in opened: Opened) async throws -> CatalogAppMetadata? {
        try await CatalogAppMetadata.load(query, clock: clock,
            readApplication: { try await opened.catalog.application($0, context: $1) },
            readReleases: { try await opened.catalog.releases($0) })
    }

    func refresh(_ source: CatalogSourceRecord, in opened: Opened,
                 fetch: @escaping SourceRefreshAndPerSourceErrors.Fetch) async throws -> SourceRefreshResult {
        let globalScope = try SettingScope(identity: Scope(installationID: installation))
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: source.id))
        let revision = ConfigurationRevision(rawValue: 1)
        let global = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: globalScope, settings: [])
        let scoped = try ConfigSnapshot(id: .init(scope: sourceScope.identity, schemaVersion: SettingSchema.v1Version,
            revision: revision), scope: sourceScope, settings: [])
        let config = try FeaturedConfiguration(snapshots: [globalScope: global, sourceScope: scoped],
            schema: M09Settings.configurationSchema())
        let owner = try await M09Settings.loadGlobalConfiguration(from: config, expectedScope: globalScope, expectedRevision: revision)
        let override = try await M09Settings.loadSourceOverrides(from: config, expectedScope: sourceScope, expectedRevision: revision)
        let policy = try FetchPolicy(context: context(sourceScope.identity, generation: source.generation),
            expectedRevision: source.revision)
        let input = try SourceRefreshRequest(policy: policy, configuration: .init(global: owner, source: override))
        let refreshes = SourceRefreshAndPerSourceErrors(installation: installation, clock: clock,
            observe: { try await opened.catalog.refreshBaseline($0) }, fetch: fetch,
            merge: { try await opened.catalog.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await opened.catalog.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await opened.catalog.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
        let results = try await refreshes.refresh([input])
        return try XCTUnwrap(results.first)
    }
}

private struct FeaturedClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private struct FeaturedFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw FeaturedFixtureError.unavailable
    }
}

private enum FeaturedFixtureError: Error { case unavailable }

private struct FeaturedProjectionFixture {
    let installation = InstallationID(uuid(0, 1))
    let operation = OperationIdentity(operationID: .init(uuid(0, 2)), attemptID: .init(uuid(0, 3)))
    let clock = FeaturedClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let digest: ByStoreDomain.SHA256Digest
    let context: CatalogRequestContext

    init() throws {
        digest = try .init(bytes: Data(repeating: 7, count: 32))
        context = try CatalogRequestContext(operation: operation, scope: Scope(installationID: installation),
            generations: .init(), sourceGeneration: .init(rawValue: 0), deadline: deadline)
    }

    struct Rows {
        let id: SourceID
        let value: FeaturedAndRecentlyUpdated.Source
        let keys: [String: SourceApplicationKey]
    }

    func source(
        _ number: UInt8, names: [String], featured: [String]? = nil, installed: [String] = [],
        dates: [String: TimeInterval] = [:], categories: [String: String] = [:], missingDisplay: Set<String> = [],
        trust: SourceTrustChoice = .metadataAndReleaseSelection
    ) throws -> Rows {
        let id = SourceID(Self.uuid(number, 0))
        let profile = CatalogRevision(sourceID: id, revision: 1, sourceGeneration: .init(rawValue: 3), corpusDigest: digest)
        let requested = try XCTUnwrap(URL(string: "https://source.example/private-fixture-\(number)"))
        let identity = try SourceURLIdentity(normalizing: requested)
        var keys: [String: SourceApplicationKey] = [:]
        var applications: [SourceApplication] = []
        var releases: [SourceApplicationKey: ReleaseDescriptor] = [:]
        for (index, name) in names.enumerated() {
            let appID = SourceAppID(Self.uuid(number, UInt8(index + 1)))
            let key = SourceApplicationKey(sourceID: id, originalBundleID: .init("example.\(name)"))
            keys[name] = key
            applications.append(try .init(id: appID, key: key, revision: profile, name: .init(name),
                category: categories[name].map { try CatalogText($0) }))
            if let date = dates[name] {
                releases[key] = try .init(id: .init(appID.rawValue), sourceAppID: appID, sourceApplication: key,
                    track: .init("stable"), version: .init("1.0.0"), build: nil, platform: .init("ios"),
                    descriptorDigest: .init(digest: digest), catalogRevision: profile, artifactURL: requested,
                    contentDigest: nil, expectedByteCount: nil, operatingSystems: .init(),
                    feedOrder: 0, publishedAt: Date(timeIntervalSince1970: date))
            }
        }
        let record = try CatalogSourceRecord(installationID: installation, id: id, originalURL: requested,
            requested: identity, finalIdentity: identity, declaredGroup: nil, trust: trust,
            decisionID: .init(Self.uuid(number, 255)), schemaDigest: digest, generation: profile.sourceGeneration,
            revision: 1, lastGood: profile, applications: applications.map(\.key), releases: releases.values.map(\.key),
            featuredApps: featured?.map { .init("example.\($0)") })
        let observed = try CatalogRequestContext(operation: operation, scope: Scope(installationID: installation, sourceID: id),
            generations: .init(), sourceGeneration: profile.sourceGeneration, deadline: deadline)
        let hidden = Set(missingDisplay.compactMap { keys[$0] })
        let projected = try FeaturedAndRecentlyUpdated.Source(record: record, context: observed,
            applications: applications.filter { !hidden.contains($0.key) },
            latestSupported: releases.filter { !hidden.contains($0.key) },
            installed: Set(installed.compactMap { keys[$0] }))
        return .init(id: id, value: projected, keys: keys)
    }

    func action(for key: SourceApplicationKey, installation: InstallationID? = nil,
                generation: SourceGeneration = .init(rawValue: 3), deadline: MonotonicDeadline? = nil) throws
        -> CatalogRequestContext {
        let scope = try Scope(installationID: installation ?? self.installation, appID: .catalog(key), sourceID: key.sourceID)
        return .init(operation: .init(operationID: .init(Self.uuid(0, 4)), attemptID: .init(Self.uuid(0, 5))),
                     scope: scope, generations: .init(), sourceGeneration: generation, deadline: deadline ?? self.deadline)
    }

    func project(_ sources: [FeaturedAndRecentlyUpdated.Source]) throws -> FeaturedAndRecentlyUpdated {
        try FeaturedAndRecentlyUpdated.project(sources, context: context, operatingSystem: CatalogOSVersion("15.0"),
            platform: .init("ios"), locale: Locale(identifier: "en-US"), clock: clock)
    }

    private static func uuid(_ source: UInt8, _ item: UInt8) -> UUID {
        UUID(uuid: (0x30, 0x7C, 0xE2, 0xED, 0x0F, 0x6C, 0x44, 0xB7, 0xA8, 0, 0, 0, 0, 0, source, item))
    }
}

private struct FeaturedConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]
    let schema: SettingSchema

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard let value = snapshots[scope], schema.validateSnapshot(value).isEmpty else {
            throw FeaturedFixtureError.unavailable
        }
        return value
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw FeaturedFixtureError.unavailable }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw FeaturedFixtureError.unavailable }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw FeaturedFixtureError.unavailable }
}
