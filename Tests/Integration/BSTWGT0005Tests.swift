@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @_spi(WidgetProjectionTesting) import ByStoreInfrastructure
import ByStoreWidgetShared
import ByStoreWorkflows
import CryptoKit
import Darwin
import Foundation
import XCTest

private typealias WireSnapshot = WidgetProjectionDTO.Snapshot

@MainActor final class BSTWGT0005Tests: XCTestCase {
    func testCurrentAndPreviousProjectionFixturesUseOnlyPublicFields() throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let current = try f.wire(1, icon: true)
        let bytes = try current.encode()
        XCTAssertEqual(try WireSnapshot.decode(bytes), current)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["version", "revision", "lastUpdated", "expiresAt", "applications",
                                       "condition", "issues", "supportedActions"])
        let apps = try XCTUnwrap(json["applications"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(apps.first).keys), ["id", "displayName", "activity", "expirationDate", "icon"])
        let v1 = try WireSnapshot.decode(Data(Self.previousSnapshot.utf8))
        XCTAssertEqual(v1.version, 1)
        XCTAssertEqual(v1.applications.first?.displayName, "Demo")
        XCTAssertTrue(v1.supportedActions.isEmpty)
        XCTAssertThrowsError(try v1.encode()) { XCTAssertEqual($0 as? WidgetWireError, .unsupportedVersion) }
        XCTAssertFalse(String(reflecting: current).contains(PublicationFixture.publicName))
    }

    func testSnapshotRejectsUnknownVersionsDuplicateKeysAndNestedPrivateFields() throws {
        let input = Self.previousSnapshot
        try reject(input.replacingOccurrences(of: "\"version\":1", with: "\"version\":9"), .unsupportedVersion)
        try reject(input.replacingOccurrences(of: "\"revision\":1", with: "\"revision\":1,\"revision\":1"), .malformed)
        try reject(input.replacingOccurrences(of: "\"activity\":\"active\"",
            with: "\"activity\":\"active\",\"accountID\":\"fixture-private-sentinel\""), .malformed)
        try reject(input.replacingOccurrences(of: "\"lastUpdated\":1800000000",
            with: "\"lastUpdated\":1800000100"), .malformed)
        XCTAssertThrowsError(try WireSnapshot.decode(Data(repeating: 0x20, count: WireSnapshot.maximumSnapshotBytes + 1))) {
            XCTAssertEqual($0 as? WidgetWireError, .tooLarge)
        }
    }

    func testActionVersionsRequireOpaqueIdentityAndExactExpiry() throws {
        let now = PublicationFixture.wall
        let fixture = try WidgetActionDTO(nonce: PublicationFixture.nonce, kind: .openApplication,
            selectedApplication: PublicationFixture.opaqueID, expiresAt: now.addingTimeInterval(60))
        let encoded = try fixture.encode()
        XCTAssertEqual(try WidgetActionDTO.decode(encoded, at: now), fixture)
        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        let previous = text.replacingOccurrences(of: "\"version\":2", with: "\"version\":1")
        XCTAssertEqual(try WidgetActionDTO.decode(Data(previous.utf8), at: now).version, 1)
        XCTAssertThrowsError(try WidgetActionDTO.decode(encoded, at: fixture.expiresAt)) {
            XCTAssertEqual($0 as? WidgetWireError, .expired)
        }
        let invalid = [
            text.replacingOccurrences(of: fixture.nonce.uuidString, with: "00000000-0000-0000-0000-000000000000"),
            text.replacingOccurrences(of: PublicationFixture.opaqueID.uuidString, with: "com.example.private-fixture"),
            text.replacingOccurrences(of: "\"openApplication\"", with: "\"openRefreshConfirmation\""),
            text.replacingOccurrences(of: "\"openApplication\"", with: "\"install\""),
            text.replacingOccurrences(of: "\"version\":2", with: "\"teamID\":\"fixture-private-sentinel\",\"version\":2")
        ]
        for value in invalid {
            XCTAssertThrowsError(try WidgetActionDTO.decode(Data(value.utf8), at: now)) {
                XCTAssertEqual($0 as? WidgetWireError, .malformed)
                XCTAssertFalse(String(reflecting: $0).contains("fixture-private-sentinel"))
            }
        }
        let unknown = text.replacingOccurrences(of: "\"version\":2", with: "\"version\":9")
        XCTAssertThrowsError(try WidgetActionDTO.decode(Data(unknown.utf8), at: now)) {
            XCTAssertEqual($0 as? WidgetWireError, .unsupportedVersion)
        }
        XCTAssertFalse(String(reflecting: fixture).contains(fixture.nonce.uuidString))
    }

    func testPartialGenerationNeverReplacesLastGoodJSONOrIcon() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let store = f.store()
        try await f.commit(1, icon: true, through: store)
        let prior = WireSnapshot.read(in: f.root, at: f.wall)
        let faulty = f.store { $0 == .snapshot }
        await assertFailure(.persistenceFailure) { try await f.commit(2, icon: true, through: faulty) }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), prior)
        XCTAssertEqual(WireSnapshot.readIcon(try f.wireIcon(), in: f.root), f.png)
        try await f.commit(2, icon: false, through: store)
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(2)))
        XCTAssertNil(WireSnapshot.readIcon(try f.wireIcon(), in: f.root))
    }

    func testDeletedOrCorruptIconUsesFallbackWithValidProjection() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, icon: true, through: f.store())
        let icon = try f.wireIcon()
        let iconURL = f.root.appendingPathComponent("current").appendingPathComponent(icon.digest + ".png")
        XCTAssertEqual(WireSnapshot.readIcon(icon, in: f.root), f.png)
        try FileManager.default.removeItem(at: iconURL)
        XCTAssertNil(WireSnapshot.readIcon(icon, in: f.root))
        try Data("fixture-private-sentinel".utf8).write(to: iconURL)
        XCTAssertNil(WireSnapshot.readIcon(icon, in: f.root))
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1, icon: true)))
    }

    func testMissingAndFutureSnapshotsAreUnavailableAndExpiryIsStale() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.missing))
        let previous = Data(Self.previousSnapshot.utf8)
        _ = try await f.store().commit(revision: .init(rawValue: 1), expectedRevision: 0, snapshot: previous,
            icons: [:], deadline: f.deadline, revalidate: {})
        let decoded = try WireSnapshot.decode(previous)
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(decoded))
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: decoded.expiresAt), .stale(decoded))
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall.addingTimeInterval(-1)), .unavailable(.malformed))
        let path = f.root.appendingPathComponent("current/snapshot.json")
        try Data(Self.previousSnapshot.replacingOccurrences(of: "\"version\":1", with: "\"version\":9").utf8).write(to: path)
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.unsupportedVersion))
    }

    func testLostReadbackReconcilesOnlyExactGenerationWithoutOverwriting() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, through: f.store())
        await assertFailure(.unknownOutcome, certainty: .unknown) {
            try await f.commit(2, icon: true, through: f.store { $0 == .readback })
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(2, icon: true)))
        await assertFailure(.integrityFailure) { try await f.commit(2, through: f.store()) }
        try await f.commit(2, icon: true, through: f.store())
        await assertFailure(.staleGeneration) { try await f.commit(1, through: f.store()) }
    }

    func testIncompleteStageDuringRevalidationCannotReplaceLastGood() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, icon: true, through: f.store())
        let old = WireSnapshot.read(in: f.root, at: f.wall)
        await assertFailure(.integrityFailure) {
            try await f.commit(2, through: f.store()) {
                try FileManager.default.removeItem(at: f.root.appendingPathComponent(".staging/snapshot.json"))
            }
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), old)
        XCTAssertEqual(WireSnapshot.readIcon(try f.wireIcon(), in: f.root), f.png)
    }

    func testExactRetryRechecksCommittedIconAfterRevalidation() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let store = f.store()
        try await f.commit(1, icon: true, through: store)
        let icon = try f.wireIcon()
        await assertFailure(.integrityFailure) {
            try await f.commit(1, icon: true, through: store) {
                try FileManager.default.removeItem(at: f.root.appendingPathComponent("current").appendingPathComponent(icon.digest + ".png"))
            }
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1, icon: true)))
        XCTAssertNil(WireSnapshot.readIcon(icon, in: f.root))
    }

    func testCleanupFailureReportsPartialEffectAndReopensExactNewSnapshot() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, icon: true, through: f.store())
        await assertFailure(.partialEffect, certainty: .partial) {
            try await f.commit(2, through: f.store { $0 == .cleanup })
        }
        let stage = f.root.appendingPathComponent(".staging")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(2)))
        try await f.commit(2, through: f.store())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testMalformedIconAndOversizeSnapshotCannotCreateGeneration() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let store = f.store()
        let wire = try f.wire(1)
        let payload = try wire.encode()
        let ref = try f.domainIcon()
        await assertFailure(.invalidInput) {
            _ = try await store.commit(revision: .init(rawValue: 1), expectedRevision: 0, snapshot: payload,
                icons: [ref: Data(repeating: 1, count: 13)], deadline: f.deadline, revalidate: {})
        }
        await assertFailure(.invalidInput) {
            _ = try await store.commit(revision: .init(rawValue: 1), expectedRevision: 0,
                snapshot: Data(repeating: 1, count: WireSnapshot.maximumSnapshotBytes + 1), icons: [:],
                deadline: f.deadline, revalidate: {})
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.missing))
    }

    func testWriterAndReaderRefuseSymlinkedGenerations() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, through: f.store())
        let old = f.root.appendingPathComponent("current")
        let moved = f.root.appendingPathComponent("fixture-moved")
        try FileManager.default.moveItem(at: old, to: moved)
        try FileManager.default.createSymbolicLink(at: old, withDestinationURL: moved)
        let bytes = try Data(contentsOf: moved.appendingPathComponent("snapshot.json"))
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.missing))
        await assertFailure(.integrityFailure) { try await f.commit(2, through: f.store()) }
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("snapshot.json")), bytes)
    }

    func testTwoWritersCannotPublishDuringOneSuspendedCommit() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let gate = PublicationGate()
        let writer = Task { try await f.commit(1, through: f.store()) { await gate.pause() } }
        let observer = Task {
            _ = await writer.result
            await gate.finish()
        }
        guard await gate.waitUntilPaused() else {
            try await writer.value
            return XCTFail("Commit finished before its final revalidation")
        }
        await assertFailure(.unavailable) { try await f.commit(1, through: f.store()) }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.missing))
        await gate.resume()
        try await writer.value
        await observer.value
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1)))
    }

    func testM17CommittedProjectionPublishesOnlyAllowlistedValuesAndExactReloadIntent() async throws {
        let f = try PublicationFixture()
        let privateFixture = try ArtifactRepositoryFixture()
        defer { f.cleanup(); privateFixture.cleanup() }
        let database = try await privateFixture.open()
        do {
            let committed = try f.projection(context: .init(scope: privateFixture.scope,
                scopeGeneration: .init(rawValue: 4), generations: privateFixture.generations))
            let discovery = try ResourceRecoveryStore(store: database, schema: privateFixture.schema, clock: privateFixture.clock)
            let bridge = WidgetBridgeRepository(installationID: privateFixture.installation, schema: privateFixture.schema,
                store: database, files: privateFixture.files, discovery: discovery, clock: f.clock, wallClock: { f.wall },
                current: { _ in .init(context: committed.context,
                    installedRevisions: Dictionary(uniqueKeysWithValues: committed.applications.map { ($0.installedApplicationID, $0.revision) }),
                    deadline: f.deadline) },
                readInput: { _, _ in throw UnexpectedWidgetFixtureError() }, permitsRemoval: { _, _ in false })
            let revision = try await bridge.publish(committed, expectedRevision: 0)
            let query = try f.query(context: committed.context)
            let workflow = f.workflow(bridge: bridge, through: f.store())
            let receipt = try await workflow.publish(query, expectedSharedRevision: 0)
            XCTAssertEqual(receipt.projection, committed.identity)
            XCTAssertEqual(receipt.sharedRevision, revision)
            XCTAssertEqual(receipt.reloadIntent, committed.reloadIntent)
            let stored = try await bridge.read(query)
            XCTAssertEqual(stored, committed)
            let bytes = try Data(contentsOf: f.root.appendingPathComponent("current/snapshot.json"))
            for privateValue in ["fixture-private-sentinel", privateFixture.installation.rawValue.uuidString,
                                 committed.applications[0].installedApplicationID.rawValue.uuidString] {
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(privateValue))
            }
            XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1)))
            try await database.close()
        } catch {
            try await database.close()
            throw error
        }
    }

    func testGenerationChangeAtFinalReadPreservesLastGoodAndSuppressesReload() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, through: f.store())
        let initial = try f.projection()
        let changed = try f.projection(context: .init(scope: initial.context.scope,
            scopeGeneration: .init(rawValue: 10), generations: initial.context.generations))
        let port = PublicationBridge([initial, changed])
        let workflow = f.workflow(bridge: port, through: f.store())
        await assertFailure(.staleGeneration) {
            _ = try await workflow.publish(f.query(context: initial.context), expectedSharedRevision: 1)
        }
        let counts = await port.counts
        XCTAssertEqual(counts, [2, 0])
        let foreign = try f.projection(context: .init(scope: .init(installationID: .init(UUID())),
            scopeGeneration: .init(rawValue: 3), generations: .init()))
        await assertFailure(.staleGeneration) {
            _ = try await f.workflow(bridge: PublicationBridge([foreign]), through: f.store())
                .publish(f.query(context: initial.context), expectedSharedRevision: 1)
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1)))
    }

    func testPreReadCancellationAndCancellationDuringFinalReadLeaveLastGood() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, through: f.store())
        let source = try f.projection()
        let query = try f.query(context: source.context)
        let gate = PublicationGate()
        let bridge = PublicationBridge([source, source], secondRead: { await gate.pause() })
        let workflow = f.workflow(bridge: bridge, through: f.store())
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await workflow.publish(query, expectedSharedRevision: 1)
        }
        await assertFailure(.cancelled, certainty: .cancelled) { _ = try await cancelled.value }
        let preRead = await bridge.counts
        XCTAssertEqual(preRead, [0, 0])
        let late = Task { try await workflow.publish(query, expectedSharedRevision: 1) }
        let observer = Task {
            _ = await late.result
            await gate.finish()
        }
        guard await gate.waitUntilPaused() else {
            _ = try await late.value
            return XCTFail("Publication finished before the final owner read")
        }
        late.cancel()
        await gate.resume()
        await assertFailure(.cancelled, certainty: .cancelled) { _ = try await late.value }
        await observer.value
        let postRead = await bridge.counts
        XCTAssertEqual(postRead, [2, 0])
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1)))
    }

    func testDeadlineAfterFinalReadPreservesLastGood() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        try await f.commit(1, through: f.store())
        let source = try f.projection()
        let bridge = PublicationBridge([source, source], secondRead: { f.clock.expire() })
        await assertFailure(.deadlineExceeded) {
            _ = try await f.workflow(bridge: bridge, through: f.store())
                .publish(f.query(context: source.context), expectedSharedRevision: 1)
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .current(try f.wire(1)))
    }

    func testIncompleteAndUnavailableProjectionsDoNotInventOperationAuthority() async throws {
        let f = try PublicationFixture()
        defer { f.cleanup() }
        let noData = try WireSnapshot(revision: 1, lastUpdated: f.wall, expiresAt: f.wall.addingTimeInterval(10),
            applications: [], condition: .unavailable, issues: [.setupRequired])
        XCTAssertEqual(try WireSnapshot.decode(noData.encode()).condition, .unavailable)
        XCTAssertThrowsError(try WireSnapshot(revision: 1, lastUpdated: f.wall, expiresAt: f.wall.addingTimeInterval(10),
            applications: [], condition: .unavailable, supportedActions: [.openUpdates]))
        let source = try f.projection()
        let bridge = PublicationBridge([source])
        let invalidReceipt = WidgetSnapshotPublication(bridge: bridge, clock: f.clock, wallClock: { f.wall },
            publish: { _, _, _, _, _ in .init(rawValue: 9) })
        await assertFailure(.unknownOutcome, certainty: .unknown) {
            _ = try await invalidReceipt.publish(f.query(context: source.context), expectedSharedRevision: 0)
        }
        XCTAssertEqual(WireSnapshot.read(in: f.root, at: f.wall), .unavailable(.missing))
    }

    private static let previousSnapshot =
        #"{"applications":[{"activity":"active","displayName":"Demo","id":"74531AEB-0905-4058-8CBD-50FCDB2EEFD1"}],"expiresAt":1800000060,"lastUpdated":1800000000,"revision":1,"version":1}"#

    private func reject(_ text: String, _ error: WidgetWireError, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertThrowsError(try WireSnapshot.decode(Data(text.utf8)), file: file, line: line) {
            XCTAssertEqual($0 as? WidgetWireError, error, file: file, line: line)
            XCTAssertFalse(String(reflecting: $0).contains("fixture-private-sentinel"), file: file, line: line)
        }
    }

    private func assertFailure(_ expected: FailureCode, certainty: EffectCertainty = .unavailable,
                               file: StaticString = #filePath, line: UInt = #line,
                               _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("fixture-private-sentinel"), file: file, line: line)
        } catch {
            XCTFail("Unexpected failure type: \(type(of: error))", file: file, line: line)
        }
    }
}

