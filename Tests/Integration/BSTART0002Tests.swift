@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
import Foundation
import XCTest
import zlib

@MainActor
final class BSTART0002Tests: XCTestCase {
    func testStoredAndDeflatedMembersUseExactSafeLinksAndExecutableModes() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let binary = "Payload/Demo.app/Versions/A/Demo"
        let manifest = "Payload/Demo.app/info.txt"
        let vectors = [
            TestZIPMember(manifest, text: "immutable note", mode: 0o106777),
            TestZIPMember.deflated(binary),
            TestZIPMember("Payload/Demo.app/Versions/Current", text: "A", mode: 0o120777),
            TestZIPMember("Payload/Demo.app/Demo", text: "Versions/Current/Demo", mode: 0o120777),
        ]
        let source = try await rig.protect(TestZIP.make(vectors))
        let scope = try BundleRelativePath(rawValue: "Payload/Demo.app")
        let executable = try BundleRelativePath(rawValue: binary)
        let policy = try ArchivePolicy(streamingBufferBytes: 4)
        let stage = try await rig.adapter.extract(source.lease, for: source.job, authorization: source.authorization, policy: policy,
                                                  linkBoundary: scope, executables: [executable])
        XCTAssertEqual(stage.entryCount, 4)
        XCTAssertEqual(stage.expandedBytes, vectors.reduce(0) { $0 + UInt64($1.plain.count) })
        XCTAssertEqual(stage.operation, source.job.operation)
        XCTAssertNotEqual(stage.operation, source.lease.file.operation)
        await assertFailure(.staleGeneration, request: source) {
            try await rig.adapter.withStage(stage, authorization: source.authorization) { _ in
                XCTFail("The original file's creation attempt cannot claim the new stage")
            }
        }
        try await rig.adapter.withStage(stage, authorization: source.stageAuthorization) { root in
            let manager = FileManager.default
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(binary), encoding: .utf8), "controlled deflate payload\n")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(manifest), encoding: .utf8), "immutable note")
            XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: root.appendingPathComponent("Payload/Demo.app/Demo").path),
                           "Versions/Current/Demo")
            let mode = try manager.attributesOfItem(atPath: root.appendingPathComponent(binary).path)[.posixPermissions] as? NSNumber
            let dataMode = try manager.attributesOfItem(atPath: root.appendingPathComponent(manifest).path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o700)
            XCTAssertEqual(dataMode?.intValue, 0o600)
        }
        let secondLease = try await rig.read(source.lease.file, authorization: source.authorization)
        let unchanged: @Sendable (UnsafeRawBufferPointer) -> Void = { bytes in
            XCTAssertTrue(Data(bytes).elementsEqual(TestZIP.make(vectors)))
        }
        try await rig.fixture.files.withBorrowedFile(secondLease, authorization: source.authorization, using: unchanged)
        try await rig.adapter.release(stage, authorization: source.stageAuthorization)
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    func testUnsafeNamesAndCaseOrUnicodeCollisionsNeverCreateAStage() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let pathCases = [
            ["../escaped"], ["/data"], ["C:/data"], ["\\\\host\\data"], ["App//data"], ["App/N\u{0}ame"],
            ["App/App.txt", "app/Other.txt"], ["Å", "A\u{030A}"], ["same", "same"], ["leaf", "leaf/child"],
        ]
        for paths in pathCases {
            let input = try await rig.protect(TestZIP.make(paths.map { TestZIPMember($0, text: "private sentinel bytes") }))
            await assertFailure(.invalidInput, request: input, redacting: paths) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
            }
            XCTAssertTrue(try rig.stageNames().isEmpty)
        }
    }

    func testLinkEscapesLinkCyclesAndWritesThroughAliasesAreRejected() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let boundary = try BundleRelativePath(rawValue: "Payload/App.app")
        let base = "Payload/App.app/"
        let portal = [
            [TestZIPMember(base + "escape", text: "../../elsewhere", mode: 0o120777), TestZIPMember("elsewhere", text: "sentinel")],
            [TestZIPMember(base + "one", text: "two", mode: 0o120777), TestZIPMember(base + "two", text: "one", mode: 0o120777)],
            [TestZIPMember(base + "sub/ancestor", text: "..", mode: 0o120777)],
            [TestZIPMember(base + "dir/data", text: "fixture"), TestZIPMember(base + "alias", text: "dir", mode: 0o120777),
             TestZIPMember(base + "alias/untrusted", text: "fixture")],
            [TestZIPMember(base + "A/toB", text: "../B", mode: 0o120777),
             TestZIPMember(base + "B/toA", text: "../A", mode: 0o120777)],
        ]
        for members in portal {
            let input = try await rig.protect(TestZIP.make(members))
            await assertFailure(.invalidInput, request: input) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                                                   policy: ArchivePolicy(), linkBoundary: boundary)
            }
            XCTAssertTrue(try rig.stageNames().isEmpty)
        }
    }

    func testZIP64AndStreamDescriptorAreCheckedAgainstTheSameMembers() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let normal = TestZIPMember("entry", text: "bounded ZIP64 bytes")
        let valid = try await rig.protect(TestZIP.make([normal], zip64: true, descriptor: true))
        let stage = try await rig.adapter.extract(valid.lease, for: valid.job, authorization: valid.authorization, policy: ArchivePolicy())
        try await rig.adapter.withStage(stage, authorization: valid.stageAuthorization) { root in
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("entry")), normal.plain)
        }
        try await rig.adapter.release(stage, authorization: valid.stageAuthorization)

        var over = normal
        over.expandedOverride = UInt64.max
        let oversized = try await rig.protect(TestZIP.make([over], zip64: true))
        await assertFailure(.invalidInput, request: oversized) {
            _ = try await rig.adapter.extract(oversized.lease, for: oversized.job, authorization: oversized.authorization, policy: ArchivePolicy())
        }
        var bad = TestZIP.make([normal], descriptor: true)
        bad[30 + normal.path.utf8.count + normal.plain.count + 4] ^= 0x40
        let badDescriptor = try await rig.protect(bad)
        await assertFailure(.integrityFailure, request: badDescriptor) {
            _ = try await rig.adapter.extract(badDescriptor.lease, for: badDescriptor.job, authorization: badDescriptor.authorization, policy: ArchivePolicy())
        }
    }

    func testZIP32AndZIP64PreserveEmptyAndNonemptyMembersWithAndWithoutDescriptors() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let items = [TestZIPMember("first", text: ""), TestZIPMember.deflated("second")]
        for wide in [false, true] {
            for descriptor in [false, true] {
                let input = try await rig.protect(TestZIP.make(items, zip64: wide, descriptor: descriptor))
                let stage = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                                                          policy: ArchivePolicy(streamingBufferBytes: 4))
                XCTAssertEqual(stage.entryCount, items.count)
                try await rig.adapter.withStage(stage, authorization: input.stageAuthorization) { root in
                    for item in items {
                        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(item.path)), item.plain)
                    }
                }
                try await rig.adapter.release(stage, authorization: input.stageAuthorization)
            }
        }
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    func testAggregateLimitsAndReservedSpaceFailBeforeWriting() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let data = TestZIP.make([TestZIPMember("one", text: "123"), TestZIPMember("two", text: "456")])
        let limits = try [
            ArchivePolicy(compressedInputBytes: UInt64(data.count - 1)),
            ArchivePolicy(singleEntryExpandedBytes: 3, totalExpandedBytes: 5),
            ArchivePolicy(entryCount: 1), ArchivePolicy(pathUTF8Bytes: 2),
        ]
        for policy in limits {
            let input = try await rig.protect(data)
            await assertFailure(.invalidInput, request: input) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: policy)
            }
        }
        let input = try await rig.protect(data)
        let exact = try ArchivePolicy(compressedInputBytes: UInt64(data.count), singleEntryExpandedBytes: 3,
                                      totalExpandedBytes: 6, entryCount: 2, pathUTF8Bytes: 3, pathDepth: 1,
                                      expansionRatio: 1, streamingBufferBytes: 1)
        await assertFailure(.invalidInput, request: input) {
            _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                                              policy: exact, additionalFreeSpace: .max)
        }
        XCTAssertTrue(try rig.stageNames().isEmpty)
        let next = try await rig.read(input.lease.file, authorization: input.authorization)
        let stage = try await rig.adapter.extract(next, for: input.job, authorization: input.authorization, policy: exact)
        XCTAssertEqual(stage.expandedBytes, 6)
        try await rig.adapter.release(stage, authorization: input.stageAuthorization)
    }

    func testShortDeflateAndExcessiveRatioPreserveInputAndLeaveNoStage() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let valid = TestZIPMember.deflated("private-input")
        let short = TestZIPMember(valid.path, plain: valid.plain, compressed: valid.compressed.dropLast(2),
                                  mode: valid.mode, method: 8)
        let incomplete = TestZIP.make([short])
        let input = try await rig.protect(incomplete)
        await assertFailure(.integrityFailure, request: input, redacting: [valid.path]) {
            _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
                                              policy: ArchivePolicy(streamingBufferBytes: 4))
        }
        let reread = try await rig.read(input.lease.file, authorization: input.authorization)
        let compare: @Sendable (UnsafeRawBufferPointer) -> Void = { bytes in
            XCTAssertTrue(Data(bytes).elementsEqual(incomplete))
        }
        try await rig.fixture.files.withBorrowedFile(reread, authorization: input.authorization, using: compare)
        // Independent, raw DEFLATE of 64 "a" bytes. The entire vector is six compressed bytes.
        let small = TestZIPMember("small", plain: Data(repeating: 97, count: 64),
                                  compressed: Data([0x4b, 0x4c, 0xa4, 0x0c, 0x00, 0x00]), mode: 0o100644, method: 8)
        let limited = try await rig.protect(TestZIP.make([small]))
        await assertFailure(.invalidInput, request: limited) {
            _ = try await rig.adapter.extract(limited.lease, for: limited.job, authorization: limited.authorization,
                                              policy: ArchivePolicy(expansionRatio: 10))
        }
        XCTAssertTrue(try rig.stageNames().isEmpty)
        let next = try await rig.read(limited.lease.file, authorization: limited.authorization)
        let stage = try await rig.adapter.extract(next, for: limited.job, authorization: limited.authorization,
                                                  policy: ArchivePolicy(expansionRatio: 11))
        XCTAssertEqual(stage.expandedBytes, 64)
        try await rig.adapter.release(stage, authorization: limited.stageAuthorization)
    }

    func testCancellationAfterFileCloseDrainsAndDiscardsStage() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let adapter = rig.instrument { point, _ in
            if case .afterFileClose = point { withUnsafeCurrentTask { $0?.cancel() } }
            return false
        }
        let input = try await rig.protect(TestZIP.make([TestZIPMember("file", text: "synthetic")]))
        let job = Task {
            try await adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
        await assertFailure(.cancelled, request: input) { _ = try await job.value }
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    func testMalformedMetadataQuotaAndCorruptionLeaveLastGoodStageUntouched() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let item = TestZIPMember("Payload/data", text: "private immutable bytes")
        let good = try await rig.protect(TestZIP.make([item]))
        let original = try await rig.adapter.extract(good.lease, for: good.job, authorization: good.authorization, policy: ArchivePolicy())
        let initialNames = try rig.stageNames()
        var mismatch = TestZIP.make([item])
        mismatch[30] = 65
        var corrupt = TestZIP.make([item])
        corrupt[30 + item.path.utf8.count] ^= 0x22
        let truncated = Data(TestZIP.make([item]).dropLast(2))
        for bytes in [mismatch, corrupt, truncated] {
            let input = try await rig.protect(bytes)
            await assertFailure(.integrityFailure, request: input, redacting: [item.path, "private immutable bytes"]) {
                _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
            }
            XCTAssertEqual(try rig.stageNames(), initialNames)
        }
        let quota = try ArchivePolicy(singleEntryExpandedBytes: 4)
        let oversized = try await rig.protect(TestZIP.make([item]))
        await assertFailure(.invalidInput, request: oversized) {
            _ = try await rig.adapter.extract(oversized.lease, for: oversized.job, authorization: oversized.authorization, policy: quota)
        }
        try await rig.adapter.withStage(original, authorization: good.stageAuthorization) { path in
            XCTAssertEqual(try Data(contentsOf: path.appendingPathComponent(item.path)), item.plain)
        }
        try await rig.adapter.release(original, authorization: good.stageAuthorization)
    }

    func testSubstitutedDirectoryIsNeverFollowedAndOwnerRetainsQuarantine() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let outside = rig.fixture.root.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let adapter = rig.instrument { point, root in
            guard case .beforeFileOpen = point else { return false }
            let child = root.appendingPathComponent("nested")
            do {
                try FileManager.default.moveItem(at: child, to: root.appendingPathComponent("moved"))
                try FileManager.default.createSymbolicLink(at: child, withDestinationURL: outside)
                return false
            } catch {
                return true
            }
        }
        let input = try await rig.protect(TestZIP.make([TestZIPMember("nested/content", text: "private bytes")]))
        await assertFailure(.persistenceFailure, request: input) {
            _ = try await adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        XCTAssertEqual(try rig.stageNames().count, 1)
        let next = try await rig.read(input.lease.file, authorization: input.authorization)
        await assertFailure(.unavailable, request: input) {
            _ = try await adapter.extract(next, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
    }

    func testCloseFailurePreservesPrimaryErrorAndCleanupCanBeRecovered() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let probe = ArchiveFaultProbe()
        let adapter = rig.instrument { point, _ in probe.failOnce(point) }
        let input = try await rig.protect(TestZIP.make([TestZIPMember("document", text: "fixture")]))
        await assertFailure(.persistenceFailure, request: input) {
            _ = try await adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
        XCTAssertEqual(try rig.stageNames().count, 1)
        let recovered = try await adapter.recoverQuarantine(authorization: input.stageAuthorization)
        XCTAssertTrue(recovered)
        XCTAssertTrue(try rig.stageNames().isEmpty)
        _ = try await rig.read(input.lease.file, authorization: input.authorization)
    }

    func testWrongScopeExpiredLeaseAndCancellationDoNotExposeStage() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let input = try await rig.protect(TestZIP.make([TestZIPMember("safe", text: "fixture")]))
        let wrong = try FileScope(rootID: UUID(), owner: input.authorization.owner, operation: input.authorization.operation,
            scope: input.authorization.scope, generations: input.authorization.generations, allowedActions: [.read],
            deadline: input.authorization.deadline)
        await assertFailure(.staleGeneration, request: input) {
            _ = try await rig.adapter.extract(input.lease, for: input.job, authorization: wrong, policy: ArchivePolicy())
        }
        let expired = ConfinedArchiveAdapter(files: rig.fixture.files, stageParent: rig.parent,
                                             clock: ExpiredArchiveClock(value: input.lease.deadline.instant))
        await assertFailure(.deadlineExceeded, request: input) {
            _ = try await expired.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
        let gate = ArchiveStartGate()
        let worker = Task {
            await gate.wait()
            return try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization, policy: ArchivePolicy())
        }
        worker.cancel()
        await gate.release()
        await assertFailure(.cancelled, request: input) { _ = try await worker.value }
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    #if os(macOS)
    // T06 checks host signing inputs only. No account, certificate, device or installation is involved.
    func testSignedBundleRemainsVerifiableAfterIndependentZIPRoundTrip() async throws {
        let rig = try ArchiveIsolationFixture()
        defer { rig.fixture.cleanup() }
        let root = rig.fixture.root
        let bundle = "Payload/Sample.app"
        let main = bundle + "/Contents/MacOS/Sample"
        let nested = bundle + "/Contents/Helpers/Helper"
        let info = bundle + "/Contents/Info.plist"
        let resource = bundle + "/Contents/Resources/note"
        let seal = bundle + "/Contents/_CodeSignature/CodeResources"
        for path in [main, nested, resource] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        let metadata = ["CFBundleIdentifier": "org.example.ArchiveFixture", "CFBundleExecutable": "Sample",
                        "CFBundlePackageType": "APPL", "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: root.appendingPathComponent(info))
        try PropertyListSerialization.data(fromPropertyList: ["org.example.archive-test": true], format: .xml, options: 0)
            .write(to: root.appendingPathComponent("fixture.plist"))
        try Data("fixture resource".utf8).write(to: root.appendingPathComponent(resource))
        try Data("int main(void) { return 0; }".utf8).write(to: root.appendingPathComponent("sample.c"))
        try Self.run("/usr/bin/xcrun", ["--sdk", "macosx", "clang", "sample.c", "-o", main], in: root)
        try FileManager.default.copyItem(at: root.appendingPathComponent(main), to: root.appendingPathComponent(nested))
        let sign = ["--force", "--sign", "-", "--timestamp=none"]
        try Self.run("/usr/bin/codesign", sign + [nested], in: root)
        try Self.run("/usr/bin/codesign", sign + ["--entitlements", "fixture.plist", "--generate-entitlement-der", bundle], in: root)
        let verify = ["--verify", "--strict", "--deep", bundle]
        try Self.run("/usr/bin/codesign", verify, in: root)
        try Self.run("/usr/bin/zip", ["-q", "-X", "-r", "sample.zip", "Payload"], in: root)
        let input = try await rig.protect(Data(contentsOf: root.appendingPathComponent("sample.zip")))
        let stage = try await rig.adapter.extract(input.lease, for: input.job, authorization: input.authorization,
            policy: ArchivePolicy(), linkBoundary: BundleRelativePath(rawValue: bundle),
            executables: [BundleRelativePath(rawValue: main), BundleRelativePath(rawValue: nested)])
        try await rig.adapter.withStage(stage, authorization: input.stageAuthorization) { directory in
            for path in [main, nested, info, resource, seal] {
                XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(path)),
                               try Data(contentsOf: root.appendingPathComponent(path)))
            }
            try Self.run("/usr/bin/codesign", verify, in: directory)
        }
        try await rig.adapter.release(stage, authorization: input.stageAuthorization)
        XCTAssertTrue(try rig.stageNames().isEmpty)
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            XCTFail("Host fixture tool failed: \(tool) (\(process.terminationStatus))")
            throw CocoaError(.fileReadUnknown)
        }
    }
    #endif

    private func assertFailure(_ expected: FailureCode, request: ArchiveIsolationFixture.Input,
                               redacting: [String] = [], file: StaticString = #filePath, line: UInt = #line,
                               body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed archive failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, expected, file: file, line: line)
            if let scope = failure?.scope { XCTAssertEqual(scope, request.lease.file.scope, file: file, line: line) }
            for value in redacting where value.count > 3 {
                XCTAssertFalse(String(describing: error).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(value), file: file, line: line)
            }
        }
    }
}

