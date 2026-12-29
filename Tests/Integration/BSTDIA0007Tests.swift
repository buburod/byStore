@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class BSTDIA0007Tests: XCTestCase {
    func testSelectedPlistFieldsFormatAsTextXMLAndJSONWithoutPrivateValues() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let input = try await f.publish()
        let workflow = f.workflow()
        let report = try await f.inspect(input, .information, using: workflow)
        let field = BundleResourceInspection.CopySelection.field(["CFBundleShortVersionString"])
        let text = try await workflow.copy(report, selection: field, format: .text)
        let json = try await workflow.copy(report, selection: field, format: .json)
        let xml = try await workflow.copy(report, selection: field, format: .xml)
        XCTAssertEqual(String(decoding: text, as: UTF8.self), "1.2.3")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed) as? String, "1.2.3")
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: xml, format: nil) as? String, "1.2.3")
        let nested = try await workflow.copy(report, selection: .field(["CFBundleSupportedPlatforms", "0"]), format: .text)
        XCTAssertEqual(String(decoding: nested, as: UTF8.self), "iPhoneOS")

        await expect(.userRejected) {
            _ = try await workflow.copy(report, selection: .field(["CFBundleIdentifier"]), format: .text)
        }
        await expect(.userRejected) {
            _ = try await workflow.copy(report, selection: .displayProjection, format: .json)
        }
        XCTAssertFalse(String(describing: report).contains("PRIVATE240"))
        XCTAssertFalse(String(reflecting: report.fields).contains("PRIVATE240"))
        try f.assertClean()
        try await f.store.close()
    }

    func testCodeResourcesCopiesApprovedStructuredCountsWithoutResourceNames() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let sealed = try PropertyListSerialization.data(fromPropertyList: [
            "files2": ["PRIVATE240-sealed-resource": ["hash2": Data(repeating: 22, count: 32)]],
            "rules2": ["PRIVATE240-pattern": true]
        ], format: .binary, options: 0)
        let input = try await f.publish(extras: [f.app + "/_CodeSignature/CodeResources": sealed])
        let workflow = f.workflow()
        let report = try await f.inspect(input, .codeResources, using: workflow)
        let json = try await workflow.copy(report, selection: .displayProjection, format: .json)
        let xml = try await workflow.copy(report, selection: .displayProjection, format: .xml)
        let text = try await workflow.copy(report, selection: .displayProjection, format: .text)
        for representation in [json, xml, text] {
            XCTAssertFalse(String(decoding: representation, as: UTF8.self).contains("PRIVATE240"))
        }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: json) as? [String: Int], ["files2Count": 1, "rules2Count": 1])
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Int],
            ["files2Count": 1, "rules2Count": 1])
        let again = try await workflow.copy(report, selection: .displayProjection, format: .json)
        XCTAssertEqual(again, json)
        try f.assertClean()
        try await f.store.close()
    }

    func testPreviewRequiresExactOwnerAdmissionAndDoesNotProduceCopyBytes() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jPZkAAAAASUVORK5CYII="))
        let path = try BundleRelativePath(rawValue: f.app + "/preview.png")
        let other = try BundleRelativePath(rawValue: f.app + "/private.png")
        let input = try await f.publish(extras: [path.rawValue: png, other.rawValue: png])
        let workflow = f.workflow(preview: { resource, binding in
            resource.path == path && binding.lease.scope == f.storage.scope
                && binding.selection == BundleDiagnosticSelection(resource: .preview(path))
        })
        await expect(.userRejected) { _ = try await f.inspect(input, .preview(other), using: workflow) }
        let report = try await f.inspect(input, .preview(path), using: workflow)
        XCTAssertTrue(report.canPreview)
        let observed = try await workflow.withPreview(report) { format, payload in
            guard case .png = format else { throw CocoaError(.fileReadCorruptFile) }
            return Data(payload)
        }
        XCTAssertEqual(observed, png)
        await expect(.userRejected) {
            _ = try await workflow.copy(report, selection: .displayProjection, format: .json)
        }
        try f.assertClean()
        try await f.store.close()
    }

    func testMachOAndEntitlementsUseObservedBytesAndExistingBoundedDecoders() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let signed = try PortableBundleDiagnosticVector()
        let input = try await f.publish(executable: signed.executable)
        let workflow = f.workflow(executable: { bytes, check in
            let validator = try MachOValidation(maximumBytes: Int(ArchivePolicy.maximumStreamingBufferBytes), maximumRecords: 2_048)
            return try validator.inspect(bytes, checkpoint: check).slices.map(\.cpuType)
        })
        let machine = try await f.inspect(input, .executable, using: workflow)
        let machineJSON = try await workflow.copy(machine, selection: .displayProjection, format: .json)
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: machineJSON) as? [String: Any])
        XCTAssertEqual(payload["sliceCount"] as? Int, 1)
        XCTAssertEqual((payload["architectureTypes"] as? [Int])?.count, 1)
        let signedView = try await f.inspect(input, .executable, using: f.workflow())
        XCTAssertTrue(signedView.fields.contains { $0.key == "signedFileTypes" })

        let entitlements = try await f.inspect(input, .entitlements, using: workflow)
        let data = try await workflow.copy(entitlements, selection: .displayProjection, format: .json)
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(fields["entitlementCount"] as? Int, 1)
        XCTAssertEqual(fields["get-task-allow"] as? Bool, true)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("FIXTUREM08"))
        try f.assertClean()
        try await f.store.close()
    }

    func testMalformedExecutableDERAndCodeResourcesDoNotEmitViews() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let workflow = f.workflow()
        let malformedImage = try await f.publish(executable: Data([0, 0, 0, 0]))
        await expect(.unavailable) { _ = try await f.inspect(malformedImage, .executable, using: workflow) }
        let signed = try PortableBundleDiagnosticVector()
        var invalidDER = signed.executable
        invalidDER[signed.derPayloadOffset] = 0
        let invalid = try await f.publish(executable: invalidDER)
        await expect(.invalidInput) { _ = try await f.inspect(invalid, .entitlements, using: workflow) }
        let malformedPlist = try PropertyListSerialization.data(fromPropertyList: ["files2": [1, 2]], format: .binary, options: 0)
        let invalidSeal = try await f.publish(extras: [f.app + "/_CodeSignature/CodeResources": malformedPlist])
        await expect(.invalidInput) { _ = try await f.inspect(invalidSeal, .codeResources, using: workflow) }
        try f.assertClean()
        try await f.store.close()
    }

    func testForeignSelectionAndUnsafeArchiveAreRejectedBeforeDelivery() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let original = try await f.publish()
        let absent = try BundleRelativePath(rawValue: "Payload/Other.app")
        let workflow = f.workflow()
        await expect(.unavailable) {
            _ = try await f.inspect(original, .information, using: workflow, target: absent)
        }
        let unsafe = try await f.publish(extras: ["Payload/Demo.app/../PRIVATE240-outside": Data([1])])
        await expect(.invalidInput) { _ = try await f.inspect(unsafe, .information, using: workflow) }
        try f.assertClean()
        try await f.store.close()
    }

    func testPrivateProtectedUnclassifiedAndMixedNestedReleaseFailsClosed() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let input = try await f.publish()
        for release: BundleDiagnosticField.Release in [.privateValue, .protectedValue, .unclassified, .publicDiagnostic] {
            let workflow = f.workflow(postprocess: { reading in
                let foreign = try ArtifactLease(id: UUID(), artifact: input.artifact, operation: input.operation,
                    scope: Scope(installationID: .init(UUID())), generations: .init(), deadline: input.deadline,
                    issuedAt: f.storage.clock.now())
                let binding = release == .publicDiagnostic
                    ? BundleDiagnosticBinding(lease: foreign, manifestID: reading.binding.manifestID, selection: reading.binding.selection)
                    : reading.binding
                let nested = BundleDiagnosticField(binding: binding, key: "blocked", release: release, value: .text("PRIVATE240-value"))
                let root = BundleDiagnosticField(binding: reading.binding, key: "structured", release: .publicDiagnostic,
                    value: .dictionary([nested]))
                return .init(binding: reading.binding, fields: [root])
            })
            let report = try await f.inspect(input, .information, using: workflow)
            for format: BundleResourceInspection.CopyFormat in [.text, .xml, .json] {
                await expect(release == .publicDiagnostic ? .staleGeneration : .userRejected) {
                    _ = try await workflow.copy(report, selection: .displayProjection, format: format)
                }
                await expect(release == .publicDiagnostic ? .staleGeneration : .userRejected) {
                    _ = try await workflow.copy(report, selection: .field(["structured", "blocked"]), format: format)
                }
            }
        }
        try f.assertClean()
        try await f.store.close()
    }

    func testEmptyDuplicateAndOversizedDisplaySelections() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let input = try await f.publish()
        let empty = f.workflow(postprocess: { .init(binding: $0.binding, fields: []) })
        let none = try await f.inspect(input, .information, using: empty)
        let zero = try await empty.copy(none, selection: .displayProjection, format: .xml)
        XCTAssertTrue(zero.isEmpty)
        let normal = f.workflow()
        let report = try await f.inspect(input, .information, using: normal)
        let unselected = try await normal.copy(report, selection: .field([]), format: .json)
        XCTAssertTrue(unselected.isEmpty)

        let repeated = f.workflow(postprocess: { value in
            let field = BundleDiagnosticField(binding: value.binding, key: "number", release: .publicDiagnostic,
                value: .integer(1))
            return .init(binding: value.binding, fields: [field, field])
        })
        let duplicate = try await f.inspect(input, .information, using: repeated)
        await expect(.invalidInput) { _ = try await repeated.copy(duplicate, selection: .displayProjection, format: .json) }
        let oversized = f.workflow(postprocess: { value in
            .init(binding: value.binding, fields: [.init(binding: value.binding, key: "size", release: .publicDiagnostic,
                value: .text(String(repeating: "a", count: Int(ArchivePolicy.maximumPathUTF8Bytes) + 1)))])
        })
        let large = try await f.inspect(input, .information, using: oversized)
        await expect(.invalidInput) { _ = try await oversized.copy(large, selection: .displayProjection, format: .json) }
        try f.assertClean()
        try await f.store.close()
    }

    func testCancellationAndStalePostReadConfigurationCannotPublishOrHoldAnExtraction() async throws {
        let f = try await BundleDiagnosticFixture.open()
        defer { f.storage.cleanup() }
        let input = try await f.publish()
        let cancel = f.workflow(postprocess: { reading in
            withUnsafeCurrentTask { $0?.cancel() }
            return reading
        })
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task { try await f.inspect(input, .information, using: cancel) }.value
        }
        let changes = BundleDiagnosticRevisions()
        let drift = f.workflow(current: { _ in
            .init(scope: f.storage.scope, generations: f.storage.generations,
                  configurationRevision: .init(rawValue: await changes.value))
        }, postprocess: { reading in
            await changes.advance()
            return reading
        })
        await expect(.staleGeneration) { _ = try await f.inspect(input, .information, using: drift) }
        let expired = f.workflow(wall: f.wall.addingTimeInterval(61))
        await expect(.deadlineExceeded) { _ = try await f.inspect(input, .information, using: expired) }
        let tracked = await f.reader.active
        XCTAssertTrue(tracked.isEmpty)
        try f.assertClean()
        try await f.store.close()
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("PRIVATE240"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE240"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed failure.", file: file, line: line)
        }
    }
}