private struct PublicationFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    static let publicName = "Demo"
    static let opaqueID = UUID(uuid: (0x74, 0x53, 0x1a, 0xeb, 9, 5, 0x40, 0x58, 0x8c, 0xbd, 0x50, 0xfc, 0xdb, 0x2e, 0xef, 0xd1))
    static let nonce = UUID(uuid: (1, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 2))

    let root: URL
    let clock = PublicationClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20))
    let wall = Self.wall
    let context: WidgetProjectionContext
    let png: Data

    init() throws {
        let temporary = FileManager.default.temporaryDirectory
        let resolved = temporary.withUnsafeFileSystemRepresentation { path in path.flatMap { realpath($0, nil) } }
        let canonical = try XCTUnwrap(resolved)
        defer { free(canonical) }
        let parent = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        root = parent.appendingPathComponent("bst-wgt-0005-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        context = try .init(scope: .init(installationID: .init(UUID())), scopeGeneration: .init(rawValue: 3), generations: .init())
        png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGPQidjwHwAEHAI0Xd5boAAAAABJRU5ErkJggg=="))
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func wireIcon() throws -> WireSnapshot.Icon {
        try .init(digest: domainIcon().digest.hex, pixelWidth: 1, pixelHeight: 1)
    }

    func domainIcon() throws -> WidgetIconReference {
        try .init(digest: .init(bytes: Data(SHA256.hash(data: png))), pixelWidth: 1, pixelHeight: 1)
    }

    func wire(_ revision: UInt64, icon: Bool = false) throws -> WireSnapshot {
        try .init(revision: revision, lastUpdated: wall, expiresAt: wall.addingTimeInterval(60),
            applications: [.init(id: Self.opaqueID, displayName: Self.publicName, activity: .active,
                expirationDate: wall.addingTimeInterval(600), icon: icon ? wireIcon() : nil)], supportedActions: [.openApplication])
    }

    func projection(context: WidgetProjectionContext? = nil) throws -> WidgetProjection {
        let scope = context ?? self.context
        let identity = WidgetProjectionIdentity(revision: .init(rawValue: 1), schemaVersion: WidgetProjection.currentSchemaVersion)
        return try .init(identity: identity, context: scope, generatedAt: wall, expiresAt: wall.addingTimeInterval(60),
            condition: .current, applications: [
                .init(installedApplicationID: .init(UUID()), key: .init(deviceID: .init(UUID()),
                    effectiveBundleID: .init("example.fixture-private-sentinel")), revision: .init(rawValue: 1),
                    displayName: .init(Self.publicName), expiresAt: wall.addingTimeInterval(600), activity: .active,
                    updateStatus: .unknown)
            ], operations: [], refresh: .init(schedulingState: .notScheduled), supportedActions: [.openApplication],
            reloadIntent: .init(requestID: .init(UUID()), context: scope, projectionIdentity: identity,
                reason: .projectionChanged, notBefore: wall, expiresAt: wall.addingTimeInterval(60)))
    }

    func query(context: WidgetProjectionContext) throws -> WidgetQuery {
        try .init(requestID: .init(UUID()), context: context, kind: .activeApplications, instance: .init(rawValue: UUID()),
            freshnessRequirement: .currentOnly, deadline: deadline)
    }

    func store(_ fault: (@Sendable (WidgetProjectionStore.FaultPoint) -> Bool)? = nil) -> WidgetProjectionStore {
        if let fault { return .init(root: root, clock: clock, fault: fault) }
        return .init(root: root, clock: clock)
    }

    func commit(_ revision: UInt64, icon: Bool = false, through store: WidgetProjectionStore,
                revalidate: @Sendable () async throws -> Void = {}) async throws {
        let data = try wire(revision, icon: icon).encode()
        _ = try await store.commit(revision: .init(rawValue: revision), expectedRevision: revision - 1,
            snapshot: data, icons: icon ? [domainIcon(): png] : [:], deadline: deadline, revalidate: revalidate)
    }

    func workflow(bridge: any WidgetBridgePort, through store: WidgetProjectionStore) -> WidgetSnapshotPublication {
        .init(bridge: bridge, clock: clock, wallClock: { wall }, publish: { snapshot, revision, expected, deadline, revalidate in
            let rows = try snapshot.applications.map {
                try WireSnapshot.Application(id: Self.opaqueID, displayName: $0.displayName.value,
                    activity: .active, expirationDate: $0.expiresAt)
            }
            let wire = try WireSnapshot(revision: revision.rawValue, lastUpdated: snapshot.generatedAt,
                expiresAt: snapshot.expiresAt, applications: rows, supportedActions: [.openApplication])
            return try await store.commit(revision: revision, expectedRevision: expected, snapshot: wire.encode(),
                icons: [:], deadline: deadline, revalidate: revalidate)
        })
    }
}

private final class PublicationClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var uptime: UInt64 = 10

    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: uptime) } }
    func expire() { lock.withLock { uptime = 21 } }
}

