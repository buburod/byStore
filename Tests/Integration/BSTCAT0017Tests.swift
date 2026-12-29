@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor final class BSTCAT0017Tests: XCTestCase {
    func testOrdinaryAdmissionRejectsMarketplaceFeedBeforeAnyWrite() async throws {
        let f = try CatalogFlavorFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let input = try f.input()
        let initial = try await opened.repository.revision(deadline: f.deadline)
        let workflow = f.admission(opened.repository, data: try f.feed(marketplace: true))
        await expect(.invalidInput) {
            _ = try await workflow.preview(input, policy: .init(context: input.context, expectedRevision: 0))
        }
        let current = try await opened.repository.revision(deadline: f.deadline)
        XCTAssertEqual(current, initial)
        try await opened.store.close()
    }

    func testFlavorRejectionThroughRefreshRetainsCommittedCorpusAcrossReopen() async throws {
        let f = try CatalogFlavorFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let first = try await f.add(f.feed(), in: opened.repository)
        let invalid = try f.feed(privacy: ["NSCameraUsageDescription": NSNull()])
        let refresh = f.refresh(opened.repository, data: invalid)
        let request = try await f.request(for: first)
        let results = try await refresh.refresh([request])
        let result = try XCTUnwrap(results.first)
        if case .failed(let reason, let lastGood) = result.outcome {
            XCTAssertEqual(reason.code, .invalidInput)
            XCTAssertEqual(lastGood, first.lastGood)
            XCTAssertFalse(String(reflecting: reason).contains("flavor-private-sentinel"))
        } else {
            XCTFail("Malformed privacy metadata must not replace the last-good corpus.")
        }
        try await opened.store.close()
        let reopened = try await f.open()
        let saved = try await reopened.repository.source(first.id, deadline: f.deadline)
        XCTAssertEqual(saved?.lastGood, first.lastGood)
        XCTAssertEqual(saved?.applications, first.applications)
        XCTAssertEqual(saved?.releases, first.releases)
        XCTAssertEqual(saved?.lastFailure?.code, .invalidInput)
        try await reopened.store.close()
    }

    func testOrdinaryAndMarketplaceReferenceDisagreeOnlyOnMarketplaceIdentifier() async throws {
        let f = try CatalogFlavorFixture()
        let ordinary = try f.decode(f.feed())
        let marketplace = try f.decode(f.feed(marketplace: true))
        XCTAssertTrue(try f.report(ordinary, .ordinary).isAdmissible)
        XCTAssertEqual(try f.report(ordinary, .marketplaceReference).issues,
                       [.init(code: .missingRequiredField, severity: .blocking)])
        XCTAssertEqual(try f.report(marketplace, .ordinary).issues,
                       [.init(code: .unsupportedPlatform, severity: .blocking)])
        XCTAssertTrue(try f.report(marketplace, .marketplaceReference).isAdmissible)
        XCTAssertEqual(marketplace.apps.first?.marketplaceID?.value, "flavor-private-sentinel-market")
        XCTAssertFalse(String(reflecting: marketplace).contains("flavor-private-sentinel"))
    }

    func testBothFlavorsRequirePrivacyUsageDescriptions() throws {
        let f = try CatalogFlavorFixture()
        for market in [false, true] {
            let flavor: ConditionalSourceFlavorValidation.Flavor = market ? .marketplaceReference : .ordinary
            let admitted = try f.decode(f.feed(marketplace: market, privacy: ["NSCameraUsageDescription": "Scan a code"]))
            XCTAssertTrue(try f.report(admitted, flavor).isAdmissible)
            let invalid = try f.decode(f.feed(marketplace: market, privacy: ["NSCameraUsageDescription": NSNull()]))
            XCTAssertEqual(try f.report(invalid, flavor).issues, [.init(code: .missingRequiredField, severity: .blocking)])
        }
    }

    func testExplicitIPadSizeIsRequiredWithoutChangingPhoneFallback() throws {
        let f = try CatalogFlavorFixture()
        let image = "https://assets.example/screen.png"
        let withIPad: [[String: Any]] = [
            ["imageURL": image, "width": 2048, "height": 2732]
        ]
        let valid = try f.decode(f.feed(screenshots: ["ipad": withIPad, "iphone": [image]]))
        XCTAssertTrue(try f.report(valid, .ordinary).isAdmissible)
        XCTAssertEqual(valid.apps.first?.screenshots.last?.width, 2048)
        XCTAssertNil(valid.apps.first?.screenshots.first?.width)
        let absentSize = try f.decode(f.feed(screenshots: ["ipad": [image]]))
        let missingHeight = try f.decode(f.feed(screenshots: ["ipad": [["imageURL": image, "width": 2048]]]))
        for source in [absentSize, missingHeight] {
            XCTAssertEqual(try f.report(source, .ordinary).issues, [.init(code: .invalidSize, severity: .blocking)])
        }
    }

    func testOrdinaryOwnerAdmitsSizedTabletAndPrivacyWithUntypedDecorationsRetained() async throws {
        let f = try CatalogFlavorFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let data = try f.feed(privacy: ["NSCameraUsageDescription": "Scan a code"],
                              screenshots: ["ipad": [["imageURL": "https://assets.example/screen.png", "width": 10, "height": 20]]])
        let before = try f.decode(data)
        let source = try await f.add(data, in: opened.repository)
        XCTAssertEqual(source.lastGood?.corpusDigest, before.payloadDigest)
        XCTAssertEqual(before.originalFeed, data)
        XCTAssertEqual(source.applications.count, 1)
        let key = try XCTUnwrap(source.applications.first)
        let context = try f.context(app: key, source: source.id)
        let app = try await opened.repository.application(key, context: context)
        XCTAssertEqual(app?.screenshots.count, 1)
        try await opened.store.close()
    }

    func testReportPreservesDeadlineCancellationAndRedaction() async throws {
        let f = try CatalogFlavorFixture()
        let decoded = try f.decode(f.feed())
        await expect(.deadlineExceeded) { _ = try f.report(decoded, .ordinary, clock: FlavorClock(tick: 200)) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try f.report(decoded, .ordinary)
        }
        await expect(.cancelled) { _ = try await task.value }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ call: () async throws -> Void) async {
        do { try await call(); XCTFail("Expected failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("flavor-private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("flavor-private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }
}

private struct CatalogFlavorFixture: Sendable {
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let root: URL
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 200))
    let clock = FlavorClock(tick: 10)

    init() throws {
        let home = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0017-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion, minimumReadableVersion: 1)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadUnknown) }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: FlavorSourceFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        let owner = try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts, clock: clock)
        return (store, owner)
    }

    func context(app: SourceApplicationKey? = nil, source: SourceID? = nil) throws -> CatalogRequestContext {
        .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: try .init(installationID: installation, appID: app.map(ApplicationScopeID.catalog), sourceID: source),
            generations: .init(), sourceGeneration: .init(rawValue: 1), deadline: deadline)
    }

    func input() throws -> SourceInput {
        try .init(url: XCTUnwrap(URL(string: "https://fixture.example/feed?sentinel=flavor-private-sentinel")), context: context())
    }

    func feed(marketplace: Bool = false, privacy: [String: Any] = [:], screenshots: [String: Any]? = nil) throws -> Data {
        var row: [String: Any] = [
            "name": "Fixture", "bundleIdentifier": "org.example.flavor",
            "developerName": "Fixture developer", "localizedDescription": "Fixture summary",
            "iconURL": "https://assets.example/icon.png",
            "appPermissions": ["privacy": privacy],
            "versions": [["version": "1.0", "buildVersion": "1", "date": "2025-01-03", "size": 20,
                          "downloadURL": "https://assets.example/app.ipa"]]
        ]
        if let screenshots { row["screenshots"] = screenshots }
        if marketplace { row["marketplaceID"] = "flavor-private-sentinel-market" }
        return try JSONSerialization.data(withJSONObject: ["name": "Catalog fixture", "apps": [row]], options: .sortedKeys)
    }

    func decode(_ data: Data) throws -> DecodedCatalogSource {
        let input = try input()
        return try LegacyAndModernSourceFormats.decode(data, input: input,
            policy: .init(context: input.context, expectedRevision: 0), clock: clock)
    }

    func report(_ feed: DecodedCatalogSource, _ flavor: ConditionalSourceFlavorValidation.Flavor,
                clock: (any MonotonicClock)? = nil) throws -> SourceValidationReport {
        try ConditionalSourceFlavorValidation.report(feed, flavor: flavor, clock: clock ?? self.clock)
    }

    func admission(_ repository: CatalogRepository, data: Data) -> SourceAddValidation {
        .init(installation: installation, clock: clock, observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in .init(data: data, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
    }

    func add(_ data: Data, in repository: CatalogRepository) async throws -> CatalogSourceRecord {
        let input = try input()
        let workflow = admission(repository, data: data)
        let addition = try await workflow.preview(input, policy: .init(context: input.context, expectedRevision: 0))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: addition.candidate,
            trustChoice: .metadataAndReleaseSelection, context: input.context, expiresAt: deadline)
        let result = try await workflow.add(addition, consent: consent, batchID: UUID())
        let saved = try await repository.source(XCTUnwrap(result.admittedSourceID), deadline: deadline)
        return try XCTUnwrap(saved)
    }

    func refresh(_ repository: CatalogRepository, data: Data) -> SourceRefreshAndPerSourceErrors {
        .init(installation: installation, clock: clock, observe: { try await repository.refreshBaseline($0) },
            fetch: { .feed(.init(data: data, finalURL: $0.input.url)) },
            merge: { try await repository.mergeRefresh($0, policy: $1, expected: $2, batchID: $3) },
            confirm: { try await repository.confirmNotModified($0, validators: $1, policy: $2, expected: $3, batchID: $4) },
            recordFailure: { try await repository.recordFailure($0, policy: $1, expected: $2, batchID: $3) })
    }

    func request(for source: CatalogSourceRecord) async throws -> SourceRefreshRequest {
        let policy = try FetchPolicy(context: context(source: source.id), expectedRevision: source.revision)
        let globalScope = try SettingScope(installationID: installation)
        let sourceScope = try SettingScope(identity: Scope(installationID: installation, sourceID: source.id))
        let revision = ConfigurationRevision(rawValue: 3)
        let global = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1, revision: revision),
            scope: globalScope, settings: [])
        let local = try ConfigSnapshot(id: .init(scope: sourceScope.identity, schemaVersion: 1, revision: revision),
            scope: sourceScope, settings: [])
        let port = FlavorConfiguration(snapshots: [globalScope: global, sourceScope: local])
        let globalValues = try await M09Settings.loadGlobalConfiguration(from: port, expectedScope: globalScope, expectedRevision: revision)
        let sourceValues = try await M09Settings.loadSourceOverrides(from: port, expectedScope: sourceScope, expectedRevision: revision)
        return try .init(policy: policy, configuration: .init(global: globalValues, source: sourceValues))
    }
}

private struct FlavorClock: MonotonicClock {
    let tick: UInt64
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: tick) }
}

private struct FlavorSourceFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw CocoaError(.fileReadUnknown)
    }
}

private struct FlavorConfiguration: ConfigurationPort {
    let snapshots: [SettingScope: ConfigSnapshot]

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        try XCTUnwrap(snapshots[scope])
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw CocoaError(.fileWriteUnknown) }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw CocoaError(.fileWriteUnknown) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw CocoaError(.fileReadUnknown) }
}