private struct BundleDiagnosticFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let store: PrivateStore
    let owner: ArtifactsRepository
    let reader: BundleDiagnosticRetentions
    let stages: URL
    let app = "Payload/Demo.app"
    let wall = Date(timeIntervalSince1970: 1_800_000_000)

    static func open() async throws -> Self {
        let fixture = try ArtifactRepositoryFixture()
        let store = try await fixture.open()
        let stages = fixture.root.appendingPathComponent("bundle-resource-observation")
        try FileManager.default.createDirectory(at: stages, withIntermediateDirectories: false)
        let owner = fixture.owner(store)
        return .init(storage: fixture, store: store, owner: owner, reader: .init(owner: owner), stages: stages)
    }

    func publish(executable: Data = Data([1]), extras: [String: Data] = [:]) async throws -> ArtifactLease {
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "org.example.PRIVATE240",
            "CFBundleExecutable": "Demo",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "7",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "PRIVATE240-unclassified": ["child": "PRIVATE240-value"]
        ], format: .binary, options: 0)
        var entries = extras
        entries[app + "/Info.plist"] = info
        entries[app + "/Demo"] = executable
        let archive = try Archive(accessMode: .create)
        for (path, data) in entries.sorted(by: { $0.key < $1.key }) {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { offset, count in
                let start = Int(offset)
                return data.subdata(in: start..<(start + count))
            }
        }
        let operation = storage.newOperation()
        let (artifact, file) = try await storage.place(try XCTUnwrap(archive.data), operation: operation)
        let revision = try await storage.revision(store)
        let receipt = try await owner.publish(ArtifactOwnershipRecord(subject: .acquired(artifact), file: file),
            operation: operation, expected: revision, batchID: UUID(), deadline: storage.deadline)
        XCTAssertEqual(receipt.disposition, .committed)
        return try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: storage.scope,
            generations: storage.generations, deadline: storage.deadline, issuedAt: storage.clock.now())
    }

    func workflow(current: BundleResourceInspection.Current? = nil, wall: Date? = nil,
                  executable: BundleManifestInspector.InspectExecutable? = nil,
                  preview: @escaping BundleManifestInspector.AdmitPreview = { _, _ in false },
                  postprocess: @escaping @Sendable (BundleDiagnosticReading) async throws -> BundleDiagnosticReading = { $0 })
        -> BundleResourceInspection {
        let archives = ConfinedArchiveAdapter(files: storage.files, stageParent: stages, clock: storage.clock)
        let inspector = BundleManifestInspector(files: storage.files, archives: archives, clock: storage.clock)
        return .init(originals: reader, current: current ?? { _ in
            .init(scope: storage.scope, generations: storage.generations, configurationRevision: .init(rawValue: 1))
        }, read: { original, selection, policy in
            let value = try await inspector.inspectDiagnosticResource(original, selection: selection, policy: policy,
                executable: executable, admitPreview: preview)
            return try await postprocess(value)
        }, clock: storage.clock, wallClock: { wall ?? self.wall })
    }

    func inspect(_ input: ArtifactLease, _ kind: BundleDiagnosticSelection.Resource,
                 using workflow: BundleResourceInspection, target: BundleRelativePath? = nil)
        async throws -> BundleResourceInspection.Report {
        let context = try FrozenContext(operationID: input.operation.operationID, scope: input.scope,
            configurationRevision: .init(rawValue: 1), generations: input.generations,
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        return try await workflow.inspect(input, context: context, selection: .init(target: target, resource: kind),
            policy: ArchivePolicy())
    }

    func assertClean(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stages.path), [], file: file, line: line)
    }
}

