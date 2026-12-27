@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class BSTCAT0009Tests: XCTestCase {
    func testReopenedSourceAppRetainsLiveMetadataAndExactCompatibleReleases() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let one = try await fixture.add(first.repository, url: "https://one.example/feed", category: "Utilities")
        let two = try await fixture.add(first.repository, url: "https://two.example/feed", category: "Music")
        try await first.store.close()

        let reopened = try await fixture.open()
        let revision = try await reopened.repository.revision(deadline: fixture.deadline)
        let firstQuery = try fixture.query(one)
        let secondQuery = try fixture.query(two)
        let original = try await fixture.load(firstQuery, repository: reopened.repository)
        let alternate = try await fixture.load(secondQuery, repository: reopened.repository)
        let metadata = try XCTUnwrap(original)
        let otherMetadata = try XCTUnwrap(alternate)
        XCTAssertEqual(metadata.application.name.value, "Example app")
        XCTAssertEqual(metadata.application.developer?.value, "Fixture developer")
        XCTAssertEqual(metadata.application.subtitle?.value, "Fixture subtitle")
        XCTAssertEqual(metadata.application.category?.value, "utilities")
        XCTAssertEqual(otherMetadata.application.category?.value, "music")
        XCTAssertEqual(metadata.application.icon?.url.absoluteString, MetadataFixture.iconURL)
        XCTAssertEqual(metadata.application.id == otherMetadata.application.id, false)
        XCTAssertEqual(metadata.application.key.originalBundleID, otherMetadata.application.key.originalBundleID)
        XCTAssertEqual(metadata.application.key.sourceID, one.id)
        XCTAssertEqual(otherMetadata.application.key.sourceID, two.id)
        XCTAssertEqual(metadata.application.revision, one.lastGood)
        XCTAssertEqual(metadata.compatibleReleases.map(\.key.version.rawValue), ["1.0"])
        let release = try XCTUnwrap(metadata.compatibleReleases.first)
        XCTAssertEqual(release.artifactURL.absoluteString, "https://assets.example/Original.ipa")
        XCTAssertEqual(release.expectedByteCount, 12)
        XCTAssertEqual(release.contentDigest?.digest.bytes, Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(release.operatingSystems.minimum, try CatalogOSVersion("15.0"))
        XCTAssertEqual(release.operatingSystems.maximum, try CatalogOSVersion("16.9"))
        XCTAssertEqual(release.sourceAppID, metadata.application.id)
        let newer = try await fixture.load(fixture.query(one, operatingSystem: "18.0"), repository: reopened.repository)
        XCTAssertEqual(newer?.compatibleReleases.map(\.key.version.rawValue), ["2.0"])
        XCTAssertNil(newer?.compatibleReleases.first?.contentDigest)
        let after = try await reopened.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, revision)
        try await reopened.store.close()
    }

    func testMarkupInAppDescriptionRemainsLiteralAndRedacted() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let loaded = try await fixture.load(fixture.query(record), repository: process.repository)
        let metadata = try XCTUnwrap(loaded)
        let display = try XCTUnwrap(metadata.displayDescription)
        XCTAssertEqual(metadata.application.localizedDescription?.value, MetadataFixture.hostileDescription)
        XCTAssertEqual(String(display.characters), MetadataFixture.hostileDescription)
        for run in display.runs {
            XCTAssertNil(run.link)
            XCTAssertNil(run.inlinePresentationIntent)
        }
        for output in [String(describing: metadata), String(reflecting: metadata), String(reflecting: metadata.application)] {
            XCTAssertFalse(output.contains("private-metadata"))
        }
        try await process.store.close()
    }

    func testOlderOwnerRowsReopenWithoutFabricatingCategoryOrIcon() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let id = SourceID(UUID())
        let sourceURL = try XCTUnwrap(URL(string: "https://legacy.example/feed"))
        let context = fixture.context()
        let urlIdentity = try SourceURLIdentity(normalizing: sourceURL)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 42, count: 32))
        let candidate = try SourceCandidate(id: UUID(), revision: digest, requestIdentity: urlIdentity, finalIdentity: urlIdentity,
            redirects: [], schemaDigest: digest, declaredGroupID: nil, validation: SourceValidationReport(issues: []),
            context: context)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: candidate, trustChoice: .metadataOnly,
            context: context, expiresAt: context.deadline)
        let first = try await process.repository.add(id, originalURL: sourceURL, candidate: candidate, consent: consent,
            expected: process.repository.revision(deadline: fixture.deadline), batchID: UUID())
        XCTAssertEqual(first.disposition, .committed)
        let rev = CatalogRevision(sourceID: id, revision: 2, sourceGeneration: context.sourceGeneration, corpusDigest: digest)
        let key = SourceApplicationKey(sourceID: id, originalBundleID: .init(rawValue: "org.example.catalog.legacy"))
        let older = try SourceApplication(id: .init(UUID()), key: key, revision: rev, name: CatalogText("Legacy app"))
        let sourceScope = try Scope(installationID: fixture.installation, sourceID: id)
        let refreshed = try await process.repository.merge(
            CatalogCorpus(revision: rev, schemaDigest: digest, applications: [older], releases: []),
            policy: FetchPolicy(context: fixture.context(scope: sourceScope), expectedRevision: 1),
            expected: process.repository.revision(deadline: fixture.deadline), batchID: UUID()
        )
        XCTAssertEqual(refreshed.disposition, .committed)
        try await process.store.close()

        let reopened = try await fixture.open()
        let source = try await reopened.repository.source(id, deadline: fixture.deadline)
        let loaded = try await fixture.load(fixture.query(XCTUnwrap(source)), repository: reopened.repository)
        let metadata = try XCTUnwrap(loaded)
        XCTAssertEqual(metadata.application, older)
        XCTAssertNil(metadata.application.category)
        XCTAssertNil(metadata.application.icon)
        XCTAssertNil(metadata.displayDescription)
        XCTAssertTrue(metadata.compatibleReleases.isEmpty)
        try await reopened.store.close()
    }

    func testMalformedIconURLsDoNotReplaceLastGoodCatalog() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let accepted = try await fixture.add(process.repository)
        let query = try fixture.query(accepted)
        let before = try await fixture.load(query, repository: process.repository)
        let revision = try await process.repository.revision(deadline: fixture.deadline)
        for link in [
            "javascript:private-metadata-script",
            "https://private-metadata-user:private-metadata-password@assets.example/icon.png",
            "file:///private-metadata-file.png"
        ] {
            await expect(.invalidInput) {
                _ = try await fixture.add(process.repository, url: "https://rejected.example/feed", icon: link)
            }
        }
        let after = try await fixture.load(query, repository: process.repository)
        XCTAssertEqual(after, before)
        let unchanged = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(unchanged, revision)
        try await process.store.close()
    }

    func testUnrelatedStaleAndDuplicateReadResultsAreRejectedBeforeDelivery() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let second = try await fixture.add(process.repository, url: "https://second.example/feed")
        let query = try fixture.query(record)
        let first = try await fixture.load(query, repository: process.repository)
        let other = try await fixture.load(fixture.query(second), repository: process.repository)
        let accepted = try XCTUnwrap(first)
        let foreign = try XCTUnwrap(other)
        await expect(.staleGeneration) {
            _ = try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in foreign.application },
                readReleases: { _ in
                    XCTFail("A different source app reached release reads")
                    return []
                })
        }
        await expect(.staleGeneration) {
            _ = try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in accepted.application },
                readReleases: { _ in foreign.compatibleReleases })
        }
        let wrongOS = try await fixture.load(fixture.query(record, operatingSystem: "18.0"), repository: process.repository)
        let wrongOSReleases = try XCTUnwrap(wrongOS).compatibleReleases
        await expect(.staleGeneration) {
            _ = try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in accepted.application },
                readReleases: { _ in wrongOSReleases })
        }
        await expect(.integrityFailure) {
            _ = try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in accepted.application },
                readReleases: { _ in accepted.compatibleReleases + accepted.compatibleReleases })
        }
        let outdated = CatalogRevision(sourceID: query.catalogRevision.sourceID, revision: 2,
            sourceGeneration: query.catalogRevision.sourceGeneration, corpusDigest: query.catalogRevision.corpusDigest)
        let wrongEpoch = try ReleaseQuery(sourceApplication: query.sourceApplication, targetOS: query.targetOS,
            platform: query.platform, catalogRevision: outdated, context: query.context)
        await expect(.staleGeneration) { _ = try await fixture.load(wrongEpoch, repository: process.repository) }
        try await process.store.close()
    }

    func testCancellationDeadlineAndReadFailureDoNotDeliverMetadata() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record)
        let loaded = try await fixture.load(query, repository: process.repository)
        let accepted = try XCTUnwrap(loaded)
        let baseline = try await process.repository.revision(deadline: fixture.deadline)
        let expired = try fixture.query(record, deadline: .init(instant: fixture.clock.now()))
        let unread: CatalogAppMetadata.ReadApplication = { _, _ in
            XCTFail("An expired or already cancelled request reached storage")
            return nil
        }
        await expect(.deadlineExceeded) {
            _ = try await CatalogAppMetadata.load(expired, clock: fixture.clock,
                readApplication: unread, readReleases: { _ in [] })
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: unread, readReleases: { _ in [] })
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        let appReadCancelled = Task {
            try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return accepted.application
                },
                readReleases: { _ in
                    XCTFail("A cancelled app read reached release reads")
                    return []
                })
        }
        await expect(.cancelled) { _ = try await appReadCancelled.value }
        let releaseReadCancelled = Task {
            try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in accepted.application },
                readReleases: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return accepted.compatibleReleases
                })
        }
        await expect(.cancelled) { _ = try await releaseReadCancelled.value }
        await expect(.persistenceFailure) {
            _ = try await CatalogAppMetadata.load(query, clock: fixture.clock,
                readApplication: { _, _ in accepted.application },
                readReleases: { _ in throw MetadataFixtureFailure.unreadable("private-metadata-store-error") })
        }
        let missing = try await CatalogAppMetadata.load(query, clock: fixture.clock,
            readApplication: { _, _ in nil },
            readReleases: { _ in
                XCTFail("An unavailable app reached release reads")
                return []
            })
        XCTAssertNil(missing)
        let retained = try await fixture.load(query, repository: process.repository)
        XCTAssertEqual(retained, accepted)
        let after = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, baseline)
        try await process.store.close()
    }

    func testExactBoundedProtectedIconAndOversizedImagePreserveLastGood() async throws {
        let fixture = try MetadataFixture()
        defer { fixture.cleanup() }
        let icon = try Self.image(width: 2)
        let oversized = try Self.image(width: CatalogDecodedImage.maximumSourceSide + 1)
        let process = try await fixture.open(images: [icon, oversized])
        let record = try await fixture.add(process.repository)
        let query = try fixture.query(record)
        let loaded = try await fixture.load(query, repository: process.repository)
        let metadata = try XCTUnwrap(loaded)
        let cache = try process.cache(installation: fixture.installation, clock: fixture.clock, key: metadata.application.key)
        let original = try await process.stageIcon(icon, context: query.context, rootID: fixture.installation.rawValue)
        let content = try XCTUnwrap(metadata.iconContent(for: original.artifact, rootID: original.file.rootID))
        let saved = try await cache.remember(content, file: original.file, context: query.context,
            expected: process.store.revision(for: query.context.scope, generations: query.context.generations), batchID: UUID())
        let before = try await process.store.revision(for: query.context.scope, generations: query.context.generations)
        let displayed: Int? = try await metadata.withCachedIcon(saved, context: query.context, cache: cache, clock: fixture.clock) {
            image, label, freshness in
            XCTAssertEqual(image.width, 2)
            XCTAssertEqual(image.height, 1)
            XCTAssertEqual(label.value, "Example app")
            XCTAssertEqual(freshness, .current)
            return image.width
        }
        XCTAssertEqual(displayed, 2)
        let wrongURL = try fixture.url("https://assets.example/other.png?token=private-metadata-url")
        let wrongKey = try CatalogCacheContentKey(sourceID: record.id, url: wrongURL, kind: .icon,
                                                contentDigest: saved.artifact.id.digest)
        let mismatched = try CatalogCachedContent(key: wrongKey, revision: saved.revision, rootID: saved.rootID,
                                                   artifact: saved.artifact, accessibilityLabel: saved.accessibilityLabel)
        await expect(.staleGeneration) {
            let _: Bool? = try await metadata.withCachedIcon(mismatched, context: query.context, cache: cache,
                clock: fixture.clock) { _, _, _ in
                    XCTFail("An unrelated icon reached presentation")
                    return false
                }
        }
        let candidate = try await process.stageIcon(oversized, context: query.context, rootID: fixture.installation.rawValue)
        let tooLarge = try XCTUnwrap(metadata.iconContent(for: candidate.artifact, rootID: candidate.file.rootID))
        await expect(.invalidInput) {
            _ = try await cache.remember(tooLarge, file: candidate.file, context: query.context, expected: before, batchID: UUID())
        }
        let after = try await process.store.revision(for: query.context.scope, generations: query.context.generations)
        XCTAssertEqual(after, before)
        let retained = try await metadata.withCachedIcon(saved, context: query.context, cache: cache, clock: fixture.clock) {
            image, _, _ in image.width
        }
        XCTAssertEqual(retained, displayed)
        try await process.store.close()
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-metadata"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-metadata"), file: file, line: line)
        }
    }

    private static func image(width: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 1))
        let image = try XCTUnwrap(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return bytes as Data
    }
}

