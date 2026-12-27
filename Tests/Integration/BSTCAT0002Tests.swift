@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0002Tests: XCTestCase {
    func testRoutePreservesTheNestedURLAndCanonicalSourceIdentity() throws {
        let f = try SourceLinkFixture()
        let context = f.context()
        let address = "https://EXAMPLE.test:443/section/../Feed?tag=private-link%26text&tag=second#preview"
        let parsed = try DeepLinkSourceAddition(f.link(address, route: "ByStore://SOURCE/", field: "URL"), context: context)
        XCTAssertEqual(parsed.input.url.absoluteString, address)
        XCTAssertEqual(parsed.input.context, context)
        XCTAssertEqual(parsed.sourceIdentity.normalizedURL.rawValue, "https://example.test/Feed?tag=private-link%26text&tag=second")
        XCTAssertFalse(String(describing: parsed).contains("private-link"))
        XCTAssertFalse(String(reflecting: parsed).contains("private-link"))

        let local = try DeepLinkSourceAddition(f.link("http://[::1]:8080/Feed"), context: context)
        XCTAssertEqual(local.sourceIdentity.normalizedURL.rawValue, "http://[::1]:8080/Feed")
        let international = try DeepLinkSourceAddition(f.link("https://bücher.example/Feed"), context: context)
        XCTAssertEqual(international.sourceIdentity.normalizedURL.rawValue, "https://xn--bcher-kva.example/Feed")

        let encodedKey = f.link(address).replacingOccurrences(of: "?url=", with: "?%75rl=")
        let equivalent = try DeepLinkSourceAddition(encodedKey, context: context)
        XCTAssertEqual(equivalent, parsed)
    }

    func testMalformedAmbiguousAndOversizedLinksFailAtIntake() async throws {
        let f = try SourceLinkFixture()
        let target = "https://example.test/Feed?tag=private-link"
        let valid = f.link(target)
        let bad = [
            f.link(target, route: "https://bystore.example/source"),
            f.link(target, route: "bystore://install"),
            f.link(target, route: "bystore://source/private-link"),
            f.link(target, route: "bystore://person@source"),
            f.link(target, route: "bystore://source:"),
            f.link(target, route: "bystore://source:8443"),
            f.link(target, field: "other"),
            "bystore://source",
            "bystore://source?url=",
            valid + "&url=https://other.example/Feed",
            valid + "&unknown=private-link",
            valid + "#private-link",
            f.link("file:///private-link"),
            f.link("https://user:private-link@example.test/Feed"),
            f.link("https://example.test/private-link%oops"),
            f.link("https://example.test/private-link\nmore"),
            f.link("https://example.test/") + String(repeating: "a", count: SourceURLIdentity.maximumURLUTF8Count),
            "bystore://source?url=https%253A%252F%252Fexample.test",
            "bystore://source?url=https%3A%2F%2Fexample.test%incomplete",
        ]
        for value in bad {
            await expect(.invalidInput) { _ = try DeepLinkSourceAddition(value, context: f.context()) }
        }
        let origin = "https://example.test/"
        let count = SourceURLIdentity.maximumURLUTF8Count - origin.utf8.count
        let exact = try DeepLinkSourceAddition(f.link(origin + String(repeating: "a", count: count)), context: f.context())
        XCTAssertEqual(exact.input.url.absoluteString.utf8.count, SourceURLIdentity.maximumURLUTF8Count)
    }

    func testPreviewAndExplicitConsentCommitTheExactSourceWithoutChangingDiscovery() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let discovered = try SourceDiscoveryFeed(version: 1,
            recommended: [SourceDiscoveryEntry(identifier: "fixture-recommendation")], blocked: [])
        let previous = try await f.commitDiscovery(discovered, to: opened.repository)
        let effects = SourceLinkEffects()
        let owner = f.owner(opened.repository, effects: effects)
        let pending = try f.pending("https://catalog.example/Feed?proof=private-link")
        let initialCounts = await effects.counts()
        XCTAssertEqual(initialCounts, .init(reads: 0, writes: 0))
        let preview = try await pending.prepareReview(using: owner, policy: f.policy(for: pending, bypassCache: true))
        let previewCounts = await effects.counts()
        XCTAssertEqual(previewCounts, .init(reads: 1, writes: 0))
        let anonymousRequest = await effects.lastRequest()
        XCTAssertEqual(anonymousRequest?.input, pending.input)
        XCTAssertEqual(anonymousRequest?.policy.responseCachingDisabled, true)

        XCTAssertEqual(preview.candidate.requestIdentity, pending.sourceIdentity)
        XCTAssertEqual(preview.candidate.context, pending.input.context)
        let invisible = try await opened.repository.source(preview.sourceID, deadline: f.deadline)
        XCTAssertNil(invisible)
        let choice = try f.consent(preview, trust: .metadataOnly)
        let result = try await owner.add(preview, consent: choice, batchID: UUID())
        XCTAssertEqual(result.admittedSourceID, preview.sourceID)
        let finalCounts = await effects.counts()
        XCTAssertEqual(finalCounts, .init(reads: 1, writes: 1))
        let current = try await opened.repository.discoverySnapshot(for: f.scope, before: f.deadline)
        XCTAssertEqual(current.feed, previous.feed)
        XCTAssertEqual(current.defaultSourceIDs, ["fixture-recommendation"])
        XCTAssertEqual(current.revision, try previous.revision.successor())
        try await opened.store.close()

        let reopened = try await f.open()
        let stored = try await reopened.repository.source(preview.sourceID, deadline: f.deadline)
        XCTAssertEqual(stored?.requested, pending.sourceIdentity)
        XCTAssertEqual(stored?.trust, .metadataOnly)
        XCTAssertEqual(stored?.decisionID, choice.decisionID)
        XCTAssertEqual(stored?.lastGood?.corpusDigest, preview.candidate.revision)
        XCTAssertFalse(String(reflecting: stored).contains("private-link"))
        try await reopened.store.close()
    }

    func testDeclinedExpiredAndOtherPreviewDecisionsHaveNoAuthority() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let effects = SourceLinkEffects()
        let owner = f.owner(opened.repository, effects: effects)
        let first = try f.pending("https://first.example/private-link")
        let other = try f.pending("https://other.example/private-link")
        let before = try await opened.repository.revision(deadline: f.deadline)
        let preview = try await first.prepareReview(using: owner, policy: f.policy(for: first))
        let unrelated = try await other.prepareReview(using: owner, policy: f.policy(for: other))
        let unrelatedConsent = try f.consent(unrelated, trust: .metadataAndReleaseSelection)
        let blocked = try f.consent(preview, trust: .blocked)
        let expired = try f.consent(preview, trust: .metadataOnly, expires: .init(instant: f.clock.now()))
        await expect(.staleGeneration) { _ = try await owner.add(preview, consent: unrelatedConsent, batchID: UUID()) }
        await expect(.userRejected) { _ = try await owner.add(preview, consent: blocked, batchID: UUID()) }
        await expect(.deadlineExceeded) { _ = try await owner.add(preview, consent: expired, batchID: UUID()) }
        let observed = await effects.counts()
        XCTAssertEqual(observed, .init(reads: 2, writes: 0))
        let unchanged = try await opened.repository.revision(deadline: f.deadline)
        XCTAssertEqual(unchanged, before)
        try await opened.store.close()
    }

    func testIndependentDuplicateReviewsCannotCreateTwoSourceRows() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let effects = SourceLinkEffects()
        let owner = f.owner(opened.repository, effects: effects)
        let link = try f.pending("https://canonical.example:443/Dir/../Feed")
        let alias = try f.pending("https://canonical.example/Feed")
        XCTAssertEqual(link.sourceIdentity, alias.sourceIdentity)
        let prior = try await opened.repository.revision(deadline: f.deadline)
        let a = try await link.prepareReview(using: owner, policy: f.policy(for: link))
        let b = try await alias.prepareReview(using: owner, policy: f.policy(for: alias))
        XCTAssertNotEqual(a.sourceID, b.sourceID)
        let firstConsent = try f.consent(a, trust: .metadataAndReleaseSelection)
        let secondConsent = try f.consent(b, trust: .metadataOnly)
        async let first = Self.attempt(owner, a, firstConsent)
        async let second = Self.attempt(owner, b, secondConsent)
        let outcomes = await [first, second]
        let accepted = outcomes.compactMap { try? $0.get() }.compactMap(\.admittedSourceID)
        XCTAssertEqual(accepted.count, 1)
        let rejected = outcomes.compactMap { outcome -> FailureCode? in
            if case .failure(let error) = outcome { return (error as? Failure)?.code }
            return nil
        }
        XCTAssertEqual(rejected.count, 1)
        XCTAssertTrue(rejected.allSatisfy { [.duplicateIdentity, .staleGeneration, .conflictingIdentity].contains($0) })
        let current = try await opened.repository.sourceAdmissionSnapshot(context: f.context())
        XCTAssertEqual(current.registry.entries.map(\.sourceID), accepted)
        XCTAssertEqual(current.revision, try prior.successor())
        await expect(.duplicateIdentity) { _ = try await alias.prepareReview(using: owner, policy: f.policy(for: alias)) }
        try await opened.store.close()
    }

    func testRedirectBlockingAndMalformedFeedsPreserveTheLastGoodRegistry() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let deniedURL = try XCTUnwrap(URL(string: "https://denied.example/Feed"))
        let deniedEntry = try SourceDiscoveryEntry(identifier: "blocked-feed", sourceURL: deniedURL)
        let feed = try SourceDiscoveryFeed(version: 1, recommended: [], blocked: [deniedEntry])
        let prior = try await f.commitDiscovery(feed, to: opened.repository)
        let effects = SourceLinkEffects()
        let candidate = try f.pending("https://example.test/Feed")
        let denied = try f.pending(deniedURL.absoluteString)
        let blockedOwner = f.owner(opened.repository, effects: effects, redirect: deniedURL)
        await expect(.userRejected) { _ = try await denied.prepareReview(using: blockedOwner, policy: f.policy(for: denied)) }
        let beforeRedirect = await effects.counts()
        XCTAssertEqual(beforeRedirect, .init(reads: 0, writes: 0))
        await expect(.userRejected) { _ = try await candidate.prepareReview(using: blockedOwner, policy: f.policy(for: candidate)) }

        let malformed = f.owner(opened.repository, effects: effects, body: Data("private-link-invalid-json".utf8))
        await expect(.invalidInput) { _ = try await candidate.prepareReview(using: malformed, policy: f.policy(for: candidate)) }
        let after = try await opened.repository.discoverySnapshot(for: f.scope, before: f.deadline)
        XCTAssertEqual(after, prior)
        let counts = await effects.counts()
        XCTAssertEqual(counts, .init(reads: 2, writes: 0))
        try await opened.store.close()
    }

    func testWrongScopeDeadlineAndCancellationNeverPublishAPreview() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let effects = SourceLinkEffects()
        let owner = f.owner(opened.repository, effects: effects)
        let pending = try f.pending("https://catalog.example/private-link")
        let wrongPolicy = try FetchPolicy(context: f.context(), expectedRevision: 0)
        await expect(.staleGeneration) { _ = try await pending.prepareReview(using: owner, policy: wrongPolicy) }
        let foreign = try f.pending("https://catalog.example/private-link",
            context: f.context(scope: Scope(installationID: .init(UUID()))))
        await expect(.staleGeneration) { _ = try await foreign.prepareReview(using: owner, policy: f.policy(for: foreign)) }
        let expired = try f.pending("https://catalog.example/private-link",
            context: f.context(deadline: .init(instant: f.clock.now())))
        await expect(.deadlineExceeded) { _ = try await expired.prepareReview(using: owner, policy: f.policy(for: expired)) }

        let policy = try f.policy(for: pending)
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pending.prepareReview(using: owner, policy: policy)
        }
        await expect(.cancelled) { _ = try await early.value }
        let before = await effects.counts()
        XCTAssertEqual(before, .init(reads: 0, writes: 0))
        let lateOwner = f.owner(opened.repository, effects: effects, cancelAfterRead: true)
        let late = Task { try await pending.prepareReview(using: lateOwner, policy: policy) }
        await expect(.cancelled) { _ = try await late.value }
        let after = await effects.counts()
        XCTAssertEqual(after, .init(reads: 1, writes: 0))
        let view = try await opened.repository.sourceAdmissionSnapshot(context: f.context())
        XCTAssertTrue(view.registry.entries.isEmpty)
        try await opened.store.close()
    }

    func testStorageFailureAndUncertainCommitNeverPublishOrRedispatch() async throws {
        let f = try SourceLinkFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let effects = SourceLinkEffects()
        let owner = f.owner(opened.repository, effects: effects)
        let pending = try f.pending("https://catalog.example/private-link")
        let policy = try f.policy(for: pending)
        let baseline = try await opened.repository.revision(deadline: f.deadline)

        let rejected = try await pending.prepareReview(using: owner, policy: policy)
        await opened.store.armFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) {
            _ = try await owner.add(rejected, consent: f.consent(rejected, trust: .metadataOnly), batchID: UUID())
        }
        let absent = try await opened.repository.source(rejected.sourceID, deadline: f.deadline)
        XCTAssertNil(absent)

        let unknown = try await pending.prepareReview(using: owner, policy: policy)
        let decision = try f.consent(unknown, trust: .metadataOnly)
        let batch = UUID()
        await opened.store.armFaultForTesting(.unknownBeforeSave)
        let result = try await owner.add(unknown, consent: decision, batchID: batch)
        guard case .unknown(let failure) = result.receipt.disposition else { return XCTFail("Expected reconciliation.") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.operationID, pending.input.context.operation.operationID)
        XCTAssertEqual(failure.attemptID, pending.input.context.operation.attemptID)
        XCTAssertEqual(result.receipt.batchID, batch)
        XCTAssertEqual(result.proposedSourceID, unknown.sourceID)
        XCTAssertNil(result.admittedSourceID)
        await expect(.unavailable) { _ = try await owner.add(unknown, consent: decision, batchID: UUID()) }
        let counts = await effects.counts()
        XCTAssertEqual(counts, .init(reads: 2, writes: 2))
        try await opened.store.close()

        let reopened = try await f.open()
        let state = try await reopened.repository.sourceAdmissionSnapshot(context: f.context())
        XCTAssertEqual(state.revision, baseline)
        XCTAssertTrue(state.registry.entries.isEmpty)
        try await reopened.store.close()
    }

    private nonisolated static func attempt(_ owner: SourceAddValidation, _ preview: ValidatedSourceAddition,
                                            _ consent: SourceConsent) async -> Result<SourceAdmissionResult, any Error> {
        do {
            return .success(try await owner.add(preview, consent: consent, batchID: UUID()))
        } catch {
            return .failure(error)
        }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-link"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-link"), file: file, line: line)
        }
    }
}

