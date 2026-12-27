@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0005Tests: XCTestCase {
    func testConsentedSourceAndFirstCatalogCommitTogetherAndReopen() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let input = try fixture.input()
        let final = try fixture.url("https://cdn.example/Current.json")
        let redirect = try fixture.redirect(input.url, final)
        let validators = try CatalogHTTPValidators(entityTag: "\"private-admission-etag\"")
        let response = SourceFeedResponse(data: fixture.feed(), finalURL: final, redirects: [redirect],
                                          validators: validators)
        let workflow = fixture.workflow(first.repository) { _, policy in
            XCTAssertFalse(policy.responseCachingDisabled)
            return response
        }
        let baseline = try await first.repository.revision(deadline: fixture.deadline)
        let proposal = try await workflow.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0))
        XCTAssertEqual(proposal.candidate.redirects, [redirect])
        XCTAssertEqual(proposal.candidate.finalIdentity, try SourceURLIdentity(normalizing: final))
        XCTAssertEqual(proposal.feed.originalFeed, response.data)
        XCTAssertEqual(proposal.feed.payloadDigest, proposal.candidate.revision)
        XCTAssertEqual(proposal.feed.groupID?.rawValue, "private-admission-group")
        for value in [String(reflecting: proposal), String(reflecting: response), String(reflecting: proposal.feed)] {
            XCTAssertFalse(value.contains("private-admission"))
        }
        let stagedRevision = try await first.repository.revision(deadline: fixture.deadline)
        let stagedSource = try await first.repository.source(proposal.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(stagedRevision, baseline)
        XCTAssertNil(stagedSource)

        let batch = UUID()
        let consent = try fixture.consent(proposal)
        let result = try await workflow.add(proposal, consent: consent, batchID: batch)
        XCTAssertEqual(result.admittedSourceID, proposal.sourceID)
        XCTAssertEqual(result.receipt.disposition, .committed)
        XCTAssertEqual(result.receipt.batchID, batch)
        XCTAssertEqual(result.receipt.expectedRevision, baseline)
        XCTAssertEqual(result.receipt.resultingRevision, try baseline.successor())
        let source = try await first.repository.source(proposal.sourceID, deadline: fixture.deadline)
        let committed = try XCTUnwrap(source)
        XCTAssertEqual(committed.originalURL, input.url)
        XCTAssertEqual(committed.finalIdentity, proposal.candidate.finalIdentity)
        XCTAssertEqual(committed.trust, .metadataOnly)
        XCTAssertEqual(committed.decisionID, consent.decisionID)
        XCTAssertEqual(committed.validators, validators)
        XCTAssertEqual(committed.lastGood?.corpusDigest, proposal.feed.payloadDigest)
        XCTAssertEqual(committed.applications.count, 1)
        XCTAssertEqual(committed.releases.count, 1)
        try await first.store.close()

        let reopened = try await fixture.open()
        let revision = try await reopened.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(revision, result.receipt.resultingRevision)
        let restored = try await reopened.repository.source(proposal.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(restored, committed)
        let key = try XCTUnwrap(committed.applications.first)
        let appScope = try Scope(installationID: fixture.installation, appID: .catalog(key), sourceID: proposal.sourceID)
        let context = fixture.context(scope: appScope)
        let app = try await reopened.repository.application(key, context: context)
        XCTAssertEqual(app?.name.value, "Example app")
        XCTAssertEqual(app?.revision, committed.lastGood)
        let corpus = try XCTUnwrap(committed.lastGood)
        let query = try ReleaseQuery(sourceApplication: key, targetOS: CatalogOSVersion("15.0"), platform: .init("ios"),
                                     catalogRevision: corpus, context: context)
        let releases = try await reopened.repository.releases(query)
        XCTAssertEqual(releases.map(\.key.version.rawValue), ["1.0"])
        XCTAssertEqual(releases.map(\.key), committed.releases)
        XCTAssertEqual(releases.first?.sourceAppID, app?.id)
        let release = try XCTUnwrap(releases.first)
        let target = try TargetCompatibility(sourceApplication: key, operatingSystem: query.targetOS,
            platform: query.platform, catalogRevision: corpus, context: context,
            download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: corpus.corpusDigest)))
        await expect(.userRejected) {
            _ = try await reopened.repository.select(release.id, target: target, expected: revision, batchID: UUID())
        }
        let unchanged = try await reopened.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(unchanged, revision)
        try await reopened.store.close()
    }

    func testDuplicateNormalizedURLFinalURLAndSourceIDPreserveIndependentGroupAndCacheChoice() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let initial = try fixture.input()
        let endpoint = try fixture.url("https://mirror.example/catalog")
        let firstHop = try fixture.redirect(initial.url, endpoint)
        let hits = AdmissionCounter()
        let workflow = fixture.workflow(process.repository) { input, _ in
            await hits.increment()
            return SourceFeedResponse(data: fixture.feed(), finalURL: endpoint,
                                      redirects: input.url == initial.url ? [firstHop] : [try fixture.redirect(input.url, endpoint)])
        }
        let accepted = try await workflow.preview(initial, policy: FetchPolicy(context: initial.context, expectedRevision: 0))
        _ = try await workflow.add(accepted, consent: fixture.consent(accepted), batchID: UUID())
        let before = try await process.repository.revision(deadline: fixture.deadline)
        let canonicalDuplicate = try fixture.input("https://SOURCE.example:443/Feed?token=private-admission-url")
        let exactFinal = try fixture.input(endpoint.absoluteString)
        let different = try fixture.input("https://other.example/Feed")
        for input in [canonicalDuplicate, exactFinal] {
            await expect(.duplicateIdentity) {
                _ = try await workflow.preview(input, policy: .init(context: input.context, expectedRevision: 0))
            }
        }
        let preflightReads = await hits.value
        XCTAssertEqual(preflightReads, 1)
        await expect(.duplicateIdentity) {
            _ = try await workflow.preview(different, policy: .init(context: different.context, expectedRevision: 0),
                                           sourceID: accepted.sourceID)
        }
        await expect(.duplicateIdentity) {
            _ = try await workflow.preview(different, policy: .init(context: different.context, expectedRevision: 0))
        }
        let after = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        let validators = try CatalogHTTPValidators(entityTag: "\"private-admission-etag\"")
        let isolated = fixture.workflow(process.repository) { input, policy in
            XCTAssertTrue(policy.responseCachingDisabled)
            return SourceFeedResponse(data: fixture.feed(), finalURL: input.url, validators: validators)
        }
        let next = try await isolated.preview(different,
            policy: .init(context: different.context, expectedRevision: 0, responseCachingDisabled: true))
        XCTAssertEqual(next.candidate.declaredGroupID, accepted.candidate.declaredGroupID)
        let added = try await isolated.add(next, consent: fixture.consent(next), batchID: UUID())
        XCTAssertEqual(added.admittedSourceID, next.sourceID)
        let saved = try await process.repository.source(next.sourceID, deadline: fixture.deadline)
        XCTAssertNotNil(saved?.lastGood)
        XCTAssertNil(saved?.validators)
        try await process.store.close()
    }

    func testBlockedRequestAndRedirectCannotEnterAndNewBlockInvalidatesPreview() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let input = try fixture.input()
        let destination = try fixture.url("https://mirror.example/catalog")
        let hop = try fixture.redirect(input.url, destination)
        let hits = AdmissionCounter()
        let workflow = fixture.workflow(process.repository) { _, _ in
            await hits.increment()
            return SourceFeedResponse(data: fixture.feed(), finalURL: destination, redirects: [hop])
        }
        let policy = try FetchPolicy(context: input.context, expectedRevision: 0)
        let preview = try await workflow.preview(input, policy: policy)
        let prior = try await process.repository.revision(deadline: fixture.deadline)
        let denial = try SourceDiscoveryEntry(identifier: "private-admission-denied", sourceURL: destination)
        let block = try SourceDiscoveryFeed(version: 1, recommended: [], blocked: [denial])
        let updated = try await process.repository.commitDiscovery(block, replacing: prior,
            context: fixture.context(), batchID: UUID())
        await expect(.userRejected) {
            _ = try await workflow.add(preview, consent: fixture.consent(preview), batchID: UUID())
        }
        await expect(.userRejected) {
            _ = try await workflow.preview(input, policy: policy)
        }
        let fetches = await hits.value
        XCTAssertEqual(fetches, 2)
        let direct = try fixture.input(destination.absoluteString)
        await expect(.userRejected) {
            _ = try await workflow.preview(direct, policy: .init(context: direct.context, expectedRevision: 0))
        }
        let finalFetches = await hits.value
        XCTAssertEqual(finalFetches, fetches)
        let untouched = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(untouched, updated.resultingRevision)
        let rejected = try await process.repository.source(preview.sourceID, deadline: fixture.deadline)
        XCTAssertNil(rejected)
        try await process.store.close()
    }

    func testMalformedDuplicateAndOverBudgetCatalogsLeaveTheRegistryUnchanged() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let input = try fixture.input()
        let before = try await process.repository.revision(deadline: fixture.deadline)
        let release = fixture.release()
        let app = fixture.application()
        let duplicateRelease = fixture.application(releases: [release, release])
        let limit = (OwnerMutationPlan.maximumMutations - 2) / 2
        let iosApps = (0..<(limit / 2)).map { fixture.application(bundle: "org.example.cap\($0)") }
        let apps = iosApps + [fixture.application(bundle: "org.example.metadata", platform: "macos")]
        let overLimit = apps + [fixture.application(bundle: "org.example.extra", platform: "macos")]
        let invalid: [(Data, FailureCode)] = [
            (Data(#"{"name":"private-admission-malformed","apps":!!}"#.utf8), .invalidInput),
            (fixture.feed(apps: [app, app]), .duplicateIdentity),
            (fixture.feed(apps: [duplicateRelease]), .duplicateIdentity),
            (fixture.feed(apps: overLimit), .invalidInput)
        ]
        for (body, code) in invalid {
            let workflow = fixture.workflow(process.repository) { input, _ in SourceFeedResponse(data: body, finalURL: input.url) }
            await expect(code) {
                _ = try await workflow.preview(input, policy: .init(context: input.context, expectedRevision: 0))
            }
        }
        let oversizedTransport = fixture.workflow(process.repository) { input, _ in
            SourceFeedResponse(data: fixture.feed(), finalURL: input.url)
        }
        await expect(.invalidInput) {
            _ = try await oversizedTransport.preview(input,
                policy: .init(context: input.context, expectedRevision: 0, responseByteLimit: UInt64(fixture.feed().count - 1)))
        }
        let afterRejection = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(afterRejection, before)

        let exactBody = fixture.feed(apps: apps)
        let exact = fixture.workflow(process.repository) { input, _ in SourceFeedResponse(data: exactBody, finalURL: input.url) }
        let accepted = try await exact.preview(input,
            policy: .init(context: input.context, expectedRevision: 0, responseByteLimit: UInt64(exactBody.count)))
        XCTAssertEqual(accepted.feed.apps.count, apps.count)
        let admitted = try await exact.add(accepted, consent: fixture.consent(accepted), batchID: UUID())
        XCTAssertEqual(admitted.receipt.resultingRevision, try before.successor())
        let stored = try await process.repository.source(accepted.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(stored?.applications.count, apps.count)
        XCTAssertEqual(stored?.releases.count, iosApps.count)
        try await process.store.close()
    }

    func testRedirectPolicyRejectsUnboundDiscontinuousCyclicAndDowngradedChains() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let input = try fixture.input()
        let other = try fixture.url("https://redirect.example/feed")
        let alternate = try fixture.url("https://other.example/feed")
        let insecure = try fixture.url("http://redirect.example/feed")
        let toOther = try fixture.redirect(input.url, other)
        let before = try await process.repository.revision(deadline: fixture.deadline)
        let cases: [(final: URL, hops: [SourceRedirectEvidence], limit: UInt8)] = [
            (other, [], 5),
            (alternate, [toOther], 5),
            (alternate, [toOther, try fixture.redirect(input.url, alternate)], 5),
            (input.url, [toOther, try fixture.redirect(other, input.url)], 5),
            (insecure, [try fixture.redirect(input.url, insecure)], 5),
            (other, [try fixture.redirect(input.url, other, code: 304)], 5),
            (other, [toOther], 0)
        ]
        for item in cases {
            let workflow = fixture.workflow(process.repository) { _, _ in
                SourceFeedResponse(data: fixture.feed(), finalURL: item.final, redirects: item.hops)
            }
            await expect(.invalidInput) {
                _ = try await workflow.preview(input,
                    policy: .init(context: input.context, expectedRevision: 0, redirectLimit: item.limit))
            }
        }
        let after = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(after, before)
        try await process.store.close()
    }

    func testScopeConsentStaleStateDeadlineAndCooperativeCancellationDoNotPublish() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let workflow = fixture.workflow(process.repository)
        let input = try fixture.input()
        let before = try await process.repository.revision(deadline: fixture.deadline)
        let wrong = fixture.context(scope: try Scope(installationID: .init(UUID())))
        let crossed = SourceInput(url: input.url, context: wrong)
        await expect(.staleGeneration) {
            _ = try await workflow.preview(crossed, policy: .init(context: wrong, expectedRevision: 0))
        }
        let expired = fixture.context(deadline: .init(instant: fixture.clock.now()))
        await expect(.deadlineExceeded) {
            _ = try await workflow.preview(SourceInput(url: input.url, context: expired),
                policy: .init(context: expired, expectedRevision: 0))
        }
        let policy = try FetchPolicy(context: input.context, expectedRevision: 0)
        let first = try await workflow.preview(input, policy: policy)
        let unrelated = try await workflow.preview(input, policy: policy)
        let mismatched = try fixture.consent(unrelated)
        let expiredConsent = try SourceConsent(decisionID: .init(UUID()), candidate: first.candidate,
            trustChoice: .metadataOnly, context: first.candidate.context, expiresAt: .init(instant: fixture.clock.now()))
        await expect(.staleGeneration) { _ = try await workflow.add(first, consent: mismatched, batchID: UUID()) }
        await expect(.deadlineExceeded) { _ = try await workflow.add(first, consent: expiredConsent, batchID: UUID()) }

        let suspended = AdmissionReadGate()
        let pendingWorkflow = fixture.workflow(process.repository) { _, _ in
            await suspended.pause()
            return SourceFeedResponse(data: fixture.feed(), finalURL: input.url)
        }
        let pending = Task { try await pendingWorkflow.preview(input, policy: policy) }
        await suspended.waitForRead()
        pending.cancel()
        await suspended.resume()
        await expect(.cancelled) { _ = try await pending.value }
        let afterCancellation = try await process.repository.revision(deadline: fixture.deadline)
        XCTAssertEqual(afterCancellation, before)

        let latestRead = AdmissionReadGate()
        let waitingWorkflow = fixture.workflow(process.repository) { _, _ in
            await latestRead.pause()
            return SourceFeedResponse(data: fixture.feed(), finalURL: input.url)
        }
        let waiting = Task { try await waitingWorkflow.preview(input, policy: policy) }
        await latestRead.waitForRead()
        let feed = try SourceDiscoveryFeed(version: 1, recommended: [], blocked: [])
        let authorized = try await process.repository.commitDiscovery(feed, replacing: before,
            context: fixture.context(), batchID: UUID())
        await latestRead.resume()
        await expect(.staleGeneration) { _ = try await waiting.value }
        await expect(.staleGeneration) {
            _ = try await workflow.add(first, consent: fixture.consent(first), batchID: UUID())
        }
        let current = try await process.repository.revision(deadline: fixture.deadline)
        let unpublished = try await process.repository.source(first.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(current, authorized.resultingRevision)
        XCTAssertNil(unpublished)
        try await process.store.close()
    }

    func testRollbackAndUnknownOutcomePreserveOriginalAttemptAndReopenWithoutRedispatch() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let input = try fixture.input()
        let policy = try FetchPolicy(context: input.context, expectedRevision: 0)
        let workflow = fixture.workflow(process.repository)
        let baseline = try await process.repository.revision(deadline: fixture.deadline)
        let rejected = try await workflow.preview(input, policy: policy)
        await process.store.armFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) {
            _ = try await workflow.add(rejected, consent: fixture.consent(rejected), batchID: UUID())
        }
        let rolledBack = try await process.repository.source(rejected.sourceID, deadline: fixture.deadline)
        XCTAssertNil(rolledBack)

        let uncertain = try await workflow.preview(input, policy: policy)
        let batch = UUID()
        let consent = try fixture.consent(uncertain)
        await process.store.armFaultForTesting(.unknownBeforeSave)
        let result = try await workflow.add(uncertain, consent: consent, batchID: batch)
        guard case .unknown(let failure) = result.receipt.disposition else { return XCTFail("Expected unresolved write") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.operationID, input.context.operation.operationID)
        XCTAssertEqual(failure.attemptID, input.context.operation.attemptID)
        XCTAssertEqual(result.receipt.batchID, batch)
        XCTAssertEqual(result.receipt.expectedRevision, baseline)
        XCTAssertEqual(result.proposedSourceID, uncertain.sourceID)
        XCTAssertNil(result.admittedSourceID)
        XCTAssertNil(result.receipt.resultingRevision)
        await expect(.unavailable) { _ = try await workflow.add(uncertain, consent: consent, batchID: UUID()) }
        try await process.store.close()

        let reopened = try await fixture.open()
        let unresolved = try await reopened.repository.source(uncertain.sourceID, deadline: fixture.deadline)
        let revision = try await reopened.repository.revision(deadline: fixture.deadline)
        XCTAssertNil(unresolved)
        XCTAssertEqual(revision, baseline)
        let newInput = try fixture.input("https://fresh.example/catalog")
        let next = fixture.workflow(reopened.repository)
        let staged = try await next.preview(newInput, policy: .init(context: newInput.context, expectedRevision: 0))
        await reopened.store.armFaultForTesting(.unknownAfterSave)
        let confirmed = try await next.add(staged, consent: fixture.consent(staged), batchID: UUID())
        XCTAssertEqual(confirmed.receipt.disposition, .committed)
        XCTAssertEqual(confirmed.admittedSourceID, staged.sourceID)
        XCTAssertEqual(confirmed.receipt.resultingRevision, try baseline.successor())
        let saved = try await reopened.repository.source(staged.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(saved?.lastGood?.corpusDigest, staged.feed.payloadDigest)
        try await reopened.store.close()
    }

    func testMismatchedCommitReceiptCannotAttributeSuccess() async throws {
        let fixture = try AdmissionFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let repository = process.repository
        let workflow = SourceAddValidation(installation: fixture.installation, clock: fixture.clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: { input, _ in SourceFeedResponse(data: fixture.feed(), finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, _, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: UUID(), initialCorpus: corpus)
            })
        let input = try fixture.input()
        let preview = try await workflow.preview(input, policy: .init(context: input.context, expectedRevision: 0))
        await expect(.unknownOutcome) {
            _ = try await workflow.add(preview, consent: fixture.consent(preview), batchID: UUID())
        }
        let readback = try await repository.source(preview.sourceID, deadline: fixture.deadline)
        XCTAssertEqual(readback?.lastGood?.corpusDigest, preview.feed.payloadDigest)
        try await process.store.close()
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-admission"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-admission"), file: file, line: line)
        }
    }
}

