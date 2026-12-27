@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest
import ZIPFoundation

@MainActor
final class BSTART0010Tests: XCTestCase {
    func testProtectedOriginalProducesDeterministicManifestWithNestedTargets() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let files = try [
            "Payload/Demo.app/Info.plist": info("org.example.private-sentinel", binary: "Demo", extras: [
                "CFBundleShortVersionString": "3.2.1", "CFBundleVersion": "91",
                "CFBundleSupportedPlatforms": ["iPhoneOS"], "MinimumOSVersion": "15.0"
            ]),
            "Payload/Demo.app/Demo": Data("inert demo executable fixture".utf8),
            "Payload/Demo.app/Readme.txt": Data("inert readme fixture".utf8),
            "Payload/Demo.app/Empty.txt": Data(),
            "Payload/Demo.app/PlugIns/Widget.appex/Info.plist": info("org.example.private-sentinel.widget", binary: "Widget"),
            "Payload/Demo.app/PlugIns/Widget.appex/Widget": Data("inert widget executable fixture".utf8),
            "Payload/Demo.app/Frameworks/Example.framework/Versions/A/Resources/Info.plist":
                info("org.example.private-sentinel.framework", binary: "Example"),
            "Payload/Demo.app/Frameworks/Example.framework/Versions/A/Example": Data("inert framework executable fixture".utf8)
        ]
        let input = try await fixture.publish(ipa(files))
        let revision = try await fixture.persistence.revision(fixture.store)
        let workflow = fixture.workflow()
        let first = try await workflow.inspect(input, policy: ArchivePolicy(streamingBufferBytes: 32))
        let later = try await workflow.inspect(input, policy: ArchivePolicy())
        XCTAssertEqual(later, first)
        XCTAssertEqual(first.version.rawValue, "3.2.1")
        XCTAssertEqual(first.build.rawValue, "91")
        XCTAssertEqual(first.manifest.platform.rawValue, "ios")
        XCTAssertEqual(first.manifest.minimumOSVersion, "15.0")
        XCTAssertEqual(first.manifest.artifactID, input.artifact.id)
        XCTAssertEqual(first.manifest.expandedByteCount, files.values.reduce(0) { $0 + UInt64($1.count) })
        let main = try XCTUnwrap(first.manifest.targets.first(where: { $0.kind == .mainApplication }))
        let nested = try XCTUnwrap(first.manifest.targets.first(where: { $0.kind == .nestedCode }))
        let extensionTarget = try XCTUnwrap(first.manifest.targets.first(where: { $0.kind == .appExtension }))
        XCTAssertEqual(main.originalBundleID?.rawValue, "org.example.private-sentinel")
        XCTAssertEqual(main.executablePath.rawValue, "Payload/Demo.app/Demo")
        XCTAssertEqual(main.executableDigest, try digest(XCTUnwrap(files[main.executablePath.rawValue])))
        XCTAssertEqual(main.infoPlistDigest, try digest(XCTUnwrap(files["Payload/Demo.app/Info.plist"])))
        XCTAssertEqual(extensionTarget.parentPath, main.path)
        XCTAssertEqual(extensionTarget.executableDigest, try digest(XCTUnwrap(files[extensionTarget.executablePath.rawValue])))
        XCTAssertEqual(nested.parentPath, main.path)
        XCTAssertTrue(nested.executablePath.rawValue.hasSuffix("/Versions/A/Example"))
        XCTAssertTrue(main.resources.contains { $0.path.rawValue == "Payload/Demo.app/Readme.txt" })
        XCTAssertFalse(String(reflecting: first).contains("private-sentinel"))
        let final = try await fixture.persistence.revision(fixture.store)
        XCTAssertEqual(final, revision)
        try fixture.assertNoExtraction()
    }

    func testMissingHistoricalReleaseFieldsKeepPinnedDefaults() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let artifact = try await fixture.publish(simpleIPA())
        let contents = try await fixture.workflow().inspect(artifact, policy: ArchivePolicy())
        XCTAssertEqual(contents.version.rawValue, "1.0")
        XCTAssertEqual(contents.build.rawValue, "1")
        XCTAssertEqual(contents.manifest.platform.rawValue, "ios")
        XCTAssertNil(contents.manifest.minimumOSVersion)
        try fixture.assertNoExtraction()
    }

    func testOversizedMetadataCannotCreateExtraction() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let bytes = Data(repeating: 65, count: Int(ArchivePolicy.maximumStreamingBufferBytes) + 1)
        let input = try await fixture.publish(ipa(["Payload/Demo.app/Info.plist": bytes, "Payload/Demo.app/Demo": Data([1])]))
        await assertFailure(.invalidInput, input: input) {
            _ = try await fixture.workflow().inspect(input, policy: ArchivePolicy())
        }
        try fixture.assertNoExtraction()
    }

    func testMultiplePayloadAppsCannotSelectOneByZIPOrder() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let large = try ipa([
            "Payload/Demo.app/Info.plist": info("org.example.private-sentinel", binary: "Demo"),
            "Payload/Demo.app/Demo": Data([1]),
            "Payload/Other.app/Info.plist": info("org.example.other", binary: "Other"),
            "Payload/Other.app/Other": Data([2])
        ])
        let input = try await fixture.publish(large)
        await assertFailure(.invalidInput, input: input) {
            _ = try await fixture.workflow().inspect(input, policy: ArchivePolicy())
        }
        try fixture.assertNoExtraction()
    }

    func testMalformedMetadataAndMissingExtensionExecutableHaveNoDelivery() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        for metadata in [Data([1, 2, 3]), try info("org.example.private-sentinel.widget", binary: "Missing")] {
            let input = try await fixture.publish(ipa([
                "Payload/Demo.app/Info.plist": info("org.example.private-sentinel", binary: "Demo"),
                "Payload/Demo.app/Demo": Data([1]),
                "Payload/Demo.app/PlugIns/Widget.appex/Info.plist": metadata
            ]))
            await assertFailure(.invalidInput, input: input) {
                _ = try await fixture.workflow().inspect(input, policy: ArchivePolicy())
            }
            try fixture.assertNoExtraction()
        }
    }

    func testStaleAndCancelledRequestsNeverCreateExtraction() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let input = try await fixture.publish(simpleIPA())
        let wrong = try Scope(installationID: .init(UUID()))
        let stale = fixture.workflow(current: { _ in (wrong, input.generations) })
        await assertFailure(.staleGeneration, input: input) {
            _ = try await stale.inspect(input, policy: ArchivePolicy())
        }
        let workflow = fixture.workflow()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await workflow.inspect(input, policy: ArchivePolicy())
        }
        await assertFailure(.cancelled, input: input) { _ = try await task.value }
        try fixture.assertNoExtraction()
    }

    func testTighterArchiveProcessingDeadlineAppliesBeforeReadingMetadata() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let input = try await fixture.publish(simpleIPA())
        let archives = ConfinedArchiveAdapter(files: fixture.persistence.files, stageParent: fixture.stages,
            clock: fixture.persistence.clock)
        let inspector = BundleManifestInspector(files: fixture.persistence.files, archives: archives,
            clock: AdvancingInspectionClock())
        let workflow = MetadataInspection(originals: fixture.owner, clock: fixture.persistence.clock,
            current: { _ in (input.scope, input.generations) }, inspect: { try await inspector.inspect($0, policy: $1) })
        await assertFailure(.deadlineExceeded, input: input) {
            _ = try await workflow.inspect(input, policy: ArchivePolicy(processingNanoseconds: 1))
        }
        try fixture.assertNoExtraction()
    }

    func testFailedCleanupCannotEraseThePrimaryMalformedMetadataFailure() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let bytes = try ipa(["Payload/Demo.app/Info.plist": Data([1, 2, 3]), "Payload/Demo.app/Demo": Data([1])])
        let input = try await fixture.publish(bytes)
        let revision = try await fixture.persistence.revision(fixture.store)
        let workflow = fixture.workflow(fault: { flag, _ in flag == .beforeDiscard })
        await assertFailure(.invalidInput, input: input) {
            _ = try await workflow.inspect(input, policy: ArchivePolicy())
        }
        let final = try await fixture.persistence.revision(fixture.store)
        XCTAssertEqual(final, revision)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.stages.path).count, 1)
    }

    func testOwnerReadbackMismatchAndExpiryRejectProjection() async throws {
        let fixture = try await MetadataFixture.open()
        defer { fixture.persistence.cleanup() }
        let input = try await fixture.publish(simpleIPA())
        let good = try await fixture.workflow().inspect(input, policy: ArchivePolicy())
        let otherBytes = try ipa(["Payload/Other.app/Info.plist": info("org.example.other", binary: "Other"),
                                  "Payload/Other.app/Other": Data([2])])
        let other = try await fixture.publish(otherBytes)
        let workflow = MetadataInspection(originals: fixture.owner, clock: fixture.persistence.clock,
            current: { _ in (other.scope, other.generations) }, inspect: { _, _ in good })
        await assertFailure(.integrityFailure, input: other) {
            _ = try await workflow.inspect(other, policy: ArchivePolicy())
        }
        let expired = try ArtifactLease(id: input.id, artifact: input.artifact, operation: input.operation, scope: input.scope,
            generations: input.generations, deadline: .init(instant: fixture.persistence.clock.now()), issuedAt: .init(uptimeNanoseconds: 0))
        await assertFailure(.deadlineExceeded, input: expired) {
            _ = try await fixture.workflow().inspect(expired, policy: ArchivePolicy())
        }
        try fixture.assertNoExtraction()
    }

    private func assertFailure(_ expected: FailureCode, input: ArtifactLease, _ body: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.operationID, input.operation.operationID, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains(input.scope.installationID.rawValue.uuidString), file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct MetadataFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let store: PrivateStore
    let owner: ArtifactsRepository
    let stages: URL

    static func open() async throws -> Self {
        let persistence = try ArtifactRepositoryFixture()
        let store = try await persistence.open()
        let root = persistence.root.appendingPathComponent("metadata-inspection")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return Self(persistence: persistence, store: store, owner: persistence.owner(store), stages: root)
    }

    func publish(_ bytes: Data) async throws -> ArtifactLease {
        let operation = persistence.newOperation()
        let (artifact, file) = try await persistence.place(bytes, operation: operation)
        let observed = try await persistence.revision(store)
        let receipt = try await owner.publish(ArtifactOwnershipRecord(subject: .acquired(artifact), file: file),
            operation: operation, expected: observed, batchID: UUID(), deadline: persistence.deadline)
        XCTAssertEqual(receipt.disposition, .committed)
        return try ArtifactLease(id: UUID(), artifact: artifact, operation: operation, scope: persistence.scope,
            generations: persistence.generations, deadline: persistence.deadline, issuedAt: persistence.clock.now())
    }

    func workflow(current: IpaAndAppDirectoryAcquisition.CurrentContext? = nil,
                  fault: (@Sendable (ArchiveStageFaultPoint, URL) -> Bool)? = nil) -> MetadataInspection {
        let archive: ConfinedArchiveAdapter
        if let fault {
            archive = ConfinedArchiveAdapter(files: persistence.files, stageParent: stages, clock: persistence.clock, fault: fault)
        } else {
            archive = ConfinedArchiveAdapter(files: persistence.files, stageParent: stages, clock: persistence.clock)
        }
        let inspector = BundleManifestInspector(files: persistence.files, archives: archive, clock: persistence.clock)
        return MetadataInspection(originals: owner, clock: persistence.clock,
            current: current ?? { _ in (persistence.scope, persistence.generations) }) {
                try await inspector.inspect($0, policy: $1)
            }
    }

    func assertNoExtraction() throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stages.path), [])
    }
}