private struct SourceLinkFixture: Sendable {
    let root: URL
    let scope: Scope
    let schema: StoreSchema
    let installation = InstallationID(UUID())
    let clock = SourceLinkClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0002-" + UUID().uuidString)
        scope = try Scope(installationID: installation)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
    }

    func context(scope: Scope? = nil, deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope ?? self.scope, generations: .init(), sourceGeneration: .init(rawValue: 1), deadline: deadline ?? self.deadline)
    }

    func pending(_ address: String, context: CatalogRequestContext? = nil) throws -> DeepLinkSourceAddition {
        try DeepLinkSourceAddition(link(address), context: context ?? self.context())
    }

    func link(_ address: String, route: String = "bystore://source", field: String = "url") -> String {
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: field, value: address)]
        return route + "?" + (query.percentEncodedQuery ?? "")
    }

    func policy(for pending: DeepLinkSourceAddition, bypassCache: Bool = false) throws -> FetchPolicy {
        try FetchPolicy(context: pending.input.context, expectedRevision: 0, responseCachingDisabled: bypassCache)
    }

    func consent(_ proposal: ValidatedSourceAddition, trust: SourceTrustChoice,
                 expires: MonotonicDeadline? = nil) throws -> SourceConsent {
        try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: trust,
            context: proposal.candidate.context, expiresAt: expires ?? deadline)
    }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw SourceLinkFixtureError.unavailable }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: SourceLinkFixtureFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return (store, try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts, clock: clock))
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func commitDiscovery(_ feed: SourceDiscoveryFeed, to repository: CatalogRepository) async throws -> SourceDiscoverySnapshot {
        _ = try await repository.commitDiscovery(feed, replacing: repository.revision(deadline: deadline),
            context: context(), batchID: UUID())
        return try await repository.discoverySnapshot(for: scope, before: deadline)
    }

    func owner(_ repository: CatalogRepository, effects: SourceLinkEffects,
               body: Data = Data(#"{"name":"Fixture","apps":[]}"#.utf8), redirect: URL? = nil,
               cancelAfterRead: Bool = false) -> SourceAddValidation {
        SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, policy in
                await effects.record(input, policy)
                if cancelAfterRead { withUnsafeCurrentTask { $0?.cancel() } }
                guard let redirect else { return SourceFeedResponse(data: body, finalURL: input.url) }
                let hop = try SourceRedirectEvidence(from: SourceURLIdentity(normalizing: input.url),
                    to: SourceURLIdentity(normalizing: redirect), statusCode: 302)
                return SourceFeedResponse(data: body, finalURL: redirect, redirects: [hop])
            },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                await effects.recordWrite()
                return try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
    }
}

private actor SourceLinkEffects {
    struct Counts: Equatable, Sendable {
        let reads: Int
        let writes: Int
    }

    private var requests: [(input: SourceInput, policy: FetchPolicy)] = []
    private var writes = 0

    func record(_ input: SourceInput, _ policy: FetchPolicy) { requests.append((input, policy)) }
    func recordWrite() { writes += 1 }
    func counts() -> Counts { Counts(reads: requests.count, writes: writes) }
    func lastRequest() -> (input: SourceInput, policy: FetchPolicy)? { requests.last }
}

private struct SourceLinkClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private enum SourceLinkFixtureError: Error { case unavailable }

private struct SourceLinkFixtureFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw SourceLinkFixtureError.unavailable
    }
}
