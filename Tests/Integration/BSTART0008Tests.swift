@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Darwin
import Foundation
import XCTest

@MainActor
final class BSTART0008Tests: XCTestCase {
    func testRemoteIPACommitsExactOriginalAndReusesVerifiedBytes() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let bytes = try makeIPA()
        let url = FixtureHTTP.response(bytes)
        defer { FixtureHTTP.remove(url) }
        let input = try rig.input(.remote(url), bytes: bytes)
        let workflow = rig.workflow()
        let first = try await workflow.acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(),
            expected: rig.revision())
        XCTAssertEqual(first.artifact.id.kind.rawValue, "ipa")
        XCTAssertEqual(first.operation, input.operation)
        XCTAssertEqual(first.scope, input.scope)
        XCTAssertEqual(first.generations, input.generations)
        let committed = try await rig.original(first)
        XCTAssertEqual(committed, bytes)
        let revision = try await rig.revision()
        let later = try rig.input(.remote(url), bytes: bytes)
        let second = try await workflow.acquire(later, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        XCTAssertEqual(second.artifact, first.artifact)
        XCTAssertEqual(second.operation, later.operation)
        let unchanged = try await rig.revision()
        XCTAssertEqual(revision, unchanged)
        try rig.checkTransientStagesAreEmpty()
    }

    func testScopedLocalIPAUsesExactSelectionAndReleasesGrant() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let bytes = try makeIPA()
        try bytes.write(to: rig.selection)
        let input = try rig.input(.localSelection(rig.selectionID), bytes: bytes)
        let result = try await rig.workflow().acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(),
            expected: rig.revision())
        let retained = try await rig.original(result)
        XCTAssertEqual(retained, bytes)
        XCTAssertEqual(try Data(contentsOf: rig.selection), bytes)
        XCTAssertEqual(rig.grant.counts, [1, 1])
        try rig.checkTransientStagesAreEmpty()
    }

    func testAppDirectoryCapturesTreeAndLinkAsInertEntry() async throws {
        let rig = try await ArtifactDownloadFixture.make(directory: true)
        defer { rig.cleanup() }
        try FileManager.default.createDirectory(at: rig.selection, withIntermediateDirectories: false)
        try plist().write(to: rig.selection.appendingPathComponent("Info.plist"))
        let resource = Data("private resource fixture".utf8)
        try resource.write(to: rig.selection.appendingPathComponent("Demo"))
        try FileManager.default.createSymbolicLink(atPath: rig.selection.appendingPathComponent("Alias").path,
                                                  withDestinationPath: "Demo")
        let input = try rig.input(.localSelection(rig.selectionID))
        let lease = try await rig.workflow().acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(),
            expected: rig.revision())
        XCTAssertEqual(lease.artifact.id.kind.rawValue, "app-directory")
        let retained = try await rig.original(lease)
        let readback = try ArchiveIsolationFixture()
        defer { readback.fixture.cleanup() }
        let source = try await readback.protect(retained)
        let boundary = try BundleRelativePath(rawValue: "Payload/Demo.app")
        let stage = try await readback.adapter.extract(source.lease, for: source.job, authorization: source.authorization,
                                                       policy: ArchivePolicy(), linkBoundary: boundary)
        try await readback.adapter.withStage(stage, authorization: source.stageAuthorization) { directory in
            let extracted = directory.appendingPathComponent("Payload/Demo.app", isDirectory: true)
            let alias = extracted.appendingPathComponent("Alias")
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), "Demo")
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("Demo")), resource)
        }
        try await readback.adapter.release(stage, authorization: source.stageAuthorization)
        XCTAssertEqual(rig.grant.counts, [1, 1])
        try rig.checkTransientStagesAreEmpty()
    }

    func testUnrecognizedArchiveAndWrongDigestPreserveLastGood() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let bytes = try makeIPA()
        try bytes.write(to: rig.selection)
        let workflow = rig.workflow()
        let source = AcquisitionSource.localSelection(rig.selectionID)
        let original = try await workflow.acquire(rig.input(source), policy: AcquisitionPolicy(), archive: ArchivePolicy(),
            expected: rig.revision())
        let revision = try await rig.revision()
        let wrongDigest = try rig.input(source, bytes: Data(repeating: 1, count: bytes.count))
        await requireFailure(.integrityFailure, input: wrongDigest) {
            _ = try await workflow.acquire(wrongDigest, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        try Data("private sentinel invalid archive".utf8).write(to: rig.selection)
        let malformed = try rig.input(source)
        await requireFailure(.invalidInput, input: malformed) {
            _ = try await workflow.acquire(malformed, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        let current = try await rig.revision()
        let retained = try await rig.original(original)
        XCTAssertEqual(current, revision)
        XCTAssertEqual(retained, bytes)
        try rig.checkTransientStagesAreEmpty()
    }

    func testDeniedFileScopeDoesNotReadOrPublish() async throws {
        let rig = try await ArtifactDownloadFixture.make(authorized: false)
        defer { rig.cleanup() }
        let input = try rig.input(.localSelection(rig.selectionID))
        let revision = try await rig.revision()
        await requireFailure(.userRejected, input: input) {
            _ = try await rig.workflow().acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        let current = try await rig.revision()
        XCTAssertEqual(current, revision)
        XCTAssertEqual(rig.grant.counts, [1, 0])
        try rig.checkTransientStagesAreEmpty()
    }

    func testInterruptedDownloadNeverCommitsOrAutomaticallyStartsAnotherRequest() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let bytes = try makeIPA()
        let url = FixtureHTTP.response(bytes, interrupt: true)
        defer { FixtureHTTP.remove(url) }
        let input = try rig.input(.remote(url), bytes: bytes)
        let revision = try await rig.revision()
        await requireFailure(.transportFailure, input: input) {
            _ = try await rig.workflow().acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        XCTAssertEqual(FixtureHTTP.requests(url), 1)
        let current = try await rig.revision()
        XCTAssertEqual(current, revision)
        try rig.checkTransientStagesAreEmpty()
    }

    func testBoundedResponseAndUnconsentedHTTPHaveNoPublication() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let bytes = try makeIPA()
        let url = FixtureHTTP.response(bytes, includeLength: false)
        defer { FixtureHTTP.remove(url) }
        let revision = try await rig.revision()
        let input = try rig.input(.remote(url))
        await requireFailure(.invalidInput, input: input) {
            _ = try await rig.workflow().acquire(input, policy: AcquisitionPolicy(maximumCompressedBytes: UInt64(bytes.count - 1)),
                archive: ArchivePolicy(), expected: revision)
        }
        let http = try rig.input(.remote(URL(string: "http://private-sentinel.invalid/local")!))
        await requireFailure(.userRejected, input: http) {
            _ = try await rig.workflow().acquire(http, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        let current = try await rig.revision()
        XCTAssertEqual(current, revision)
        try rig.checkTransientStagesAreEmpty()
    }

    func testRedirectPolicyAdmitsOneHTTPSHopAndBlocksDowngrade() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let source = URL(string: "https://private-sentinel.invalid/original")!
        let input = try rig.input(.remote(source))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let suspended = session.dataTask(with: source)
        let response = HTTPURLResponse(url: source, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)!
        let transfer = ArtifactHTTPTransfer(input: input, policy: try AcquisitionPolicy(maximumRedirects: 1),
            limit: 1_024, clock: rig.clock, deadline: input.deadline, protocolClasses: [])
        func proposal(_ address: String, on transfer: ArtifactHTTPTransfer) async -> URLRequest? {
            await withCheckedContinuation { result in
                var request = URLRequest(url: URL(string: address)!)
                request.setValue("private-sentinel", forHTTPHeaderField: "Authorization")
                transfer.urlSession(session, task: suspended, willPerformHTTPRedirection: response, newRequest: request) {
                    result.resume(returning: $0)
                }
            }
        }
        let secure = "https://other.invalid/new"
        let admitted = await proposal(secure, on: transfer)
        XCTAssertEqual(admitted?.url, URL(string: secure))
        XCTAssertNil(admitted?.value(forHTTPHeaderField: "Authorization"))
        let exhausted = await proposal(secure, on: transfer)
        XCTAssertNil(exhausted)
        let downgradeCheck = ArtifactHTTPTransfer(input: input, policy: try AcquisitionPolicy(), limit: 1_024,
            clock: rig.clock, deadline: input.deadline, protocolClasses: [])
        let insecure = await proposal("http://other.invalid/new", on: downgradeCheck)
        XCTAssertNil(insecure)
    }

    func testStaleGenerationAndExpiredDeadlineCannotEnterFileCapture() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let input = try rig.input(.localSelection(rig.selectionID))
        let revision = try await rig.revision()
        let foreign = try Scope(installationID: .init(UUID()))
        let stale = rig.workflow(current: { _ in (foreign, rig.generations) })
        await requireFailure(.staleGeneration, input: input, reportedScope: foreign) {
            _ = try await stale.acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        let expired = try rig.input(.localSelection(rig.selectionID), deadline: .init(instant: rig.clock.now()))
        await requireFailure(.deadlineExceeded, input: expired) {
            _ = try await rig.workflow().acquire(expired, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
        }
        XCTAssertEqual(rig.grant.counts, [0, 0])
        try rig.checkTransientStagesAreEmpty()
    }

    func testCancellationAfterSelectionReturnsNeverOpensTheGrant() async throws {
        let rig = try await ArtifactDownloadFixture.make()
        defer { rig.cleanup() }
        let entered = AcquisitionFixtureGate()
        let workflow = rig.workflow(resolve: { _, _, _, _ in
            await entered.suspend()
            return rig.selection
        })
        let input = try rig.input(.localSelection(rig.selectionID))
        let revision = try await rig.revision()
        let capture = Task {
            do {
                return try await workflow.acquire(input, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: revision)
            } catch {
                await entered.finish()
                throw error
            }
        }
        let selectionEntered = await entered.waitUntilEntered()
        XCTAssertTrue(selectionEntered)
        capture.cancel()
        await entered.resume()
        await requireFailure(.cancelled, input: input) { _ = try await capture.value }
        let current = try await rig.revision()
        XCTAssertEqual(current, revision)
        XCTAssertEqual(rig.grant.counts, [0, 0])
        try rig.checkTransientStagesAreEmpty()
    }

    func testFileWriteFailureDoesNotPublishAndCommitUncertaintyKeepsOriginalContext() async throws {
        let blocked = try await ArtifactDownloadFixture.make(fileFault: { $0 == .write ? ENOSPC : nil })
        defer { blocked.cleanup() }
        let bytes = try makeIPA()
        try bytes.write(to: blocked.selection)
        let candidate = try blocked.input(.localSelection(blocked.selectionID))
        let prior = try await blocked.revision()
        do {
            _ = try await blocked.workflow().acquire(candidate, policy: AcquisitionPolicy(), archive: ArchivePolicy(), expected: prior)
            XCTFail("Injected storage failure must prevent publication")
        } catch let failure as Failure {
            XCTAssertEqual(failure.domain, .persistence)
            XCTAssertEqual(failure.operationID, candidate.operation.operationID)
        }
        let unchanged = try await blocked.revision()
        XCTAssertEqual(unchanged, prior)

        let interrupted = try await ArtifactDownloadFixture.make(storeFault: .unknownBeforeSave)
        defer { interrupted.cleanup() }
        try bytes.write(to: interrupted.selection)
        let input = try interrupted.input(.localSelection(interrupted.selectionID))
        let revision = try await interrupted.revision()
        do {
            _ = try await interrupted.workflow().acquire(input, policy: AcquisitionPolicy(),
                archive: ArchivePolicy(), expected: revision)
            XCTFail("Uncertain publication must require reconciliation")
        } catch let failure as Failure {
            XCTAssertEqual(failure.effectCertainty, .unknown)
            XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
            XCTAssertEqual(failure.operationID, input.operation.operationID)
            XCTAssertEqual(failure.attemptID, input.operation.attemptID)
        }
        try blocked.checkTransientStagesAreEmpty()
        try interrupted.checkTransientStagesAreEmpty()
    }

    private func requireFailure(_ code: FailureCode, input: AcquisitionSpec, reportedScope: Scope? = nil,
                                _ body: () async throws -> Void,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected failure " + code.rawValue, file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.operationID, input.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure.scope, reportedScope ?? input.scope, file: file, line: line)
            for diagnostic in [String(describing: failure), String(reflecting: failure), String(reflecting: input)] {
                XCTAssertFalse(diagnostic.contains("private-sentinel"), file: file, line: line)
                XCTAssertFalse(diagnostic.contains(input.operation.operationID.rawValue.uuidString), file: file, line: line)
            }
        } catch {
            XCTFail("Expected normalized failure", file: file, line: line)
        }
    }
}

struct ArtifactDownloadFixture: Sendable {
    let root: URL
    let selection: URL
    let selectionID = UUID()
    let scope: Scope
    let generations = ContextGenerations()
    let rootID = UUID()
    let clock = ArtifactRepositoryClock()
    let sources = ArtifactAcquisitionSources()
    fileprivate let grant: FixtureGrant
    let schema: StoreSchema
    let store: PrivateStore
    let files: ProtectedFileStore

    private init(directory: Bool, authorized: Bool, fileFault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)?,
                 storeFault: PrivateStoreFault, schemaVersion: UInt32) throws {
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let candidate = configured ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let path = candidate.hasPrefix("/var/") ? "/private" + candidate : candidate
        root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("acquisition-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        selection = root.appendingPathComponent(directory ? "Demo.app" : "private-sentinel.ipa", isDirectory: directory)
        grant = FixtureGrant(authorized: authorized)
        let installation = InstallationID(UUID())
        scope = try Scope(installationID: installation)
        schema = try StoreSchema(id: .init(rawValue: UUID()), version: schemaVersion,
            minimumReadableVersion: 1)
        store = PrivateStore(rootURL: root, installationID: installation, clock: clock, fault: storeFault)
        files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
            sourceAccess: sources, clock: clock, fault: fileFault)
        for name in ["captures", "extractions"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
    }

    static func make(directory: Bool = false, authorized: Bool = true,
                     fileFault: (@Sendable (ProtectedFileFaultPoint) -> Int32?)? = nil,
                     storeFault: PrivateStoreFault = .none,
                     schemaVersion: UInt32 = PrivateStore.artifactWriterSchemaVersion) async throws -> Self {
        let result = try Self(directory: directory, authorized: authorized, fileFault: fileFault, storeFault: storeFault, schemaVersion: schemaVersion)
        guard case .ready = try await result.store.open(result.schema) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    static func archive(executable: String = "inert fixture file") throws -> Data {
        try makeIPA(executable: executable)
    }

    func revision() async throws -> StoreRevision { try await store.revision(for: scope, generations: generations) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func input(_ source: AcquisitionSource, bytes: Data? = nil,
               deadline: MonotonicDeadline = .init(instant: .init(uptimeNanoseconds: 120_000_000_000))) throws -> AcquisitionSpec {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let digest = try bytes.map { try ArtifactContentDigest(digest: .init(bytes: Data(SHA256.hash(data: $0)))) }
        return try AcquisitionSpec(download: .init(downloadID: .init(UUID()),
            requestFingerprint: .init(digest: .init(bytes: Data(repeating: 7, count: 32)))),
            operation: operation, scope: scope, generations: generations, source: source,
            expectedDigest: digest, expectedByteCount: bytes.map { UInt64($0.count) }, deadline: deadline)
    }

    func workflow(current: IpaAndAppDirectoryAcquisition.CurrentContext? = nil, resolve: ArtifactDownloader.Selection? = nil)
        -> IpaAndAppDirectoryAcquisition {
        let owner = ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID, clock: clock)
        let downloader = ArtifactDownloader(repository: owner, files: files, sources: sources,
            archives: ConfinedArchiveAdapter(files: files, stageParent: root.appendingPathComponent("extractions"), clock: clock),
            rootID: rootID, stageParent: root.appendingPathComponent("captures"), clock: clock,
            selection: resolve ?? { id, _, scope, generations in
                guard id == selectionID, scope == self.scope, generations == self.generations else {
                    throw CocoaError(.fileReadNoPermission)
                }
                return selection
            }, protocolClasses: [FixtureHTTP.self], beginAccess: { _ in grant.begin() }, endAccess: { _ in grant.end() })
        return IpaAndAppDirectoryAcquisition(clock: clock, current: current ?? { _ in (scope, generations) }) {
            try await downloader.capture($0, policy: $1, archive: $2, expected: $3, revalidate: $4)
        }
    }

    func original(_ lease: ArtifactLease) async throws -> Data {
        let owner = ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID, clock: clock)
        let request = try OriginalPayloadRequest(artifactID: lease.artifact.id, byteCount: lease.artifact.byteCount,
            operation: lease.operation, scope: scope, generations: generations, deadline: lease.deadline)
        let retained = try await owner.retainOriginal(request)
        let original = try XCTUnwrap(retained)
        guard case .file(let reference) = original.resource.reference else { throw CocoaError(.fileReadUnknown) }
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: reference.operation, scope: scope,
            generations: generations, allowedActions: [.read], deadline: lease.deadline)
        let receipt = try await files.files(.read(reference, leaseDeadline: lease.deadline), authorization: authorization)
        guard case .readLease(let file) = receipt.outcome else { throw CocoaError(.fileReadUnknown) }
        let capture = FixtureBytes()
        try await files.withBorrowedFile(file, authorization: authorization) { capture.store(Data($0)) }
        await owner.releaseOriginal(original)
        return capture.read()
    }

    func checkTransientStagesAreEmpty() throws {
        for name in ["captures", "extractions"] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(name).path), [])
        }
    }
}

