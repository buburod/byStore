@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@MainActor
final class BSTART0019Tests: XCTestCase {
    func testIconUsesTheCatalogLabelAndProtectsTheOriginalDuringDisplay() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let service = try rig.cache()
        let candidate = try await rig.candidate(Self.icon(), kind: .icon)
        let committed = try await rig.remember(candidate, using: service)
        let received: Void? = try await service.withCached(committed, expected: committed.key, context: candidate.context) { value, freshness in
            guard case .icon(let image, let label) = value else { return XCTFail("Expected icon") }
            XCTAssertEqual(image.width, 2)
            XCTAssertEqual(image.height, 2)
            XCTAssertEqual(label.value, "Private fixture icon description")
            XCTAssertEqual(freshness, .current)
            let request = try rig.originalRequest(committed, context: candidate.context)
            do {
                _ = try await rig.owner.retireOriginal(request, expected: rig.currentStoreRevision(), batchID: UUID())
                XCTFail("An active display permitted retirement")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .userRejected)
            }
        }
        XCTAssertNotNil(received)
        let request = try rig.originalRequest(committed, context: candidate.context)
        let retired = try await rig.owner.retireOriginal(request, expected: rig.currentStoreRevision(), batchID: UUID())
        XCTAssertEqual(retired.disposition, .committed)
        let missed = try await service.withCached(committed, expected: committed.key, context: candidate.context) { _,_ in
            XCTFail("A retired cache entry reached a new display")
            return false
        }
        XCTAssertNil(missed)
        try await rig.store.close()
    }

    func testMarkdownReopensAsBoundedTextWithAnExplicitOfflineStaleObservation() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let notes = "**Release**\n\nReady for review."
        let input = try await rig.candidate(Data(notes.utf8), kind: .markdown)
        let committed = try await rig.remember(input, using: rig.cache())
        try await rig.store.close()
        let reopened = try await rig.fixture.open()
        let reader = try rig.reopening(reopened)
        await reader.authority.setFreshness(.stale)
        let cache = try reader.cache()
        let text = try await cache.withCached(committed, expected: committed.key, context: input.context) { value, freshness in
            XCTAssertEqual(freshness, .stale)
            guard case .markdown(let text) = value else { return "" }
            return text.value
        }
        XCTAssertEqual(text, notes)
        await reader.authority.setFreshness(.unavailable)
        let missed = try await cache.withCached(committed, expected: committed.key, context: input.context) { _,_ in
            XCTFail("A source without a last-good revision produced a hit")
            return false
        }
        XCTAssertNil(missed)
        try await reopened.close()
    }

    func testMalformedCandidatesCannotReplaceLastGoodContent() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let service = try rig.cache()
        let good = try await rig.candidate(Data("Last good release notes".utf8), kind: .markdown)
        let committed = try await rig.remember(good, using: service)
        let goodRevision = try await rig.currentStoreRevision()
        let png = try Self.icon()
        let corruptIcon = try await rig.candidate(Data(png.dropLast(12)), kind: .icon)
        let corruptMarkdown = try await rig.candidate(Data([0xC0, 0xAF]), kind: .markdown)
        for candidate in [corruptIcon, corruptMarkdown] {
            await assertFailure(.invalidInput) { _ = try await rig.remember(candidate, using: service) }
        }
        let unchanged = try await rig.currentStoreRevision()
        XCTAssertEqual(unchanged, goodRevision)
        let text = try await service.withCached(committed, expected: committed.key, context: good.context) { value,_ in
            if case .markdown(let text) = value { return text.value }
            return ""
        }
        XCTAssertEqual(text, "Last good release notes")
        try await rig.store.close()
    }

    func testFingerprintScopeRootAndIndependentCurrentGenerationMustMatch() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let service = try rig.cache()
        let input = try await rig.candidate(Data("Scope-bound notes".utf8), kind: .markdown)
        let cached = try await rig.remember(input, using: service)
        let sameCanonicalURL = try CatalogCacheContentKey(sourceID: rig.sourceID,
            url: XCTUnwrap(URL(string: "https://MEDIA.EXAMPLE.invalid:443/catalog.md?token=private-catalog-query")),
            kind: .markdown, contentDigest: cached.key.contentDigest)
        XCTAssertEqual(cached.key, sameCanonicalURL)
        let wrongURL = try CatalogCacheContentKey(sourceID: rig.sourceID,
            url: XCTUnwrap(URL(string: "https://media.example.invalid/other.md?token=private-catalog-query")),
            kind: .markdown, contentDigest: cached.key.contentDigest)
        await assertFailure(.staleGeneration, redacting: ["private-catalog-query", rig.sourceID.rawValue.uuidString]) {
            _ = try await service.withCached(cached, expected: wrongURL, context: input.context) { _,_ in false }
        }
        let wrongScope = try Scope(installationID: rig.fixture.installation, sourceID: SourceID(UUID()))
        let context = CatalogRequestContext(operation: input.context.operation, scope: wrongScope, generations: input.context.generations,
            sourceGeneration: input.context.sourceGeneration, deadline: input.context.deadline)
        await assertFailure(.staleGeneration) {
            _ = try await service.withCached(cached, expected: cached.key, context: context) { _,_ in false }
        }
        let wrongRoot = try CatalogCachedContent(key: cached.key, revision: cached.revision, rootID: UUID(), artifact: cached.artifact)
        await assertFailure(.staleGeneration) {
            _ = try await service.withCached(wrongRoot, expected: cached.key, context: input.context) { _,_ in false }
        }
        await rig.authority.changeGeneration()
        await assertFailure(.staleGeneration) {
            _ = try await service.withCached(cached, expected: cached.key, context: input.context) { _,_ in false }
        }
        XCTAssertFalse(String(reflecting: cached).contains("private-catalog-query"))
        try await rig.store.close()
    }

    func testCorruptReadAndLateSourceChangeReleaseBorrowWithoutDelivery() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let input = try await rig.candidate(Data("nospill".utf8), kind: .markdown)
        let cached = try await rig.remember(input, using: rig.cache())
        let corrupt = try rig.cache(read: { _,_,_ in Data("badcopy".utf8) })
        await assertFailure(.integrityFailure) {
            _ = try await corrupt.withCached(cached, expected: cached.key, context: input.context) { _,_ in
                XCTFail("Corrupt bytes reached the display")
                return false
            }
        }
        let late = try rig.cache(read: { reference, context, bound in
            let bytes = try await rig.read(reference, context, bound)
            await rig.authority.changeGeneration()
            return bytes
        })
        await assertFailure(.staleGeneration) {
            _ = try await late.withCached(cached, expected: cached.key, context: input.context) { _,_ in
                XCTFail("A stale read reached the display")
                return false
            }
        }
        let retired = try await rig.owner.retireOriginal(rig.originalRequest(cached, context: input.context),
                                                         expected: rig.currentStoreRevision(), batchID: UUID())
        XCTAssertEqual(retired.disposition, .committed)
        try await rig.store.close()
    }

    func testCancelledReadDrainsTheOriginalLeaseBeforeRetirement() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let input = try await rig.candidate(Data("cancelled display".utf8), kind: .markdown)
        let cached = try await rig.remember(input, using: rig.cache())
        let gate = CatalogCacheReadGate()
        let service = try rig.cache(read: { reference, context, bound in
            let bytes = try await rig.read(reference, context, bound)
            await gate.pause()
            return bytes
        })
        let pending = Task {
            try await service.withCached(cached, expected: cached.key, context: input.context) { _,_ in
                XCTFail("Late result reached a cancelled display")
                return false
            }
        }
        await gate.waitForRead()
        pending.cancel()
        await assertFailure(.userRejected) {
            _ = try await rig.owner.retireOriginal(rig.originalRequest(cached, context: input.context),
                                                   expected: rig.currentStoreRevision(), batchID: UUID())
        }
        await gate.resumeRead()
        await assertFailure(.cancelled) { _ = try await pending.value }
        let retired = try await rig.owner.retireOriginal(rig.originalRequest(cached, context: input.context),
                                                         expected: rig.currentStoreRevision(), batchID: UUID())
        XCTAssertEqual(retired.disposition, .committed)
        try await rig.store.close()
    }

    func testIconWithoutAccessibilityAndOverLimitMarkdownAreRejected() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let icon = try await rig.candidate(Self.icon(), kind: .icon)
        XCTAssertThrowsError(try CatalogCachedContent(key: icon.content.key, revision: icon.content.revision,
            rootID: icon.content.rootID, artifact: icon.content.artifact)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let tooLong = try await rig.candidate(Data(repeating: 65, count: CatalogText.maximumUTF8Count + 1), kind: .markdown)
        let service = try rig.cache()
        await assertFailure(.invalidInput) { _ = try await rig.remember(tooLong, using: service) }
        let revision = try await rig.currentStoreRevision()
        XCTAssertEqual(revision.value, 0)
        try await rig.store.close()
    }

    func testExpiredRequestDoesNotReadAndStorageFailurePreservesLastGood() async throws {
        let rig = try await CatalogCacheFixture()
        defer { rig.fixture.cleanup() }
        let good = try await rig.candidate(Data("Last good document".utf8), kind: .markdown)
        let saved = try await rig.remember(good, using: rig.cache())
        let before = try await rig.currentStoreRevision()
        let expired = CatalogRequestContext(operation: good.context.operation, scope: good.context.scope,
            generations: good.context.generations, sourceGeneration: good.context.sourceGeneration,
            deadline: .init(instant: rig.fixture.clock.now()))
        let unreadable = try rig.cache(read: { _, _, _ in
            XCTFail("An expired request opened protected bytes")
            throw CocoaError(.fileReadNoPermission)
        })
        await assertFailure(.deadlineExceeded) {
            _ = try await unreadable.withCached(saved, expected: saved.key, context: expired) { _,_ in false }
        }
        let failed = try rig.cache(publish: { _, _, request, _, _ in
            throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure,
                phase: .committing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: request.operation.operationID, attemptID: request.operation.attemptID, scope: request.scope)
        })
        let candidate = try await rig.candidate(Data("Private replacement document".utf8), kind: .markdown)
        await assertFailure(.persistenceFailure, redacting: ["Private replacement document", "private-catalog-query"]) {
            _ = try await rig.remember(candidate, using: failed)
        }
        let after = try await rig.currentStoreRevision()
        XCTAssertEqual(before, after)
        let retained = try await rig.cache().withCached(saved, expected: saved.key, context: good.context) { value,_ in
            if case .markdown(let text) = value { return text.value }
            XCTFail("Expected Markdown")
            return ""
        }
        XCTAssertEqual(retained, "Last good document")
        try await rig.store.close()
    }

    private static func icon() throws -> Data {
        let graphics = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        graphics.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: 1)
        graphics.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try XCTUnwrap(graphics.makeImage())
        let output = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return output as Data
    }

    private func assertFailure(_ expected: FailureCode, redacting: [String] = [], _ action: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await action()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, expected, file: file, line: line)
            for value in redacting {
                XCTAssertFalse(String(describing: error).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(value), file: file, line: line)
            }
        }
    }
}

