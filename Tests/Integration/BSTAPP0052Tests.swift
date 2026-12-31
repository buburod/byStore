@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest
@testable import ByStore

@MainActor
final class BSTAPP0052Tests: XCTestCase {
    func testScopedDocumentUsesConfinedPreflightAndHandsOffOneApprovedOriginal() async throws {
        let run = try await IngressFixture.make()
        defer { run.rig.cleanup() }
        let bytes = try archive()
        try bytes.write(to: run.rig.selection)
        let preview = try await run.ingress.prepare(.document(run.rig.selection)) { true }
        XCTAssertEqual(preview.inspected.metadata.manifest.targets.map(\.originalBundleID), [.init("org.example.demo"), .init("org.example.demo.extension")])
        XCTAssertEqual(Set(preview.inspected.permissions.map(\.identifier.value)), ["NSCameraUsageDescription", "NSMicrophoneUsageDescription"])
        XCTAssertEqual(preview.inspected.lease.artifact.id.digest.digest.bytes, Data(SHA256.hash(data: bytes)))
        let stored = try await run.rig.revision()
        await expect(.staleGeneration) { _ = try await run.ingress.takeApproved(preview) }
        try await run.ingress.approve(preview, answer: answer(preview))
        await expect(.staleGeneration) { try await run.ingress.approve(preview, answer: answer(preview)) }
        let candidate = try await run.ingress.takeApproved(preview)
        XCTAssertEqual(candidate.preview, preview)
        XCTAssertEqual(candidate.original.lease, preview.inspected.lease)
        XCTAssertEqual(candidate.answer.requestID, preview.decision.id)
        await expect(.staleGeneration) { _ = try await run.ingress.takeApproved(preview) }
        let unchanged = try await run.rig.revision()
        XCTAssertEqual(unchanged, stored)
        XCTAssertEqual(try Data(contentsOf: run.rig.selection), bytes)
        try run.rig.checkTransientStagesAreEmpty()
        await run.owner.releaseOriginal(candidate.original)
        try await run.rig.store.close()
    }

