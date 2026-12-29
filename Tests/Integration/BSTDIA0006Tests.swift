@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTDIA0006Tests: XCTestCase {
    func testOwnerDirectoryPagesAreStableAcrossInputOrdersAndScopedParents() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let parent = UUID()
        let query = try f.query(parent: parent, maximum: 1)
        let children = try (1...3).map { try f.entry(for: query, name: "item-\($0)") }
        let ordered = children.sorted { $0.reference.id.uuidString < $1.reference.id.uuidString }
        let capability = try f.capability(for: query)
        let first = try await f.workflow(f.adapter(directory: { _, _ in children })).inspectFiles(query, capability: capability)
        XCTAssertEqual(first, Array(ordered.prefix(1)))
        let next = try f.query(parent: parent, cursor: first.first?.reference.id, maximum: 2)
        let second = try await f.workflow(f.adapter(directory: { _, _ in Array(children.reversed()) }))
            .inspectFiles(next, capability: capability)
        XCTAssertEqual(second, Array(ordered.dropFirst()))
        let last = try f.query(parent: parent, cursor: second.last?.reference.id)
        let empty = try await f.workflow(f.adapter(directory: { _, _ in children })).inspectFiles(last, capability: capability)
        XCTAssertTrue(empty.isEmpty)
    }

    func testWrongRootParentDuplicateAndUnknownCursorAreRejected() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let query = try f.query(parent: UUID())
        let child = try f.entry(for: query)
        let capability = try f.capability(for: query)
        let adapter = f.adapter(directory: { _, _ in [child] })
        let afterMissing = try f.query(parent: query.parentID, cursor: UUID())
        await expect(.staleGeneration) { _ = try await adapter.inspectFiles(afterMissing, capability: capability) }
        let otherParent = try f.query(parent: UUID())
        await expect(.staleGeneration) { _ = try await adapter.inspectFiles(otherParent, capability: capability) }
        let wrongRoot = try f.capability(for: query, root: UUID())
        await expect(.invalidInput) { _ = try await adapter.inspectFiles(query, capability: wrongRoot) }
        await expect(.integrityFailure) {
            _ = try await f.adapter(directory: { _, _ in [child, child] }).inspectFiles(query, capability: capability)
        }

        for path in ["..", ".", "a/b", "a\\b", "PRIVATE239\u{0}hidden"] {
            XCTAssertThrowsError(try SanitizedFileName(path)) { error in
                XCTAssertEqual((error as? Failure)?.code, .invalidInput)
                XCTAssertFalse(String(reflecting: error).contains("PRIVATE239"))
            }
        }
    }

    func testApprovedPreviewBorrowsExactOriginalFileAndRedactsRepresentations() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let query = try f.query()
        let bytes = Data("PRIVATE239-opaque-fixture-content".utf8)
        let file = try await f.stage(bytes, operation: f.storage.newOperation())
        let entry = try f.entry(for: query, name: "PRIVATE239-name", original: file)
        let approval = try f.read(file)
        let adapter = f.adapter(directory: { _, _ in [entry] }, release: { _, _ in approval })
        let preview = try await f.workflow(adapter).preview(entry, in: query, capability: f.capability(for: query))
        XCTAssertEqual(preview.bytes, bytes)
        XCTAssertEqual(preview.entry, entry)
        XCTAssertFalse(String(describing: preview).contains("PRIVATE239"))
        XCTAssertFalse(String(reflecting: preview).contains(file.id.uuidString))
    }

    func testUnreleasedFileAndDifferentRevisionCannotBeBorrowed() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let query = try f.query()
        let file = try await f.stage(Data("PRIVATE239-secret".utf8))
        let entry = try f.entry(for: query, name: "harmless.txt", original: file)
        let capability = try f.capability(for: query)
        let denied = f.workflow(f.adapter(directory: { _, _ in [entry] }))
        await expect(.userRejected) { _ = try await denied.preview(entry, in: query, capability: capability) }
        let other = try await f.stage(Data("PRIVATE239-secret".utf8))
        let approval = try f.read(other)
        let substituted = f.workflow(f.adapter(directory: { _, _ in [entry] }, release: { _, _ in approval }))
        await expect(.staleGeneration) { _ = try await substituted.preview(entry, in: query, capability: capability) }
    }

    func testProtectedReadRejectsSymlinkAndPreservesFixtureTarget() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let query = try f.query()
        let file = try await f.stage(Data("fixture".utf8))
        let stored = try XCTUnwrap(f.stagedURL(for: file))
        let outside = f.storage.root.appendingPathComponent("outside-fixture")
        let bytes = Data("PRIVATE239-held".utf8)
        try bytes.write(to: outside)
        try FileManager.default.removeItem(at: stored)
        try FileManager.default.createSymbolicLink(at: stored, withDestinationURL: outside)
        let entry = try f.entry(for: query, original: file)
        let approval = try f.read(file)
        let adapter = f.adapter(directory: { _, _ in [entry] }, release: { _, _ in approval })
        await expect(.integrityFailure) {
            _ = try await f.workflow(adapter).preview(entry, in: query, capability: f.capability(for: query))
        }
        XCTAssertEqual(try Data(contentsOf: outside), bytes)
    }

    func testStaleConfigurationCancellationAndDeadlineDiscardDirectoryResults() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let query = try f.query()
        let cap = try f.capability(for: query)
        let changes = ExplorerObservation()
        let stale = f.workflow(f.adapter(directory: { _, _ in
            await changes.advance()
            return []
        }), current: { _ in
            .init(scope: f.scope, generations: .init(),
                  configurationRevision: .init(rawValue: await changes.revision))
        })
        await expect(.staleGeneration) { _ = try await stale.inspectFiles(query, capability: cap) }

        let cancel = f.workflow(f.adapter(directory: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        }))
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task { try await cancel.inspectFiles(query, capability: cap) }.value
        }
        let expired = try f.query(deadline: MonotonicDeadline(instant: f.storage.clock.now()))
        await expect(.deadlineExceeded) { _ = try await f.workflow(f.adapter()).inspectFiles(expired, capability: cap) }
    }

    func testSanitizedExportRetainsExactBytesAndHandsOffOnlyOnce() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open(version: f.schema.version)
        let repository = try f.repository(store)
        let export = try await f.prepare(repository)
        let saved = try await repository.read(export.key, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(saved?.value.content, .retainedExport(export.file))
        XCTAssertEqual(export.file.revision, 2, "A retained P19 archive must be promoted for restart safety.")
        let latest = try await repository.revision(scope: f.scope, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(latest, try export.expected.successor())
        XCTAssertNotEqual(export.file.id, export.lease.stagedOutputID)
        try await store.close()
        let reopened = try await f.storage.open(version: f.schema.version)
        let reloaded = try f.repository(reopened)
        let recovered = try await reloaded.read(export.key, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(recovered?.value.content, .retainedExport(export.file))
        let read = try f.read(export.file).read
        let actual = try await f.adapter().handoff(export.request, lease: export.lease, handoffID: export.lease.handoffID,
            read: read, repository: reloaded, revalidateDestination: { XCTAssertEqual($0.destination, .documentPicker) },
            deliver: { payload in
                XCTAssertEqual(Data(payload), export.bytes)
                let json = String(decoding: payload, as: UTF8.self)
                XCTAssertFalse(json.contains(f.operation.operationID.rawValue.uuidString))
                return f.receipt(for: export.lease, certainty: .confirmed)
            })
        XCTAssertEqual(actual.certainty, .confirmed)
        await expect(.staleGeneration) {
            _ = try await f.adapter().handoff(export.request, lease: export.lease, handoffID: export.lease.handoffID,
                read: read, repository: reloaded, revalidateDestination: { _ in }, deliver: { _ in
                    XCTFail("Spent export lease was reentered.")
                    return f.receipt(for: export.lease, certainty: .confirmed)
                })
        }
        try await reopened.close()
    }

    func testPrivateOrOversizedExportNeverCommitsAndWrongHandoffNeverCallsRecipient() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open(version: f.schema.version)
        let repo = try f.repository(store)
        let expected = try await repo.revision(scope: f.scope, generations: .init(), deadline: f.storage.deadline)
        let request = try f.export(revision: expected.value)
        let raw = try await f.retained(Data("PRIVATE239-not-the-allowed-projection".utf8), id: UUID())
        await expect(.integrityFailure) {
            _ = try await f.adapter().prepareExport(request, handoffID: raw.id, events: [f.event],
                file: raw, expected: expected, batchID: UUID(), write: f.write(), repository: repo, leases: f.leases)
        }
        let limited = try f.export(revision: expected.value, maximumBytes: 1)
        let bytes = try ConfinedExplorerAdapter.archiveBytes(events: [f.event], for: request)
        let stage = try await f.retained(bytes, id: UUID())
        await expect(.integrityFailure) {
            _ = try await f.adapter().prepareExport(limited, handoffID: stage.id, events: [f.event], file: stage,
                expected: expected, batchID: UUID(), write: f.write(), repository: repo, leases: f.leases)
        }
        let current = try await repo.revision(scope: f.scope, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(current, expected)
        let result = try await f.prepare(repo)
        await expect(.invalidInput) {
            _ = try await f.adapter().handoff(result.request, lease: result.lease, handoffID: UUID(),
                read: f.read(result.file).read, repository: repo, revalidateDestination: { _ in },
                deliver: { _ in throw CocoaError(.fileWriteUnknown) })
        }
        try await store.close()
    }

    func testPartialAndUnknownHandoffsPreserveScopedRecoveryWithoutRetry() async throws {
        for certainty: EffectCertainty in [.partial, .unknown] {
            let f = try ExplorerFixture()
            defer { f.storage.cleanup() }
            let store = try await f.storage.open(version: f.schema.version)
            let repo = try f.repository(store)
            let export = try await f.prepare(repo)
            let read = try f.read(export.file).read
            if certainty == .partial {
                let result = try await f.adapter().handoff(export.request, lease: export.lease, handoffID: export.lease.handoffID,
                    read: read, repository: repo, revalidateDestination: { _ in },
                    deliver: { _ in f.receipt(for: export.lease, certainty: .partial) })
                XCTAssertEqual(result.certainty, .partial)
            } else {
                await expect(.unknownOutcome, certainty: .unknown) {
                    _ = try await f.adapter().handoff(export.request, lease: export.lease, handoffID: export.lease.handoffID,
                        read: read, repository: repo, revalidateDestination: { _ in },
                        deliver: { _ in throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: "PRIVATE239"]) })
                }
            }
            let retained = try await repo.read(export.key, generations: .init(), deadline: f.storage.deadline)
            XCTAssertEqual(retained?.value.content, .retainedExport(export.file))
            try await store.close()
        }
    }

    func testFailedStorageWriteDoesNotIssueExportOrMoveTheLastGoodRevision() async throws {
        let f = try ExplorerFixture()
        defer { f.storage.cleanup() }
        let store = try await f.storage.open(version: f.schema.version, fault: .saveFailedBeforeCommit)
        let repo = try f.repository(store)
        let original = try await repo.revision(scope: f.scope, generations: .init(), deadline: f.storage.deadline)
        await expect(.persistenceFailure) { _ = try await f.prepare(repo) }
        let unchanged = try await repo.revision(scope: f.scope, generations: .init(), deadline: f.storage.deadline)
        XCTAssertEqual(unchanged, original)
        try await store.close()
    }

    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            for value in [String(describing: failure), String(reflecting: failure)] {
                XCTAssertFalse(value.contains("PRIVATE239"), file: file, line: line)
            }
        } catch {
            XCTFail("Expected a typed failure.", file: file, line: line)
        }
    }
}