private struct CatalogCacheFixture: Sendable {
    typealias Cache = CatalogIconAndMarkdownCache<CatalogDecodedImage>
    struct Candidate: Sendable {
        let content: CatalogCachedContent
        let context: CatalogRequestContext
        let file: ProtectedFileReference
    }

    let fixture: ArtifactRepositoryFixture
    let store: PrivateStore
    let owner: ArtifactsRepository
    let sourceID: SourceID
    let scope: Scope
    let revision: CatalogRevision
    let authority: CatalogCacheAuthorityFixture

    init() async throws {
        let fixture = try ArtifactRepositoryFixture()
        let store = try await fixture.open()
        let sourceID = SourceID(UUID())
        let scope = try Scope(installationID: fixture.installation, sourceID: sourceID)
        let revision = try CatalogRevision(sourceID: sourceID, revision: 1, sourceGeneration: .init(rawValue: 1),
                                           corpusDigest: .init(bytes: Data(repeating: 73, count: 32)))
        self.init(fixture: fixture, store: store, scope: scope, revision: revision,
                  authority: CatalogCacheAuthorityFixture(scope: scope, revision: revision))
    }

    private init(fixture: ArtifactRepositoryFixture, store: PrivateStore, scope: Scope, revision: CatalogRevision,
                 authority: CatalogCacheAuthorityFixture) {
        self.fixture = fixture
        self.store = store
        owner = fixture.owner(store)
        sourceID = revision.sourceID
        self.scope = scope
        self.revision = revision
        self.authority = authority
    }

