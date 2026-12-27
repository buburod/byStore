@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class BSTCAT0011Tests: XCTestCase {
    func testPrefersExactDeviceAndFallsBackToTheOriginalOrder() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let url = ScreenshotHTTP.install(Data())
        defer { ScreenshotHTTP.remove(url) }
        let tablet = ScreenshotHTTP.install(Data())
        defer { ScreenshotHTTP.remove(tablet) }
        let (app, metadata) = try rig.application(phone: url, tablet: tablet)
        XCTAssertEqual(try CatalogScreenshotPage.preferred(for: app, device: .iphone, decoded: metadata).map(\.artwork.url), [url])
        XCTAssertEqual(try CatalogScreenshotPage.preferred(for: app, device: .ipad, decoded: metadata).map(\.artwork.url), [tablet])
        let (onlyPhone, phoneMetadata) = try rig.application(phone: url)
        let fallback = try CatalogScreenshotPage.preferred(for: onlyPhone, device: .ipad, decoded: phoneMetadata)
        XCTAssertEqual(fallback.map(\.artwork.url), [url])
        XCTAssertEqual(fallback.first?.device, .iphone)
        XCTAssertEqual(fallback.first?.declaredWidth, 100)
        XCTAssertEqual(fallback.first?.accessibilityLabel.value, "Screenshot 1")
        XCTAssertEqual(try CatalogScreenshotPage.preferred(for: app, device: .ipad).map(\.artwork), app.screenshots)
        XCTAssertThrowsError(try CatalogScreenshotPage.preferred(for: app, device: .ipad, decoded: Array(metadata.reversed()))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            XCTAssertFalse(String(reflecting: $0).contains("private-screenshot"))
        }
        try await rig.store.close()
    }

    func testDownloadsAndReopensExactProtectedScreenshotWithMeasuredDimensions() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let bytes = try Self.image()
        let url = ScreenshotHTTP.install(bytes)
        defer { ScreenshotHTTP.remove(url) }
        let page = try rig.page(url)
        let context = rig.context()
        let baseline = try await rig.revision()
        let received = try await rig.open(page, context: context, cached: nil)
        let saved = try XCTUnwrap(received)
        XCTAssertEqual(saved.width, 2)
        XCTAssertEqual(saved.height, 3)
        XCTAssertEqual(page.declaredWidth, 100)
        XCTAssertEqual(saved.page.accessibilityLabel.value, "Screenshot 1")
        XCTAssertEqual(saved.content.artifact.id.kind.rawValue, "catalog-screenshot")
        XCTAssertEqual(saved.content.artifact.byteCount, UInt64(bytes.count))
        XCTAssertEqual(saved.freshness, .current)
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        XCTAssertFalse(String(reflecting: saved).contains("private-screenshot"))
        let committed = try await rig.revision()
        XCTAssertNotEqual(committed, baseline)
        try rig.checkSpool()
        try await rig.store.close()

        let reopened = try await rig.reopen()
        await rig.authority.setFreshness(.stale)
        let fromCache = try await reopened.open(page, context: reopened.context(), cached: saved.content)
        XCTAssertEqual(fromCache?.freshness, .stale)
        XCTAssertEqual(fromCache?.height, 3)
        XCTAssertEqual(fromCache?.content, saved.content)
        let retainedRevision = try await reopened.revision()
        XCTAssertEqual(retainedRevision, committed)
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        let cacheMiss = try await reopened.open(page, context: reopened.context(), cached: nil)
        XCTAssertNil(cacheMiss)
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        try await reopened.store.close()
    }

    func testMalformedAndOversizedResponsesNeverPublishAndPreserveLastGood() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let bytes = try Self.image()
        let good = ScreenshotHTTP.install(bytes)
        let malformed = ScreenshotHTTP.install(Data("private-screenshot is not an image".utf8))
        let oversized = ScreenshotHTTP.install(bytes)
        defer { [good, malformed, oversized].forEach(ScreenshotHTTP.remove) }
        let page = try rig.page(good)
        let result = try await rig.open(page, context: rig.context(), cached: nil)
        let saved = try XCTUnwrap(result)
        let before = try await rig.revision()

        for (url, limit) in [(malformed, CatalogDecodedImage.maximumBytes), (oversized, bytes.count - 1)] {
            let context = rig.context()
            let target = try rig.page(url)
            await expect(.invalidInput, context: context) {
                _ = try await rig.open(target, context: context, cached: nil, maximumBytes: limit)
            }
            let after = try await rig.revision()
            XCTAssertEqual(after, before)
            try rig.checkSpool()
        }
        let forSmallerCache = ScreenshotHTTP.install(try Self.image(height: 4))
        defer { ScreenshotHTTP.remove(forSmallerCache) }
        let cacheLimited = try rig.workflow(maximumImageBytes: bytes.count - 1)
        let cacheContext = rig.context()
        let cacheTarget = try rig.page(forSmallerCache)
        await expect(.invalidInput, context: cacheContext) {
            _ = try await cacheLimited.open(cacheTarget, context: cacheContext, cached: nil, download: rig.download(),
                                           expected: before, policy: AcquisitionPolicy())
        }
        let afterCacheLimit = try await rig.revision()
        XCTAssertEqual(afterCacheLimit, before)
        try rig.checkSpool()
        let lastGood = try await rig.open(page, context: rig.context(), cached: saved.content)
        XCTAssertEqual(lastGood?.content, saved.content)
        XCTAssertEqual([good, malformed, oversized].map(ScreenshotHTTP.requests), [1, 1, 1])
        try await rig.store.close()
    }

    func testMismatchedAssociationExpiredRequestAndStaleGenerationCannotFetch() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let url = ScreenshotHTTP.install(try Self.image())
        defer { ScreenshotHTTP.remove(url) }
        let page = try rig.page(url)
        let value = try await rig.open(page, context: rig.context(), cached: nil)
        let saved = try XCTUnwrap(value)
        let current = try await rig.revision()
        let otherURL = ScreenshotHTTP.install(try Self.image())
        defer { ScreenshotHTTP.remove(otherURL) }
        let other = try rig.page(otherURL)
        let ctx = rig.context()
        await expect(.staleGeneration, context: ctx) {
            _ = try await rig.open(other, context: ctx, cached: saved.content)
        }
        let expired = rig.context(deadline: MonotonicDeadline(instant: .init(uptimeNanoseconds: 10)))
        await expect(.deadlineExceeded, context: expired) {
            _ = try await rig.open(page, context: expired, cached: nil)
        }
        let crossScope = try Scope(installationID: rig.fixture.installation, sourceID: SourceID(UUID()))
        let crossed = CatalogRequestContext(operation: ctx.operation, scope: crossScope, generations: ctx.generations,
                                            sourceGeneration: ctx.sourceGeneration, deadline: ctx.deadline)
        let crossRevision = try await rig.store.revision(for: crossScope, generations: ctx.generations)
        await expect(.staleGeneration, context: crossed) {
            _ = try await rig.workflow().open(page, context: crossed, cached: nil, download: rig.download(),
                                             expected: crossRevision, policy: AcquisitionPolicy())
        }
        await rig.authority.changeGeneration()
        await expect(.staleGeneration, context: ctx) {
            _ = try await rig.open(page, context: ctx, cached: saved.content)
        }
        let after = try await rig.revision()
        XCTAssertEqual(after, current)
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        XCTAssertEqual(ScreenshotHTTP.requests(otherURL), 0)
        try await rig.store.close()
    }

    func testCancelledCacheReadDeliversNothingAndReleasesTheOriginalBorrow() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let url = ScreenshotHTTP.install(try Self.image())
        defer { ScreenshotHTTP.remove(url) }
        let page = try rig.page(url)
        let initial = try await rig.open(page, context: rig.context(), cached: nil)
        let saved = try XCTUnwrap(initial)
        let gate = ScreenshotReadGate()
        let workflow = try rig.workflow(read: { file, context, bound in
            let bytes = try await rig.read(file, context, bound)
            await gate.pause()
            return bytes
        })
        let context = rig.context()
        let revision = try await rig.revision()
        let download = rig.download()
        let task = Task {
            try await workflow.open(page, context: context, cached: saved.content, download: download,
                                    expected: revision, policy: AcquisitionPolicy())
        }
        await gate.waitForRead()
        task.cancel()
        await gate.resumeRead()
        await expect(.cancelled, context: context) { _ = try await task.value }
        let request = try OriginalPayloadRequest(artifactID: saved.content.artifact.id,
            byteCount: saved.content.artifact.byteCount, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: context.deadline)
        let receipt = try await rig.owner.retireOriginal(request, expected: revision, batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        try await rig.store.close()
    }

    func testProtectedReadFailureIsTypedAndDoesNotTriggerAnotherDownload() async throws {
        let rig = try await ScreenshotFixture()
        defer { rig.fixture.cleanup() }
        let url = ScreenshotHTTP.install(try Self.image())
        defer { ScreenshotHTTP.remove(url) }
        let page = try rig.page(url)
        let initial = try await rig.open(page, context: rig.context(), cached: nil)
        let saved = try XCTUnwrap(initial)
        let broken = try rig.workflow(read: { _, _, _ in
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: "/private-screenshot"])
        })
        let context = rig.context()
        let revision = try await rig.revision()
        await expect(.persistenceFailure, context: context) {
            _ = try await broken.open(page, context: context, cached: saved.content, download: rig.download(),
                                     expected: revision, policy: AcquisitionPolicy())
        }
        XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
        let lastGood = try await rig.open(page, context: context, cached: saved.content)
        XCTAssertEqual(lastGood?.content, saved.content)
        try await rig.store.close()
    }

    func testUncertainPublicationRequiresReadbackWithoutRetryingTheTransfer() async throws {
        for fault in [PrivateStoreFault.unknownBeforeSave, .unknownAfterSave] {
            let rig = try await ScreenshotFixture()
            defer { rig.fixture.cleanup() }
            let url = ScreenshotHTTP.install(try Self.image())
            defer { ScreenshotHTTP.remove(url) }
            let page = try rig.page(url)
            let context = rig.context()
            let initial = try await rig.revision()
            await rig.store.armFaultForTesting(fault)
            if fault == .unknownBeforeSave {
                do {
                    _ = try await rig.open(page, context: context, cached: nil)
                    XCTFail("Unreconciled publication delivered a preview.")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.effectCertainty, .unknown)
                    XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
                    XCTAssertFalse(String(reflecting: failure).contains("private-screenshot"))
                }
                let after = try await rig.revision()
                XCTAssertEqual(after, initial)
            } else {
                let reconciled = try await rig.open(page, context: context, cached: nil)
                XCTAssertEqual(reconciled?.height, 3)
                let after = try await rig.revision()
                XCTAssertNotEqual(after, initial)
            }
            XCTAssertEqual(ScreenshotHTTP.requests(url), 1)
            try rig.checkSpool()
            try await rig.store.close()
        }
    }

    private func expect(_ code: FailureCode, context: CatalogRequestContext, file: StaticString = #filePath,
                        line: UInt = #line, action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("Expected typed rejection.", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let operation = failure.operationID {
                XCTAssertEqual(operation, context.operation.operationID, file: file, line: line)
            }
            XCTAssertFalse(String(describing: failure).contains("private-screenshot"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-screenshot"), file: file, line: line)
        } catch {
            XCTFail("Expected typed failure.", file: file, line: line)
        }
    }

    private static func image(height: Int = 3) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 2, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 2, height: height))
        let image = try XCTUnwrap(canvas.makeImage())
        let output = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        return output as Data
    }
}