    func testRejectedAndCancelledReviewReleasesTheExactBorrowAndPreservesTheUserFile() async throws {
        let run = try await IngressFixture.make()
        defer { run.rig.cleanup() }
        let bytes = try archive()
        try bytes.write(to: run.rig.selection)
        let first = try await run.ingress.prepare(.document(run.rig.selection)) { true }
        await expect(.userRejected) { try await run.ingress.approve(first, answer: answer(first, .reject)) }
        await expect(.staleGeneration) { _ = try await run.ingress.takeApproved(first) }
        let second = try await run.ingress.prepare(.document(run.rig.selection)) { true }
        XCTAssertEqual(first.inspected.lease.artifact, second.inspected.lease.artifact)
        await run.ingress.cancel()
        let input = try run.request(second.inspected.lease)
        let receipt = try await run.owner.retireOriginal(input, expected: run.rig.revision(), batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        XCTAssertEqual(try Data(contentsOf: run.rig.selection), bytes)
        try await run.rig.store.close()
    }

    func testMalformedPackageAndDeniedFileGrantCannotReachReviewOrChangeStoreRevision() async throws {
        for authorized in [true, false] {
            let run = try await IngressFixture.make(authorized: authorized)
            defer { run.rig.cleanup() }
            let bytes = authorized ? Data("not an app archive".utf8) : try archive()
            try bytes.write(to: run.rig.selection)
            let initial = try await run.rig.revision()
            await expect(authorized ? .invalidInput : .userRejected) {
                _ = try await run.ingress.prepare(.document(run.rig.selection)) { true }
            }
            let after = try await run.rig.revision()
            XCTAssertEqual(initial, after)
            XCTAssertEqual(try Data(contentsOf: run.rig.selection), bytes)
            try run.rig.checkTransientStagesAreEmpty()
            try await run.rig.store.close()
        }
    }

    func testDeadlineAndStaleScenePreventApproval() async throws {
        let clock = IngressClock()
        let run = try await IngressFixture.make(clock: clock)
        defer { run.rig.cleanup() }
        try archive().write(to: run.rig.selection)
        let current = IngressSceneWitness()
        let first = try await run.ingress.prepare(.document(run.rig.selection)) { await current.isCurrent }
        await current.leave()
        await expect(.cancelled) { try await run.ingress.approve(first, answer: answer(first)) }
        let second = try await run.ingress.prepare(.document(run.rig.selection)) { true }
        clock.expire(second.decision.deadline.instant.uptimeNanoseconds)
        await expect(.deadlineExceeded) { try await run.ingress.approve(second, answer: answer(second)) }
        await expect(.staleGeneration) { _ = try await run.ingress.takeApproved(second) }
        try await run.rig.store.close()
    }

    func testReadOnlyPermissionReviewObservesEntitlementNamesWithoutReleasingValues() async throws {
        let run = try await IngressFixture.make()
        defer { run.rig.cleanup() }
        try archive(declaresEntitlement: true).write(to: run.rig.selection)
        let preview = try await run.ingress.prepare(.document(run.rig.selection)) { true }
        let declared = preview.inspected.permissions.filter { $0.kind == .entitlement }
        XCTAssertEqual(declared.map(\.identifier.value), ["com.apple.developer.associated-domains"])
        XCTAssertTrue(declared.allSatisfy { $0.target == .init("org.example.demo") })
        XCTAssertFalse(String(reflecting: preview).contains("private-sentinel.example"))
        await run.ingress.cancel()
        try await run.rig.store.close()
    }

    func testOnlyTheAuthorizedRemoteInputIsAcquired() async throws {
        let run = try await IngressFixture.make()
        defer { run.rig.cleanup() }
        let bytes = try archive()
        let url = FixtureHTTP.response(bytes)
        defer { FixtureHTTP.remove(url) }
        await expect(.userRejected) {
            _ = try await run.ingress.prepare(.remote(URL(string: "http://example.invalid/app.ipa")!)) { true }
        }
        let captured = try await run.ingress.prepare(.remote(url)) { true }
        XCTAssertEqual(captured.acquisition.source, .remote(url))
        XCTAssertEqual(FixtureHTTP.requests(url), 1)
        XCTAssertFalse(String(reflecting: captured).contains("private-sentinel"))
        await run.ingress.cancel()
        try await run.rig.store.close()
    }

    func testCatalogReplacementWhilePausedCannotSubstituteTheFrozenRelease() async throws {
        let gate = IngressPause()
        let run = try await IngressFixture.make(pause: gate)
        defer { run.rig.cleanup() }
        let firstBytes = try archive()
        let secondBytes = try archive(version: "2.0")
        let firstURL = FixtureHTTP.response(firstBytes)
        let secondURL = FixtureHTTP.response(secondBytes)
        defer { FixtureHTTP.remove(firstURL); FixtureHTTP.remove(secondURL) }
        let transport = IngressFeed(try feed(url: firstURL, bytes: firstBytes, version: "1.0"))
        let owner = try await run.catalog(transport)
        let initialContext = try run.catalogContext()
        let input = try SourceInput(url: URL(string: "https://source.example/feed")!, context: initialContext)
        let candidate = try await owner.preview(input)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: candidate, trustChoice: .metadataAndReleaseSelection,
                                        context: initialContext, expiresAt: initialContext.deadline)
        let id = try await owner.add(candidate, consent: consent)
        let observed = try await run.repository.source(id, deadline: initialContext.deadline)
        let source = try XCTUnwrap(observed)
        let pinned = try await run.select(source, owner: owner)
        let work = Task { try await run.ingress.prepare(.catalog(pinned)) { true } }
        await gate.waitUntilEntered()
        await transport.replace(try feed(url: secondURL, bytes: secondBytes, version: "2.0"))
        let current = try run.catalogContext(source: source)
        let refreshed = try await owner.refresh(id, policy: FetchPolicy(context: current, expectedRevision: source.revision))
        XCTAssertNotEqual(refreshed, pinned.release.catalogRevision)
        await gate.resume()
        let review = try await work.value
        XCTAssertEqual(review.release, pinned.release)
        XCTAssertEqual(review.acquisition, pinned.spec)
        XCTAssertEqual(review.inspected.lease.artifact.id.digest.digest.bytes, Data(SHA256.hash(data: firstBytes)))
        XCTAssertEqual(FixtureHTTP.requests(firstURL), 1)
        XCTAssertEqual(FixtureHTTP.requests(secondURL), 0)
        await expect(.staleGeneration) { _ = try await owner.takeIngress(pinned.spec) }
        await run.ingress.cancel()
        try await run.rig.store.close()
    }

    private func answer(_ preview: ArtifactIngressPreview, _ choice: DecisionChoice = .approve) -> DecisionAnswer {
        let decision = preview.decision
        return DecisionAnswer(requestID: decision.id, operationID: decision.operationID, attemptID: decision.attemptID,
                              generations: preview.acquisition.generations, choice: choice)
    }

