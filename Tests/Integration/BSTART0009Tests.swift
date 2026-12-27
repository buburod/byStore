@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTART0009Tests: XCTestCase {
    func testMissingDeclarationPreservesOriginalWithoutCallingOwnerEffects() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original)
        let result = try await fixture.workflow(port).prepare(nil, original: fixture.original, destinations: [],
            policy: AcquisitionPolicy(), archive: ArchivePolicy())
        XCTAssertEqual(result, fixture.original)
        let state = await port.state
        XCTAssertEqual(state, .init())
    }

    func testExplicitAndURLFilenameDestinationsUseStableOrderAndRequireReadback() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original)
        let result = try await fixture.workflow(port).prepare(
            plist([["downloadURL": fixture.url("two.bin")], ["downloadURL": fixture.url("one.bin"), "path": "Data/a.bin"]]),
            original: fixture.original, destinations: [
                try fixture.admission("two.bin"), try fixture.admission("Data/a.bin")
            ], policy: AcquisitionPolicy(), archive: ArchivePolicy())
        XCTAssertNotEqual(result.artifact.id, fixture.original.artifact.id)
        let state = await port.state
        XCTAssertEqual(state.requested, ["one.bin", "two.bin"])
        XCTAssertEqual(state.paths, ["Data/a.bin", "two.bin"])
        XCTAssertEqual(state.readbacks, 1)
        XCTAssertEqual(state.releases, 2)
    }

    func testAllDestinationsAndOriginsAreAdmittedBeforeFirstDownload() async throws {
        let fixture = try Fixture()
        let allowed = [try fixture.admission("Data/a.bin"), try fixture.admission("Data/b.bin")]
        let good = ["downloadURL": fixture.url("one.bin"), "path": "Data/a.bin"]
        let cases: [([String: String], FailureCode)] = [
            (["downloadURL": fixture.url("two.bin"), "path": "../Data/b.bin"], .invalidInput),
            (["downloadURL": fixture.url("two.bin"), "path": "Data/B.bin"], .invalidInput),
            (["downloadURL": fixture.url("two.bin"), "path": "Data/a.bin"], .invalidInput),
            (["downloadURL": "http://private-sentinel.invalid/two.bin", "path": "Data/b.bin"], .userRejected),
            (["downloadURL": "file:///private-sentinel", "path": "Data/b.bin"], .invalidInput)
        ]
        for (invalid, code) in cases {
            let port = OwnerFixture(original: fixture.original)
            await fails(code, original: fixture.original) {
                _ = try await fixture.workflow(port).prepare(plist([good, invalid]), original: fixture.original, destinations: allowed,
                    policy: AcquisitionPolicy(), archive: ArchivePolicy())
            }
            let state = await port.state
            XCTAssertEqual(state, .init())
        }
    }

    func testMalformedAndOverBudgetPlistAreRejectedWithoutUse() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original)
        let allowed = [try fixture.admission("a.bin")]
        let runner = fixture.workflow(port)
        for input in [Data("private-sentinel not a property list".utf8),
                      try plist([["downloadURL": fixture.url("a.bin")]])] {
            await fails(.invalidInput, original: fixture.original) {
                _ = try await runner.prepare(input, original: fixture.original, destinations: allowed,
                    policy: AcquisitionPolicy(), archive: ArchivePolicy(singleEntryExpandedBytes: 16))
            }
        }
        let state = await port.state
        XCTAssertEqual(state, .init())
    }

    func testKnownDigestAndAggregateMismatchNeverReachApply() async throws {
        let fixture = try Fixture()
        let declarations = try plist([["downloadURL": fixture.url("a.bin")], ["downloadURL": fixture.url("b.bin")]])
        for (allowed, archive, byteCount) in [
            ([try fixture.admission("a.bin", expected: Fixture.digest(1)), try fixture.admission("b.bin")], try ArchivePolicy(), UInt64(5)),
            ([try fixture.admission("a.bin"), try fixture.admission("b.bin")],
             try ArchivePolicy(singleEntryExpandedBytes: 1_024, totalExpandedBytes: 1_024), UInt64(600))
        ] {
            let port = OwnerFixture(original: fixture.original, byteCount: byteCount)
            await fails(.integrityFailure, original: fixture.original) {
                _ = try await fixture.workflow(port).prepare(declarations, original: fixture.original, destinations: allowed,
                    policy: AcquisitionPolicy(), archive: archive)
            }
            let state = await port.state
            XCTAssertTrue(state.paths.isEmpty)
            XCTAssertEqual(state.releases, state.requested.count)
        }
    }

    func testStaleOwnerContextAndDeadlineProhibitDispatch() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original)
        let declarations = try plist([["downloadURL": fixture.url("a.bin")]])
        let allowed = [try fixture.admission("a.bin")]
        let foreign = try Scope(installationID: .init(UUID()))
        let stale = fixture.workflow(port, current: { _ in (foreign, fixture.original.generations) })
        await fails(.staleGeneration, original: fixture.original) {
            _ = try await stale.prepare(declarations, original: fixture.original, destinations: allowed,
                policy: AcquisitionPolicy(), archive: ArchivePolicy())
        }
        let expired = fixture.workflow(port, clock: ExpiredDependencyClock())
        await fails(.deadlineExceeded, original: fixture.original) {
            _ = try await expired.prepare(declarations, original: fixture.original, destinations: allowed,
                policy: AcquisitionPolicy(), archive: ArchivePolicy())
        }
        let state = await port.state
        XCTAssertEqual(state, .init())
    }

    func testCancelledOwnerTaskCannotDispatch() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original)
        let workflow = fixture.workflow(port)
        let declaration = try plist([["downloadURL": fixture.url("a.bin")]])
        let allowed = [try fixture.admission("a.bin")]
        let pending = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await workflow.prepare(declaration, original: fixture.original, destinations: allowed,
                policy: AcquisitionPolicy(), archive: ArchivePolicy())
        }
        await fails(.cancelled, original: fixture.original) { _ = try await pending.value }
        let state = await port.state
        XCTAssertEqual(state, .init())
    }

    func testConfirmedWriteFailureReleasesOnlyBorrowedInputs() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original, mode: .refusedWrite)
        await fails(.persistenceFailure, original: fixture.original) {
            _ = try await fixture.workflow(port).prepare(plist([["downloadURL": fixture.url("a.bin")]]),
                original: fixture.original, destinations: [fixture.admission("a.bin")],
                policy: AcquisitionPolicy(), archive: ArchivePolicy())
        }
        let state = await port.state
        XCTAssertEqual(state.requested, ["a.bin"])
        XCTAssertEqual(state.readbacks, 0)
        XCTAssertEqual(state.releases, 1)
    }

    func testFailedReadbackPreventsDeliveryAndAutomaticRedispatch() async throws {
        let fixture = try Fixture()
        let port = OwnerFixture(original: fixture.original, mode: .mismatchedReadback)
        let runner = fixture.workflow(port)
        let declarations = try plist([["downloadURL": fixture.url("a.bin")]])
        for _ in 0..<2 {
            await fails(.unknownOutcome, original: fixture.original) {
                _ = try await runner.prepare(declarations, original: fixture.original, destinations: [fixture.admission("a.bin")],
                    policy: AcquisitionPolicy(), archive: ArchivePolicy())
            }
        }
        let state = await port.state
        XCTAssertEqual(state.requested, ["a.bin"])
        XCTAssertEqual(state.readbacks, 1)
        XCTAssertEqual(state.releases, 0)
    }

    func testRawDependencyUsesExistingBoundedTransferAndM17Readback() async throws {
        let parent = try ArtifactRepositoryFixture()
        defer { parent.cleanup() }
        let store = try await parent.open()
        let directory = parent.root.appendingPathComponent("dependency-spool")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let sources = ArtifactAcquisitionSources()
        let files = ProtectedFileStore(rootURL: parent.root.appendingPathComponent("dependency-files"),
            installationID: parent.installation, sourceAccess: sources, clock: parent.clock)
        let owner = ArtifactsRepository(store: store, schema: parent.schema, files: files, rootID: parent.rootID, clock: parent.clock)
        let downloader = ArtifactDownloader(repository: owner, files: files, sources: sources,
            archives: ConfinedArchiveAdapter(files: files, stageParent: directory, clock: parent.clock),
            rootID: parent.rootID, stageParent: directory, clock: parent.clock, selection: { _, _, _, _ in
                throw CocoaError(.fileReadNoPermission)
            }, protocolClasses: [DependencyURLFixture.self], beginAccess: { _ in false }, endAccess: { _ in })
        let bytes = DependencyURLFixture.body
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let operation = parent.newOperation()
        let request = try AcquisitionSpec(download: .init(downloadID: .init(UUID()), requestFingerprint: .init(digest: digest)),
            operation: operation, scope: parent.scope, generations: parent.generations,
            source: .remote(URL(string: "https://private-sentinel.invalid/resource")!), expectedDigest: .init(digest: digest),
            expectedByteCount: UInt64(bytes.count), deadline: parent.deadline)
        let revision = try await parent.revision(store)
        let lease = try await downloader.captureDependency(request, policy: AcquisitionPolicy(), expected: revision, revalidate: {})
        XCTAssertEqual(lease.artifact.id.kind.rawValue, "declared-dependency")
        XCTAssertEqual(lease.artifact.id.digest.digest, digest)
        let lookup = try OriginalPayloadRequest(artifactID: lease.artifact.id, byteCount: lease.artifact.byteCount,
            operation: operation, scope: parent.scope, generations: parent.generations, deadline: parent.deadline)
        let observed = try await owner.retainOriginal(lookup)
        XCTAssertEqual(observed?.lease.artifact, lease.artifact)
        if let observed { await owner.releaseOriginal(observed) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        try await store.close()
    }

    private func fails(_ code: FailureCode, original: ArtifactLease, _ action: () async throws -> Void,
                       file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await action()
            XCTFail("Expected typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, original.operation.operationID, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-sentinel"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private-sentinel"), file: file, line: line)
        } catch { XCTFail("Expected normalized failure", file: file, line: line) }
    }
}