private struct ExplorerFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let files: ProtectedFileStore
    let schema: StoreSchema
    let operation: OperationIdentity
    let event: SanitizedEvent
    let leases: ProtectedFileExportLeaseRegistry
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    private let source = ExplorerFixtureSource()
    var scope: Scope { storage.scope }

    init() throws {
        storage = try ArtifactRepositoryFixture()
        schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.diagnosticsWriterSchemaVersion, minimumReadableVersion: 1)
        leases = ProtectedFileExportLeaseRegistry(clock: storage.clock)
        files = ProtectedFileStore(rootURL: storage.root.appendingPathComponent("explorer-files"),
            installationID: storage.installation, sourceAccess: source, exportLeases: leases, clock: storage.clock)
        operation = storage.newOperation()
        event = try SanitizedEvent(category: .storage, code: .init(rawValue: 4), correlation: operation, occurredAt: wall)
    }

    func context() throws -> FrozenContext {
        try .init(operationID: operation.operationID, scope: scope, configurationRevision: .init(rawValue: 1),
            generations: .init(), deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
    }

    func query(parent: UUID? = nil, cursor: UUID? = nil, maximum: Int = 100,
               deadline: MonotonicDeadline? = nil) throws -> ExplorerQuery {
        try .init(operation: operation, context: context(), owner: .diagnostics, rootID: storage.rootID,
            parentID: parent, cursor: cursor, maximumEntries: maximum, deadline: deadline ?? storage.deadline)
    }

    func capability(for query: ExplorerQuery, root: UUID? = nil) throws -> FileScope {
        try .init(rootID: root ?? query.rootID, owner: query.owner, operation: query.operation,
            scope: scope, generations: .init(), allowedActions: [.enumerate], deadline: storage.deadline)
    }

    func entry(for query: ExplorerQuery, name: String = "approved.txt", original: ProtectedFileReference? = nil)
        throws -> ExplorerEntry {
        let digest = try original?.digest ?? hash(Data([0]))
        let observed = try ProtectedFileReference(id: original?.id ?? UUID(), rootID: query.rootID, owner: query.owner,
            operation: query.operation, scope: scope, generations: .init(), digest: digest,
            byteCount: original?.byteCount ?? 1, revision: original?.revision ?? 1)
        return try ExplorerEntry(reference: observed, parentID: query.parentID,
            name: SanitizedFileName(name), kind: .file, for: query)
    }

    func adapter(directory: @escaping ConfinedExplorerAdapter.Directory = { _, _ in [] },
                 release: @escaping ConfinedExplorerAdapter.Release = { _, _ in nil }) -> ConfinedExplorerAdapter {
        .init(files: files, directory: directory, release: release, clock: storage.clock, wallClock: { wall })
    }

    func workflow(_ adapter: ConfinedExplorerAdapter, current: StorageExplorerAndExport.Current? = nil,
                  issue: @escaping StorageExplorerAndExport.Issue = { _, _ in throw CocoaError(.featureUnsupported) })
        -> StorageExplorerAndExport {
        .init(current: current ?? { _ in .init(scope: scope, generations: .init(), configurationRevision: .init(rawValue: 1)) },
            list: adapter.inspectFiles, read: adapter.preview,
            issue: issue, clock: storage.clock, wallClock: { wall })
    }

    func read(_ file: ProtectedFileReference) throws -> ConfinedExplorerAdapter.PreviewAdmission {
        .init(file: file, read: try .init(rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: storage.deadline))
    }

    func write(operation: OperationIdentity? = nil) throws -> FileScope {
        try .init(rootID: storage.rootID, owner: .diagnostics, operation: operation ?? self.operation, scope: scope,
            generations: .init(), allowedActions: [.write, .rename], deadline: storage.deadline)
    }

    func retained(_ bytes: Data, id: UUID) async throws -> ProtectedFileReference {
        let stage = try await stage(bytes, id: id)
        let promoted = try await files.files(.promote(stage, expectedRevision: stage.revision), authorization: write())
        guard case .promoted(let file) = promoted.outcome else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    func stage(_ bytes: Data, operation: OperationIdentity? = nil, id: UUID = UUID()) async throws -> ProtectedFileReference {
        let operation = operation ?? self.operation
        let digest = try hash(bytes)
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("fixtureDiagnostic")),
            byteCount: UInt64(bytes.count), storageReferenceID: id)
        source.put(id, bytes)
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: operation, scope: scope,
            generations: .init(), digest: digest, byteCount: UInt64(bytes.count), deadline: storage.deadline)
        let receipt = try await files.files(.stage(stage), authorization: write(operation: operation))
        guard case .staged(let file) = receipt.outcome else { throw CocoaError(.fileWriteUnknown) }
        return file
    }

    func stagedURL(for file: ProtectedFileReference) -> URL? {
        let root = storage.root.appendingPathComponent("explorer-files")
        guard let rows = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        return rows.compactMap { $0 as? URL }.first {
            $0.lastPathComponent == "data"
                && $0.deletingLastPathComponent().lastPathComponent == file.id.uuidString.lowercased() + ".candidate"
        }
    }

    func repository(_ store: PrivateStore) throws -> DiagnosticsRepository {
        let discovery = try ResourceRecoveryStore(store: store, schema: schema, clock: storage.clock, protectedFiles: files)
        return .init(installationID: storage.installation, schema: schema, store: store, files: files,
            generations: ConfigurationGenerationFenceCoordinator(initial: [scope: .init()], clock: storage.clock),
            discovery: discovery, clock: storage.clock, wallClock: { wall })
    }

    func export(revision: UInt64, maximumBytes: UInt64 = 1_024) throws -> DiagnosticExport {
        try .init(operation: operation, context: context(), revision: .init(rawValue: revision), categories: [.storage],
            maximumEntries: 10, maximumBytes: maximumBytes, protection: .init(owner: .diagnostics,
                purpose: .diagnosticsExport, recipientID: UUID(), destination: .documentPicker, format: .diagnosticsArchive,
                mode: .sanitized, explicitConsent: true, requiresPassphrase: false, passphrase: nil), deadline: storage.deadline)
    }

    func prepare(_ repository: DiagnosticsRepository) async throws
        -> (request: DiagnosticExport, lease: ExportLease, file: ProtectedFileReference,
            key: DiagnosticRecordKey, bytes: Data, expected: StoreRevision) {
        let expected = try await repository.revision(scope: scope, generations: .init(), deadline: storage.deadline)
        let request = try export(revision: expected.value)
        let bytes = try ConfinedExplorerAdapter.archiveBytes(events: [event], for: request)
        let handoff = UUID()
        let file = try await retained(bytes, id: handoff)
        let batch = UUID()
        let adapter = adapter()
        let workflow = workflow(adapter, issue: { request, handoff in
            try await adapter.prepareExport(request, handoffID: handoff, events: [event], file: file,
                expected: expected, batchID: batch, write: write(), repository: repository, leases: leases)
        })
        let lease = try await workflow.export(request, handoffID: handoff)
        return (request, lease, file, .init(scope: scope, kind: .export, id: file.id), bytes, expected)
    }

    func receipt(for lease: ExportLease, certainty: EffectCertainty) -> EffectReceipt {
        .init(operationID: operation.operationID, effectID: .init(lease.handoffID), scope: scope, generations: .init(),
              subjectIDs: [.operation(operation.operationID)], recordedAt: wall, certainty: certainty, evidence: .init(level: .independentlyObserved))
    }

    private func hash(_ bytes: Data) throws -> ByStoreDomain.SHA256Digest {
        try .init(bytes: Data(SHA256.hash(data: bytes)))
    }
}

private final class ExplorerFixtureSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UUID: Data] = [:]

    func put(_ id: UUID, _ data: Data) { lock.withLock { bytes[id] = data } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source,
              let data = lock.withLock({ bytes[artifact.storageReferenceID] }) else { throw CocoaError(.fileReadNoSuchFile) }
        try data.withUnsafeBytes(body)
    }
}

private actor ExplorerObservation {
    private(set) var revision: UInt64 = 1
    func advance() { revision += 1 }
}
