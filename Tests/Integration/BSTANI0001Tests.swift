import ByStoreDomain
import CryptoKit
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTANI0001Tests: XCTestCase {
    func testCreateUpdateTombstoneAndReopenRespectTheNaturalKey() async throws {
        let fixture = try ProviderRepositoryFixture()
        let first = try await fixture.open()
        let original = try fixture.state(id: 1)
        let otherProvider = try fixture.state(id: 2, provider: "second-provider")
        let otherRevision = try fixture.state(id: 3, configuration: 2)
        let otherAccount = try fixture.state(id: 4, account: fixture.otherAccount)
        for state in [original, otherProvider, otherRevision, otherAccount] {
            let prepared = try await first.repository.prepare(
                state, replacing: nil, operation: fixture.operation(10), deadline: fixture.deadline
            )
            let committed = try await first.repository.submit(prepared)
            XCTAssertEqual(committed.certainty, .confirmed)
            try await assertRetained(state, from: first.repository, fixture: fixture)
        }

        let updated = try fixture.state(id: 1, revision: 2, generation: 2)
        let change = try await first.repository.prepare(
            updated, replacing: original.revision, operation: fixture.operation(11), deadline: fixture.deadline
        )
        _ = try await first.repository.submit(change)
        await expect(.staleGeneration) {
            try await first.repository.prepare(updated, replacing: original.revision,
                                               operation: fixture.operation(12), deadline: fixture.deadline)
        }
        let removal = try await first.repository.prepareRemoval(
            updated.scope, revision: updated.revision, operation: fixture.operation(13), deadline: fixture.deadline
        )
        let deleted = try await first.repository.submit(removal)
        XCTAssertEqual(deleted.certainty, .confirmed)
        try await first.store.close()

        let reopened = try await fixture.open()
        guard case .absent = try await reopened.repository.read(updated.scope, operation: fixture.operation(14), deadline: fixture.deadline) else {
            try await reopened.store.close()
            return XCTFail("The confirmed removal must survive reopening")
        }
        let witness = try await reopened.repository.reconcile(removal)
        XCTAssertEqual(witness?.resultingRevision, deleted.resultingRevision)
        XCTAssertEqual(witness?.certainty, .confirmed)
        for state in [otherProvider, otherRevision, otherAccount] {
            try await assertRetained(state, from: reopened.repository, fixture: fixture)
        }
        try await reopened.store.close()
    }

    func testExactLoginAttemptIsolationAndConcurrentAdmission() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let login = fixture.operation(1)
        let later = fixture.operation(2)
        let original = try fixture.state(id: 1, loginAttempt: login.attemptID)
        await expect(.staleGeneration) {
            try await stack.repository.prepare(original, replacing: nil, operation: later, deadline: fixture.deadline)
        }
        let first = try await stack.repository.prepare(original, replacing: nil, operation: login, deadline: fixture.deadline)
        let duplicate = try fixture.state(id: 2, loginAttempt: login.attemptID)
        let second = try await stack.repository.prepare(duplicate, replacing: nil, operation: login, deadline: fixture.deadline)
        async let a = Self.submit(first, to: stack.repository)
        async let b = Self.submit(second, to: stack.repository)
        let outcomes = await (a, b)
        XCTAssertEqual([outcomes.0, outcomes.1].compactMap { $0 }, [.staleGeneration])
        guard case .retained(let accepted) = try await stack.repository.read(
            original.scope, operation: login, deadline: fixture.deadline
        ) else { return XCTFail("Exactly one original login record must be visible") }
        await expect(.staleGeneration) {
            try await stack.repository.read(original.scope, operation: later, deadline: fixture.deadline)
        }
        XCTAssertTrue([original, duplicate].contains(accepted))
        let separate = try fixture.state(id: 3, loginAttempt: later.attemptID)
        let prepared = try await stack.repository.prepare(separate, replacing: nil, operation: later, deadline: fixture.deadline)
        _ = try await stack.repository.submit(prepared)
        guard case .retained(let independent) = try await stack.repository.read(
            separate.scope, operation: later, deadline: fixture.deadline
        ) else { return XCTFail("The independent attempt must have its own record") }
        XCTAssertEqual(independent, separate)
        try await stack.store.close()
    }

    func testReplacementRequiresItsVaultNamespaceAndRetainsLastGoodBindings() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let original = try fixture.state(id: 1, blob: 41)
        try await fixture.vault.stage(original, under: original.scope.stateKey)
        let initial = try await stack.repository.prepare(original, replacing: nil,
                                                         operation: fixture.operation(10), deadline: fixture.deadline)
        _ = try await stack.repository.submit(initial)
        let replacement = try fixture.state(id: 1, revision: 2, generation: 2, blob: 42, manifest: true)
        let wrongNamespace = try fixture.state(id: 2, provider: "other-provider").scope.stateKey
        try await fixture.vault.stage(replacement, under: wrongNamespace)
        await expect(.unavailable, sentinel: original.stateID.rawValue.uuidString) {
            try await stack.repository.prepare(replacement, replacing: original.revision,
                                               operation: fixture.operation(11), deadline: fixture.deadline)
        }
        try await assertRetained(original, from: stack.repository, fixture: fixture)
        try await fixture.vault.stage(replacement, under: replacement.scope.stateKey)
        let prepared = try await stack.repository.prepare(replacement, replacing: original.revision,
                                                          operation: fixture.operation(12), deadline: fixture.deadline)
        try await assertRetained(original, from: stack.repository, fixture: fixture)
        _ = try await stack.repository.submit(prepared)
        await expect(.conflictingIdentity) {
            try await stack.repository.prepareRemoval(replacement.scope, revision: replacement.revision,
                                                      operation: fixture.operation(13), deadline: fixture.deadline)
        }
        try await stack.store.close()
        let reopened = try await fixture.open()
        let request = try await fixture.inventory(reopened, scope: replacement.scope)
        let inventory = try await reopened.repository.inventory(request)
        guard case .complete(let attestation) = inventory.end else { return XCTFail("Both protected references must be inventoried") }
        XCTAssertEqual(attestation.scannedCount, 2)
        XCTAssertEqual(Set(inventory.entries.map(\.source)), [
            .committed(.provider(original.stateID)), .retained(.provider(original.stateID)),
        ])
        let old = try XCTUnwrap(inventory.entries.first { $0.source == .retained(.provider(original.stateID)) })
        let release = try RecoveryHoldResolutionRequest(owner: .anisette, resource: old.resource,
            subject: .operation(fixture.operation(10)), expectedStoreRevision: request.query.view.revision,
            resolutionAttemptID: ProviderRepositoryFixture.id(91))
        await expect(.unavailable) { try await reopened.repository.authorizeHoldResolution(release) }
        try await assertRetained(replacement, from: reopened.repository, fixture: fixture)
        try await reopened.store.close()
    }

    func testLegacyConflictsRemainVisibleAndUnavailableForMutationAfterMigration() async throws {
        let fixture = try ProviderRepositoryFixture()
        let old = try await fixture.open(version: PrivateStore.accountSelectionWriterSchemaVersion)
        let a = try fixture.state(id: 1)
        let b = try fixture.state(id: 2)
        try await fixture.seed([a], on: old.store, operation: fixture.operation(10))
        try await fixture.seed([b], on: old.store, operation: fixture.operation(11))
        try await old.store.close()

        let current = try await fixture.open()
        guard case .conflicting(let retained) = try await current.repository.read(
            a.scope, operation: fixture.operation(12), deadline: fixture.deadline
        ) else { return XCTFail("A legacy logical-key conflict must remain visible") }
        XCTAssertEqual(Set(retained), Set([a, b]))
        await expect(.conflictingIdentity) {
            try await current.repository.prepareRemoval(a.scope, revision: a.revision,
                                                        operation: fixture.operation(13), deadline: fixture.deadline)
        }
        let request = try await fixture.inventory(current, scope: a.scope)
        let result = try await current.repository.inventory(request)
        XCTAssertEqual(result.end, .incomplete(.conflicting))
        try await current.store.close()
    }

    func testUnknownBeforeAndAfterSaveAreDistinguishedByReadback() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let state = try fixture.state(id: 1)
        let failed = try await stack.repository.prepare(state, replacing: nil, operation: fixture.operation(10), deadline: fixture.deadline)
        await stack.store.armFaultForTesting(.unknownBeforeSave)
        let before = try await stack.repository.submit(failed)
        XCTAssertEqual(before.certainty, .unknown)
        let absent = try await stack.repository.reconcile(failed)
        XCTAssertNil(absent)
        let committed = try await stack.repository.prepare(state, replacing: nil,
                                                           operation: fixture.operation(11), deadline: fixture.deadline)
        await stack.store.armFaultForTesting(.unknownAfterSave)
        let uncertain = try await stack.repository.submit(committed)
        XCTAssertEqual(uncertain.certainty, .unknown)
        try await stack.store.close()

        let reopened = try await fixture.open()
        let result = try await reopened.repository.reconcile(committed)
        XCTAssertEqual(result?.certainty, .confirmed)
        try await assertRetained(state, from: reopened.repository, fixture: fixture)
        try await reopened.store.close()
    }

    func testInventoryPagesBindToOneVaultEpochAndCompleteCoverage() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let states = try (1...129).map { ordinal in
            try fixture.state(id: ordinal, configuration: UInt64(ordinal), blob: 1_000 + ordinal)
        }
        for state in states { try await fixture.vault.stage(state, under: state.scope.stateKey) }
        try await fixture.seed(states, on: stack.store, operation: fixture.operation(30))
        let scope = try XCTUnwrap(states.first?.scope)
        let request = try await fixture.inventory(stack, scope: scope)
        let first = try await stack.repository.inventory(request)
        XCTAssertEqual(first.entries.count, 128)
        guard case .next(let cursor) = first.end else { return XCTFail("Expected another owner page") }
        let next = try RecoveryInventoryRequest(query: request.query, after: cursor)
        let terminal = try await stack.repository.inventory(next)
        guard case .complete(let attestation) = terminal.end else { return XCTFail("Expected terminal coverage") }
        XCTAssertEqual(terminal.entries.count, 1)
        XCTAssertEqual(attestation.scannedCount, 129)
        XCTAssertTrue(Set(first.entries).isDisjoint(with: terminal.entries))
        await fixture.vault.advanceEpoch()
        await expect(.staleGeneration) { try await stack.repository.inventory(next) }
        try await stack.store.close()
    }

    func testProtectedFileInventoryReadsOnlyExplicitProviderBindings() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let state = try fixture.state(id: 1)
        let files = fixture.fileStore()
        let operation = fixture.operation(10)
        let file = try await fixture.promoteFile(91, state: state, operation: operation, using: files)
        let owner = try await fixture.inventory(stack, scope: state.scope, storage: .files(rootID: file.rootID))
        let partition = try XCTUnwrap(owner.query.target.partition)
        let exact = try RecoveryPhysicalResourceIdentity.from(RecoveryResource(partition: partition, reference: .file(file)))
        let query = try RecoveryInventoryQuery(view: owner.query.view, target: .storage(partition))
        let page = try await files.recoveryStorageInventoryPage(
            RecoveryInventoryRequest(query: query), registeredBindings: [exact]
        )
        guard case .complete = page.end else { return XCTFail("The exact registered file must be covered") }
        XCTAssertEqual(page.entries.map(\.resource.reference), [.file(file)])
        XCTAssertEqual(page.entries.map(\.generation), [.current])
        await files.endRecoveryInventory(owner.query.view)
        try await stack.store.close()
    }

    func testFileCommitmentsReopenAndPinTheExactOriginalOwnerRevision() async throws {
        let fixture = try ProviderRepositoryFixture()
        let files = fixture.fileStore()
        let original = try fixture.state(id: 1, manifest: true)
        let operation = fixture.operation(10)
        let file = try await fixture.promoteFile(91, state: original, operation: operation, using: files)
        let stack = try await fixture.open(files: files)
        await expect(.staleGeneration) {
            try await stack.repository.prepare(original, replacing: nil, protectedFiles: [file],
                                               operation: fixture.operation(11), deadline: fixture.deadline)
        }
        let otherAccount = try fixture.state(id: 3, account: fixture.otherAccount)
        await expect(.staleGeneration) {
            try await stack.repository.prepare(otherAccount, replacing: nil, protectedFiles: [file],
                                               operation: operation, deadline: fixture.deadline)
        }
        let forged = try ProtectedFileReference(id: file.id, rootID: file.rootID, owner: file.owner,
            operation: file.operation, scope: file.scope, generations: file.generations,
            digest: ByStoreDomain.SHA256Digest(bytes: Data(repeating: 49, count: 32)),
            byteCount: file.byteCount, revision: file.revision)
        let rejected = try await stack.repository.prepare(original, replacing: nil, protectedFiles: [forged],
                                                          operation: operation, deadline: fixture.deadline)
        await expect(.integrityFailure, sentinel: file.id.uuidString) {
            try await stack.repository.submit(rejected)
        }
        let create = try await stack.repository.prepare(original, replacing: nil, protectedFiles: [file],
                                                        operation: operation, deadline: fixture.deadline)
        await stack.store.armFaultForTesting(.unknownAfterSave)
        let result = try await stack.repository.submit(create)
        XCTAssertEqual(result.certainty, .unknown)
        try await stack.store.close()

        let reopened = try await fixture.open(files: fixture.fileStore())
        let restored = try await reopened.repository.reconcile(create)
        XCTAssertEqual(restored?.certainty, .confirmed)
        try await assertRetained(original, from: reopened.repository, fixture: fixture)
        let initialQuery = try await fixture.inventory(reopened, scope: original.scope, storage: .files(rootID: file.rootID))
        let page = try await reopened.repository.inventory(initialQuery)
        guard case .complete = page.end else { return XCTFail("The reopened committed file requires terminal coverage") }
        let binding = try XCTUnwrap(page.entries.first)
        XCTAssertEqual(binding.resource.reference, .file(file))
        XCTAssertEqual(binding.source, .committed(.provider(original.stateID)))
        XCTAssertEqual(binding.committedRevision, restored?.resultingRevision)
        XCTAssertFalse(String(reflecting: binding).contains(file.id.uuidString))

        let otherProvider = try fixture.state(id: 2, provider: "different-provider")
        let proposed = try await reopened.repository.prepare(otherProvider, replacing: nil, protectedFiles: [file],
                                                             operation: operation, deadline: fixture.deadline)
        await expect(.conflictingIdentity) { try await reopened.repository.submit(proposed) }
        let updated = try fixture.state(id: 1, revision: 2, generation: 2)
        let retire = try await reopened.repository.prepare(updated, replacing: original.revision, protectedFiles: [],
                                                           operation: fixture.operation(12), deadline: fixture.deadline)
        _ = try await reopened.repository.submit(retire)
        await expect(.staleGeneration) {
            try await reopened.repository.read(original.scope, operation: operation, deadline: fixture.deadline)
        }
        await expect(.conflictingIdentity) {
            try await reopened.repository.prepareRemoval(updated.scope, revision: updated.revision,
                                                          operation: fixture.operation(13), deadline: fixture.deadline)
        }
        let renewedQuery = try await fixture.inventory(reopened, scope: updated.scope, storage: .files(rootID: file.rootID))
        let retained = try await reopened.repository.inventory(renewedQuery)
        guard case .complete = retained.end else { return XCTFail("The last-good file is still covered after replacement") }
        XCTAssertEqual(retained.entries.map(\.resource.reference), [.file(file)])
        XCTAssertEqual(retained.entries.map(\.source), [.retained(.provider(original.stateID))])
        XCTAssertEqual(retained.entries.map(\.committedRevision), [binding.committedRevision])
        try await reopened.store.close()
    }

    func testBackendFailureRedactsTheUnderlyingDetailAndPreservesLastGood() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let state = try fixture.state(id: 1, blob: 41)
        try await fixture.vault.stage(state, under: state.scope.stateKey)
        let plan = try await stack.repository.prepare(state, replacing: nil, operation: fixture.operation(10),
                                                       deadline: fixture.deadline)
        _ = try await stack.repository.submit(plan)
        await fixture.vault.failNextRead()
        let update = try fixture.state(id: 1, revision: 2, generation: 2, blob: 41)
        await expect(.unavailable, sentinel: "private-backend-description-sentinel") {
            try await stack.repository.prepare(update, replacing: state.revision, operation: fixture.operation(11),
                                               deadline: fixture.deadline)
        }
        try await assertRetained(state, from: stack.repository, fixture: fixture)
        try await stack.store.close()
    }

    func testCancellationDeadlineAndUnsupportedFileCoveragePreserveState() async throws {
        let fixture = try ProviderRepositoryFixture()
        let stack = try await fixture.open()
        let state = try fixture.state(id: 1, blob: 101)
        try await fixture.vault.stage(state, under: state.scope.stateKey)
        await expect(.deadlineExceeded) {
            try await stack.repository.prepare(state, replacing: nil, operation: fixture.operation(10),
                                               deadline: MonotonicDeadline(instant: fixture.clock.now()))
        }
        let barrier = ProviderFixtureBarrier()
        await fixture.vault.pauseNextRead(at: barrier)
        let attempt = Task {
            try await stack.repository.prepare(state, replacing: nil, operation: fixture.operation(11), deadline: fixture.deadline)
        }
        await barrier.wait()
        attempt.cancel()
        await barrier.resume()
        await expect(.cancelled) { try await attempt.value }
        guard case .absent = try await stack.repository.read(state.scope, operation: fixture.operation(12), deadline: fixture.deadline) else {
            return XCTFail("Cancellation must preserve the absence of a commit")
        }
        let request = try await fixture.inventory(stack, scope: state.scope, storage: .files(rootID: ProviderRepositoryFixture.id(90)))
        let unsupported = try await stack.repository.inventory(request)
        XCTAssertEqual(unsupported.end, .incomplete(.unsupportedFamily))
        try await stack.store.close()
    }

    private static func submit(_ plan: ProviderOwnerMutation, to repository: AnisetteRepository) async -> FailureCode? {
        do {
            let result = try await repository.submit(plan)
            XCTAssertEqual(result.certainty, .confirmed)
            return nil
        } catch {
            return (error as? Failure)?.code ?? .invariantViolation
        }
    }

    private func assertRetained(
        _ state: ProviderStateSnapshot, from repository: AnisetteRepository, fixture: ProviderRepositoryFixture
    ) async throws {
        let read = try await repository.read(state.scope, operation: fixture.operation(99), deadline: fixture.deadline)
        guard case .retained(let original) = read else { return XCTFail("Expected exact retained metadata") }
        XCTAssertEqual(original, state)
        XCTAssertFalse(String(reflecting: read).contains(state.stateID.rawValue.uuidString))
    }

    private func expect<T>(
        _ code: FailureCode, sentinel: String? = nil, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected a typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            if let sentinel {
                XCTAssertFalse(String(describing: error).contains(sentinel), file: file, line: line)
                XCTAssertFalse(String(reflecting: error).contains(sentinel), file: file, line: line)
            }
        }
    }
}