private struct Fixture: Sendable {
    let clock = ArtifactRepositoryClock()
    let original: ArtifactLease

    init() throws {
        let artifact = try ArtifactRef(id: .init(digest: Self.digest(3), kind: .init("ipa")),
            byteCount: 20, storageReferenceID: UUID())
        original = try ArtifactLease(id: UUID(), artifact: artifact,
            operation: .init(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID())),
            scope: .init(installationID: .init(UUID())), generations: ContextGenerations(),
            deadline: .init(instant: .init(uptimeNanoseconds: 5_000_000_000)), issuedAt: clock.now())
    }

    static func digest(_ value: UInt8) throws -> ArtifactContentDigest {
        try .init(digest: .init(bytes: Data(repeating: value, count: 32)))
    }

    func url(_ name: String) -> String { "https://private-sentinel.invalid/" + name }

    func admission(_ path: String, expected: ArtifactContentDigest? = nil) throws -> IPADeclaredDependencyAdmission {
        .init(destination: try BundleRelativePath(rawValue: path), expectedDigest: expected)
    }

    func workflow(_ owner: OwnerFixture, current: IpaDeclaredDependencyDownload.CurrentContext? = nil,
                  clock: (any MonotonicClock)? = nil) -> IpaDeclaredDependencyDownload {
        .init(clock: clock ?? self.clock, current: current ?? { _ in (original.scope, original.generations) },
              download: { request, _, check in try await owner.download(request, check: check) },
              apply: { try await owner.apply($0, $1) },
              readback: { try await owner.readback($0, $1) },
              release: { await owner.release($0) })
    }
}