struct ArchiveIsolationFixture: Sendable {
    typealias Input = (lease: ProtectedFileReadLease, job: ArtifactLease, authorization: FileScope, stageAuthorization: FileScope)
    let fixture: ArtifactRepositoryFixture
    let parent: URL
    let adapter: ConfinedArchiveAdapter

    init() throws {
        fixture = try ArtifactRepositoryFixture()
        parent = fixture.root.appendingPathComponent("archive-stages", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        adapter = ConfinedArchiveAdapter(files: fixture.files, stageParent: parent, clock: fixture.clock)
    }

    func instrument(_ fault: @escaping @Sendable (ArchiveStageFaultPoint, URL) -> Bool) -> ConfinedArchiveAdapter {
        ConfinedArchiveAdapter(files: fixture.files, stageParent: parent, clock: fixture.clock, fault: fault)
    }

    func protect(_ bytes: Data) async throws -> Input {
        let (artifact, source) = try await fixture.place(bytes, operation: fixture.newOperation())
        let auth = try FileScope(rootID: source.rootID, owner: source.owner, operation: source.operation, scope: source.scope,
                                 generations: source.generations, allowedActions: [.read, .delete], deadline: fixture.deadline)
        let job = try ArtifactLease(id: UUID(), artifact: artifact, operation: fixture.newOperation(), scope: source.scope,
                                    generations: source.generations, deadline: fixture.deadline, issuedAt: fixture.clock.now())
        let stage = try FileScope(rootID: source.rootID, owner: source.owner, operation: job.operation, scope: source.scope,
                                  generations: source.generations, allowedActions: [.read, .delete], deadline: fixture.deadline)
        return (try await read(source, authorization: auth), job, auth, stage)
    }

    func read(_ source: ProtectedFileReference, authorization: FileScope) async throws -> ProtectedFileReadLease {
        let receipt = try await fixture.files.files(.read(source, leaseDeadline: authorization.deadline), authorization: authorization)
        guard case .readLease(let lease) = receipt.outcome else { throw CocoaError(.fileReadUnknown) }
        return lease
    }

    func stageNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted()
    }
}

