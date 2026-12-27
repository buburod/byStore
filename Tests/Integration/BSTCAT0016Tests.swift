@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTCAT0016Tests: XCTestCase {
    func testLegacyAndModernFeedsRetainTypedClaimsAndExactWireBytes() throws {
        let f = try HeritageFixture()
        for modern in [false, true] {
            let payload = f.feed(modern: modern)
            let decoded = try f.decode(payload)
            XCTAssertEqual(decoded.originalFeed, payload)
            XCTAssertEqual(decoded.schemaVersion, modern ? 2 : 1)
            let source = try XCTUnwrap(decoded.authenticationHeritage)
            XCTAssertEqual(source.supportURL, decoded.supportURL)
            XCTAssertEqual(source.supportURL?.query, "note=private-heritage-support")
            XCTAssertEqual(source.availability, .unavailable)
            XCTAssertTrue(source.legacyTokenFieldPresent)
            XCTAssertEqual(source.skipPatreonDownloads, "private-heritage-skip")
            let pledge = try XCTUnwrap(decoded.apps.first?.pledge)
            XCTAssertEqual(pledge.enforcement, .inert)
            XCTAssertFalse(pledge.isRequired)
            XCTAssertEqual(pledge.legacyClaim?.isRequired, true)
            XCTAssertEqual(pledge.legacyClaim?.isPledged, false)
            XCTAssertEqual(pledge.legacyClaim?.isHidden, true)
            XCTAssertEqual(pledge.legacyClaim?.prefersCustomPledge, false)
            XCTAssertEqual(pledge.legacyClaim?.amount, Decimal(string: "12.34", locale: Locale(identifier: "en_US_POSIX")))
            XCTAssertEqual(pledge.legacyClaim?.currency, "private-heritage-currency")
            let values: [any CustomDebugStringConvertible] = [decoded, source, pledge, try XCTUnwrap(pledge.legacyClaim)]
            for value in values {
                XCTAssertFalse(String(describing: value).contains("private-heritage"))
                XCTAssertFalse(String(reflecting: value).contains("private-heritage"))
            }
        }
    }

    func testAbsentClaimsAndExplicitEmptyCompatibilityValuesRemainDistinct() throws {
        let f = try HeritageFixture()
        let absent = try f.decode(f.feed(source: "", pledge: ""))
        XCTAssertNil(absent.authenticationHeritage)
        XCTAssertNil(absent.apps.first?.pledge)
        let empty = try f.decode(f.feed(source: #""userInfo":{"skipPatreonDownloads":""},"#,
            pledge: #""isPledged":false,"pledgeCurrency":"","pledgeAmount":0,"#))
        XCTAssertEqual(empty.authenticationHeritage?.skipPatreonDownloads, "")
        XCTAssertEqual(empty.authenticationHeritage?.legacyTokenFieldPresent, false)
        XCTAssertEqual(empty.apps.first?.pledge?.legacyClaim?.isPledged, false)
        XCTAssertNil(empty.apps.first?.pledge?.legacyClaim?.isRequired)
        XCTAssertEqual(empty.apps.first?.pledge?.legacyClaim?.currency, "")
        XCTAssertEqual(empty.apps.first?.pledge?.legacyClaim?.amount, 0)
    }

    func testProtectedOwnerBatchAndReopeningPreserveHeritageAndExcludeCredential() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let payload = f.feed()
        let expected = try f.decode(payload)
        let enrolled = try await f.add(payload, repository: opened.repository)
        let key = try XCTUnwrap(enrolled.applications.first)
        let revision = try XCTUnwrap(enrolled.lastGood)
        let before = try await opened.repository.application(key, context: f.context(for: enrolled.id))
        XCTAssertEqual(enrolled.authenticationHeritage, expected.authenticationHeritage)
        XCTAssertEqual(before?.pledge, expected.apps.first?.pledge)
        try await opened.store.close()

        let reopened = try await f.open()
        let restored = try await reopened.repository.source(enrolled.id, deadline: f.deadline)
        let after = try await reopened.repository.application(key, context: f.context(for: enrolled.id))
        XCTAssertEqual(restored, enrolled)
        XCTAssertEqual(after, before)
        XCTAssertEqual(after?.revision, revision)
        XCTAssertEqual(after?.pledge.enforcement, .inert)
        XCTAssertEqual(restored?.authenticationHeritage?.availability, .unavailable)
        XCTAssertFalse(String(reflecting: restored).contains("private-heritage"))
        XCTAssertFalse(String(reflecting: after).contains("private-heritage"))
        try await reopened.store.close()

        try assertNoStoredCredential(in: f.root)
    }

    func testPledgeAndTokenFieldsDoNotChangeReleaseEligibilityOrTrustConsent() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let payload = f.feed(pledge: #""isPledgeRequired":true,"isPledged":true,"#)
        let metadataOnly = try await f.add(payload, repository: opened.repository)
        let authorized = try await f.add(payload, repository: opened.repository,
            address: "https://allowed.example/feed", trust: .metadataAndReleaseSelection)
        XCTAssertEqual(metadataOnly.trust, .metadataOnly)
        XCTAssertEqual(authorized.trust, .metadataAndReleaseSelection)

        for record in [metadataOnly, authorized] {
            let key = try XCTUnwrap(record.applications.first)
            let revision = try XCTUnwrap(record.lastGood)
            let context = try f.context(for: record.id, application: key)
            let targetOS = try CatalogOSVersion("15.0")
            let platform = ReleasePlatformID("ios")
            let query = try ReleaseQuery(sourceApplication: key, channel: nil, targetOS: targetOS, platform: platform,
                catalogRevision: revision, context: context, limit: 1)
            let releases = try await opened.repository.releases(query)
            let release = try XCTUnwrap(releases.first)
            let target = try TargetCompatibility(sourceApplication: key, operatingSystem: targetOS, platform: platform,
                catalogRevision: revision, context: context,
                download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: revision.corpusDigest)))
            let snapshot = try await opened.repository.revision(deadline: f.deadline)
            if record.trust == .metadataOnly {
                await expect(.userRejected) {
                    _ = try await opened.repository.select(release.id, target: target, expected: snapshot, batchID: UUID())
                }
                let after = try await opened.repository.revision(deadline: f.deadline)
                XCTAssertEqual(snapshot, after)
            } else {
                let spec = try await opened.repository.select(release.id, target: target, expected: snapshot, batchID: UUID())
                XCTAssertEqual(spec.releaseID, release.id)
            }
        }
        try await opened.store.close()
    }

    func testUntrustedFieldsKeepTypedErrorAndLastGoodOnInvalidCandidates() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let saved = try await f.add(f.feed(), repository: opened.repository)
        let expected = try await opened.repository.revision(deadline: f.deadline)
        let malformed = [
            f.feed(source: #""userInfo":{"patreonAccessToken":["private-heritage-bad"]},"#),
            f.feed(source: #""patreonURL":"file:///private-heritage-bad","#),
            f.feed(source: #""userInfo":{"patreonAccessToken":"private-heritage-bad","patreonAccessToken":"other"},"#),
            f.feed(pledge: #""isPledged":"private-heritage-bad","#),
            f.feed(pledge: #""pledgeAmount":["private-heritage-bad"],"#),
            f.feed(pledge: #""isPledgeRequired":true,"isPledgeRequired":false,"#),
        ]
        for body in malformed {
            await expect(.invalidInput) {
                _ = try await f.add(body, repository: opened.repository, address: "https://bad.example/feed")
            }
        }
        let observed = try await opened.repository.revision(deadline: f.deadline)
        let record = try await opened.repository.source(saved.id, deadline: f.deadline)
        XCTAssertEqual(expected, observed)
        XCTAssertEqual(saved, record)
        try await opened.store.close()
    }

    func testHeritageUsesTheEstablishedUTF8AndFeedBounds() async throws {
        let f = try HeritageFixture()
        let exactText = String(repeating: "é", count: CatalogText.maximumUTF8Count / 2)
        let atLimit = f.feed(source: "\"userInfo\":{\"skipPatreonDownloads\":\"\(exactText)\"},",
            pledge: "\"pledgeCurrency\":\"\(exactText)\",")
        let parsed = try f.decode(atLimit, byteLimit: UInt64(atLimit.count))
        XCTAssertEqual(parsed.authenticationHeritage?.skipPatreonDownloads, exactText)
        XCTAssertEqual(parsed.apps.first?.pledge?.legacyClaim?.currency, exactText)
        let over = exactText + "a"
        await expect(.invalidInput) { _ = try f.decode(atLimit, byteLimit: UInt64(atLimit.count - 1)) }
        await expect(.invalidInput) {
            _ = try f.decode(f.feed(source: "\"userInfo\":{\"skipPatreonDownloads\":\"\(over)\"},"))
        }
        await expect(.invalidInput) { _ = try f.decode(f.feed(pledge: "\"pledgeCurrency\":\"\(over)\",")) }
    }

    func testPledgeCurrencyParticipatesInTheApplicationMetadataBudget() throws {
        let source = SourceID(UUID())
        let key = SourceApplicationKey(sourceID: source, originalBundleID: .init("org.example.boundary"))
        let revision = try CatalogRevision(sourceID: source, revision: 1, sourceGeneration: .init(rawValue: 1),
            corpusDigest: .init(bytes: Data(repeating: 1, count: 32)))
        let full = try CatalogText(String(repeating: "a", count: CatalogText.maximumUTF8Count))
        let count = SourceApplication.maximumNewsItems
        let capacity = 8 * 1_024 * 1_024
        let name = try CatalogText("A")
        let identifiers = try (0..<count).map { try CatalogText(String(format: "n%03d", $0)) }
        let fixedSize = name.value.utf8.count + identifiers.reduce(0) { $0 + $1.value.utf8.count }
        let finalBody = try CatalogText(String(repeating: "a",
            count: capacity - fixedSize - (2 * count - 1) * full.value.utf8.count - 1))
        let news = try identifiers.enumerated().map { index, id in
            try CatalogNewsItem(identifier: id, title: full, body: index == count - 1 ? finalBody : full)
        }
        let id = SourceAppID(UUID())
        func application(currency: String) throws -> SourceApplication {
            let claim = try CatalogPledgeMetadata.LegacyClaim(isRequired: nil, isPledged: nil, isHidden: nil,
                prefersCustomPledge: nil, amount: nil, currency: currency)
            return try SourceApplication(id: id, key: key, revision: revision, name: name,
                news: news, pledge: CatalogPledgeMetadata(legacyClaim: claim))
        }
        XCTAssertEqual(try application(currency: "X").pledge.legacyClaim?.currency, "X")
        XCTAssertThrowsError(try application(currency: "XX")) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testAReopenedSourceReadsNewHeritageAtTheNewCorpusRevision() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let record = try await f.add(f.feed(), repository: opened.repository)
        let key = try XCTUnwrap(record.applications.first)
        let context = try f.context(for: record.id)
        let original = try await opened.repository.application(key, context: context)
        let oldApp = try XCTUnwrap(original)
        let current = try f.decode(f.feed(source: #""userInfo":{"skipPatreonDownloads":"replacement"},"#,
            pledge: #""isPledgeRequired":false,"pledgeAmount":0,"#))
        let decoded = try XCTUnwrap(current.apps.first)
        let revision = CatalogRevision(sourceID: record.id, revision: record.revision + 1,
            sourceGeneration: record.generation, corpusDigest: current.payloadDigest)
        let app = try SourceApplication(id: oldApp.id, key: key, revision: revision, name: decoded.name,
            pledge: decoded.pledge)
        let wireRelease = try XCTUnwrap(decoded.releases.first)
        let releaseKey = try XCTUnwrap(record.releases.first)
        let priorQuery = try ReleaseQuery(sourceApplication: key, channel: nil, targetOS: CatalogOSVersion("15.0"),
            platform: ReleasePlatformID("ios"), catalogRevision: XCTUnwrap(record.lastGood),
            context: f.context(for: record.id, application: key), limit: 1)
        let releases = try await opened.repository.releases(priorQuery)
        let originalRelease = try XCTUnwrap(releases.first)
        XCTAssertEqual(originalRelease.key, releaseKey)
        let release = try ReleaseDescriptor(id: originalRelease.id, sourceAppID: app.id, sourceApplication: key,
            track: wireRelease.track, version: wireRelease.version, build: wireRelease.build,
            platform: releaseKey.platform, descriptorDigest: wireRelease.descriptorDigest, catalogRevision: revision,
            artifactURL: wireRelease.downloadURL, contentDigest: wireRelease.contentDigest,
            expectedByteCount: wireRelease.byteCount, operatingSystems: wireRelease.operatingSystems,
            feedOrder: 0, publishedAt: wireRelease.date)
        let corpus = try CatalogCorpus(revision: revision, schemaDigest: record.schemaDigest,
            applications: [app], releases: [release], authenticationHeritage: current.authenticationHeritage)
        let policy = try FetchPolicy(context: context, expectedRevision: record.revision)
        let saved = try await opened.repository.merge(corpus, policy: policy,
            expected: opened.repository.revision(deadline: f.deadline), batchID: UUID())
        XCTAssertEqual(saved.disposition, .committed)
        try await opened.store.close()

        let reopened = try await f.open()
        let fresh = try await reopened.repository.source(record.id, deadline: f.deadline)
        let refreshedApp = try await reopened.repository.application(key, context: context)
        XCTAssertEqual(fresh?.lastGood, revision)
        XCTAssertEqual(fresh?.authenticationHeritage, current.authenticationHeritage)
        XCTAssertEqual(fresh?.authenticationHeritage?.legacyTokenFieldPresent, false)
        XCTAssertNil(fresh?.authenticationHeritage?.supportURL)
        XCTAssertEqual(refreshedApp, app)
        XCTAssertEqual(oldApp.pledge.legacyClaim?.isRequired, true)
        XCTAssertEqual(app.pledge.legacyClaim?.isRequired, false)
        XCTAssertFalse(app.pledge.isRequired)
        await expect(.staleGeneration) { _ = try await reopened.repository.releases(priorQuery) }
        try await reopened.store.close()
    }

    func testCancelledExpiredAndForeignPreviewsCannotReachTheWriter() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let baseline = try await opened.repository.revision(deadline: f.deadline)
        let address = try XCTUnwrap(URL(string: "https://source.example/feed"))
        let input = SourceInput(url: address, context: f.context())
        let policy = try FetchPolicy(context: input.context, expectedRevision: 0)
        let readNever: SourceAddValidation.Fetch = { _, _ in
            XCTFail("An expired, cancelled or foreign request reached the fetch boundary.")
            throw HeritageFixtureError.unavailable
        }
        let early = f.workflow(opened.repository, fetch: readNever)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await early.preview(input, policy: policy)
        }
        await expect(.cancelled) { _ = try await cancelled.value }
        let expired = SourceInput(url: address, context: f.context(deadline: .init(instant: f.clock.now())))
        await expect(.deadlineExceeded) {
            _ = try await early.preview(expired, policy: FetchPolicy(context: expired.context, expectedRevision: 0))
        }
        let foreign = SourceInput(url: address, context: f.context(scope: try Scope(installationID: .init(UUID()))))
        await expect(.staleGeneration) {
            _ = try await early.preview(foreign, policy: FetchPolicy(context: foreign.context, expectedRevision: 0))
        }
        let body = f.feed()
        let delayed = f.workflow(opened.repository, fetch: { incoming, _ in
            let response = SourceFeedResponse(data: body, finalURL: incoming.url)
            withUnsafeCurrentTask { $0?.cancel() }
            return response
        })
        let interrupted = Task { try await delayed.preview(input, policy: policy) }
        await expect(.cancelled) { _ = try await interrupted.value }
        let after = try await opened.repository.revision(deadline: f.deadline)
        XCTAssertEqual(baseline, after)
        try await opened.store.close()
    }

    func testUnknownWriteAndRecordedFailurePreserveLastGoodHeritage() async throws {
        let f = try HeritageFixture()
        defer { f.cleanup() }
        let opened = try await f.open()
        let body = f.feed()
        let good = try await f.add(body, repository: opened.repository)
        let priorRevision = try XCTUnwrap(good.lastGood)
        let failure = FailureClassification(domain: .transport, code: .transportFailure, phase: .acquiring,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead)
        let scopedPolicy = try FetchPolicy(context: f.context(for: good.id), expectedRevision: good.revision)
        let observation = try await opened.repository.recordFailure(failure, policy: scopedPolicy,
            expected: opened.repository.revision(deadline: f.deadline), batchID: UUID())
        XCTAssertEqual(observation.disposition, .committed)
        let recorded = try await opened.repository.source(good.id, deadline: f.deadline)
        XCTAssertEqual(recorded?.lastFailure, failure)
        XCTAssertEqual(recorded?.lastGood, priorRevision)
        XCTAssertEqual(recorded?.authenticationHeritage, good.authenticationHeritage)

        let url = try XCTUnwrap(URL(string: "https://unknown.example/feed"))
        let input = SourceInput(url: url, context: f.context())
        let workflow = f.workflow(opened.repository, fetch: { request, _ in
            SourceFeedResponse(data: body, finalURL: request.url)
        })
        let preview = try await workflow.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0))
        let consent = try f.consent(preview, trust: .metadataOnly)
        let batch = UUID()
        await opened.store.armFaultForTesting(.unknownBeforeSave)
        let outcome = try await workflow.add(preview, consent: consent, batchID: batch)
        guard case .unknown(let error) = outcome.receipt.disposition else { return XCTFail("Expected reconciliation.") }
        XCTAssertEqual(error.code, .unknownOutcome)
        XCTAssertNil(outcome.admittedSourceID)
        await expect(.unavailable) { _ = try await workflow.add(preview, consent: consent, batchID: batch) }
        try await opened.store.close()

        let reopened = try await f.open()
        let preserved = try await reopened.repository.source(good.id, deadline: f.deadline)
        let absent = try await reopened.repository.source(preview.sourceID, deadline: f.deadline)
        XCTAssertEqual(preserved, recorded)
        XCTAssertNil(absent)
        try await reopened.store.close()
    }

    private func assertNoStoredCredential(in root: URL) throws {
        let storeDirectory = root.appendingPathComponent("store")
        let entries = try XCTUnwrap(FileManager.default.enumerator(at: storeDirectory, includingPropertiesForKeys: [.isRegularFileKey]))
        let sentinel = Data("private-heritage-token".utf8)
        var examinedDatabase = false
        for case let file as URL in entries where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            examinedDatabase = examinedDatabase || file.lastPathComponent.contains("sqlite")
            XCTAssertNil(try Data(contentsOf: file).range(of: sentinel))
        }
        XCTAssertTrue(examinedDatabase)
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected a typed failure.", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-heritage"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-heritage"), file: file, line: line)
        }
    }
}

