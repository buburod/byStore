@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import CryptoKit
import Foundation
import XCTest

@MainActor
final class BSTDIA0001Tests: XCTestCase {
    func testEventCreateUpdateTombstoneAndRemoveWithExactCAS() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let repo = try f.owner(store)
        let first = try await f.insert(repo)
        let firstRevision = try XCTUnwrap(first.resultingRevision)
        let old = try await repo.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(old?.value.content, .event(f.event))
        let replacement = try f.event(code: 2)
        let update = try await f.write(.update(f.id, replacement, expectedRecordRevision: firstRevision.value),
            repo: repo, expected: firstRevision)
        let updateRevision = try XCTUnwrap(update.resultingRevision)
        await expect(.staleGeneration) {
            _ = try await f.write(.tombstone(f.id, expectedRecordRevision: firstRevision.value),
                repo: repo, expected: updateRevision)
        }
        let current = try await repo.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(current?.value.content, .event(replacement))
        await expect(.userRejected) {
            _ = try await f.write(.remove(f.id, expectedRecordRevision: updateRevision.value),
                repo: repo, expected: updateRevision)
        }
        let tombstone = try await f.write(.tombstone(f.id, expectedRecordRevision: updateRevision.value),
            repo: repo, expected: updateRevision)
        let tombstoneRevision = try XCTUnwrap(tombstone.resultingRevision)
        let retained = try await repo.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(retained?.value.content, .event(nil))
        await expect(.conflictingIdentity) { _ = try await f.insert(repo) }
        _ = try await f.write(.remove(f.id, expectedRecordRevision: tombstoneRevision.value), repo: repo, expected: tombstoneRevision)
        let removed = try await repo.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertNil(removed)
        try await store.close()
    }

    func testSameIdentifierInDifferentScopesDoesNotMerge() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let second = try Scope(installationID: f.storage.installation, accountID: .init(UUID()))
        let generations = ContextGenerations(account: .init(rawValue: 1))
        let store = try await f.open()
        let repo = try f.owner(store, other: [second: generations])
        _ = try await f.insert(repo)
        let revision = try await repo.revision(scope: second, generations: generations, deadline: f.deadline)
        let event = try f.event(code: 3)
        _ = try await f.write(.create(f.id, event), repo: repo, expected: revision)
        let scopedKey = DiagnosticRecordKey(scope: second, kind: .event, id: f.id.rawValue)
        let original = try await repo.read(f.key, generations: .init(), deadline: f.deadline)
        let scoped = try await repo.read(scopedKey, generations: generations, deadline: f.deadline)
        XCTAssertEqual(original?.value.content, .event(f.event))
        XCTAssertEqual(scoped?.value.content, .event(event))
        await expect(.staleGeneration) {
            _ = try await repo.read(scopedKey, generations: .init(account: .init(rawValue: 2)), deadline: f.deadline)
        }
    }

    func testExactReplayReconcilesUnknownSaveAfterOpeningAgain() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open(fault: .unknownAfterSave)
        let repo = try f.owner(store)
        let expected = try await repo.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        let batchID = UUID()
        let uncertain = try await f.write(.create(f.id, f.event), repo: repo, expected: expected, batchID: batchID)
        XCTAssertEqual(uncertain.certainty, .unknown)
        try await store.close()

        let reopened = try await f.open()
        let owner = try f.owner(reopened)
        let recovered = try await f.write(.create(f.id, f.event), repo: owner, expected: expected, batchID: batchID)
        XCTAssertEqual(recovered.resultingRevision?.value, expected.value + 1)
        let read = try await owner.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(read?.value.content, .event(f.event))
        XCTAssertEqual(read?.revision, recovered.resultingRevision?.value)
        try await reopened.close()
    }

    func testConcurrentCASOnlyAdmitsOneWriterAndEditsCannotChangeCorrelation() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let first = try f.owner(store)
        let other = try f.owner(store)
        let rev = try await first.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        let left = f.event
        let right = try f.event(code: 2)
        async let a = Self.attempt(f, repo: first, revision: rev, event: left)
        async let b = Self.attempt(f, repo: other, revision: rev, event: right)
        let results = await [a, b]
        XCTAssertEqual(results.filter { $0 == nil }.count, 1)
        XCTAssertTrue(results.compactMap { $0 }.allSatisfy { $0 == .staleGeneration || $0 == .conflictingIdentity })
        let record = try await first.read(f.key, generations: .init(), deadline: f.deadline)
        let committed = try XCTUnwrap(record)
        let changed = try SanitizedEvent(category: .health, code: .init(rawValue: 31),
            correlation: f.storage.newOperation(), occurredAt: f.wall)
        let current = try await first.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        await expect(.conflictingIdentity) {
            _ = try await f.write(.update(f.id, changed, expectedRecordRevision: committed.revision),
                repo: first, expected: current)
        }
        let unchanged = try await first.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(unchanged?.value, committed.value)
    }

    func testRetainedExportUsesExactProtectedFileAndReopensWithoutLeaseAuthority() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let event = try await f.insert(owner)
        let expected = try XCTUnwrap(event.resultingRevision)
        let file = try await f.stageExport()
        let request = try f.export(revision: expected.value)
        let batch = UUID()
        let receipt = try await owner.retainExport(request, file: file, expected: expected, batchID: batch)
        XCTAssertEqual(receipt.certainty, .confirmed)
        try await store.close()

        let reopened = try await f.open()
        let recovery = try f.recovery(reopened)
        let repo = try f.owner(reopened, discovery: recovery)
        let readback = try await repo.retainExport(request, file: file, expected: expected, batchID: batch)
        XCTAssertEqual(readback, receipt)
        let key = DiagnosticRecordKey(scope: f.scope, kind: .export, id: file.id)
        let record = try await repo.read(key, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(record?.value.content, .retainedExport(file))
        let resource = try f.resource(file)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let inventory = try RecoveryInventoryRequest(query: .init(view: view, target: .owner(resource.key.partition)))
        let page = try await repo.inventory(inventory)
        XCTAssertEqual(page.entries.map(\.resource), [resource])
        XCTAssertEqual(page.entries.first?.source, .retained(.diagnostic(key)))
        guard case .complete(let terminal) = page.end else { return XCTFail("Missing terminal attestation") }
        XCTAssertEqual(terminal.query, inventory.query)
        XCTAssertEqual(terminal.scannedCount, 1)
        await recovery.endRecovery(view)
        try await reopened.close()
    }

    func testInvalidExportScopeAndMissingPhysicalCandidateAreRejected() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let expected = try await owner.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        let file = try await f.stageExport()
        let request = try f.export(revision: expected.value)
        let missing = try ProtectedFileReference(id: UUID(), rootID: file.rootID, owner: file.owner,
            operation: file.operation, scope: file.scope, generations: file.generations, digest: file.digest,
            byteCount: file.byteCount, revision: file.revision)
        await expect(.staleGeneration) {
            _ = try await owner.retainExport(request, file: missing, expected: expected, batchID: UUID())
        }
        let foreign = try ProtectedFileReference(id: file.id, rootID: file.rootID, owner: file.owner,
            operation: f.storage.newOperation(), scope: file.scope, generations: file.generations, digest: file.digest,
            byteCount: file.byteCount, revision: file.revision)
        await expect(.staleGeneration) {
            _ = try await owner.retainExport(request, file: foreign, expected: expected, batchID: UUID())
        }
        let after = try await owner.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        XCTAssertEqual(after, expected)
    }

    func testExportHolderRefusesReleaseAfterReplayAcknowledgment() async throws {
        let f = try DiagnosticFixture()
        var openStore: PrivateStore?
        defer {
            do {
                try await openStore?.close()
                f.storage.cleanup()
            } catch {
                XCTFail("The diagnostics fixture could not close its store before cleanup.")
            }
        }
        let first = try await f.open()
        openStore = first
        let owner = try f.owner(first)
        let file = try await f.stageExport()
        let expected = try await owner.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        _ = try await owner.retainExport(f.export(revision: expected.value), file: file, expected: expected, batchID: UUID())
        let hold = try await f.writeJournal(first, resource: f.resource(file), legacy: false)
        try await first.close()
        openStore = nil

        let reopened = try await f.open()
        openStore = reopened
        let recovery = try f.recovery(reopened)
        let repo = try f.owner(reopened, discovery: recovery)
        let registrationID = UUID()
        try await recovery.registerOwnerAuthority(.init(id: registrationID, instanceID: UUID(), owner: .diagnostics,
            families: [.diagnosticsExports], scopes: [f.scope], partitions: [hold.resource.key.partition],
            operations: [.holdResolution], registrationRevision: 1, port: repo))
        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [registrationID])

        let original = try await recovery.beginRecovery(f.recoveryRequest)
        let partition = hold.resource.key.partition
        let page = try await repo.eventObligations(.init(query: .init(view: original, target: .outbox(partition))))
        XCTAssertEqual(page.holds, [hold])
        guard case .complete(let terminal) = page.end else { return XCTFail("Missing exact outbox coverage") }
        XCTAssertEqual(terminal.scannedCount, 1)
        await recovery.endRecovery(original)

        let journal = OperationJournalStore(store: reopened, schema: f.schema)
        let replay = CommittedEventReplayRequest(operationID: hold.operation.operationID, owner: hold.owner,
            scope: hold.scope, generations: hold.generations, after: .init(rawValue: 0))
        guard case .events(let events) = try await CommittedEventOutbox(journal: journal).replay(replay),
              let event = events.events.first else { return XCTFail("Missing event") }
        _ = try await journal.acknowledgeConsumerEvent(event, request: replay, consumer: .diagnostics)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let query = try RecoveryInventoryRequest(query: .init(view: view, target: .outbox(partition)))
        let acknowledged = try await repo.eventObligations(query)
        XCTAssertEqual(acknowledged.holds.first?.delivery, .eventAcknowledged)
        let resolution = try RecoveryHoldResolutionRequest(owner: .diagnostics, resource: hold.resource,
            subject: .event(operation: hold.operation, revision: hold.eventRevision, consumer: .diagnostics),
            expectedStoreRevision: view.revision, resolutionAttemptID: UUID())
        await expect(.userRejected) {
            _ = try await recovery.resolveHold(.init(request: resolution, approvingOwner: .diagnostics))
        }
        let retained = try await repo.eventObligations(query)
        XCTAssertEqual(retained.holds, acknowledged.holds)
        await recovery.endRecovery(view)
    }

    func testWriterUpgradePreservesOriginalRowsAndMissingLegacyCoverage() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let old = try await f.open(version: PrivateStore.accountTransferWriterSchemaVersion)
        let priorSchema = try f.schema(version: PrivateStore.accountTransferWriterSchemaVersion)
        let resource = try await f.resource(f.stageExport())
        let legacy = try await f.writeJournal(old, resource: resource, schema: priorSchema, legacy: true)
        try await old.close()
        let new = try await f.open()
        let recovery = try f.recovery(new)
        let repo = try f.owner(new, discovery: recovery)
        let view = try await recovery.beginRecovery(f.recoveryRequest)
        let page = try await repo.eventObligations(.init(query: .init(view: view,
            target: .outbox(resource.key.partition))))
        XCTAssertEqual(page.unknownLegacy.map(\.eventRevision), [legacy.eventRevision])
        XCTAssertTrue(page.holds.isEmpty)
        await recovery.endRecovery(view)
        _ = try await f.insert(repo)
        try await new.close()

        let rejected = try await f.makeStore().open(priorSchema)
        XCTAssertEqual(rejected, .unsupportedSchema(actualVersion: f.schema.version))
    }

    func testDeadlineCancellationAndDiagnosticRepresentationsRemainBounded() async throws {
        let f = try DiagnosticFixture()
        defer { f.storage.cleanup() }
        let store = try await f.open()
        let owner = try f.owner(store)
        let original = try await owner.revision(scope: f.scope, generations: .init(), deadline: f.deadline)
        await expect(.deadlineExceeded) {
            _ = try await owner.write(.create(f.id, f.event), expected: original, operation: f.operation, batchID: UUID(),
                deadline: .init(instant: f.storage.clock.now()))
        }
        await expect(.cancelled, certainty: .cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.insert(owner)
            }.value
        }
        let empty = try await owner.read(f.key, generations: .init(), deadline: f.deadline)
        XCTAssertNil(empty)
        _ = try await f.insert(owner)
        let record = try await owner.read(f.key, generations: .init(), deadline: f.deadline)
        let badScope = try Scope(installationID: .init(UUID()))
        let badKey = DiagnosticRecordKey(scope: badScope, kind: .event, id: f.id.rawValue)
        let actual = await expect(.staleGeneration) {
            _ = try await owner.read(badKey, generations: .init(), deadline: f.deadline)
        }
        for output in [String(describing: record), String(reflecting: record?.value), String(reflecting: actual)] {
            XCTAssertFalse(output.contains(f.id.rawValue.uuidString))
            XCTAssertFalse(output.contains(f.operation.operationID.rawValue.uuidString))
            XCTAssertFalse(output.contains(f.scope.installationID.rawValue.uuidString))
            XCTAssertFalse(output.contains(badScope.installationID.rawValue.uuidString))
        }
    }

    private static func attempt(_ f: DiagnosticFixture, repo: DiagnosticsRepository, revision: StoreRevision,
                                event: SanitizedEvent) async -> FailureCode? {
        do {
            _ = try await f.write(.create(f.id, event), repo: repo, expected: revision)
            return nil
        } catch let failure as Failure {
            return failure.code
        } catch {
            return .invariantViolation
        }
    }

    @discardableResult
    private func expect(_ code: FailureCode, certainty: EffectCertainty = .unavailable,
                        file: StaticString = #filePath, line: UInt = #line, _ perform: () async throws -> Void) async -> Failure? {
        do {
            try await perform()
            XCTFail("Expected failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertEqual(failure.effectCertainty, certainty, file: file, line: line)
            return failure
        } catch {
            XCTFail("Unexpected failure type", file: file, line: line)
        }
        return nil
    }
}