private struct MetadataFixture: Sendable {
    static let iconURL = "https://assets.example/icon.png?token=private-metadata-icon"
    static let hostileDescription = "[private-metadata-link](javascript:alert(1)) ![image](https://assets.example/ignored.png) <script>literal</script>"
    let root: URL
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let scope: Scope
    let clock = MetadataClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0009-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
    }

    func open(images: [Data] = []) async throws -> MetadataProcess {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw MetadataFixtureFailure.unreadable("fixture") }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: MetadataIconSources(bytes: images), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        let repository = try CatalogRepository(store: store, schema: schema, installationID: installation,
            artifacts: artifacts, clock: clock)
        return MetadataProcess(store: store, repository: repository, artifacts: artifacts, files: files)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(scope: Scope? = nil, deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope ?? self.scope, generations: .init(), sourceGeneration: .init(rawValue: 1),
            deadline: deadline ?? self.deadline)
    }

    func url(_ value: String) throws -> URL { try XCTUnwrap(URL(string: value)) }

    func add(_ repository: CatalogRepository, url input: String = "https://catalog.example/feed",
             category: String = "Utilities", icon: String = Self.iconURL) async throws -> CatalogSourceRecord {
        let request = try SourceInput(url: url(input), context: context())
        let body = Data("""
            {"name":"Fixture source","apps":[{"name":"Example app","bundleIdentifier":"org.example.catalog.app",
            "developerName":"Fixture developer","localizedDescription":"\(Self.hostileDescription)",
            "subtitle":"Fixture subtitle","category":"\(category)","iconURL":"\(icon)",
            "versions":[{"version":"2.0","date":"2025-01-02","downloadURL":"https://assets.example/New.ipa","size":20,"minOSVersion":"17.0"},
                        {"version":"1.0","date":"2025-01-01","downloadURL":"https://assets.example/Original.ipa","size":12,
                         "minOSVersion":"15.0","maxOSVersion":"16.9","sha256":"\(String(repeating: "AB", count: 32))"}]}]}
            """.utf8)
        let workflow = SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in SourceFeedResponse(data: body, finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
        let proposal = try await workflow.preview(request, policy: FetchPolicy(context: request.context, expectedRevision: 0))
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: .metadataOnly,
            context: request.context, expiresAt: deadline)
        let saved = try await workflow.add(proposal, consent: consent, batchID: UUID())
        let id = try XCTUnwrap(saved.admittedSourceID)
        let source = try await repository.source(id, deadline: deadline)
        return try XCTUnwrap(source)
    }

    func query(_ record: CatalogSourceRecord, operatingSystem: String = "15.0",
               deadline: MonotonicDeadline? = nil) throws -> ReleaseQuery {
        let key = try XCTUnwrap(record.applications.first)
        let scope = try Scope(installationID: installation, appID: .catalog(key), sourceID: key.sourceID)
        return try ReleaseQuery(sourceApplication: key, targetOS: CatalogOSVersion(operatingSystem), platform: .init("ios"),
                                catalogRevision: XCTUnwrap(record.lastGood), context: context(scope: scope, deadline: deadline))
    }

    func load(_ query: ReleaseQuery, repository: CatalogRepository) async throws -> CatalogAppMetadata? {
        try await CatalogAppMetadata.load(query, clock: clock,
            readApplication: { try await repository.application($0, context: $1) },
            readReleases: { try await repository.releases($0) })
    }
}