    private func expect(_ code: FailureCode, _ action: () async throws -> Void, file: StaticString = #filePath,
                        line: UInt = #line) async {
        do { try await action(); XCTFail("Expected typed failure", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Unexpected failure type: \(type(of: error))", file: file, line: line) }
    }
}

private struct IngressFixture: Sendable {
    let rig: ArtifactDownloadFixture
    let owner: ArtifactsRepository
    let repository: CatalogRepository
    let config: ConfigurationRepository
    let fence: ConfigurationGenerationFenceCoordinator
    let ingress: ArtifactIngressComposition

    static func make(authorized: Bool = true, clock: any MonotonicClock = ArtifactRepositoryClock(),
                     pause: IngressPause? = nil) async throws -> Self {
        let rig = try await ArtifactDownloadFixture.make(authorized: authorized, schemaVersion: PrivateStore.catalogWriterSchemaVersion)
        let owner = ArtifactsRepository(store: rig.store, schema: rig.schema, files: rig.files, rootID: rig.rootID, clock: rig.clock)
        let catalog = try CatalogRepository(store: rig.store, schema: rig.schema, installationID: rig.scope.installationID,
                                            artifacts: owner, clock: rig.clock)
        let fence = ConfigurationGenerationFenceCoordinator(initial: [rig.scope: .init()], clock: rig.clock)
        let schema = try SettingSchema(descriptors: M08Settings.configurationDescriptors() + M09Settings.configurationDescriptors())
        let config = ConfigurationRepository(store: rig.store, schema: rig.schema, settingSchema: schema,
            currentGenerations: .init(), clock: rig.clock, generationFence: fence)
        let archives = ConfinedArchiveAdapter(files: rig.files, stageParent: rig.root.appendingPathComponent("extractions"), clock: rig.clock)
        let inspector = BundleManifestInspector(files: rig.files, archives: archives, clock: rig.clock)
        let ingress = ArtifactIngressComposition(installation: rig.scope.installationID,
            operatingSystem: try CatalogOSVersion("15.0"), platform: .init("ios"), settings: config, clock: clock,
            originals: owner, capture: { intent, document, validate in
                if let pause { await pause.enter() }
                let input = intent.acquisition
                let workflow = rig.workflow(current: { operation in
                    guard input.operation == operation else { throw CocoaError(.fileReadNoPermission) }
                    try await validate()
                    return (input.scope, input.generations)
                }, resolve: { id, operation, scope, generations in
                    guard let document, input.source == .localSelection(id), input.operation == operation,
                          input.scope == scope, input.generations == generations else { throw CocoaError(.fileReadNoPermission) }
                    return document
                })
                let revision = try await owner.acquisitionRevision(for: input)
                return try await workflow.acquire(input, policy: intent.acquisitionPolicy, archive: intent.archivePolicy,
                                                  expected: revision)
            }, inspect: { original, policy in
                let observed = try await inspector.inspectForReview(original, policy: policy)
                return try PermissionReview.Inspection(metadata: observed.metadata, lease: original.lease,
                    targets: observed.permissions.map {
                        try .init(path: $0.path, entitlements: $0.entitlements, privacyKeys: $0.usageKeys)
                    })
            })
        return Self(rig: rig, owner: owner, repository: catalog, config: config, fence: fence, ingress: ingress)
    }

    func request(_ lease: ArtifactLease) throws -> OriginalPayloadRequest {
        try .init(artifactID: lease.artifact.id, byteCount: lease.artifact.byteCount, operation: lease.operation,
                  scope: lease.scope, generations: lease.generations, deadline: lease.deadline)
    }

    func catalog(_ transport: IngressFeed) async throws -> CatalogComposition {
        let settingsScope = try SettingScope(identity: rig.scope)
        let snapshot = try await config.snapshot(settingsScope)
        let context = try CatalogBrowseContext(scope: rig.scope, generations: .init(), configuration: snapshot.id,
            registryGeneration: .init(rawValue: 1), operatingSystem: CatalogOSVersion("15.0"), platform: .init("ios"))
        return try CatalogComposition(context: context, clock: rig.clock, configuration: config, repository: repository,
            sourceConfiguration: { _, request in
                let scope = try SettingScope(identity: request.scope)
                try await fence.replace(.init(), for: scope.identity)
                let snapshot = try await config.snapshot(scope)
                return try await M09Settings.loadSourceOverrides(from: config, expectedScope: scope, expectedRevision: snapshot.revision)
            }, fetchPreview: { input, _ in .init(data: await transport.bytes, finalURL: input.url) },
            fetchRefresh: { input in .feed(.init(data: await transport.bytes, finalURL: input.input.url)) })
    }

    func catalogContext(source: CatalogSourceRecord? = nil, application: SourceApplicationKey? = nil) throws -> CatalogRequestContext {
        let scope = try Scope(installationID: rig.scope.installationID, appID: application.map(ApplicationScopeID.catalog), sourceID: source?.id)
        return .init(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: scope, generations: .init(), sourceGeneration: source?.generation ?? .init(rawValue: 1),
            deadline: .init(instant: .init(uptimeNanoseconds: 120_000_000_000)))
    }

    func select(_ source: CatalogSourceRecord, owner: CatalogComposition) async throws -> FrozenCatalogIngress {
        let app = try XCTUnwrap(source.applications.first)
        let request = try catalogContext(source: source, application: app)
        let revision = try XCTUnwrap(source.lastGood)
        let query = try ReleaseQuery(sourceApplication: app, targetOS: owner.context.operatingSystem, platform: owner.context.platform,
                                     catalogRevision: revision, context: request)
        let results = try await owner.releases(query)
        let release = try XCTUnwrap(results.first)
        let download = DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: release.key.artifactDescriptorDigest.digest))
        let target = try TargetCompatibility(sourceApplication: app, operatingSystem: query.targetOS, platform: query.platform,
                                             catalogRevision: revision, context: request, download: download)
        let selected = try await owner.select(release.id, target: target)
        return try await owner.takeIngress(selected)
    }
}

