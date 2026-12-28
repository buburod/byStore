@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTBAK0013Tests: XCTestCase {
    func testFirstPromotionAndReplacementBothReadBackAfterReopening() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        var store = try await f.open()
        let original = try await f.app.artifact(34, store: store, schema: f.schema)
        let first = try await f.candidate(original: original)
        let owner = try f.owner(store)
        let firstReceipt = try await f.workflow(first, owner: owner).promote()
        XCTAssertEqual(firstReceipt.resultingRevision?.value, 1)
        let second = try await f.candidate(original: original, prior: first.manifest)
        let secondReceipt = try await f.workflow(second, owner: owner).promote()
        XCTAssertEqual(secondReceipt.resultingRevision?.value, 2)
        try await store.close()

        store = try await f.open()
        let reopened = try f.owner(store)
        let verifiedOriginal = try await f.read(first, owner: reopened)
        let replacement = try await f.read(second, owner: reopened)
        XCTAssertEqual(verifiedOriginal, .verified(first.record))
        XCTAssertEqual(replacement, .verified(second.record))
        try await store.close()
    }

    func testDiskFullAndMidTransactionRollbackPreservePriorVerifiedGeneration() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let original = try await f.app.artifact(34, store: store, schema: f.schema)
        let first = try await f.candidate(original: original)
        _ = try await f.workflow(first, owner: owner).promote()
        for fault in [PrivateStoreFault.diskFullBeforeSave, .failAfterFirstMutation] {
            let second = try await f.candidate(original: original, prior: first.manifest)
            let workflow = try await f.workflow(second, owner: owner)
            let before = try await store.recoveryStoreRevision(schema: f.schema)
            await store.armFaultForTesting(fault)
            await expect(.persistenceFailure, candidate: second) { _ = try await workflow.promote() }
            let prior = try await f.read(first, owner: owner)
            let missing = try await f.read(second, owner: owner)
            let after = try await store.recoveryStoreRevision(schema: f.schema)
            XCTAssertEqual(prior, .verified(first.record))
            XCTAssertNil(missing)
            XCTAssertEqual(after, before)
            let manifestFile = try XCTUnwrap(second.record.resources.first { $0.key.id == second.manifest.manifestReceipt.storageReferenceID })
            guard case .file(let held) = manifestFile.reference else { return XCTFail("Missing staged manifest") }
            let scope = try FileScope(rootID: held.rootID, owner: .backup, operation: held.operation, scope: held.scope,
                generations: held.generations, allowedActions: [.read], deadline: f.app.deadline)
            let read = try await f.files.files(.read(held, leaseDeadline: f.app.deadline), authorization: scope)
            guard case .readLease = read.outcome else { return XCTFail("Prepared recovery evidence was lost") }
        }
        try await store.close()
    }

    func testLostAcknowledgementReconcilesOriginalBatchWithoutRedispatch() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        var store = try await f.open()
        let original = try await f.app.artifact(34, store: store, schema: f.schema)
        let owner = try f.owner(store)
        let first = try await f.candidate(original: original)
        _ = try await f.workflow(first, owner: owner).promote()
        let second = try await f.candidate(original: original, prior: first.manifest)
        let expected = try await owner.revision(scope: second.plan.scope, generations: second.plan.generations, deadline: f.app.deadline)
        let batch = UUID()
        let pending = try await f.workflow(second, owner: owner, expected: expected, batch: batch)
        await store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome, candidate: second) { _ = try await pending.promote() }
        await expect(.staleGeneration, candidate: second) { _ = try await pending.promote() }
        try await store.close()

        store = try await f.open()
        let reopened = try f.owner(store)
        let recovered = try await f.workflow(second, owner: reopened, expected: expected, batch: batch)
        let receipt = try await recovered.reconcile(until: f.app.deadline)
        XCTAssertEqual(receipt?.batchID, batch)
        XCTAssertEqual(receipt?.disposition, .committed)
        let prior = try await f.read(first, owner: reopened)
        XCTAssertEqual(prior, .verified(first.record))
        try await store.close()
    }

    func testMissingReceiptDuringRecoveryDoesNotReopenSubmission() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let candidate = try await f.candidate(original: f.app.artifact(34, store: store, schema: f.schema))
        let batch = UUID()
        let expected = try await owner.revision(scope: candidate.plan.scope,
            generations: candidate.plan.generations, deadline: f.app.deadline)
        let initial = try await f.workflow(candidate, owner: owner, expected: expected, batch: batch)
        await store.armFaultForTesting(.unknownBeforeSave)
        await expect(.unknownOutcome, candidate: candidate) { _ = try await initial.promote() }

        let recovered = try await f.workflow(candidate, owner: owner, expected: expected, batch: batch)
        let unresolved = try await recovered.reconcile(until: f.app.deadline)
        XCTAssertNil(unresolved)
        await expect(.staleGeneration, candidate: candidate) { _ = try await recovered.promote() }
        let absent = try await f.read(candidate, owner: owner)
        XCTAssertNil(absent)
        try await store.close()
    }

    func testStalePriorCannotAuthorizePublication() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.open()
        let original = try await f.app.artifact(34, store: store, schema: f.schema)
        let owner = try f.owner(store)
        let neverPublished = try await f.candidate(original: original)
        let replacement = try await f.candidate(original: original, prior: neverPublished.manifest)
        let workflow = try await f.workflow(replacement, owner: owner)
        await expect(.staleGeneration, candidate: replacement) { _ = try await workflow.promote() }
        let absent = try await f.read(replacement, owner: owner)
        XCTAssertNil(absent)
        try await store.close()
    }

    func testCancellationBeforeCommitAndForeignRevisionDoNotWrite() async throws {
        let f = try TemporaryBackupFixture()
        defer { f.app.persistence.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let candidate = try await f.candidate(original: f.app.artifact(34, store: store, schema: f.schema))
        let workflow = try await f.workflow(candidate, owner: owner)
        let cancelled = await Task { () -> Failure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try await workflow.promote(); return nil }
            catch { return error as? Failure }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
        let wrong = try StoreRevision(schemaID: f.schema.id, schemaVersion: f.schema.version, scope: candidate.plan.scope,
                                      generations: .init(account: .init(rawValue: 9)), value: 0)
        let incompatible = try await f.workflow(candidate, owner: owner, expected: wrong)
        await expect(.staleGeneration, candidate: candidate) { _ = try await incompatible.promote() }
        let read = try await f.read(candidate, owner: owner)
        XCTAssertNil(read)
        try await store.close()
    }

    private func expect(_ code: FailureCode, candidate: TemporaryBackupFixture.Candidate,
                        file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a scoped backup publication failure", file: file, line: line)
        } catch {
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, code, file: file, line: line)
            XCTAssertEqual(failure?.operationID, candidate.plan.operation.operationID, file: file, line: line)
            XCTAssertEqual(failure?.scope, candidate.plan.scope, file: file, line: line)
            XCTAssertFalse(String(reflecting: error).contains("private-sentinel"), file: file, line: line)
        }
    }
}