struct TestZIPMember: Sendable {
    let path: String
    let plain: Data
    let compressed: Data
    let mode: UInt32
    let method: UInt16
    var expandedOverride: UInt64?

    init(_ path: String, text: String, mode: UInt32 = 0o100644) {
        self.init(path, plain: Data(text.utf8), compressed: Data(text.utf8), mode: mode, method: 0)
    }

    init(_ path: String, plain: Data, compressed: Data, mode: UInt32, method: UInt16) {
        self.path = path
        self.plain = plain
        self.compressed = compressed
        self.mode = mode
        self.method = method
    }

    static func deflated(_ path: String) -> Self {
        // Created with Python zlib in raw DEFLATE mode independently of the parser.
        let bytes: [UInt8] = [
            0x4B, 0xCE, 0xCF, 0x2B, 0x29, 0xCA, 0xCF, 0xC9, 0x49, 0x4D, 0x51, 0x48, 0x49, 0x4D,
            0xCB, 0x49, 0x2C, 0x49, 0x55, 0x28, 0x48, 0xAC, 0xCC, 0xC9, 0x4F, 0x4C, 0xE1, 0x02, 0x00,
        ]
        return Self(path, plain: Data("controlled deflate payload\n".utf8), compressed: Data(bytes), mode: 0o100755, method: 8)
    }
}