private struct DiagnosticFixture: Sendable {
    let storage: ArtifactRepositoryFixture
    let scope: Scope
    let schema: StoreSchema
    let files: ProtectedFileStore
    let source: DiagnosticFixtureBytes
    let id = RequestID(UUID())
    let operation: OperationIdentity
    let event: SanitizedEvent
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    var deadline: MonotonicDeadline { storage.deadline }
    var recoveryRequest: ResourceRecoveryRequest { .init(installationID: storage.installation, deadline: deadline) }

    init() throws {
        storage = try ArtifactRepositoryFixture()
        scope = storage.scope
        schema = try StoreSchema(id: storage.schemaID, version: PrivateStore.diagnosticsWriterSchemaVersion, minimumReadableVersion: 1)
        source = DiagnosticFixtureBytes()
        files = ProtectedFileStore(rootURL: storage.root.appendingPathComponent("diagnostic-files"),
            installationID: storage.installation, sourceAccess: source, clock: storage.clock)
        operation = storage.newOperation()
        event = try .init(category: .operation, code: .init(rawValue: 1), correlation: operation, occurredAt: wall)
    }

    var key: DiagnosticRecordKey { .init(scope: scope, kind: .event, id: id.rawValue) }

    func event(code: UInt16) throws -> SanitizedEvent {
        try .init(category: event.category, code: .init(rawValue: code), correlation: operation, occurredAt: wall)
    }