private struct TemporaryBackupFixture: Sendable {
    struct Candidate: Sendable {
        let plan: BackupPlan
        let manifest: BackupManifest
        let record: BackupOwnerRecord
    }

    let app: InstalledRepositoryFixture
    let schema: StoreSchema
    let source = TemporaryManifestSource()
    let files: ProtectedFileStore
    let root = UUID()

    init() throws {
        let app = try InstalledRepositoryFixture()
        self.app = app
        schema = try StoreSchema(id: app.persistence.schemaID, version: PrivateStore.backupsWriterSchemaVersion, minimumReadableVersion: 1)
        files = ProtectedFileStore(rootURL: app.persistence.root.appendingPathComponent("files"),
                                   installationID: app.persistence.installation, sourceAccess: source, clock: app.clock)
    }

    func open() async throws -> PrivateStore { try await app.open(version: schema.version) }

    func owner(_ store: PrivateStore) throws -> BackupsRepository {
        try BackupsRepository(store: store, schema: schema, installationID: app.persistence.installation,
                             generations: app.fence, files: files, clock: app.clock)
    }

    func candidate(original: InstalledArtifactHold, prior: BackupManifest? = nil) async throws -> Candidate {
        let operation = app.persistence.newOperation()
        let appRecord = try app.record(1, hold: original)
        let artifact = try ArtifactRef(id: original.artifactID, byteCount: original.file.byteCount,
                                       manifestID: original.manifestID, storageReferenceID: original.file.id)
        let helper = try BackupHelperIdentity(effectiveBundleID: .init("example.temporary.helper"), version: "1.0", artifact: artifact)
        let intent = try BackupRequest(kind: .manual, target: appRecord, originalPayload: artifact, helper: helper,
                                       roots: [.documents, .library])
        let selection = try SelectionContext(scope: app.scope, selectedApplications: [.installed(id: app.installedID, key: app.key,
            revision: appRecord.revision)], configurationRevision: .init(rawValue: 1), generations: app.generations,
            interactionPolicy: .foreground, deadline: app.deadline)
        let plan = try BackupPlan(request: intent, selection: selection, operation: operation,
            planVersion: .init(revision: 1, digest: app.digest(6)), reservedBackupRecordID: .init(UUID()),
            helperNonce: UUID(), expectedTransferRootID: UUID(), lastGoodBackup: prior, issuedAt: app.clock.now())
        let raw = Data("private-sentinel-\(plan.reservedBackupRecordID.rawValue)".utf8)
        let hash = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: raw)))
        let stagedID = UUID()
        let reference = try BackupContentReference(id: stagedID, byteCount: UInt64(raw.count), digest: hash)
        source.set(stagedID, data: raw)
        let authorization = try FileScope(rootID: root, owner: .backup, operation: operation, scope: app.scope,
            generations: app.generations, allowedActions: [.write, .rename], deadline: app.deadline)
        let prepared = try await files.files(.stage(.init(id: stagedID, source: .backup(reference), operation: operation,
            scope: app.scope, generations: app.generations, digest: hash, byteCount: reference.byteCount,
            deadline: app.deadline)), authorization: authorization)
        guard case .staged(let file) = prepared.outcome else { throw CocoaError(.fileWriteUnknown) }
        let final = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
        guard case .promoted(let file) = final.outcome else { throw CocoaError(.fileWriteUnknown) }
        let manifestReceipt = try ArtifactRef(id: .init(digest: .init(digest: hash), kind: .init("backup-manifest")),
                                              byteCount: file.byteCount, storageReferenceID: file.id)
        let response = HelperResponse(callbackID: UUID(), operation: operation, helperNonce: plan.helperNonce,
            backupID: .init(recordID: plan.reservedBackupRecordID, manifestDigest: .init(digest: hash)), scope: app.scope,
            generations: app.generations, manifestReceipt: manifestReceipt)
        let manifest = try BackupManifest(plan: plan, receipt: plan.accept(response, at: app.clock.now()),
            capturedAt: app.date, operatingSystemVersion: "18.0", profileMappingRevision: 1, groupMappingRevision: 1,
            capturedRoots: intent.roots, entries: [], completeness: .complete,
            integrityEvidence: .init(level: .cryptographicallyVerified, expectedDigest: hash, actualDigest: hash))
        let partition = try RecoveryPartition(family: .backupState, scope: app.scope, storage: .files(rootID: root))
        let record = try BackupOwnerRecord(subject: .backup(manifest), scope: app.scope, generations: app.generations,
            origin: operation, lastMutation: operation, revision: 1, state: .committed,
            resources: [.init(partition: partition, reference: .file(file)),
                        .init(partition: app.partition(), reference: .file(original.file))])
        return Candidate(plan: plan, manifest: manifest, record: record)
    }

    func read(_ candidate: Candidate, owner: BackupsRepository) async throws -> BackupsRepository.Record? {
        try await owner.record(candidate.record.key, scope: app.scope, generations: app.generations, deadline: app.deadline)
    }

    func workflow(_ candidate: Candidate, owner: BackupsRepository, expected: StoreRevision? = nil, batch: UUID = UUID())
        async throws -> BackupTemporaryPromotion {
        let boundary: StoreRevision
        if let expected { boundary = expected }
        else { boundary = try await owner.revision(scope: app.scope, generations: app.generations, deadline: app.deadline) }
        return BackupTemporaryPromotion(plan: candidate.plan, candidate: candidate.record, expected: boundary, batchID: batch,
            clock: app.clock, revalidate: { scope, generations in
                let current = try await app.fence.currentGenerations(for: scope)
                guard current == generations else { throw CocoaError(.validationMissingMandatoryProperty) }
            }, readBackup: { id, deadline in
                guard case .verified(let record)? = try await owner.record(.backup(id), scope: app.scope,
                    generations: app.generations, deadline: deadline) else { return nil }
                return record
            }, publish: { record, expected, batch, deadline in
                try await owner.publish(record, expected: expected, batchID: batch, deadline: deadline)
            }, reconcile: { record, expected, batch, deadline in
                try await owner.reconcile(record, expected: expected, batchID: batch, deadline: deadline)
            })
    }
}

private final class TemporaryManifestSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [UUID: Data] = [:]

    func set(_ id: UUID, data: Data) { lock.withLock { files[id] = data } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
        using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .backup(let ref) = source, authorization.owner == .backup,
              let bytes = lock.withLock({ files[ref.id] }) else { throw CocoaError(.fileReadNoSuchFile) }
        try bytes.withUnsafeBytes(body)
    }
}