/// Uses the same M17 fixture schema on the host and in the app-hosted test target.
private struct ScreenshotStoreFixture: Sendable {
    let root: URL
    let installation = InstallationID(UUID())
    let rootID = UUID()
    let schema: StoreSchema
    let generations = ContextGenerations()
    let clock = ScreenshotClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init() throws {
        let base = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let path = base.hasPrefix("/var/") ? "/private" + base : base
        root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("m09-screenshot-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.artifactWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func open() async throws -> PrivateStore {
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func newOperation() -> OperationIdentity {
        OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }
}

private struct ScreenshotClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private struct ScreenshotFixture: Sendable {
    typealias Cache = CatalogIconAndMarkdownCache<CatalogDecodedImage>

    let fixture: ScreenshotStoreFixture
    let store: PrivateStore
    let files: ProtectedFileStore
    let sources: ArtifactAcquisitionSources
    let owner: ArtifactsRepository
    let scope: Scope
    let corpus: CatalogRevision
    let spool: URL
    let authority: ScreenshotCatalogAuthority

    init() async throws {
        let fixture = try ScreenshotStoreFixture()
        let store = try await fixture.open()
        let sources = ArtifactAcquisitionSources()
        let files = ProtectedFileStore(rootURL: fixture.root.appendingPathComponent("screenshot-files"),
            installationID: fixture.installation, sourceAccess: sources, clock: fixture.clock)
        let sourceID = SourceID(UUID())
        let scope = try Scope(installationID: fixture.installation, sourceID: sourceID)
        let corpus = try CatalogRevision(sourceID: sourceID, revision: 1, sourceGeneration: .init(rawValue: 1),
                                       corpusDigest: .init(bytes: Data(repeating: 72, count: 32)))
        let spool = fixture.root.appendingPathComponent("screenshot-spool")
        try FileManager.default.createDirectory(at: spool, withIntermediateDirectories: false)
        self.init(fixture: fixture, store: store, files: files, sources: sources, scope: scope,
                  corpus: corpus, spool: spool, authority: ScreenshotCatalogAuthority(scope: scope, corpus: corpus))
    }

    private init(fixture: ScreenshotStoreFixture, store: PrivateStore, files: ProtectedFileStore,
                 sources: ArtifactAcquisitionSources, scope: Scope, corpus: CatalogRevision, spool: URL,
                 authority: ScreenshotCatalogAuthority) {
        self.fixture = fixture
        self.store = store
        self.files = files
        self.sources = sources
        owner = ArtifactsRepository(store: store, schema: fixture.schema, files: files, rootID: fixture.rootID, clock: fixture.clock)
        self.scope = scope
        self.corpus = corpus
        self.spool = spool
        self.authority = authority
    }

    func reopen() async throws -> Self {
        Self(fixture: fixture, store: try await fixture.open(), files: files, sources: sources,
             scope: scope, corpus: corpus, spool: spool, authority: authority)
    }

    func context(deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: fixture.newOperation(), scope: scope, generations: fixture.generations,
                              sourceGeneration: corpus.sourceGeneration, deadline: deadline ?? fixture.deadline)
    }

    func download() -> DownloadIdentity {
        DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: corpus.corpusDigest))
    }

    func revision() async throws -> StoreRevision {
        try await store.revision(for: scope, generations: fixture.generations)
    }

    func checkSpool() throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: spool.path), [])
    }

    func application(phone: URL, tablet: URL? = nil) throws -> (SourceApplication, [DecodedCatalogScreenshot]) {
        let tabletPayload = tablet.map { ",\"ipad\":[\"\($0.absoluteString)\"]" } ?? ""
        let feed = Data("""
            {"name":"Fixture","apps":[{"name":"App","bundleIdentifier":"org.example.screenshots",
            "developerName":"Fixture","localizedDescription":"Screenshot fixture","iconURL":"https://example.invalid/icon.png",
            "screenshots":{"iphone":[{"imageURL":"\(phone.absoluteString)","width":100,"height":150}]\(tabletPayload)},
            "versions":[{"version":"1","date":"2025-01-01","downloadURL":"https://example.invalid/app.ipa","size":12}]}]}
            """.utf8)
        let context = context()
        let source = SourceInput(url: URL(string: "https://example.invalid/source.json")!, context: context)
        let parsed = try LegacyAndModernSourceFormats.decode(feed, input: source,
            policy: FetchPolicy(context: context, expectedRevision: corpus.revision), clock: fixture.clock)
        let metadata = try XCTUnwrap(parsed.apps.first)
        let application = try SourceApplication(id: .init(UUID()),
            key: SourceApplicationKey(sourceID: corpus.sourceID, originalBundleID: metadata.bundleID),
            revision: corpus, name: metadata.name, screenshots: metadata.screenshots.map(\.artwork))
        return (application, metadata.screenshots)
    }

    func page(_ url: URL) throws -> CatalogScreenshotPage {
        let (app, metadata) = try application(phone: url)
        return try XCTUnwrap(CatalogScreenshotPage.preferred(for: app, device: .iphone, decoded: metadata).first)
    }

    func workflow(read reader: Cache.Read? = nil, maximumImageBytes: Int = CatalogDecodedImage.maximumBytes) throws
        -> ScreenshotsAndPreview<CatalogDecodedImage> {
        let cache = try Cache(rootID: fixture.rootID, owner: owner, clock: fixture.clock, maximumIconBytes: maximumImageBytes,
            observe: { try await authority.observe($0) },
            read: reader ?? { file, context, bound in try await read(file, context, bound) },
            publish: { artifact, file, request, expected, batch in
                try await owner.rememberOriginal(artifact, file: file, request: request, expected: expected, batchID: batch)
            },
            decodeIcon: { try CatalogDecodedImage(data: $0) })
        let downloader = ArtifactDownloader(repository: owner, files: files, sources: sources,
            archives: ConfinedArchiveAdapter(files: files, stageParent: spool, clock: fixture.clock),
            rootID: fixture.rootID, stageParent: spool, clock: fixture.clock,
            selection: { _, _, _, _ in throw CocoaError(.fileReadNoPermission) },
            protocolClasses: [ScreenshotHTTP.self], beginAccess: { _ in false }, endAccess: { _ in })
        return ScreenshotsAndPreview(cache: cache, clock: fixture.clock, dimensions: { ($0.width, $0.height) }) {
            try await downloader.captureCatalogScreenshot($0, policy: $1, expected: $2, revalidate: $3)
        }
    }

    func open(_ page: CatalogScreenshotPage, context: CatalogRequestContext, cached: CatalogCachedContent?,
              maximumBytes: Int = CatalogDecodedImage.maximumBytes) async throws -> CatalogScreenshotPreview<CatalogDecodedImage>? {
        let expected = try await revision()
        return try await workflow().open(page, context: context, cached: cached, download: download(), expected: expected,
                                          policy: AcquisitionPolicy(maximumCompressedBytes: UInt64(maximumBytes)))
    }

    func read(_ file: ProtectedFileReference, _ context: CatalogRequestContext, _ bound: Int) async throws -> Data {
        guard file.byteCount <= UInt64(bound) else { throw CocoaError(.fileReadTooLarge) }
        let authorization = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: context.deadline)
        let result = try await files.files(.read(file, leaseDeadline: context.deadline), authorization: authorization)
        guard case .readLease(let lease) = result.outcome else { throw CocoaError(.fileReadUnknown) }
        let output = ScreenshotBytes()
        try await files.withBorrowedFile(lease, authorization: authorization) { output.set(Data($0)) }
        return output.get()
    }
}