private func plist() throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleIdentifier": "org.example.private-sentinel.demo",
        "CFBundleExecutable": "Demo",
        "CFBundleVersion": "1",
        "CFBundlePackageType": "APPL"
    ], format: .binary, options: 0)
}

private func makeIPA(executable: String = "inert fixture file") throws -> Data {
    let files = [("Info.plist", try plist()), ("Demo", Data(executable.utf8))]
    return TestZIP.make(files.map { name, bytes in
        TestZIPMember("Payload/Demo.app/" + name, plain: bytes, compressed: bytes, mode: 0o100644, method: 0)
    })
}

private final class FixtureBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    func store(_ data: Data) { lock.withLock { bytes = data } }
    func read() -> Data { lock.withLock { bytes } }
}

private final class FixtureGrant: @unchecked Sendable {
    let authorized: Bool
    private let lock = NSLock()
    private var begins = 0
    private var ends = 0

    init(authorized: Bool) { self.authorized = authorized }
    func begin() -> Bool { lock.withLock { begins += 1; return authorized } }
    func end() { lock.withLock { ends += 1 } }
    var counts: [Int] { lock.withLock { [begins, ends] } }
}

private actor AcquisitionFixtureGate {
    private var worker: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Bool, Never>?
    private var finished = false

    func suspend() async {
        await withCheckedContinuation { continuation in
            worker = continuation
            observer?.resume(returning: true)
            observer = nil
        }
    }
    func waitUntilEntered() async -> Bool {
        if worker != nil { return true }
        if finished { return false }
        return await withCheckedContinuation { observer = $0 }
    }
    func finish() {
        finished = true
        observer?.resume(returning: false)
        observer = nil
    }
    func resume() {
        worker?.resume()
        worker = nil
    }
}

final class FixtureHTTP: URLProtocol, @unchecked Sendable {
    private struct Reply {
        let bytes: Data
        let interrupt: Bool
        let contentLength: Bool
        var requests = 0
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [URL: Reply] = [:]

    static func response(_ bytes: Data, interrupt: Bool = false, includeLength: Bool = true) -> URL {
        let url = URL(string: "https://private-sentinel.invalid/" + UUID().uuidString)!
        lock.withLock { responses[url] = Reply(bytes: bytes, interrupt: interrupt, contentLength: includeLength) }
        return url
    }
    static func remove(_ url: URL) { lock.withLock { _ = responses.removeValue(forKey: url) } }
    static func requests(_ url: URL) -> Int { lock.withLock { responses[url]?.requests ?? 0 } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.lock.withLock({
            Self.responses[url]?.requests += 1
            return Self.responses[url]
        }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let headers = reply.contentLength ? ["Content-Length": String(reply.bytes.count)] : [:]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if reply.interrupt {
            client?.urlProtocol(self, didLoad: reply.bytes.prefix(10))
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        } else {
            client?.urlProtocol(self, didLoad: reply.bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
