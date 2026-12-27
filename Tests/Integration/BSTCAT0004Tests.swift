import ByStoreWorkflows
import Foundation
import XCTest
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

@MainActor
final class BSTCAT0004Tests: XCTestCase {
    func testDefaultIDsAndIndependentCatalogEntriesSurviveReopening() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        var process = try await fixture.open()
        let sentinelURL = try url("https://example.test/Feed?token=private-discovery")
        let older = try await process.registry.preview(SourceInput(url: sentinelURL, context: fixture.context()))
        let olderStage = try fixture.stage(older)
        let initialAdmissions = try await process.registry.addStaged([olderStage])
        guard case .added(let olderID) = try XCTUnwrap(initialAdmissions.first).outcome else {
            return XCTFail("The pre-discovery registry must accept an ordinary consented source.")
        }
        try await process.store.close()

        process = try await fixture.open(bypassingCache: true)
        let legacy = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertNil(legacy.defaultSourceIDs)
        let input = Data("""
            {"version":1,"default":[{"identifier":"without-url"},{"identifier":"recommended",
              "sourceURL":"https://recommended.example/feed","bundleIDs":["org.example.fixture"]}],
             "blocked":[{"identifier":"blocked","sourceURL":"https://blocked.example/feed"}]}
            """.utf8)
        await process.reader.set(input)
        let refreshed = try await fixture.refresh(process.registry)
        XCTAssertEqual(refreshed.expectedRevision, legacy.revision)
        XCTAssertEqual(refreshed.disposition, .committed)
        let after = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(after.revision, refreshed.resultingRevision)
        XCTAssertEqual(after.defaultSourceIDs, ["without-url", "recommended"])
        XCTAssertEqual(after.feed?.availableRecommendations.map(\.identifier), ["recommended"])
        XCTAssertEqual(after.feed?.availableRecommendations.first?.bundleIDs, ["org.example.fixture"])
        let cacheRequests = await process.reader.cacheRequests
        XCTAssertEqual(cacheRequests, [true])
        let oldRecord = try await process.repository.source(olderID, deadline: fixture.deadline)
        XCTAssertEqual(oldRecord?.originalURL, sentinelURL)
        let newCandidate = try await process.registry.preview(SourceInput(
            url: url("https://recommended.example/feed"), context: fixture.context()
        ))
        let staged = try fixture.stage(newCandidate)
        let added = try await process.registry.addStaged([staged])
        guard case .added(let addedID) = try XCTUnwrap(added.first).outcome else {
            return XCTFail("The independent catalog addition must commit.")
        }
        try await process.store.close()