private actor BundleDiagnosticRetentions: OriginalPayloadOwnerPort {
    let owner: ArtifactsRepository
    private(set) var active = Set<UUID>()

    init(owner: ArtifactsRepository) { self.owner = owner }

    func retainOriginal(_ request: OriginalPayloadRequest) async throws -> OriginalPayloadLease? {
        let original = try await owner.retainOriginal(request)
        if let original { active.insert(original.lease.id) }
        return original
    }

    func releaseOriginal(_ original: OriginalPayloadLease) async {
        await owner.releaseOriginal(original)
        active.remove(original.lease.id)
    }
}

private actor BundleDiagnosticRevisions {
    private(set) var value: UInt64 = 1
    func advance() { value += 1 }
}


/// Transport of the existing independent verifier fixture. It contains only the synthetic
/// executable bytes. The local fixture generator discards the temporary identity material.
private struct PortableBundleDiagnosticVector {
    let executable: Data
    let derPayloadOffset = 9024

    init() throws {
        let encoded = """
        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
        AAA=
        """
        let data = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        let archive = try Archive(data: data, accessMode: .read)
        let entry = try XCTUnwrap(archive["diagnostic-executable"])
        var bytes = Data()
        _ = try archive.extract(entry) { bytes.append($0) }
        XCTAssertEqual(bytes.count, 12288)
        executable = bytes
    }
}
