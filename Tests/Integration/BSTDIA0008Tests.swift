@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import CryptoKit
import Darwin
import Foundation
import SQLite3
import XCTest

@MainActor
final class BSTDIA0008Tests: XCTestCase {
    func testProtectedSnapshotIncludesCommittedWALAndExcludesPendingTransaction() async throws {
        let f = try await StoreSnapshotFixture.open()
        defer { f.close() }
        try f.execute("PRAGMA journal_mode=WAL")
        try f.execute("PRAGMA wal_autocheckpoint=0")
        try f.execute("CREATE TABLE diagnostics_fixture(value TEXT NOT NULL)")
        try f.execute("INSERT INTO diagnostics_fixture VALUES ('committed fixture')")
        try f.execute("BEGIN IMMEDIATE")
        try f.execute("INSERT INTO diagnostics_fixture VALUES ('uncommitted fixture')")
        let wal = URL(fileURLWithPath: f.source.path + "-wal")
        let shm = URL(fileURLWithPath: f.source.path + "-shm")
        try f.protectSidecars()
        let mainBefore = try Data(contentsOf: f.source)
        let walBefore = try Data(contentsOf: wal)
        XCTAssertGreaterThan(walBefore.count, 32)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shm.path))

        let sealed = try f.seal()
        XCTAssertNil(sealed.range(of: Data("committed fixture".utf8)))
        let cleartext = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: f.recipient.key,
                                        authenticating: f.associatedData)
        XCTAssertEqual(try f.readValues(in: cleartext), ["committed fixture"])
        expect(.invalidInput) { _ = try f.seal(maximum: UInt64(sealed.count - 1)) }
        XCTAssertEqual(try f.seal(maximum: UInt64(sealed.count)).count, sealed.count)
        XCTAssertEqual(try Data(contentsOf: f.source), mainBefore)
        XCTAssertEqual(try Data(contentsOf: wal), walBefore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shm.path))
    }

    func testSnapshotFailsClosedOnAnUnpairedSidecar() async throws {
        let f = try await StoreSnapshotFixture.open()
        defer { f.close() }
        try f.disconnect()
        let wal = URL(fileURLWithPath: f.source.path + "-wal")
        let shm = URL(fileURLWithPath: f.source.path + "-shm")
        if FileManager.default.fileExists(atPath: shm.path) {
            try FileManager.default.removeItem(at: shm)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shm.path))
        let marker = Data("synthetic inconsistent WAL".utf8)
        try marker.write(to: wal)
        try f.protectSidecars()
        let before = try Data(contentsOf: f.source)
        expect(.integrityFailure) { _ = try f.seal() }
        XCTAssertEqual(try Data(contentsOf: f.source), before)
        XCTAssertEqual(try Data(contentsOf: wal), marker)
    }

    func testRecipientScopeConsentLimitAndDeadlineAreEnforced() async throws {
        let f = try await StoreSnapshotFixture.open()
        defer { f.close() }
        expect(.userRejected) { _ = try f.seal(recipientID: UUID()) }
        expect(.userRejected) { _ = try f.seal(consent: false) }
        expect(.invalidInput) { _ = try f.seal(maximum: 1) }
        expect(.deadlineExceeded) { _ = try f.seal(deadline: .init(instant: f.clock.now())) }
        let foreign = try Scope(installationID: .init(UUID()))
        expect(.staleGeneration) { _ = try f.seal(scope: foreign) }
    }

    func testSanitizedDiagnosticExportAndEncryptedDatabaseImageAreSeparate() async throws {
        let f = try await StoreSnapshotFixture.open()
        defer { f.close() }
        let context = try FrozenContext(operationID: f.operation.operationID, scope: f.scope,
            configurationRevision: .init(rawValue: 1), generations: .init(),
            deadline: .init(instant: Date(timeIntervalSince1970: 1_900_000_000)), interactionPolicy: .foreground)
        expect(.invalidInput) {
            _ = try DiagnosticExport(operation: f.operation, context: context, revision: .init(rawValue: 1),
                categories: [.storage], maximumEntries: 1, maximumBytes: 4_096,
                protection: f.protection(), deadline: f.deadline)
        }
        let sanitized = ExportProtection(owner: .diagnostics, purpose: .diagnosticsExport,
            recipientID: f.recipient.id, destination: .documentPicker, format: .diagnosticsArchive, mode: .sanitized,
            explicitConsent: true, requiresPassphrase: false, passphrase: nil)
        XCTAssertNoThrow(try DiagnosticExport(operation: f.operation, context: context, revision: .init(rawValue: 1),
            categories: [.storage], maximumEntries: 1, maximumBytes: 4_096,
            protection: sanitized, deadline: f.deadline))
        let revision = try StoreRevision(schemaID: f.store.schemaID, schemaVersion: f.store.schema.version,
            scope: f.scope, generations: .init(), value: 0)
        let requested = try DatabaseMaintenanceRequest(revision: revision, operation: f.operation,
            context: context, deadline: f.deadline)
        expect(.invalidInput) { _ = try DatabaseImageExport(request: requested, protection: sanitized) }
        XCTAssertNoThrow(try DatabaseImageExport(request: requested, protection: f.protection()))
    }

    func testRecreationNeedsExactApprovalAndPreservesTheStoreAtExclusiveStartup() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let owner = f.owner(store)
        let original = try await f.request(store)
        let review = try await owner.reviewRecreation(original)
        await expectFailure(.userRejected) {
            try await owner.authorizeRecreation(review, answer: f.answer(review, choice: .reject))
        }
        try await owner.authorizeRecreation(review, answer: f.answer(review))
        await expectFailure(.staleGeneration) {
            try await owner.authorizeRecreation(review, answer: f.answer(review))
        }

        let before = try f.attempt()
        XCTAssertEqual(before.phase, .candidateValidated)
        XCTAssertEqual(before.recreation?.revision, original.revision.value)
        XCTAssertEqual(before.snapshotDigest, review.imageDigest.hex)
        try await store.close()
        let reopened = try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock)
        let readiness = try await reopened.store.open(reopened.schema)
        XCTAssertNotNil(readiness.revision)
        XCTAssertEqual(reopened.installationID, f.storage.installation)
        let rebuilt = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        XCTAssertEqual(rebuilt, original.revision)
        XCTAssertEqual(try f.attempt().phase, .completed)
        XCTAssertEqual(try Data(contentsOf: f.sentinel), f.retainedData)
        try await reopened.store.close()

        let again = try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock)
        XCTAssertEqual(try f.attempt().phase, .completed)
        let next = try await again.store.open(again.schema)
        XCTAssertNotNil(next.revision)
        let alreadyConsumed = try await f.request(again.store)
        await expectFailure(.unavailable) {
            _ = try await f.owner(again.store).reviewRecreation(alreadyConsumed)
        }
        try await again.store.close()
    }

    func testChangingTheStoreAfterApprovalLeavesTheNewerRevisionAuthoritative() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let owner = f.owner(store)
        let original = try await f.request(store)
        let review = try await owner.reviewRecreation(original)
        try await owner.authorizeRecreation(review, answer: f.answer(review))
        try await f.saveFlag(false, to: store)
        let newer = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertGreaterThan(newer.value, original.revision.value)
        try await store.close()

        let reopened = try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock)
        XCTAssertEqual(try f.attempt().phase, .promotionFailed)
        let readiness = try await reopened.store.open(reopened.schema)
        XCTAssertNotNil(readiness.revision)
        let observed = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        XCTAssertEqual(observed, newer)
        XCTAssertEqual(try Data(contentsOf: f.sentinel), f.retainedData)
        try await reopened.store.close()
    }

    func testCancelledReviewLeavesTheCommittedRequestAndNoRecoveryIntent() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let owner = f.owner(store)
        let request = try await f.request(store)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await owner.reviewRecreation(request)
        }
        await expectFailure(.cancelled) { _ = try await cancelled.value }
        let observed = try await store.recoveryStoreRevision(schema: f.schema)
        XCTAssertEqual(observed, request.revision)
        let directory = f.storage.root.appendingPathComponent(StoreMigrator.snapshotDirectoryName)
            .appendingPathComponent("DatabaseRecreation")
        XCTAssertNil(try StoreMigrator.readAttempt(under: directory))
        try await store.close()
    }

    func testDecisionExpiringDuringVerificationNeverArmsRecreation() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let request = try await f.request(store)
        let review = try await f.owner(store).reviewRecreation(request)
        let finishingClock = RecreationReviewExpiryClock(deadline: request.deadline.instant)
        let owner = f.owner(store, clock: finishingClock)
        await expectFailure(.deadlineExceeded) {
            try await owner.authorizeRecreation(review, answer: f.answer(review))
        }
        XCTAssertEqual(try f.attempt().phase, .snapshotPrepared)
        try await store.close()
    }

    func testInterruptedRecreationPreservesLastGoodAndDoesNotSubmitAgain() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let owner = f.owner(store)
        let original = try await f.request(store)
        let review = try await owner.reviewRecreation(original)
        try await owner.authorizeRecreation(review, answer: f.answer(review))
        try await store.close()

        XCTAssertThrowsError(try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock,
            recreationFaults: .init(point: .beforePromotion)))
        let writeAhead = try f.attempt()
        XCTAssertEqual(writeAhead.phase, .promotionPending)
        let reopened = try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock,
            recreationFaults: .init(point: .beforePromotion))
        let reconciled: StoreMigrationPhase = writeAhead.sourceStoreDigest == writeAhead.snapshotDigest
            ? .promotionOutcomeUnknown : .promotionFailed
        XCTAssertEqual(try f.attempt().phase, reconciled)
        let readiness = try await reopened.store.open(reopened.schema)
        XCTAssertNotNil(readiness.revision)
        let observed = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        XCTAssertEqual(observed, original.revision)
        XCTAssertEqual(try Data(contentsOf: f.sentinel), f.retainedData)
        try await f.saveFlag(false, to: reopened.store)
        let laterRevision = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        try await reopened.store.close()
        let again = try PrivateStore.applicationStartup(rootURL: f.storage.root, clock: f.storage.clock,
            recreationFaults: .init(point: .beforePromotion))
        let next = try await again.store.open(again.schema)
        XCTAssertNotNil(next.revision)
        let laterReadback = try await again.store.recoveryStoreRevision(schema: again.schema)
        XCTAssertEqual(laterReadback, laterRevision)
        XCTAssertEqual(try f.attempt().phase, reconciled)
        try await again.store.close()
    }

    func testDatabaseImageUsesOneExactEncryptedLeaseAndRechecksTheRevisionBeforeHandoff() async throws {
        let f = try DatabaseMaintenanceFixture()
        defer { f.storage.cleanup() }
        let store = try await f.openWithRecreationRequest()
        let probe = DatabaseImageDeliveryProbe()
        let owner = f.owner(store, deliver: probe.record)
        let base = try await f.request(store)
        let request = try DatabaseImageExport(request: base, protection: f.protection)
        let destinationID = UUID()
        let lease = try await owner.exportImage(request, handoffID: destinationID)
        XCTAssertEqual(lease.handoffID, destinationID)
        XCTAssertEqual(lease.purpose, .databaseImageExport)
        XCTAssertEqual(lease.mode, .encrypted)
        XCTAssertEqual(probe.bytes, nil)
        let cleanup = try await owner.handoffImage(lease)
        XCTAssertNil(cleanup)
        let bytes = try XCTUnwrap(probe.bytes)
        let aad = Data(("byStore:private-store:v1:" + f.storage.installation.rawValue.uuidString
            + ":" + base.operation.operationID.rawValue.uuidString + ":" + base.operation.attemptID.rawValue.uuidString
            + ":" + f.recipientID.uuidString + ":" + f.protection.destination.rawValue).utf8)
        let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: f.key, authenticating: aad)
        let header = Data("SQLite format 3\0".utf8)
        XCTAssertEqual(clear.prefix(header.count), header)
        XCTAssertFalse(bytes.starts(with: header))
        await expectFailure(.staleGeneration) { _ = try await owner.handoffImage(lease) }
        await expectFailure(.unavailable) { _ = try await owner.exportImage(request, handoffID: UUID()) }

        let current = try await f.request(store)
        let pending = try await owner.exportImage(.init(request: current, protection: f.protection), handoffID: UUID())
        try await f.saveFlag(false, to: store)
        await expectFailure(.staleGeneration) { _ = try await owner.handoffImage(pending) }
        XCTAssertEqual(probe.bytes, bytes)
        try await owner.cancelImage(pending)
        try await store.close()
    }

    private func expectFailure(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected typed \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
        } catch {
            XCTFail("Expected typed Failure", file: file, line: line)
        }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () throws -> Void) {
        do {
            try body()
            XCTFail("Expected typed \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("bystore"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("database-fixture"), file: file, line: line)
        } catch {
            XCTFail("Expected a typed failure.", file: file, line: line)
        }
    }
}