        process = try await fixture.open()
        let reopened = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(reopened.feed, after.feed)
        XCTAssertEqual(reopened.defaultSourceIDs, after.defaultSourceIDs)
        XCTAssertEqual(reopened.revision.value, after.revision.value + 1)
        let persisted = try await process.repository.source(addedID, deadline: fixture.deadline)
        XCTAssertEqual(persisted?.trust, .metadataOnly)
        XCTAssertFalse(String(reflecting: reopened).contains("without-url"))
        XCTAssertFalse(String(describing: after.feed).contains("blocked.example"))
        try await process.store.close()
    }

    func testOutageMalformedDuplicateAndStorageFailurePreserveLastGood() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        await process.reader.set(fixture.valid)
        _ = try await fixture.refresh(process.registry)
        let previous = try await process.registry.snapshot(before: fixture.deadline)
        let cacheRequests = await process.reader.cacheRequests
        XCTAssertEqual(cacheRequests, [false])

        await process.reader.set(nil)
        await expect(.transportFailure) { _ = try await fixture.refresh(process.registry) }
        await process.reader.set(Data(#"{"version":1,"blocked":"private-discovery-value"}"#.utf8))
        await expect(.invalidInput) { _ = try await fixture.refresh(process.registry) }
        await process.reader.set(Data(#"{"version":1,"default":[{"identifier":"same"},{"identifier":"same"}]}"#.utf8))
        await expect(.duplicateIdentity) { _ = try await fixture.refresh(process.registry) }
        await process.reader.set(Data(repeating: 0x20, count: Int(FetchPolicy.maximumResponseBytes) + 1))
        await expect(.invalidInput) { _ = try await fixture.refresh(process.registry) }
        await process.reader.set(fixture.valid)
        await expect(.staleGeneration) { _ = try await fixture.refresh(process.registry, configuration: 2) }

        await process.store.armFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) { _ = try await fixture.refresh(process.registry) }
        let unchanged = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(unchanged, previous)

        // Authorized complete empty feed differs from both outage and an absent observation.
        await process.reader.set(Data(#"{"version":1,"default":[],"blocked":[]}"#.utf8))
        let emptyCommit = try await fixture.refresh(process.registry)
        let empty = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(empty.revision, emptyCommit.resultingRevision)
        XCTAssertEqual(empty.defaultSourceIDs, [])
        try await process.store.close()
    }

    func testNewBlockListRefusesStagedAndDirectAdmissionWithoutReinterpretingURLs() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        let blockedURL = try url("https://source.example/Feed?token=private-discovery")
        let otherURL = try url("https://source.example/feed?token=private-discovery")
        let previouslyAllowedURL = try url("https://old.example/legacy")
        let previouslyAllowed = try await process.registry.preview(
            SourceInput(url: previouslyAllowedURL, context: fixture.context())
        )
        let priorAdmission = try await process.registry.addStaged([fixture.stage(previouslyAllowed)])
        guard case .added(let installedSource) = try XCTUnwrap(priorAdmission.first).outcome else {
            return XCTFail("The source added before the update must have durable owner state.")
        }
        let retained = try await process.repository.source(installedSource, deadline: fixture.deadline)
        let first = try await process.registry.preview(SourceInput(url: blockedURL, context: fixture.context()))
        let second = try await process.registry.preview(SourceInput(url: otherURL, context: fixture.context()))
        let firstStage = try fixture.stage(first)
        let secondStage = try fixture.stage(second)
        let update = Data("""
            {"version":1,"default":[{"identifier":"now-blocked","sourceURL":"\(blockedURL.absoluteString)"}],
             "blocked":[{"identifier":"exact","sourceURL":"\(blockedURL.absoluteString)"},
                        {"identifier":"old.example/legacy"}]}
            """.utf8)
        await process.reader.set(update)
        _ = try await fixture.refresh(process.registry)
        let current = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(current.feed?.availableRecommendations, [])
        let legacy = try SourceURLIdentity(normalizing: url("https://www.old.example/Legacy/"))
        XCTAssertEqual(current.feed?.blocks(legacy), true)
        let origin = second.requestIdentity
        let redirect = try SourceCandidate(id: UUID(), revision: second.revision, requestIdentity: origin,
            finalIdentity: origin, redirects: [
                SourceRedirectEvidence(from: origin, to: legacy, statusCode: 302),
                SourceRedirectEvidence(from: legacy, to: origin, statusCode: 302),
            ], schemaDigest: second.schemaDigest, declaredGroupID: nil, validation: second.validation, context: second.context)
        XCTAssertEqual(current.feed?.blocks(redirect), true)
        XCTAssertEqual(current.feed?.blocks(try SourceURLIdentity(normalizing: otherURL)), false)
        XCTAssertEqual(current.feed?.blocks(try SourceURLIdentity(
            normalizing: url("http://source.example/Feed?token=private-discovery")
        )), false)
        await expect(.userRejected) {
            _ = try await process.repository.add(SourceID(first.id), originalURL: blockedURL, candidate: first,
                consent: firstStage.consent, expected: current.revision, batchID: UUID())
        }

        let receipts = try await process.registry.addStaged([firstStage, secondStage])
        guard case .failed(let denied) = receipts[0].outcome, case .added(let accepted) = receipts[1].outcome else {
            return XCTFail("The updated list must reject the first stage and preserve independent consent for the next.")
        }
        XCTAssertEqual(denied.code, .userRejected)
        XCTAssertEqual(receipts[0].operation, first.context.operation)
        XCTAssertFalse(String(reflecting: receipts[0]).contains("private-discovery"))
        let attempts = await process.catalog.attempts
        XCTAssertEqual(attempts, [previouslyAllowed.context.operation, second.context.operation])
        let retainedAfterUpdate = try await process.repository.source(installedSource, deadline: fixture.deadline)
        XCTAssertEqual(retainedAfterUpdate, retained)
        let deniedSource = try await process.repository.source(SourceID(first.id), deadline: fixture.deadline)
        let acceptedSource = try await process.repository.source(accepted, deadline: fixture.deadline)
        XCTAssertNil(deniedSource)
        XCTAssertEqual(acceptedSource?.originalURL, otherURL)
        try await process.store.close()
    }

    func testSuspendedReadCannotReplaceANewerRegistryAndCancellationDoesNotWrite() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open()
        await process.reader.set(fixture.valid)
        let gate = DiscoveryGate()
        await process.reader.pause(using: gate)
        let stale = Task { try await fixture.refresh(process.registry) }
        await gate.waitForRead()
        let original = try await process.registry.snapshot(before: fixture.deadline)
        let fresh = try SourceDiscoveryFeed(version: 1, recommended: [SourceDiscoveryEntry(identifier: "newer")], blocked: [])
        let updated = try await process.repository.commitDiscovery(fresh, replacing: original.revision,
            context: fixture.context(), batchID: UUID())
        await gate.release()
        await expect(.staleGeneration) { _ = try await stale.value }

        let cancelGate = DiscoveryGate()
        await process.reader.pause(using: cancelGate)
        let cancelled = Task { try await fixture.refresh(process.registry) }
        await cancelGate.waitForRead()
        cancelled.cancel()
        await cancelGate.release()
        await expect(.cancelled) { _ = try await cancelled.value }
        let expired = MonotonicDeadline(instant: fixture.clock.now())
        await expect(.deadlineExceeded) { _ = try await fixture.refresh(process.registry, deadline: expired) }
        let unchanged = try await process.registry.snapshot(before: fixture.deadline)
        XCTAssertEqual(unchanged.feed, fresh)
        XCTAssertEqual(unchanged.revision, updated.resultingRevision)
        try await process.store.close()
    }

    func testInvalidStageAndUnknownOutcomeLeaveOriginalOperationAndStopFurtherDispatch() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        let process = try await fixture.open(uncertainAt: 2)
        var stages: [StagedSourceAddition] = []
        for n in 1...3 {
            let candidate = try await process.registry.preview(SourceInput(
                url: url("https://source-\(n).example/Source"), context: fixture.context()
            ))
            stages.append(try fixture.stage(candidate))
        }
        let extraScope = try Scope(installationID: InstallationID(UUID()))
        await expect(.staleGeneration) {
            _ = try await process.repository.discoverySnapshot(for: extraScope, before: fixture.deadline)
        }
        let first = stages[0]
        let second = stages[1]
        await expect(.duplicateIdentity) { _ = try await process.registry.addStaged([first, first]) }
        await expect(.staleGeneration) {
            _ = try await process.registry.addStaged([StagedSourceAddition(candidate: first.candidate, consent: second.consent)])
        }
        let before = await process.catalog.attempts
        XCTAssertTrue(before.isEmpty)
        let receipts = try await process.registry.addStaged(stages)
        guard case .added = receipts[0].outcome, case .failed(let uncertain) = receipts[1].outcome else {
            return XCTFail("The test injects an inconclusive second owner operation.")
        }
        XCTAssertEqual(receipts[1].operation, second.candidate.context.operation)
        XCTAssertEqual(uncertain.code, .unknownOutcome)
        XCTAssertEqual(uncertain.retry, .afterReconciliation)
        XCTAssertEqual(receipts[2].outcome, .notAttempted)
        let attempted = await process.catalog.attempts
        XCTAssertEqual(attempted, [first.candidate.context.operation, second.candidate.context.operation])
        try await process.store.close()
    }

    func testBoundedAnonymousHTTPReadUsesFrozenCachePolicyAndRejectsBadResponses() async throws {
        let fixture = try DiscoveryFixture()
        defer { fixture.cleanup() }
        func reader(_ response: String) -> SourceDiscoveryHTTPReader {
            SourceDiscoveryHTTPReader(clock: fixture.clock, makeConfiguration: {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [DiscoveryFixtureURLProtocol.self]
                configuration.httpAdditionalHeaders = ["X-Fixture-Response": response]
                return configuration
            })
        }
        let accepted = try await reader("cache").readDiscoveryFeed(bypassingCache: false, deadline: fixture.deadline)
        XCTAssertEqual(accepted, Data(#"{"version":1}"#.utf8))
        let bypassed = try await reader("bypass").readDiscoveryFeed(bypassingCache: true, deadline: fixture.deadline)
        XCTAssertEqual(bypassed, accepted)
        await expect(.transportFailure) {
            _ = try await reader("not-found").readDiscoveryFeed(bypassingCache: false, deadline: fixture.deadline)
        }
        await expect(.invalidInput) {
            _ = try await reader("oversized-header").readDiscoveryFeed(bypassingCache: false, deadline: fixture.deadline)
        }
    }

    func testValidEntryCountBoundaryAndRedactedIdentifiers() throws {
        let entries = try (1...SettingValue.maximumListCount).map { try SourceDiscoveryEntry(identifier: "private-\($0)") }
        let feed = try SourceDiscoveryFeed(version: 1, recommended: entries, blocked: [])
        XCTAssertEqual(feed.defaultSourceIDs.count, SettingValue.maximumListCount)
        XCTAssertThrowsError(try SourceDiscoveryFeed(version: 1,
            recommended: entries + [SourceDiscoveryEntry(identifier: "private-extra")], blocked: [])) {
            XCTAssertEqual($0 as? SourceDiscoveryValidationFailure, .resourceLimit)
            XCTAssertFalse(String(reflecting: $0).contains("private-extra"))
        }
        XCTAssertFalse(String(reflecting: entries[0]).contains("private-1"))
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ attempt: () async throws -> Void) async {
        do {
            try await attempt()
            XCTFail("Expected failure \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-discovery"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-discovery"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed discovery error", file: file, line: line)
        }
    }

    private func url(_ value: String) throws -> URL { try XCTUnwrap(URL(string: value)) }

}

private struct DiscoveryFixture: Sendable {
    struct Process {
        let store: PrivateStore
        let repository: CatalogRepository
        let reader: DiscoveryReaderFixture
        let catalog: DiscoveryCatalogFixture
        let registry: SourceDiscoveryRegistry
    }

    let root: URL
    let installation = InstallationID(UUID())
    let schema: StoreSchema
    let scope: Scope
    let clock = DiscoveryClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let parent = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? support
        root = parent.resolvingSymlinksInPath().appendingPathComponent("BSTCAT0004-" + UUID().uuidString)
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: PrivateStore.catalogWriterSchemaVersion,
            minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    var valid: Data { Data(#"{"version":1,"default":[{"identifier":"fixture"}],"blocked":[]}"#.utf8) }

    func open(bypassingCache: Bool = false, uncertainAt: Int? = nil) async throws -> Process {
        let store = PrivateStore(rootURL: root.appendingPathComponent("store"), installationID: installation, clock: clock)
        guard case .ready = try await store.open(schema) else { throw DiscoveryFixtureFailure.unavailable }
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: DiscoveryFixtureFiles(), clock: clock)
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: installation.rawValue, clock: clock)
        let repository = try CatalogRepository(store: store, schema: schema, installationID: installation,
            artifacts: artifacts, clock: clock)
        let reader = DiscoveryReaderFixture()
        let catalog = DiscoveryCatalogFixture(owner: repository, uncertainAt: uncertainAt)
        let settingsScope = try SettingScope(identity: scope)
        let setting = try ConfigurationSetting(identity: SettingIdentity(id: SettingID(M09Settings.set088),
            scope: settingsScope), value: SettingValue(boolean: bypassingCache), businessOwner: .sourcesAndCatalog)
        let identity = ConfigSnapshotID(scope: scope, schemaVersion: SettingSchema.v1Version, revision: .init(rawValue: 1))
        let snapshot = try ConfigSnapshot(id: identity, scope: settingsScope,
            settings: bypassingCache ? [setting] : [])
        let registry = try SourceDiscoveryRegistry(installation: installation, reader: reader, store: repository,
            configuration: DiscoveryConfiguration(current: snapshot), catalog: catalog, clock: clock)
        return Process(store: store, repository: repository, reader: reader, catalog: catalog, registry: registry)
    }

    func context(_ deadline: MonotonicDeadline? = nil) -> CatalogRequestContext {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        return CatalogRequestContext(operation: operation, scope: scope, generations: ContextGenerations(),
            sourceGeneration: .init(rawValue: 1), deadline: deadline ?? self.deadline)
    }

    func refresh(_ registry: SourceDiscoveryRegistry, configuration: UInt64 = 1,
                 deadline: MonotonicDeadline? = nil) async throws -> CommitReceipt {
        try await registry.refresh(context: context(deadline), configurationRevision: .init(rawValue: configuration), batchID: UUID())
    }

    func stage(_ candidate: SourceCandidate) throws -> StagedSourceAddition {
        try StagedSourceAddition(candidate: candidate, consent: SourceConsent(decisionID: .init(UUID()),
            candidate: candidate, trustChoice: .metadataOnly, context: candidate.context, expiresAt: candidate.context.deadline))
    }
}

private struct DiscoveryClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private struct DiscoveryFixtureFiles: ProtectedFileSourceAccess {
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        throw DiscoveryFixtureFailure.unavailable
    }
}

private struct DiscoveryConfiguration: ConfigurationPort {
    let current: ConfigSnapshot

    func snapshot(_ scope: SettingScope) throws -> ConfigSnapshot {
        guard scope == current.scope else { throw DiscoveryFixtureFailure.unavailable }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) throws -> ChangePlan { throw DiscoveryFixtureFailure.unavailable }
    func commit(_ plan: ChangePlan) throws -> ConfigSnapshot { throw DiscoveryFixtureFailure.unavailable }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) throws -> ChangePlan { throw DiscoveryFixtureFailure.unavailable }
}