private struct HeritageFixture: Sendable {
    let root: URL
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let scope: Scope
    let clock = HeritageFixtureClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0016-" + UUID().uuidString)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
    }

    func open() async throws -> (store: PrivateStore, repository: CatalogRepository) {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw HeritageFixtureError.unavailable }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: HeritageFixtureFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        let repository = try CatalogRepository(store: store, schema: schema, installationID: installation,
            artifacts: artifacts, clock: clock)
        return (store, repository)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func context(scope: Scope? = nil, deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        CatalogRequestContext(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope ?? self.scope, generations: .init(), sourceGeneration: .init(rawValue: 1),
            deadline: deadline ?? self.deadline)
    }

    func context(for source: SourceID, application: SourceApplicationKey? = nil) throws -> CatalogRequestContext {
        try context(scope: Scope(installationID: installation, appID: application.map(ApplicationScopeID.catalog), sourceID: source))
    }

    func decode(_ data: Data, byteLimit: UInt64 = FetchPolicy.maximumResponseBytes) throws -> DecodedCatalogSource {
        let input = try SourceInput(url: XCTUnwrap(URL(string: "https://source.example/feed")), context: context())
        return try LegacyAndModernSourceFormats.decode(data, input: input,
            policy: FetchPolicy(context: input.context, expectedRevision: 0, responseByteLimit: byteLimit), clock: clock)
    }

    func workflow(_ repository: CatalogRepository, fetch: @escaping SourceAddValidation.Fetch) -> SourceAddValidation {
        SourceAddValidation(installation: installation, clock: clock,
            observe: { try await repository.sourceAdmissionSnapshot(context: $0) }, fetch: fetch,
            publish: { id, url, candidate, consent, expected, batch, corpus in
                try await repository.add(id, originalURL: url, candidate: candidate, consent: consent,
                    expected: expected, batchID: batch, initialCorpus: corpus)
            })
    }

    func consent(_ addition: ValidatedSourceAddition, trust: SourceTrustChoice) throws -> SourceConsent {
        try SourceConsent(decisionID: .init(UUID()), candidate: addition.candidate, trustChoice: trust,
            context: addition.candidate.context, expiresAt: deadline)
    }

    func add(_ body: Data, repository: CatalogRepository, address: String = "https://source.example/feed",
             trust: SourceTrustChoice = .metadataOnly) async throws -> CatalogSourceRecord {
        let input = try SourceInput(url: XCTUnwrap(URL(string: address)), context: context())
        let owner = workflow(repository, fetch: { request, _ in SourceFeedResponse(data: body, finalURL: request.url) })
        let preview = try await owner.preview(input, policy: FetchPolicy(context: input.context, expectedRevision: 0))
        let committed = try await owner.add(preview, consent: consent(preview, trust: trust), batchID: UUID())
        let record = try await repository.source(XCTUnwrap(committed.admittedSourceID), deadline: deadline)
        return try XCTUnwrap(record)
    }

    func feed(modern: Bool = false,
              source: String = #""patreonURL":"https://support.example/campaign?note=private-heritage-support","userInfo":{"patreonAccessToken":"private-heritage-token","skipPatreonDownloads":"private-heritage-skip","unknown":"private-heritage-opaque"},"#,
              pledge: String = #""isPledgeRequired":true,"isPledged":false,"isHiddenWithoutPledge":true,"prefersCustomPledge":false,"pledgeAmount":12.34,"pledgeCurrency":"private-heritage-currency","#) -> Data {
        let release = modern
            ? #""versions":[{"version":"1.0","date":"2025-01-03","downloadURL":"https://files.example/app.ipa","size":12}]"#
            : #""version":"1.0","versionDate":"2025-01-03","downloadURL":"https://files.example/app.ipa","size":12"#
        return Data("""
            {"name":"Fixture","version":\(modern ? 2 : 1),\(source)
              "apps":[{"name":"App","bundleIdentifier":"org.example.heritage","developerName":"Fixture",
                "localizedDescription":"Fixture", "iconURL":"https://images.example/icon.png",\(pledge)\(release)}]}
            """.utf8)
    }
}

private struct HeritageFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private enum HeritageFixtureError: Error { case unavailable }

private struct HeritageFixtureFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw HeritageFixtureError.unavailable
    }
}