private struct AdmissionFixture: Sendable {
    let root: URL
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let scope: Scope
    let clock = AdmissionClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0005-" + UUID().uuidString)
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
    }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw AdmissionFixtureFailure.unavailable }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: AdmissionFixtureFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        return (store, try CatalogRepository(store: store, schema: schema, installationID: installation, artifacts: artifacts, clock: clock))
    }

    func workflow(_ repository: CatalogRepository, fetch: SourceAddValidation.Fetch? = nil) -> SourceAddValidation {
        SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) },
            fetch: fetch ?? { input, _ in SourceFeedResponse(data: feed(), finalURL: input.url) },
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(scope: Scope? = nil, deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope ?? self.scope, generations: ContextGenerations(), sourceGeneration: .init(rawValue: 1),
            deadline: deadline ?? self.deadline)
    }

    func input(_ value: String = "https://source.example/Feed?token=private-admission-url") throws -> SourceInput {
        SourceInput(url: try url(value), context: context())
    }

    func url(_ value: String) throws -> URL { try XCTUnwrap(URL(string: value)) }

    func redirect(_ from: URL, _ to: URL, code: UInt16 = 302) throws -> SourceRedirectEvidence {
        try SourceRedirectEvidence(from: .init(normalizing: from), to: .init(normalizing: to), statusCode: code)
    }

    func consent(_ proposal: ValidatedSourceAddition) throws -> SourceConsent {
        try SourceConsent(decisionID: .init(UUID()), candidate: proposal.candidate, trustChoice: .metadataOnly,
            context: proposal.candidate.context, expiresAt: deadline)
    }

    func feed(apps: [String]? = nil) -> Data {
        Data(#"{"name":"Source fixture","identifier":"private-admission-group","apps":[\#((apps ?? [application()]).joined(separator: ","))]}"#.utf8)
    }

    func application(bundle: String = "org.example.catalog", releases: [String]? = nil,
                     platform: String = "ios") -> String {
        #"{"name":"Example app","developerName":"Fixture developer","localizedDescription":"Fixture description","bundleIdentifier":"\#(bundle)","iconURL":"https://assets.example/icon.png","platformURLs":[{"platform":"\#(platform)","downloadURL":"https://assets.example/Original.ipa"}],"versions":[\#((releases ?? [release()]).joined(separator: ","))]}"#
    }

    func release() -> String {
        #"{"version":"1.0","date":"2024-05-01","downloadURL":"https://assets.example/Original.ipa","size":12}"#
    }
}

private struct AdmissionClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private enum AdmissionFixtureFailure: Error { case unavailable }

private struct AdmissionFixtureFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw AdmissionFixtureFailure.unavailable
    }
}

private actor AdmissionCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor AdmissionReadGate {
    private var reader: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation { continuation in
            reader = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitForRead() async {
        guard reader == nil else { return }
        await withCheckedContinuation { observer = $0 }
    }

    func resume() {
        reader?.resume()
        reader = nil
    }
}