    func schema(version: UInt32) throws -> StoreSchema {
        try .init(id: storage.schemaID, version: version, minimumReadableVersion: 1)
    }

    func makeStore(_ fault: PrivateStoreFault = .none) -> PrivateStore {
        .init(rootURL: storage.root, installationID: storage.installation, clock: storage.clock, fault: fault)
    }

    func open(version: UInt32? = nil, fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        let store = makeStore(fault)
        let schema = try version.map { try self.schema(version: $0) } ?? self.schema
        guard case .ready = try await store.open(schema) else { throw DiagnosticFixtureError.open }
        return store
    }

    func recovery(_ store: PrivateStore) throws -> ResourceRecoveryStore {
        try .init(store: store, schema: schema, clock: storage.clock, protectedFiles: files)
    }

    func owner(_ store: PrivateStore, discovery: ResourceRecoveryStore? = nil,
               other: [Scope: ContextGenerations] = [:]) throws -> DiagnosticsRepository {
        var scoped = other
        scoped[scope] = .init()
        return try .init(installationID: storage.installation, schema: schema, store: store, files: files,
            generations: ConfigurationGenerationFenceCoordinator(initial: scoped, clock: storage.clock),
            discovery: discovery ?? recovery(store), clock: storage.clock, wallClock: { wall })
    }