private actor PublicationBridge: WidgetBridgePort {
    private let projections: [WidgetProjection]
    private let secondRead: @Sendable () async -> Void
    private var reads = 0
    private var writes = 0

    init(_ projections: [WidgetProjection], secondRead: @escaping @Sendable () async -> Void = {}) {
        self.projections = projections
        self.secondRead = secondRead
    }

    var counts: [Int] { [reads, writes] }

    func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        reads += 1
        if reads == 2 { await secondRead() }
        guard projections.indices.contains(reads - 1) else { throw UnexpectedWidgetFixtureError() }
        return projections[reads - 1]
    }

    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        writes += 1
        throw UnexpectedWidgetFixtureError()
    }

    func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        writes += 1
        throw UnexpectedWidgetFixtureError()
    }

    func invalidate(_ reason: ProjectionInvalidation) async throws {
        writes += 1
        throw UnexpectedWidgetFixtureError()
    }
}

private actor PublicationGate {
    private var arrival: CheckedContinuation<Bool, Never>?
    private var release: CheckedContinuation<Void, Never>?
    private var finished = false

    func pause() async {
        await withCheckedContinuation { continuation in
            release = continuation
            arrival?.resume(returning: true)
            arrival = nil
        }
    }

    func waitUntilPaused() async -> Bool {
        if release != nil { return true }
        if finished { return false }
        return await withCheckedContinuation { arrival = $0 }
    }

    func finish() {
        finished = true
        arrival?.resume(returning: false)
        arrival = nil
    }

    func resume() {
        release?.resume()
        release = nil
    }
}

private struct UnexpectedWidgetFixtureError: Error {}