private struct MetadataProcess: Sendable {
    let store: PrivateStore
    let repository: CatalogRepository
    let artifacts: ArtifactsRepository
    let files: ProtectedFileStore

    func stageIcon(_ bytes: Data, context: CatalogRequestContext, rootID: UUID) async throws
        -> (artifact: ArtifactRef, file: ProtectedFileReference) {
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: CatalogCacheContentKind.icon.artifactKind),
            byteCount: UInt64(bytes.count), manifestID: nil, storageReferenceID: UUID())
        let stage = try ProtectedFileStage(id: artifact.storageReferenceID, source: .artifact(artifact), operation: context.operation,
            scope: context.scope, generations: context.generations, digest: digest,
            byteCount: artifact.byteCount, deadline: context.deadline)
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: context.operation,
            scope: context.scope, generations: context.generations, allowedActions: [.write, .rename], deadline: context.deadline)
        let staged = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let temporary) = staged.outcome else { throw MetadataFixtureFailure.unreadable("fixture stage") }
        let promoted = try await files.files(.promote(temporary, expectedRevision: temporary.revision), authorization: authorization)
        guard case .promoted(let file) = promoted.outcome else { throw MetadataFixtureFailure.unreadable("fixture promotion") }
        return (artifact, file)
    }

    func cache(installation: InstallationID, clock: MetadataClock, key: SourceApplicationKey) throws
        -> CatalogIconAndMarkdownCache<CatalogDecodedImage> {
        try CatalogIconAndMarkdownCache(rootID: installation.rawValue, owner: artifacts, clock: clock,
            maximumIconBytes: CatalogDecodedImage.maximumBytes,
            observe: { context in
                let current = try await repository.application(key, context: context)
                let app = try XCTUnwrap(current)
                return (context, try CatalogObservation(sourceID: key.sourceID, lastGoodRevision: app.revision,
                    freshness: .current, lastFailure: nil))
            },
            read: { file, context, bound in try await readIcon(file, context: context, bound: bound) },
            publish: { artifact, file, request, expected, batch in
                try await artifacts.rememberOriginal(artifact, file: file, request: request, expected: expected, batchID: batch)
            },
            decodeIcon: { try CatalogDecodedImage(data: $0) })
    }

    private func readIcon(_ file: ProtectedFileReference, context: CatalogRequestContext, bound: Int) async throws -> Data {
        guard file.byteCount <= UInt64(bound) else { throw MetadataFixtureFailure.unreadable("fixture bounds") }
        let authorization = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: context.deadline)
        let opened = try await files.files(.read(file, leaseDeadline: context.deadline), authorization: authorization)
        guard case .readLease(let lease) = opened.outcome else { throw MetadataFixtureFailure.unreadable("fixture read") }
        let contents = MetadataIconBuffer()
        try await files.withBorrowedFile(lease, authorization: authorization) { contents.set(Data($0)) }
        return contents.get()
    }
}

private struct MetadataClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private enum MetadataFixtureFailure: Error { case unreadable(String) }

private struct MetadataIconSources: ProtectedFileSourceAccess {
    let bytes: [Data]

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source,
              let matching = bytes.first(where: { Data(SHA256.hash(data: $0)) == artifact.id.digest.digest.bytes }) else {
            throw MetadataFixtureFailure.unreadable("fixture source")
        }
        try matching.withUnsafeBytes(body)
    }
}

private final class MetadataIconBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()

    func set(_ value: Data) { lock.withLock { bytes = value } }
    func get() -> Data { lock.withLock { bytes } }
}