private actor ScreenshotCatalogAuthority {
    let scope: Scope
    let corpus: CatalogRevision
    var generation: SourceGeneration
    var freshness = CatalogFreshness.current

    init(scope: Scope, corpus: CatalogRevision) {
        self.scope = scope
        self.corpus = corpus
        generation = corpus.sourceGeneration
    }

    func setFreshness(_ value: CatalogFreshness) { freshness = value }
    func changeGeneration() { generation = .init(rawValue: 2) }

    func observe(_ context: CatalogRequestContext) throws -> (context: CatalogRequestContext, observation: CatalogObservation) {
        let current = CatalogRequestContext(operation: context.operation, scope: scope, generations: ContextGenerations(),
                                            sourceGeneration: generation, deadline: context.deadline)
        let unavailable = Failure(classification: .init(domain: .transport, code: .unavailable, phase: .acquiring,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        return try (current, CatalogObservation(sourceID: corpus.sourceID, lastGoodRevision: corpus,
            freshness: freshness, lastFailure: freshness == .current ? nil : unavailable))
    }
}

private actor ScreenshotReadGate {
    private var worker: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            worker = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitForRead() async {
        if worker == nil { await withCheckedContinuation { observer = $0 } }
    }

    func resumeRead() {
        worker?.resume()
        worker = nil
    }
}

private final class ScreenshotBytes: @unchecked Sendable {
    private var bytes = Data()
    private let lock = NSLock()
    func set(_ value: Data) { lock.withLock { bytes = value } }
    func get() -> Data { lock.withLock { bytes } }
}

private final class ScreenshotHTTP: URLProtocol, @unchecked Sendable {
    private struct Reply {
        let bytes: Data
        var requests = 0
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [URL: Reply] = [:]

    static func install(_ bytes: Data) -> URL {
        let url = URL(string: "https://private-screenshot.invalid/\(UUID().uuidString)")!
        lock.withLock { responses[url] = Reply(bytes: bytes) }
        return url
    }

    static func remove(_ url: URL) { lock.withLock { _ = responses.removeValue(forKey: url) } }
    static func requests(_ url: URL) -> Int { lock.withLock { responses[url]?.requests ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.lock.withLock({
            Self.responses[url]?.requests += 1
            return Self.responses[url]
        }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "image/png", "Content-Length": String(reply.bytes.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