private struct DatabaseMaintenanceFixture {
    let storage: ArtifactRepositoryFixture
    let schema: StoreSchema
    let sentinel: URL
    let retainedData = Data("protected owner fixture".utf8)
    let recipientID = UUID()
    let key = SymmetricKey(data: Data(repeating: 0x43, count: 32))
    var protection: ExportProtection {
        .init(owner: .diagnostics, purpose: .databaseImageExport, recipientID: recipientID,
              destination: .documentPicker, format: .databaseImage, mode: .encrypted,
              explicitConsent: true, requiresPassphrase: false, passphrase: nil)
    }

    init() throws {
        storage = try ArtifactRepositoryFixture()
        schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.configurationWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        sentinel = storage.root.appendingPathComponent("owner-fixture")
        try retainedData.write(to: sentinel)
    }

    func openWithRecreationRequest() async throws -> PrivateStore {
        let store = try await storage.open(version: schema.version)
        try await saveFlag(true, to: store)
        return store
    }

    func saveFlag(_ value: Bool, to store: PrivateStore) async throws {
        let read = try await store.readHistorical(owner: .persistenceSecurity, key: .m17DatabaseMaintenance(storage.installation),
            scope: storage.scope, generations: .init())
        var previous: M17DatabaseMaintenanceState?
        if case .m17DatabaseMaintenance(let saved)? = try read?.valueForCurrentWork() { previous = saved }
        let revision = try await storage.revision(store)
        let operation = storage.newOperation()
        let plan = try M17Settings.makeMutationPlan(recreateDatabaseOnNextStart: value, replacing: previous,
            expectedRevision: revision, schema: schema, operation: operation, planID: operation.attemptID.rawValue,
            deadline: storage.deadline)
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: revision)
    }

    func request(_ store: PrivateStore) async throws -> DatabaseMaintenanceRequest {
        let revision = try await store.recoveryStoreRevision(schema: schema)
        let operation = storage.newOperation()
        let context = try FrozenContext(operationID: operation.operationID, scope: storage.scope,
            configurationRevision: .init(rawValue: 1), generations: .init(),
            deadline: .init(instant: Date().addingTimeInterval(600)), interactionPolicy: .foreground)
        return try DatabaseMaintenanceRequest(revision: revision, operation: operation, context: context,
                                              deadline: storage.deadline)
    }

    func owner(_ store: PrivateStore, clock: (any MonotonicClock)? = nil,
               deliver: @escaping @Sendable (Data, ExportLease) throws -> Void = { _, _ in })
        -> DatabaseMaintenanceRepository {
        DatabaseMaintenanceRepository(store: store, files: storage.files, scope: storage.scope,
            rootID: storage.rootID, recipientID: recipientID, destination: .documentPicker, key: key,
            clock: clock ?? storage.clock, deliver: deliver)
    }

    func answer(_ review: DatabaseRecreationReview, choice: DecisionChoice = .approve) -> DecisionAnswer {
        .init(requestID: review.decision.id, operationID: review.decision.operationID,
              attemptID: review.decision.attemptID, generations: review.decision.generations, choice: choice)
    }

    func attempt() throws -> StoreMigrationAttempt {
        try XCTUnwrap(StoreMigrator.readAttempt(under: storage.root
            .appendingPathComponent(StoreMigrator.snapshotDirectoryName)
            .appendingPathComponent("DatabaseRecreation")))
    }
}