private final class AdvancingInspectionClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var timestamp: UInt64 = 10
    func now() -> MonotonicInstant {
        lock.withLock {
            let time = MonotonicInstant(uptimeNanoseconds: timestamp)
            timestamp += 1
            return time
        }
    }
}

private func digest(_ data: Data) throws -> ByStoreDomain.SHA256Digest {
    try .init(bytes: Data(SHA256.hash(data: data)))
}

private func info(_ identifier: String, binary: String, extras: [String: Any] = [:]) throws -> Data {
    var values = extras
    values["CFBundleIdentifier"] = identifier
    values["CFBundleExecutable"] = binary
    return try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
}

private func simpleIPA() throws -> Data {
    try ipa(["Payload/Demo.app/Info.plist": info("org.example.private-sentinel", binary: "Demo"),
             "Payload/Demo.app/Demo": Data([1])])
}

private func ipa(_ files: [String: Data]) throws -> Data {
    let archive = try Archive(accessMode: .create)
    for (name, data) in files.sorted(by: { $0.key < $1.key }) {
        try archive.addEntry(with: name, type: .file, uncompressedSize: Int64(data.count)) { offset, count in
            let start = Int(offset)
            return data.subdata(in: start..<(start + count))
        }
    }
    return try XCTUnwrap(archive.data)
}
