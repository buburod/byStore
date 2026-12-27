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
final class BSTART0016Tests: XCTestCase {
    func testSelectedImageYieldsBoundSquarePNGAtEachDeviceScale() async throws {
        let fixture = try IconFixture()
        let input = try fixture.png(width: 105, height: 45)
        let lease = try fixture.lease(input)
        let workflow = try await fixture.workflow(.replace(lease))
        for scale in UInt8(1)...3 {
            let image = try fixture.render(input, lease: lease, scale: scale)
            let source = try XCTUnwrap(CGImageSourceCreateWithData(image.png as CFData, nil))
            let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
            XCTAssertEqual(decoded.width, Int(scale) * 60)
            XCTAssertEqual(decoded.height, Int(scale) * 60)
            XCTAssertEqual(image.binding.source, lease.artifact)
            XCTAssertEqual(image.binding.stage, fixture.stage)
            XCTAssertEqual(image.binding.digest, try iconDigest(image.png))
            let plan = try fixture.plan(workflow, image)
            XCTAssertEqual(plan.changes, [.replaceIcon(target: fixture.main.path, contentDigest: image.binding.digest)])
        }
    }

    func testAlreadySizedPNGIsPreservedExactlyAndReusedDeterministically() async throws {
        let fixture = try IconFixture()
        let input = try fixture.png(width: 120, height: 120)
        let lease = try fixture.lease(input)
        let workflow = try await fixture.workflow(.replace(lease))
        let first = try fixture.render(input, lease: lease, scale: 2)
        let second = try fixture.render(input, lease: lease, scale: 2)
        XCTAssertEqual(first.png, input)
        XCTAssertEqual(first.png, second.png)
        XCTAssertEqual(try fixture.plan(workflow, first), try fixture.plan(workflow, second))
    }

    func testRetainedOverrideIsUsedOnStoreUpdateAndRestoreStartsFromOriginal() async throws {
        let fixture = try IconFixture()
        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        let saved = try fixture.saved(lease, width: 60, height: 60)
        let pending = try await fixture.workflow(nil, saved: saved, ask: true)
        XCTAssertTrue(pending.needsSelection)
        assertFailure(.unavailable) { _ = try fixture.plan(pending, nil) }

        let automatic = try await fixture.workflow(nil, saved: saved, ask: true, update: true)
        let reuse = try await fixture.workflow(.useRetained, saved: saved, ask: true)
        let restore = try await fixture.workflow(.restoreOriginal, saved: saved, ask: true)
        for workflow in [automatic, reuse] {
            XCTAssertFalse(workflow.needsSelection)
            XCTAssertEqual(workflow.retainedOverride, saved.alternateIcon)
            let rendered = try fixture.render(png, lease: lease, retained: workflow.retainedOverride)
            XCTAssertEqual(try fixture.plan(workflow, rendered).changes.count, 1)
        }
        XCTAssertFalse(restore.needsSelection)
        XCTAssertNil(restore.source)
        XCTAssertTrue(try fixture.plan(restore, nil).changes.isEmpty)
        XCTAssertEqual(saved.alternateIcon.protectedPNG, lease.artifact)
        let disabled = try await fixture.workflow(nil)
        XCTAssertTrue(try fixture.plan(disabled, nil).changes.isEmpty)
    }

    func testMalformedOversizedAndWrongDigestInputsAreRejected() throws {
        let fixture = try IconFixture()
        let bad = Data("private-sentinel-image".utf8)
        let invalid = try fixture.lease(bad)
        assertFailure(.invalidInput) { _ = try fixture.render(bad, lease: invalid) }
        let wide = try fixture.png(width: Int(M08Settings.maximumAlternateIconDimension) + 1, height: 1)
        let wideLease = try fixture.lease(wide)
        assertFailure(.invalidInput) { _ = try fixture.render(wide, lease: wideLease) }

        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        var changed = png
        changed[0] ^= 1
        assertFailure(.integrityFailure) { _ = try fixture.render(changed, lease: lease) }
        assertFailure(.invalidInput) { _ = try fixture.render(png, lease: lease, scale: 0) }
        assertFailure(.invalidInput) { _ = try fixture.render(png, lease: lease, scale: 4) }
    }