private actor IngressSceneWitness {
    private(set) var isCurrent = true
    func leave() { isCurrent = false }
}

private actor IngressFeed {
    private(set) var bytes: Data
    init(_ data: Data) { bytes = data }
    func replace(_ data: Data) { bytes = data }
}

private actor IngressPause {
    private var entered = false
    private var ready: CheckedContinuation<Void, Never>?
    private var pending: CheckedContinuation<Void, Never>?

    func enter() async {
        await withCheckedContinuation { point in
            pending = point
            entered = true
            ready?.resume()
            ready = nil
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { ready = $0 }
    }

    func resume() {
        pending?.resume()
        pending = nil
    }
}

private final class IngressClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 10
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: tick) } }
    func expire(_ value: UInt64) { lock.withLock { tick = value } }
}

private func archive(version: String = "1.0", declaresEntitlement: Bool = false) throws -> Data {
    // A structural ARM64 Mach-O fixture with no signature or executable payload.
    let executable = Data([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0,
                           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    func info(_ bundle: String, _ binary: String, _ usage: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": bundle,
            "CFBundleExecutable": binary, "CFBundleShortVersionString": version, "CFBundleVersion": "1",
            usage: "private-sentinel-use-description"], format: .binary, options: 0)
    }
    let base = "Payload/Demo.app"
    let plugin = base + "/PlugIns/Extension.appex"
    let main = declaresEntitlement ? try declaredPermissionsImage(header: executable) : executable
    let files = [(base + "/Info.plist", try info("org.example.demo", "Demo", "NSCameraUsageDescription")),
                 (base + "/Demo", main),
                 (plugin + "/Info.plist", try info("org.example.demo.extension", "Extension", "NSMicrophoneUsageDescription")),
                 (plugin + "/Extension", executable)]
    return TestZIP.make(files.map { TestZIPMember($0.0, plain: $0.1, compressed: $0.1, mode: 0o100644, method: 0) })
}

/// Bounded metadata fixture only. It contains neither an executable payload nor a signing authority.
private func declaredPermissionsImage(header: Data) throws -> Data {
    func word(_ value: UInt32, order: Endianness) -> Data {
        var encoded = order == .big ? value.bigEndian : value.littleEndian
        return withUnsafeBytes(of: &encoded) { Data($0) }
    }
    let xml = try PropertyListSerialization.data(fromPropertyList: [
        "com.apple.developer.associated-domains": ["applinks:private-sentinel.example"]
    ], format: .xml, options: 0)
    let entitlement = word(0xfade7171, order: .big) + word(UInt32(xml.count + 8), order: .big) + xml
    let body = word(0xfade0cc0, order: .big) + word(UInt32(entitlement.count + 20), order: .big)
        + word(1, order: .big) + word(5, order: .big) + word(20, order: .big) + entitlement
    var image = header
    image.replaceSubrange(16..<24, with: word(1, order: .little) + word(16, order: .little))
    image += word(0x1d, order: .little) + word(16, order: .little) + word(48, order: .little)
        + word(UInt32(body.count), order: .little) + body
    return image
}

private enum Endianness { case big, little }

private func feed(url: URL, bytes: Data, version: String) throws -> Data {
    let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes))).hex
    let release: [String: Any] = ["version": version, "date": "2025-01-03", "sha256": digest, "size": bytes.count,
                                  "downloadURL": url.absoluteString]
    let app: [String: Any] = ["name": "Demo", "bundleIdentifier": "org.example.demo", "developerName": "Fixture",
        "localizedDescription": "Fixture application", "iconURL": "https://source.example/icon.png", "versions": [release]]
    return try JSONSerialization.data(withJSONObject: ["name": "Fixture", "apps": [app]], options: .sortedKeys)
}