private enum DiscoveryFixtureFailure: Error { case unavailable }

private actor DiscoveryReaderFixture: SourceDiscoveryReader {
    private var data: Data?
    private var gate: DiscoveryGate?
    private(set) var cacheRequests: [Bool] = []

    func set(_ data: Data?) { self.data = data }
    func pause(using gate: DiscoveryGate) { self.gate = gate }

    func readDiscoveryFeed(bypassingCache: Bool, deadline: MonotonicDeadline) async throws -> Data {
        cacheRequests.append(bypassingCache)
        if let gate {
            self.gate = nil
            await gate.hold()
        }
        guard let data else { throw DiscoveryFixtureFailure.unavailable }
        return data
    }
}

private actor DiscoveryGate {
    private var completion: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func hold() async {
        await withCheckedContinuation { completion in
            self.completion = completion
            arrival?.resume()
            arrival = nil
        }
    }

    func waitForRead() async {
        if completion != nil { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        completion?.resume()
        completion = nil
    }
}

private actor DiscoveryCatalogFixture: CatalogPort {
    private let owner: CatalogRepository
    private let uncertainAt: Int?
    private(set) var attempts: [OperationIdentity] = []

    init(owner: CatalogRepository, uncertainAt: Int?) {
        self.owner = owner
        self.uncertainAt = uncertainAt
    }

    nonisolated func normalize(_ input: URL) throws -> SourceURLIdentity { try SourceURLIdentity(normalizing: input) }

    func preview(_ input: SourceInput) throws -> SourceCandidate {
        let normalized = try normalize(input.url)
        let digest = try SHA256Digest(bytes: Data(repeating: 24, count: 32))
        return try SourceCandidate(id: UUID(), revision: digest, requestIdentity: normalized, finalIdentity: normalized,
            redirects: [], schemaDigest: digest, declaredGroupID: nil, validation: SourceValidationReport(issues: []),
            context: input.context)
    }

    func add(_ candidate: SourceCandidate, consent: SourceConsent) async throws -> SourceID {
        attempts.append(candidate.context.operation)
        let context = candidate.context
        if attempts.count == uncertainAt {
            throw Failure(classification: .init(domain: .persistence, code: .unknownOutcome, phase: .committing,
                retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
        }
        let id = SourceID(candidate.id)
        let url = try XCTUnwrap(URL(string: candidate.requestIdentity.normalizedURL.rawValue))
        let receipt = try await owner.add(id, originalURL: url, candidate: candidate, consent: consent,
            expected: owner.revision(deadline: context.deadline), batchID: candidate.id)
        if case .unknown(let failure) = receipt.disposition { throw failure }
        return id
    }

    func refresh(_ id: SourceID, policy: FetchPolicy) throws -> CatalogRevision { throw DiscoveryFixtureFailure.unavailable }
    func releases(_ query: ReleaseQuery) throws -> [ReleaseDescriptor] { throw DiscoveryFixtureFailure.unavailable }
    func select(_ release: ReleaseID, target: TargetCompatibility) throws -> AcquisitionSpec { throw DiscoveryFixtureFailure.unavailable }
    func remove(_ id: SourceID, expectedRevision: UInt64) throws -> SourceRemovalReceipt { throw DiscoveryFixtureFailure.unavailable }
}

private final class DiscoveryFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.absoluteString == "https://sidestore.io/default-sources",
              request.httpMethod == "GET", request.value(forHTTPHeaderField: "Accept") == "application/json",
              request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
              let scenario = request.value(forHTTPHeaderField: "X-Fixture-Response"),
              (scenario != "cache" || request.cachePolicy == .useProtocolCachePolicy),
              (scenario != "bypass" || request.cachePolicy == .reloadIgnoringLocalCacheData) else {
            client?.urlProtocol(self, didFailWithError: DiscoveryFixtureFailure.unavailable)
            return
        }
        let status = scenario == "not-found" ? 404 : 200
        let headers = scenario == "oversized-header" ? ["Content-Length": String(FetchPolicy.maximumResponseBytes + 1)] : nil
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: DiscoveryFixtureFailure.unavailable)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"version":1}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