    func reopening(_ reopened: PrivateStore) throws -> Self {
        Self(fixture: fixture, store: reopened, scope: scope, revision: revision, authority: authority)
    }

    func candidate(_ bytes: Data, kind: CatalogCacheContentKind) async throws -> Candidate {
        let context = CatalogRequestContext(operation: fixture.newOperation(), scope: scope, generations: fixture.generations,
                                            sourceGeneration: revision.sourceGeneration, deadline: fixture.deadline)
        let (artifact, file) = try await fixture.place(bytes, operation: context.operation, kind: kind.rawValue, in: scope)
        let key = try CatalogCacheContentKey(sourceID: sourceID,
            url: XCTUnwrap(URL(string: "https://media.example.invalid/catalog.md?token=private-catalog-query")),
            kind: kind, contentDigest: artifact.id.digest)
        let content = try CatalogCachedContent(key: key, revision: revision, rootID: file.rootID, artifact: artifact,
                                               accessibilityLabel: CatalogText("Private fixture icon description"))
        return Candidate(content: content, context: context, file: file)
    }

    func cache(read reader: Cache.Read? = nil, publish publisher: Cache.Publish? = nil) throws -> Cache {
        try Cache(rootID: fixture.rootID, owner: owner, clock: fixture.clock, maximumIconBytes: CatalogDecodedImage.maximumBytes,
            observe: { try await authority.observe($0) },
            read: reader ?? { file, context, bound in try await read(file, context, bound) },
            publish: publisher ?? { artifact, file, request, expected, batch in
                try await owner.rememberOriginal(artifact, file: file, request: request, expected: expected, batchID: batch)
            },
            decodeIcon: { try CatalogDecodedImage(data: $0) })
    }