    func testSavedMetadataAndDifferentScopeCannotAuthorizeImage() async throws {
        let fixture = try IconFixture()
        let other = try IconFixture()
        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        let mistaken = try fixture.saved(lease, width: 61, height: 60)
        let wrongDevice = try other.lease(png)
        let foreignState = try other.saved(wrongDevice, width: 60, height: 60)
        assertFailure(.integrityFailure) { _ = try fixture.render(png, lease: lease, retained: mistaken.alternateIcon) }
        assertFailure(.staleGeneration) { _ = try fixture.render(png, lease: wrongDevice) }
        do {
            _ = try await fixture.workflow(.useRetained, saved: foreignState)
            XCTFail("Expected stale application scope")
        } catch let error as Failure {
            XCTAssertEqual(error.code, .staleGeneration)
        }
    }

    func testReplacementUpdatesPrimaryIconAndPreservesUnrelatedPlistValues() async throws {
        let fixture = try IconFixture()
        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        let workflow = try await fixture.workflow(.replace(lease))
        let image = try fixture.render(png, lease: lease)
        let replacement = try fixture.replace(image, plan: fixture.plan(workflow, image))
        let values = try XCTUnwrap(try PropertyListSerialization.propertyList(from: replacement.plist,
            format: nil) as? [String: Any])
        let old = try XCTUnwrap(try PropertyListSerialization.propertyList(from: fixture.plist, format: nil) as? [String: Any])
        let entries = try XCTUnwrap(values["CFBundleIcons"] as? [String: Any])
        let primary = try XCTUnwrap(entries["CFBundlePrimaryIcon"] as? [String: [String]])
        let stem = try XCTUnwrap(primary["CFBundleIconFiles"]?.first)
        XCTAssertEqual(replacement.plistPath.rawValue, fixture.main.path.rawValue + "/Info.plist")
        XCTAssertEqual(replacement.pngPath.rawValue, fixture.main.path.rawValue + "/" + stem + "@1x.png")
        XCTAssertEqual(replacement.originalPlistDigest, try iconDigest(fixture.plist))
        XCTAssertEqual(replacement.png, png)
        XCTAssertEqual(entries["CFBundleAlternateIcons"] as? [String: String], ["Retained": "Untouched"])
        let pad = try XCTUnwrap(values["CFBundleIcons~ipad"] as? [String: Any])
        XCTAssertEqual(pad["Unrelated"] as? String, (old["CFBundleIcons~ipad"] as? [String: String])?["Unrelated"])
        XCTAssertEqual(pad["CFBundlePrimaryIcon"] as? [String: [String]], primary)
        XCTAssertEqual(values["CFBundleIdentifier"] as? String, fixture.manifest.originalMainBundleID.rawValue)
        XCTAssertEqual(values["Unrelated"] as? String, "private-sentinel metadata")
        for value in [String(describing: replacement), String(reflecting: replacement), String(reflecting: workflow),
                      String(reflecting: image), String(reflecting: image.binding)] {
            XCTAssertFalse(value.contains("private-sentinel"))
        }
        var modified = fixture.plist
        modified[0] ^= 1
        assertFailure(.integrityFailure) { _ = try fixture.replace(image, plan: fixture.plan(workflow, image), plist: modified) }
    }

    func testStageBoundRenderingCannotBeReusedForAnotherStageOrExpiredRead() async throws {
        let fixture = try IconFixture()
        let other = try IconFixture()
        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        let otherLease = try other.lease(png)
        let workflow = try await fixture.workflow(.replace(lease))
        let foreign = try other.render(png, lease: otherLease)
        assertFailure(.staleGeneration) { _ = try fixture.plan(workflow, foreign) }
        assertFailure(.deadlineExceeded) { _ = try fixture.render(png, lease: lease, at: lease.deadline.instant) }
        let ready = try fixture.render(png, lease: lease)
        assertFailure(.deadlineExceeded) {
            _ = try workflow.plan(ready.binding, stage: fixture.stage, context: fixture.context, revision: 1,
                                  at: fixture.stage.deadline.instant)
        }
    }