enum TestZIP {
    static func make(_ input: [TestZIPMember], zip64: Bool = false, descriptor: Bool = false) -> Data {
        var output = Data()
        var central = Data()
        let version: UInt16 = zip64 ? 45 : 20
        let flags: UInt16 = descriptor ? 0x0808 : 0x0800
        for member in input {
            let name = Data(member.path.utf8)
            let offset = UInt64(output.count)
            let size = member.expandedOverride ?? UInt64(member.plain.count)
            let compressed = UInt64(member.compressed.count)
            let crc = member.plain.withUnsafeBytes { bytes in
                UInt32(zlib.crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress, UInt32(bytes.count)))
            }
            output.le(UInt32(0x0403_4B50)); output.le(version); output.le(flags); output.le(member.method)
            output.le(UInt32(0)); output.le(descriptor ? UInt32.zero : crc)
            output.le(zip64 ? UInt32.max : descriptor ? UInt32.zero : UInt32(compressed))
            output.le(zip64 ? UInt32.max : descriptor ? UInt32.zero : UInt32(size))
            output.le(UInt16(name.count)); output.le(UInt16(zip64 ? 20 : 0)); output.append(name)
            if zip64 {
                output.le(UInt16(1)); output.le(UInt16(16)); output.le(size); output.le(compressed)
            }
            output.append(member.compressed)
            if descriptor {
                output.le(UInt32(0x0807_4B50)); output.le(crc)
                if zip64 { output.le(compressed); output.le(size) }
                else { output.le(UInt32(compressed)); output.le(UInt32(size)) }
            }
            central.le(UInt32(0x0201_4B50)); central.le(UInt16(0x0300) | version)
            central.le(version); central.le(flags); central.le(member.method); central.le(UInt32(0)); central.le(crc)
            central.le(zip64 ? UInt32.max : UInt32(compressed)); central.le(zip64 ? UInt32.max : UInt32(size))
            central.le(UInt16(name.count)); central.le(UInt16(zip64 ? 28 : 0))
            central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0))
            central.le(member.mode << 16); central.le(zip64 ? UInt32.max : UInt32(offset)); central.append(name)
            if zip64 {
                central.le(UInt16(1)); central.le(UInt16(24)); central.le(size); central.le(compressed); central.le(offset)
            }
        }
        let start = UInt64(output.count)
        output.append(central)
        if zip64 {
            let zipEnd = UInt64(output.count)
            output.le(UInt32(0x0606_4B50)); output.le(UInt64(44)); output.le(version); output.le(version)
            output.le(UInt32(0)); output.le(UInt32(0)); output.le(UInt64(input.count)); output.le(UInt64(input.count))
            output.le(UInt64(central.count)); output.le(start)
            output.le(UInt32(0x0706_4B50)); output.le(UInt32(0)); output.le(zipEnd); output.le(UInt32(1))
        }
        output.le(UInt32(0x0605_4B50)); output.le(UInt32(0))
        output.le(zip64 ? UInt16.max : UInt16(input.count)); output.le(zip64 ? UInt16.max : UInt16(input.count))
        output.le(zip64 ? UInt32.max : UInt32(central.count)); output.le(zip64 ? UInt32.max : UInt32(start)); output.le(UInt16(0))
        return output
    }
}

private extension Data {
    mutating func le<Value: FixedWidthInteger>(_ value: Value) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}

private final class ArchiveFaultProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var fileFailed = false
    private var discardFailed = false

    func failOnce(_ point: ArchiveStageFaultPoint) -> Bool {
        lock.withLock {
            switch point {
            case .beforeFileOpen: return false
            case .afterFileClose:
                guard !fileFailed else { return false }
                fileFailed = true
            case .beforeDiscard:
                guard !discardFailed else { return false }
                discardFailed = true
            }
            return true
        }
    }
}

private struct ExpiredArchiveClock: MonotonicClock {
    let value: MonotonicInstant
    func now() -> MonotonicInstant { value }
}

private actor ArchiveStartGate {
    private var released = false
    private var pending: CheckedContinuation<Void, Never>?
    func wait() async {
        if !released { await withCheckedContinuation { pending = $0 } }
    }
    func release() {
        released = true
        pending?.resume()
        pending = nil
    }
}