    func remember(_ candidate: Candidate, using cache: Cache) async throws -> CatalogCachedContent {
        try await cache.remember(candidate.content, file: candidate.file, context: candidate.context,
                                 expected: currentStoreRevision(), batchID: UUID())
    }

    func currentStoreRevision() async throws -> StoreRevision {
        try await store.revision(for: scope, generations: fixture.generations)
    }

    func originalRequest(_ content: CatalogCachedContent, context: CatalogRequestContext) throws -> OriginalPayloadRequest {
        try OriginalPayloadRequest(artifactID: content.artifact.id, byteCount: content.artifact.byteCount,
            operation: context.operation, scope: context.scope, generations: context.generations, deadline: context.deadline)
    }

    func read(_ file: ProtectedFileReference, _ context: CatalogRequestContext, _ bound: Int) async throws -> Data {
        guard file.byteCount <= UInt64(bound) else { throw CocoaError(.fileReadTooLarge) }
        let scope = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: context.deadline)
        let opened = try await fixture.files.files(.read(file, leaseDeadline: context.deadline), authorization: scope)
        guard case .readLease(let lease) = opened.outcome else { throw CocoaError(.fileReadUnknown) }
        let bytes = CatalogCacheTestBytes()
        let collect: @Sendable (UnsafeRawBufferPointer) -> Void = { bytes.set(Data($0)) }
        try await fixture.files.withBorrowedFile(lease, authorization: scope, using: collect)
        return bytes.get()
    }
}

private actor CatalogCacheAuthorityFixture {
    let scope: Scope
    let revision: CatalogRevision
    var generation: SourceGeneration
    var freshness = CatalogFreshness.current

    init(scope: Scope, revision: CatalogRevision) {
        self.scope = scope
        self.revision = revision
        generation = revision.sourceGeneration
    }

    func setFreshness(_ value: CatalogFreshness) { freshness = value }

    func changeGeneration() {
        generation = .init(rawValue: 2)
    }

    func observe(_ context: CatalogRequestContext) throws -> (context: CatalogRequestContext, observation: CatalogObservation) {
        let current = CatalogRequestContext(operation: context.operation, scope: scope, generations: ContextGenerations(),
            sourceGeneration: generation, deadline: context.deadline)
        let error = Failure(classification: .init(domain: .transport, code: .unavailable, phase: .acquiring,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
        let observation = try CatalogObservation(sourceID: revision.sourceID, lastGoodRevision: freshness == .unavailable ? nil : revision,
            freshness: freshness, lastFailure: freshness == .current ? nil : error)
        return (current, observation)
    }
}

private actor CatalogCacheReadGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            waiting = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitForRead() async {
        if waiting != nil { return }
        await withCheckedContinuation { observer = $0 }
    }

    func resumeRead() {
        waiting?.resume()
        waiting = nil
    }
}

private final class CatalogCacheTestBytes: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func set(_ bytes: Data) { lock.withLock { data = bytes } }
    func get() -> Data { lock.withLock { data } }
}