private final class RecreationReviewExpiryClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: MonotonicInstant
    private var observed = false

    init(deadline: MonotonicInstant) { self.deadline = deadline }

    func now() -> MonotonicInstant {
        lock.withLock {
            defer { observed = true }
            return observed ? deadline : .init(uptimeNanoseconds: 10)
        }
    }
}

private final class DatabaseImageDeliveryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: Data?
    var bytes: Data? { lock.withLock { recorded } }
    func record(_ bytes: Data, _ lease: ExportLease) {
        lock.withLock { recorded = bytes }
    }
}

@MainActor
private final class StoreSnapshotFixture {
    let store: ArtifactRepositoryFixture
    let authority: StoreMigrationAuthority
    let operation: OperationIdentity
    let recipient: StoreSnapshotExporter.Recipient
    private var connection: OpaquePointer?

    var scope: Scope { store.scope }
    var clock: ArtifactRepositoryClock { store.clock }
    var deadline: MonotonicDeadline { store.deadline }
    var source: URL { store.root.appendingPathComponent(StoreMigrator.storeFileName) }

    var associatedData: Data {
        Data(("byStore:private-store:v1:" + scope.installationID.rawValue.uuidString
            + ":" + operation.operationID.rawValue.uuidString + ":" + operation.attemptID.rawValue.uuidString
            + ":" + recipient.id.uuidString + ":" + recipient.destination.rawValue).utf8)
    }