    func insert(_ repo: DiagnosticsRepository) async throws -> CommitReceipt {
        let revision = try await repo.revision(scope: scope, generations: .init(), deadline: deadline)
        return try await write(.create(id, event), repo: repo, expected: revision)
    }

    func write(_ change: DiagnosticsRepository.EventMutation, repo: DiagnosticsRepository,
               expected: StoreRevision, batchID: UUID = UUID()) async throws -> CommitReceipt {
        try await repo.write(change, expected: expected, operation: operation, batchID: batchID, deadline: deadline)
    }

    func stageExport() async throws -> ProtectedFileReference {
        let bytes = Data("{\"sanitizedCode\":1}".utf8)
        let id = UUID()
        let hash = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: hash), kind: .init("fixtureDiagnostic")),
            byteCount: UInt64(bytes.count), manifestID: nil, storageReferenceID: id)
        source.put(id, bytes)
        let authorization = try FileScope(rootID: storage.rootID, owner: .diagnostics, operation: operation,
            scope: scope, generations: .init(), allowedActions: [.write, .rename], deadline: deadline)
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: operation, scope: scope,
            generations: .init(), digest: hash, byteCount: UInt64(bytes.count), deadline: deadline)
        let receipt = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let file) = receipt.outcome else { throw DiagnosticFixtureError.file }
        let promotion = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
        guard case .promoted(let retained) = promotion.outcome else { throw DiagnosticFixtureError.file }
        return retained
    }

    func export(revision: UInt64) throws -> DiagnosticExport {
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: .init(),
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        return try .init(operation: operation, context: context, revision: .init(rawValue: revision),
            categories: [.operation], maximumEntries: 10, maximumBytes: 1024,
            protection: .init(owner: .diagnostics, purpose: .diagnosticsExport, recipientID: UUID(),
                destination: .documentPicker, format: .diagnosticsArchive, mode: .sanitized,
                explicitConsent: true, requiresPassphrase: false, passphrase: nil), deadline: deadline)
    }

    func resource(_ file: ProtectedFileReference) throws -> RecoveryResource {
        try .init(partition: .init(family: .diagnosticsExports, scope: scope, storage: .files(rootID: file.rootID)),
            reference: .file(file))
    }

    func writeJournal(_ store: PrivateStore, resource: RecoveryResource, schema: StoreSchema? = nil, legacy: Bool) async throws
        -> RecoveryOutboxHold {
        let journal = OperationJournalStore(store: store, schema: schema ?? self.schema)
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: .init(),
            deadline: .init(instant: wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: ByStoreDomain.SHA256Digest(bytes: Data(repeating: 22, count: 32))),
            deadline: deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
        let admission = OperationPlanAdmissionEvidence(requestID: plan.requestID, version: plan.version,
            disposition: .accepted, at: storage.clock.now())
        let transition = OperationEvent(operationID: operation.operationID, attemptID: operation.attemptID,
            expectedRevision: initial.revision, payload: .transition(to: .queued, evidence: .planAdmitted(admission)))
        let queued = try OperationReducer().reduce(initial, transition)
        let event = try CommittedOperationEvent(before: initial, event: transition, committedSnapshot: queued)
        let hold = try XCTUnwrap(DiagnosticsRepository.replayHolds(for: event, scope: scope, resources: [resource]).first)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .resourceFree))
        let command = JournalCommand.transition(before: initial, event: transition, committedSnapshot: queued)
        if legacy {
            _ = try await journal.journal(command, owner: .appManagement)
        } else {
            _ = try await journal.journal(command, owner: .appManagement,
                recovery: JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .holds([hold])))
        }
        return hold
    }
}

private enum DiagnosticFixtureError: Error { case open, file }

private final class DiagnosticFixtureBytes: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UUID: Data] = [:]

    func put(_ id: UUID, _ data: Data) { lock.withLock { bytes[id] = data } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard authorization.owner == .diagnostics, case .artifact(let artifact) = source,
              let data = lock.withLock({ bytes[artifact.storageReferenceID] }) else { throw DiagnosticFixtureError.file }
        try data.withUnsafeBytes(body)
    }
}