    func testCancelledPreparationProducesNoResult() async throws {
        let fixture = try IconFixture()
        let png = try fixture.png(width: 60, height: 60)
        let lease = try fixture.lease(png)
        let task = Task { @MainActor in
            try fixture.render(png, lease: lease)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch let error as Failure {
            XCTAssertEqual(error.code, .cancelled)
        }
    }

    func testCandidateFilenameCollisionRejectsConflictingBytes() async throws {
        let source = try IconFixture()
        let png = try source.png(width: 60, height: 60)
        let stem = try iconDigest(png).hex.prefix(16)
        let fixture = try IconFixture(existingIcon: ("CustomAppIcon-" + stem + "@1x.png", Data([42])))
        let lease = try fixture.lease(png)
        let workflow = try await fixture.workflow(.replace(lease))
        let image = try fixture.render(png, lease: lease)
        assertFailure(.conflictingIdentity) { _ = try fixture.replace(image, plan: fixture.plan(workflow, image)) }

        let matching = try IconFixture(existingIcon: ("CustomAppIcon-" + stem + "@1x.png", png))
        let matchingLease = try matching.lease(png)
        let matchingImage = try matching.render(png, lease: matchingLease)
        let matchingWorkflow = try await matching.workflow(.replace(matchingLease))
        XCTAssertNil(try matching.replace(matchingImage, plan: matching.plan(matchingWorkflow, matchingImage)).png)
    }

    func testRenderedPNGIsPromotedReadBackAndReusedThroughProtectedOwnerStore() async throws {
        let fixture = try IconFixture()
        let input = try fixture.png(width: 90, height: 45)
        let selected = try fixture.lease(input)
        let image = try fixture.render(input, lease: selected, scale: 2)
        let candidate = try image.retentionCandidate(at: fixture.now)
        let stage = fixture.stage
        let scope = stage.context.scope
        let rootID = UUID()
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let parent = URL(fileURLWithPath: configured ?? FileManager.default.temporaryDirectory.path).resolvingSymlinksInPath()
        let root = parent.appendingPathComponent("icon-retention-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = IconClock(value: fixture.now)
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: PrivateStore.artifactWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock)
        guard case .ready = try await store.open(schema) else { return XCTFail("Could not open artifact store") }
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: stage.operation, scope: scope,
            generations: stage.context.generations, allowedActions: [.write, .rename, .read], deadline: stage.deadline)
        let files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: scope.installationID,
            sourceAccess: IconFileSource(candidate: candidate, bytes: image.png, authorization: authorization), clock: clock)
        let owner = ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID, clock: clock)
        let request = try OriginalPayloadRequest(artifactID: candidate.id, byteCount: candidate.byteCount,
            operation: stage.operation, scope: scope, generations: stage.context.generations, deadline: stage.deadline)
        let pending = try ProtectedFileStage(id: candidate.storageReferenceID, source: .artifact(candidate),
            operation: stage.operation, scope: scope, generations: stage.context.generations, digest: image.binding.digest,
            byteCount: candidate.byteCount, deadline: stage.deadline)
        let first = try await files.files(.stage(pending), authorization: authorization)
        guard case .staged(let staged) = first.outcome else { return XCTFail("Expected protected stage") }
        let promotion = try await files.files(.promote(staged, expectedRevision: staged.revision), authorization: authorization)
        guard case .promoted(let file) = promotion.outcome else { return XCTFail("Expected protected promotion") }
        let beforeCommit = try await owner.retainOriginal(request)
        XCTAssertNil(beforeCommit)
        let expected = try await store.revision(for: scope, generations: stage.context.generations)
        let committed = try await owner.rememberOriginal(candidate, file: file, request: request,
                                                         expected: expected, batchID: UUID())
        XCTAssertEqual(committed, candidate)
        let observed = try await owner.retainOriginal(request)
        let retained = try XCTUnwrap(observed)
        let metadata = try image.retainedOverride(retained, at: fixture.now)
        let saved = try M08ApplicationConfiguration(scope: .init(identity: scope), revision: .init(rawValue: 2),
                                                    alternateIcon: metadata)
        XCTAssertEqual(metadata.pixelWidth, 120)
        XCTAssertEqual(metadata.pixelHeight, 120)
        let read = try await files.files(.read(file, leaseDeadline: stage.deadline), authorization: authorization)
        guard case .readLease(let fileLease) = read.outcome else { return XCTFail("Expected protected readback") }
        let captured = IconFileReadback()
        let capture: @Sendable (UnsafeRawBufferPointer) -> Void = { captured.set(Data($0)) }
        try await files.withBorrowedFile(fileLease, authorization: authorization, using: capture)
        let result = try XCTUnwrap(captured.get())
        XCTAssertEqual(result, image.png)
        let reuse = try await fixture.workflow(.useRetained, saved: saved)
        let rendered = try fixture.render(result, lease: retained.lease, retained: reuse.retainedOverride, scale: 2)
        XCTAssertEqual(rendered.png, result)
        XCTAssertEqual(try fixture.plan(reuse, rendered).changes.count, 1)
        await owner.releaseOriginal(retained)
    }

    private func assertFailure(_ expected: FailureCode, _ body: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        do {
            try body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let error as Failure {
            XCTAssertEqual(error.code, expected, file: file, line: line)
            XCTAssertFalse(String(describing: error).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct IconFixture: Sendable {
    let now = MonotonicInstant(uptimeNanoseconds: 10)
    let effective = EffectiveBundleID("org.example.private-sentinel")
    let context: FrozenContext
    let stage: StageLease
    let main: ManifestTarget
    let manifest: BundleManifest
    let plist: Data

    init(existingIcon: (String, Data)? = nil) throws {
        let device = DeviceID(UUID())
        let scope = try Scope(installationID: .init(UUID()), deviceID: device,
            appID: .installed(.init(deviceID: device, effectiveBundleID: effective)))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        context = try FrozenContext(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: ContextGenerations(), deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)),
            interactionPolicy: .foreground)
        let id = OriginalBundleID("org.example.private-sentinel-original")
        plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": id.rawValue, "Unrelated": "private-sentinel metadata",
            "CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconFiles": ["Original"]],
                              "CFBundleAlternateIcons": ["Retained": "Untouched"]],
            "CFBundleIcons~ipad": ["Unrelated": "OriginalPad"]
        ], format: .binary, options: 0)
        let original = try ArtifactRef(id: .init(digest: .init(digest: iconDigest(Data([3]))), kind: .init("ipa")),
            byteCount: 4096, storageReferenceID: UUID())
        let path = "Payload/Demo.app"
        let resources = try existingIcon.map { name, bytes in
            [try ManifestResource(path: .init(rawValue: path + "/" + name), digest: iconDigest(bytes), byteCount: UInt64(bytes.count))]
        } ?? []
        main = try ManifestTarget(path: .init(rawValue: path), kind: .mainApplication, parentPath: nil,
            originalBundleID: id, executablePath: .init(rawValue: path + "/Code"),
            executableDigest: iconDigest(Data([4])), infoPlistDigest: iconDigest(plist), resources: resources, byteCount: 2048)
        manifest = try BundleManifest(id: .init(digest: iconDigest(Data([5]))), artifactID: original.id, revision: 1,
            originalMainBundleID: id, targets: [main], platform: .init("ios"), expandedByteCount: 2048)
        stage = try StageLease(id: UUID(), source: original, manifest: manifest, operation: operation, context: context,
            deadline: .init(instant: .init(uptimeNanoseconds: 100)), stageRevision: 1, issuedAt: now)
    }

    func png(width: Int, height: Int) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 0.1, green: 0.4, blue: 0.7, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    func lease(_ bytes: Data) throws -> ArtifactLease {
        try ArtifactLease(id: UUID(), artifact: .init(id: .init(digest: .init(digest: iconDigest(bytes)), kind: .init("png")),
            byteCount: UInt64(bytes.count), manifestID: manifest.id, storageReferenceID: UUID()),
            operation: stage.operation, scope: context.scope, generations: context.generations,
            deadline: .init(instant: .init(uptimeNanoseconds: 50)), issuedAt: now)
    }

    func saved(_ lease: ArtifactLease, width: UInt32, height: UInt32) throws -> M08ApplicationConfiguration {
        try .init(scope: .init(identity: context.scope), revision: .init(rawValue: 1),
            alternateIcon: .init(protectedPNG: lease.artifact, targetBundleIdentifier: effective,
                                 pixelWidth: width, pixelHeight: height))
    }

    func workflow(_ selection: AlternateApplicationIconSelection?, saved: M08ApplicationConfiguration? = nil,
                  ask: Bool = false, update: Bool = false) async throws -> AlternateApplicationIcon {
        let global = try Scope(installationID: context.scope.installationID)
        let scope = try SettingScope(identity: global)
        let setting = ConfigurationSetting(identity: .init(id: try SettingID("SET-044"), scope: scope),
                                           value: SettingValue(boolean: ask), businessOwner: .artifacts)
        let snapshot = try ConfigSnapshot(id: .init(scope: global, schemaVersion: 1, revision: context.configurationRevision),
                                          scope: scope, settings: [setting])
        let globalConfiguration = try await M08Settings.loadGlobalConfiguration(from: IconConfigFixture(value: snapshot),
            expectedScope: scope, expectedRevision: context.configurationRevision)
        return try AlternateApplicationIcon(stage: stage, manifest: manifest, context: context,
            configuration: .init(configuration: globalConfiguration), saved: saved, selection: selection, isStoreUpdate: update, at: now)
    }

    func render(_ bytes: Data, lease: ArtifactLease, retained: M08AlternateIconOverride? = nil,
                scale: UInt8 = 1, at instant: MonotonicInstant? = nil) throws -> BundleIconCustomizer.Rendered {
        try BundleIconCustomizer.render(bytes, image: lease, retained: retained, stage: stage, context: context,
                                        scale: scale, at: instant ?? now)
    }

    func plan(_ workflow: AlternateApplicationIcon, _ rendered: BundleIconCustomizer.Rendered?) throws -> CustomizationPlan {
        try workflow.plan(rendered?.binding, stage: stage, context: context, revision: 1, at: now)
    }

    func replace(_ image: BundleIconCustomizer.Rendered, plan: CustomizationPlan,
                 plist: Data? = nil) throws -> BundleIconCustomizer.Replacement {
        try BundleIconCustomizer.replacement(image, plan: plan, stage: stage, manifest: manifest,
                                              context: context, originalPlist: plist ?? self.plist, at: now)
    }
}

private func iconDigest(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
    try .init(bytes: Data(SHA256.hash(data: bytes)))
}

private struct IconConfigFixture: ConfigurationPort {
    let value: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CancellationError() }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CancellationError() }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CancellationError() }
}

private struct IconClock: MonotonicClock {
    let value: MonotonicInstant
    func now() -> MonotonicInstant { value }
}

private struct IconFileSource: ProtectedFileSourceAccess {
    let candidate: ArtifactRef
    let bytes: Data
    let authorization: FileScope

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard source == .artifact(candidate), authorization == self.authorization else { throw CocoaError(.fileReadNoPermission) }
        try bytes.withUnsafeBytes(body)
    }
}

private final class IconFileReadback: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func set(_ bytes: Data) { lock.withLock { data = bytes } }
    func get() -> Data? { lock.withLock { data } }
}