    static func open() async throws -> StoreSnapshotFixture {
        let storage = try ArtifactRepositoryFixture()
        do {
            let opened = try await storage.open()
            try await opened.close()
            let authority = try StoreMigrator.acquireExclusiveAuthority(in: storage.root)
            let fixture = StoreSnapshotFixture(storage, authority: authority)
            var connection: OpaquePointer?
            guard sqlite3_open_v2(fixture.source.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  let connection else {
                if let connection { sqlite3_close_v2(connection) }
                throw CocoaError(.fileReadCorruptFile)
            }
            fixture.connection = connection
            return fixture
        } catch {
            storage.cleanup()
            throw error
        }
    }

    private init(_ store: ArtifactRepositoryFixture, authority: StoreMigrationAuthority) {
        self.store = store
        self.authority = authority
        operation = store.newOperation()
        recipient = .init(id: UUID(), scope: store.scope, destination: .documentPicker,
                          key: SymmetricKey(data: Data(repeating: 0x37, count: 32)))
    }

    func close() {
        try? disconnect()
        authority.close()
        store.cleanup()
    }

    func disconnect() throws {
        guard let connection else { return }
        sqlite3_exec(connection, "ROLLBACK", nil, nil, nil)
        guard sqlite3_close_v2(connection) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        self.connection = nil
    }

    func execute(_ sql: String) throws {
        guard let connection, sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func protectSidecars() throws {
        for suffix in ["-wal", "-shm"] {
            let path = source.path + suffix
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }

    func protection(recipientID: UUID? = nil, consent: Bool = true) -> ExportProtection {
        .init(owner: .diagnostics, purpose: .databaseImageExport, recipientID: recipientID ?? recipient.id,
              destination: recipient.destination, format: .databaseImage, mode: .encrypted,
              explicitConsent: consent, requiresPassphrase: false, passphrase: nil)
    }

    func seal(recipientID: UUID? = nil, consent: Bool = true, maximum: UInt64 = 25 * 1_024 * 1_024,
              deadline: MonotonicDeadline? = nil, scope: Scope? = nil) throws -> Data {
        let scope = scope ?? self.scope
        let admitted = StoreSnapshotExporter.Recipient(id: recipient.id, scope: scope,
            destination: recipient.destination, key: recipient.key)
        return try StoreSnapshotExporter(authority: authority, clock: clock).seal(operation: operation, scope: scope,
            protection: protection(recipientID: recipientID, consent: consent), recipient: admitted,
            deadline: deadline ?? self.deadline, maximumBytes: maximum)
    }

    func readValues(in data: Data) throws -> [String] {
        try data.withUnsafeBytes { bytes in
            var readback: OpaquePointer?
            guard sqlite3_open_v2(":memory:", &readback, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                  let readback else {
                if let readback { sqlite3_close_v2(readback) }
                throw CocoaError(.fileReadCorruptFile)
            }
            defer { sqlite3_close_v2(readback) }
            let address = UnsafeMutablePointer(mutating: bytes.bindMemory(to: UInt8.self).baseAddress)
            guard sqlite3_deserialize(readback, "main", address, Int64(bytes.count), Int64(bytes.count),
                                     UInt32(SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(readback, "SELECT value FROM diagnostics_fixture ORDER BY rowid", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw CocoaError(.fileReadCorruptFile) }
            defer { sqlite3_finalize(statement) }
            var values: [String] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return values
                case SQLITE_ROW:
                    guard let text = sqlite3_column_text(statement, 0) else { throw CocoaError(.fileReadCorruptFile) }
                    values.append(String(cString: text))
                default: throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
    }
}