private actor OwnerFixture {
    enum Mode: Sendable { case normal, refusedWrite, mismatchedReadback }

    struct State: Sendable, Equatable {
        var requested: [String] = []
        var paths: [String] = []
        var readbacks = 0
        var releases = 0
    }

    private(set) var state = State()
    private let original: ArtifactLease
    private let mode: Mode
    private let byteCount: UInt64
    private var applied: ArtifactLease?
    private var contents: [BundleRelativePath: ArtifactContentDigest] = [:]
    private var active: Set<ArtifactLease> = []

    init(original: ArtifactLease, mode: Mode = .normal, byteCount: UInt64 = 5) {
        self.original = original
        self.mode = mode
        self.byteCount = byteCount
    }

    func download(_ request: AcquisitionSpec, check: @Sendable () async throws -> Void) async throws -> ArtifactLease {
        try await check()
        guard case .remote(let url) = request.source else { throw CocoaError(.fileReadUnknown) }
        state.requested.append(url.lastPathComponent)
        let artifact = try ArtifactRef(id: .init(digest: Fixture.digest(7), kind: .init("declared-dependency")),
            byteCount: byteCount, storageReferenceID: UUID())
        let result = try ArtifactLease(id: UUID(), artifact: artifact, operation: request.operation, scope: request.scope,
            generations: request.generations, deadline: request.deadline, issuedAt: .init(uptimeNanoseconds: 10))
        active.insert(result)
        return result
    }

    func apply(_ original: ArtifactLease, _ placements: [IPADeclaredDependencyPlacement]) throws -> ArtifactLease {
        XCTAssertEqual(original, self.original)
        XCTAssertEqual(active, Set(placements.map(\.lease)))
        if mode == .refusedWrite {
            throw Failure(classification: .init(domain: .persistence, code: .persistenceFailure, phase: .acquiring,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), operationID: original.operation.operationID)
        }
        state.paths = placements.map { $0.destination.rawValue }
        contents = Dictionary(uniqueKeysWithValues: placements.map { ($0.destination, $0.lease.artifact.id.digest) })
        let artifact = try ArtifactRef(id: .init(digest: Fixture.digest(19), kind: .init("ipa")),
            byteCount: 30, storageReferenceID: UUID())
        let candidate = try ArtifactLease(id: UUID(), artifact: artifact, operation: original.operation, scope: original.scope,
            generations: original.generations, deadline: original.deadline, issuedAt: .init(uptimeNanoseconds: 10))
        applied = candidate
        return candidate
    }

    func readback(_ lease: ArtifactLease, _ paths: [BundleRelativePath]) throws -> [BundleRelativePath: ArtifactContentDigest] {
        XCTAssertEqual(lease, applied)
        XCTAssertEqual(Set(paths), Set(contents.keys))
        state.readbacks += 1
        return mode == .mismatchedReadback ? [:] : contents
    }

    func release(_ lease: ArtifactLease) {
        XCTAssertNotNil(active.remove(lease))
        state.releases += 1
    }
}

private struct ExpiredDependencyClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 5_000_000_000) }
}

private func plist(_ rows: [[String: String]]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: ["ALTDependencies": rows], format: .xml, options: 0)
}

private final class DependencyURLFixture: URLProtocol, @unchecked Sendable {
    static let body = Data("private-sentinel dependency".utf8)
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": String(Self.body.count)])!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