private final class ProviderRepositoryFixture: Sendable {
    let root: URL
    let installation = InstallationID(rawValue: ProviderRepositoryFixture.id(1))
    let account = AccountID(rawValue: ProviderRepositoryFixture.id(2))
    let otherAccount = AccountID(rawValue: ProviderRepositoryFixture.id(3))
    let clock = ProviderFixtureClock()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
    let vault = ProviderFixtureVault()

    struct Stack: Sendable {
        let store: PrivateStore
        let schema: StoreSchema
        let repository: AnisetteRepository
    }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("provider-owner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    static func id(_ value: Int) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, UInt8(value >> 8), UInt8(truncatingIfNeeded: value)))
    }

    func operation(_ value: Int) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: Self.id(2_000 + value)),
                          attemptID: AttemptID(rawValue: Self.id(3_000 + value)))
    }

    func open(
        version: UInt32 = PrivateStore.configurationWriterSchemaVersion, files: ProtectedFileStore? = nil
    ) async throws -> Stack {
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: Self.id(80)), version: version, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw ProviderFixtureError.storeUnavailable }
        return Stack(store: store, schema: schema, repository: AnisetteRepository(store: store, schema: schema, clock: clock, vault: vault, files: files))
    }

    func state(
        id: Int, provider: String = "fixture-provider", configuration: UInt64 = 1, revision: UInt64 = 1,
        generation: UInt64 = 1, account: AccountID? = nil, loginAttempt: AttemptID? = nil,
        blob: Int? = nil, manifest: Bool = false
    ) throws -> ProviderStateSnapshot {
        let owner = loginAttempt.map(ProviderStateOwner.loginAttempt) ?? .account(account ?? self.account)
        let scope = ProviderScope(installationID: installation, owner: owner,
            revision: ProviderRevision(providerID: ProviderID(rawValue: provider),
                configurationRevision: ProviderConfigurationRevision(rawValue: configuration),
                generation: ProviderGeneration(rawValue: generation)))
        let generations = ContextGenerations(account: loginAttempt == nil ? AccountGeneration(rawValue: 1) : nil)
        let reference = try blob.map { number in
            SecretRef(id: Self.id(number), owner: .anisette, purpose: .providerState, scope: try scope.protectedStorageScope(),
                      generations: generations, protectionClass: .providerState)
        }
        let manifestDigest = try manifest ? ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32)) : nil
        return try ProviderStateSnapshot(stateID: ProviderStateID(rawValue: Self.id(id)), scope: scope,
            revision: ProviderStateRevision(rawValue: revision), provisioningStatus: reference == nil ? .unprovisioned : .ready,
            adiIdentifierReference: nil, adiBlobReference: reference, libraryManifestDigest: manifestDigest,
            protectedGenerations: generations)
    }

    func seed(_ states: [ProviderStateSnapshot], on store: PrivateStore, operation: OperationIdentity) async throws {
        let first = try XCTUnwrap(states.first)
        let scope = try first.scope.protectedStorageScope()
        let revision = try await store.revision(for: scope, generations: first.protectedGenerations)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .anisette, operation: operation, scope: scope,
            generations: first.protectedGenerations, deadline: deadline, mutations: states.map { .upsert(.provider($0)) })
        let receipt = try await store.commit(.ownerChanges(plan), expectedRevision: revision)
        XCTAssertEqual(receipt.certainty, .confirmed)
    }

    func fileStore() -> ProtectedFileStore {
        let temporaryPath = root.standardizedFileURL.path
        let physicalPath = temporaryPath.hasPrefix("/var/") ? "/private" + temporaryPath : temporaryPath
        let fileRoot = URL(fileURLWithPath: physicalPath, isDirectory: true).appendingPathComponent("file-fixture", isDirectory: true)
        return ProtectedFileStore(rootURL: fileRoot, installationID: installation,
                                  sourceAccess: ProviderFixtureFileSource(), clock: clock)
    }

    func promoteFile(
        _ id: Int, state: ProviderStateSnapshot, operation: OperationIdentity, using files: ProtectedFileStore
    ) async throws -> ProtectedFileReference {
        let data = ProviderFixtureFileSource.bytes
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: data)))
        let content = try ArtifactRef(id: ArtifactID(digest: ArtifactContentDigest(digest: digest),
                                                      kind: ArtifactKindID(rawValue: "fixture")),
                                      byteCount: UInt64(data.count), storageReferenceID: Self.id(89))
        let scope = try state.scope.protectedStorageScope()
        let authorization = try FileScope(rootID: Self.id(90), owner: .anisette, operation: operation, scope: scope,
            generations: state.protectedGenerations, allowedActions: [.write, .rename], deadline: deadline)
        let stage = try ProtectedFileStage(id: Self.id(id), source: .artifact(content), operation: operation, scope: scope,
            generations: state.protectedGenerations, digest: digest, byteCount: UInt64(data.count), deadline: deadline)
        let staged = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let reference) = staged.outcome else { throw ProviderFixtureError.storeUnavailable }
        let promoted = try await files.files(.promote(reference, expectedRevision: reference.revision),
                                             authorization: authorization)
        guard case .promoted(let file) = promoted.outcome else { throw ProviderFixtureError.storeUnavailable }
        return file
    }

    func inventory(_ stack: Stack, scope: ProviderScope, storage: RecoveryStorage = .vault) async throws -> RecoveryInventoryRequest {
        let revision = try await stack.store.recoveryStoreRevision(schema: stack.schema)
        let view = try ResourceRecoveryView(id: Self.id(95), revision: revision, deadline: deadline)
        let partition = try RecoveryPartition(family: .anisetteState, scope: scope.protectedStorageScope(), storage: storage)
        return try RecoveryInventoryRequest(query: RecoveryInventoryQuery(view: view, target: .owner(partition)))
    }
}

private struct ProviderFixtureFileSource: ProtectedFileSourceAccess {
    static let bytes = Data([40, 4, 17])

    func withProtectedFileSource(
        _ source: ProtectedFileSource, authorization: FileScope, using body: (UnsafeRawBufferPointer) throws -> Void
    ) throws {
        try Self.bytes.withUnsafeBytes(body)
    }
}

private enum ProviderFixtureError: Error { case storeUnavailable }

private struct ProviderFixtureClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private actor ProviderFixtureVault: ProviderVaultMetadataReading {
    private var metadata: [UUID: RecoveryResource] = [:]
    private var epoch: UInt64 = 1
    private var pause: ProviderFixtureBarrier?
    private var nextReadFails = false

    func stage(_ state: ProviderStateSnapshot, under key: ProviderStateKey) throws {
        let partition = try RecoveryPartition(family: .anisetteState, scope: state.scope.protectedStorageScope(), storage: .vault)
        let digest = try ScopedVault.recoveryNamespaceDigest(for: .provider(key))
        for reference in [state.adiIdentifierReference, state.adiBlobReference].compactMap({ $0 }) {
            metadata[reference.id] = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: digest))
        }
        advanceEpoch()
    }

    func pauseNextRead(at barrier: ProviderFixtureBarrier) { pause = barrier }
    func advanceEpoch() { epoch += 1 }
    func failNextRead() { nextReadFails = true }

    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?, limit: Int
    ) async throws -> ScopedVaultRecoveryMetadataPage {
        if nextReadFails {
            nextReadFails = false
            throw NSError(domain: "private-backend-description-sentinel", code: 99)
        }
        if let barrier = pause {
            pause = nil
            await barrier.pause()
        }
        let matches = metadata.values.filter {
            $0.key.partition == partition && $0.key.id.uuidString > (afterAccount ?? "")
        }.sorted { $0.key.id.uuidString < $1.key.id.uuidString }
        let resources = Array(matches.prefix(limit))
        let entries = try resources.map { try RecoveryStorageEntry(resource: $0, state: .stored, generation: .current, lease: .unleased) }
        let known = Set(registeredBindings.map(\.resourceID))
        let issue: RecoveryInventoryIssue? = resources.allSatisfy { known.contains($0.key.id) } ? nil : .unknownOwner
        return ScopedVaultRecoveryMetadataPage(entries: entries, revision: epoch,
            nextAccount: matches.count > limit ? resources.last?.key.id.uuidString : nil, scannedCount: UInt64(resources.count),
            leaseEpoch: 1, protectionEpoch: 1, metadataEpoch: epoch, issue: issue)
    }
}

private actor ProviderFixtureBarrier {
    private var reached = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var departure: CheckedContinuation<Void, Never>?

    func pause() async {
        reached = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { departure = $0 }
    }

    func wait() async {
        if !reached { await withCheckedContinuation { arrival = $0 } }
    }

    func resume() {
        departure?.resume()
        departure = nil
    }
}
