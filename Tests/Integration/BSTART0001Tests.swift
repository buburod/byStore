@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import Foundation
import XCTest

@MainActor
final class BSTART0001Tests: XCTestCase {
    func testReopeningSignedOutputRetainsDistinctInputAndOutputManifests() throws {
        let input = ManifestID(digest: try digest(1))
        let output = ManifestID(digest: try digest(2))
        let signedBytes = try digest(3)
        let artifact = try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: signedBytes), kind: ArtifactKindID("signed-ipa")),
            byteCount: 12, manifestID: output, storageReferenceID: UUID()
        )
        let signingID = SigningArtifactID(recordID: SigningArtifactRecordID(rawValue: UUID()),
                                         contentDigest: SigningArtifactContentDigest(digest: signedBytes))
        let value = try SigningArtifact(
            restoring: signingID, artifact: artifact,
            operation: OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID())),
            parentArtifactID: ArtifactID(digest: ArtifactContentDigest(digest: try digest(4)), kind: ArtifactKindID("ipa")),
            inputManifestID: input, certificateID: CertificateID(digest: try digest(5)),
            profileBindings: [SigningProfileBinding(targetPath: try BundleRelativePath(rawValue: "Payload/Test.app"),
                                                    profileID: ProfileID(digest: try digest(6)))],
            signingPlanDigest: ArtifactPlanDigest(digest: try digest(7)), verificationReport: nil
        )
        XCTAssertEqual(value.inputManifestID, input)
        XCTAssertEqual(value.artifact.manifestID, output)
        XCTAssertFalse(value.isLocallyVerified)
    }

    private func digest(_ value: UInt8) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(repeating: value, count: 32))
    }
}

extension BSTART0001Tests {
    func testRealM02ImportUsesOriginalOperationAndDurableM08Approval() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let configuration = try fixture.configuration(store, owner: owner)
        let base = try await configuration.snapshot(fixture.settings)
        let siblingOperation = fixture.newOperation()
        let (siblingArtifact, siblingFile) = try await fixture.place(Data("unrelated-original".utf8), operation: siblingOperation)
        _ = try await owner.publish(ArtifactOwnershipRecord(subject: .acquired(siblingArtifact), file: siblingFile),
            operation: siblingOperation, expected: fixture.revision(store), batchID: UUID(), deadline: fixture.deadline)
        let operation = fixture.newOperation()
        let entries = [try SettingCandidateEntry(identifier: fixture.settingID.rawValue, value: .string("admitted"))]
        let frozen = try FrozenContext(operationID: operation.operationID, scope: fixture.scope,
            configurationRevision: base.revision, generations: fixture.generations,
            deadline: .init(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        let candidate = try ConfigurationCandidate(scope: fixture.settings, baseSnapshotID: base.id,
                                                   context: frozen, entries: entries)
        let (artifact, file) = try await fixture.place(JSONEncoder().encode(candidate), operation: operation, kind: "cfg")
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        let initial = try await fixture.revision(store)
        let receipt = try await owner.publish(record, operation: operation, expected: initial,
                                              batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(receipt.disposition, .committed)
        let plan = try await configuration.importCandidate(artifact, scope: fixture.settings)
        XCTAssertEqual(plan.id, operation.attemptID.rawValue)
        XCTAssertEqual(plan.validation.context.operationID, operation.operationID)
        let beforeCommit = try await owner.historical(.artifactOwner(scope: fixture.scope, generations: fixture.generations, subject: .retention(operation)), scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertNil(beforeCommit)

        let committed = try await configuration.commit(plan)
        XCTAssertEqual(committed.revision.rawValue, 1)
        XCTAssertEqual(committed.setting(fixture.settingID)?.value, try SettingValue(string: "admitted"))
        let reference = try await store.configurationRetention(id: plan.id, scope: fixture.scope, generations: fixture.generations)
        let retained = try XCTUnwrap(reference)
        XCTAssertEqual(retained.operation, operation)
        XCTAssertEqual(retained.artifact, artifact)
        XCTAssertEqual(retained.protectedFile, file)
        XCTAssertGreaterThan(retained.authorityRevision, retained.artifactRevision)
        try await owner.verifyRetainedOriginal(retained, deadline: fixture.deadline)
        try await store.close()

        let reopened = try await fixture.open()
        let restoredOwner = fixture.owner(reopened)
        try await restoredOwner.verifyRetainedOriginal(retained, deadline: fixture.deadline)
        let restoredConfiguration = try fixture.configuration(reopened, owner: restoredOwner)
        let replay = try await restoredConfiguration.commit(plan)
        XCTAssertEqual(replay, committed)
        try await reopened.close()
    }
}

struct ArtifactRepositoryFixture: Sendable {
    let root: URL
    let installation = InstallationID(UUID())
    let schemaID = StoreSchemaID(rawValue: UUID())
    let rootID = UUID()
    let scope: Scope
    let settings: SettingScope
    let generations: ContextGenerations
    let team: AccountTeamScope?
    let schema: StoreSchema
    let files: ProtectedFileStore
    private let source = ArtifactFixtureSource()
    let settingID: SettingID
    let clock = ArtifactRepositoryClock()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 10_000_000_000))

    init(teamScoped: Bool = false) throws {
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
        let candidate = configured ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let path = candidate.hasPrefix("/var/") ? "/private" + candidate : candidate
        root = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("m08-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        team = teamScoped ? try AccountTeamScope(installationID: installation, accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            teamID: .init("FIXTUREM08"), teamGeneration: .init(rawValue: 1)) : nil
        scope = try team?.scope ?? Scope(installationID: installation)
        generations = team?.generations ?? ContextGenerations()
        settings = try SettingScope(identity: scope)
        settingID = try SettingID("SET-001")
        schema = try StoreSchema(id: schemaID, version: PrivateStore.artifactWriterSchemaVersion, minimumReadableVersion: 1)
        files = ProtectedFileStore(rootURL: root.appendingPathComponent("files"), installationID: installation,
                                  sourceAccess: source, clock: clock)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func open(version: UInt32? = nil, fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        let selected = try StoreSchema(id: schemaID, version: version ?? schema.version, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock, fault: fault)
        guard case .ready = try await store.open(selected) else { throw CocoaError(.fileReadCorruptFile) }
        return store
    }

    func owner(_ store: PrivateStore) -> ArtifactsRepository {
        ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID, clock: clock)
    }

    func configuration(_ store: PrivateStore, owner: ArtifactsRepository,
                       authority: (any ConfigurationRetentionAuthority)? = nil) throws -> ConfigurationRepository {
        let definition = try SettingDefinition(id: settingID, valueKind: .string,
            defaultValue: .value(SettingValue(string: "initial")), businessOwner: .application, scopes: [.global],
            migration: .versionedRevalidation, effect: .none, transition: .none, requiresExplicitAuthorization: false)
        let settingsSchema = try SettingSchema(descriptors: [SettingDescriptor(definition: definition)])
        return ConfigurationRepository(store: store, schema: schema, settingSchema: settingsSchema,
            currentGenerations: generations, clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope: generations], clock: clock),
            artifactReader: owner, retentionAuthority: authority ?? owner)
    }

    func newOperation() -> OperationIdentity {
        OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    }

    func revision(_ store: PrivateStore) async throws -> StoreRevision {
        try await store.revision(for: scope, generations: generations)
    }

    func place(_ bytes: Data, operation: OperationIdentity, kind: String = "ipa",
               manifest: ManifestID? = nil, in targetScope: Scope? = nil) async throws -> (ArtifactRef, ProtectedFileReference) {
        let scope = targetScope ?? self.scope
        let id = UUID()
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init(kind)),
                                       byteCount: UInt64(bytes.count), manifestID: manifest, storageReferenceID: id)
        source.set(bytes, for: id)
        let stage = try ProtectedFileStage(id: id, source: .artifact(artifact), operation: operation,
            scope: scope, generations: generations, digest: digest, byteCount: UInt64(bytes.count), deadline: deadline)
        let authorization = try FileScope(rootID: rootID, owner: .artifacts, operation: operation, scope: scope,
            generations: generations, allowedActions: [.write, .rename], deadline: deadline)
        let staged = try await files.files(.stage(stage), authorization: authorization)
        guard case .staged(let file) = staged.outcome else { throw CocoaError(.fileWriteUnknown) }
        let receipt = try await files.files(.promote(file, expectedRevision: file.revision), authorization: authorization)
        guard case .promoted(let file) = receipt.outcome else { throw CocoaError(.fileWriteUnknown) }
        return (artifact, file)
    }
}

struct ArtifactRepositoryClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private final class ArtifactFixtureSource: ProtectedFileSourceAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [UUID: Data] = [:]

    func set(_ bytes: Data, for id: UUID) { lock.withLock { data[id] = bytes } }

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source,
              let bytes = lock.withLock({ data[artifact.storageReferenceID] }) else { throw CocoaError(.fileReadNoSuchFile) }
        try bytes.withUnsafeBytes(body)
    }
}

extension BSTART0001Tests {
    func testLegacyMetadataDoesNotGrantOwnershipAndExactBindingMigratesIt() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let old = try await fixture.open(version: PrivateStore.provisioningWriterSchemaVersion)
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Data("legacy-private-ipa".utf8), operation: operation)
        let legacy = try OwnerMutationPlan(id: UUID(), owner: .artifacts, operation: operation,
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline, mutations: [.upsert(.artifact(artifact))])
        let first = try await old.commit(.ownerChanges(legacy), expectedRevision: fixture.revision(old))
        XCTAssertEqual(first.disposition, .committed)
        try await old.close()

        let upgraded = try await fixture.open()
        let owner = fixture.owner(upgraded)
        let incomplete = try await owner.inventory(fixture.query(upgraded))
        guard case .incomplete(.unknownOwner) = incomplete.end else { return XCTFail("Legacy bytes have no exact owner proof") }
        await assertFailure(.staleGeneration) {
            _ = try await owner.acquire(fixture.readRequest(artifact, operation: operation))
        }
        let legacyRow = try await owner.historical(.artifact(artifact.id), scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(legacyRow?.record, .artifact(artifact))
        await assertFailure(.userRejected) {
            _ = try await upgraded.commit(.ownerChanges(legacy), expectedRevision: fixture.revision(upgraded))
        }
        let repaired = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        let migration = try await owner.publish(repaired, operation: operation, expected: fixture.revision(upgraded),
            batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(migration.disposition, .committed)
        let coverage = try await owner.inventory(fixture.query(upgraded))
        guard case .complete = coverage.end else { return XCTFail("Expected exact coverage") }
        XCTAssertEqual(coverage.entries.count, 1)
        XCTAssertEqual(coverage.entries.first?.resource.reference, .file(file))
        try await upgraded.close()
    }

    func testDownloadingOnlyAdvancesExactImmutableOriginAndValidator() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let input = DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: try digest(22)))
        let bytes = Data("complete-archive-body".utf8)
        let expected = try ArtifactContentDigest(digest: .init(bytes: Data(SHA256.hash(data: bytes))))
        let origin = try digest(23)
        let validator = try digest(24)
        let deadline = OperationDeadline(instant: Date().addingTimeInterval(120))
        let redirect = try digest(25)
        func checkpoint(_ check: ByStoreDomain.SHA256Digest, completed: Bool) throws -> ArtifactDownloadCheckpoint {
            try ArtifactDownloadCheckpoint(identity: input, source: origin, redirects: [redirect],
                strongValidator: check, expectedDigest: expected, expectedBytes: UInt64(bytes.count),
                releaseID: nil, completed: completed, deadline: deadline)
        }
        let progress = try checkpoint(validator, completed: false)
        XCTAssertTrue(progress.matchesResume(identity: input, source: origin, redirects: [redirect],
                                             strongValidator: validator, at: Date()))
        XCTAssertFalse(progress.matchesResume(identity: input, source: origin, redirects: [],
                                              strongValidator: validator, at: Date()))
        XCTAssertFalse(progress.matchesResume(identity: input, source: origin, redirects: [redirect],
                                              strongValidator: validator, at: deadline.instant))
        let (_, priorFile) = try await fixture.place(Data(bytes.prefix(5)), operation: operation)
        let prior = try ArtifactOwnershipRecord(subject: .download(progress), file: priorFile)
        _ = try await owner.publish(prior, operation: operation, expected: fixture.revision(store),
                                    batchID: UUID(), deadline: fixture.deadline)
        let (_, nextFile) = try await fixture.place(bytes, operation: operation)
        let previousRevision = try await fixture.revision(store)
        let misattributed = try ArtifactOwnershipRecord(subject: .download(checkpoint(digest(26), completed: true)), file: nextFile)
        await assertFailure(.conflictingIdentity) {
            _ = try await owner.publish(misattributed, operation: operation, expected: previousRevision,
                batchID: UUID(), deadline: fixture.deadline)
        }
        let preserved = try await owner.historical(prior.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(preserved?.record, .artifactOwnership(prior))
        let completed = try ArtifactOwnershipRecord(subject: .download(checkpoint(validator, completed: true)), file: nextFile)
        _ = try await owner.publish(completed, operation: operation, expected: previousRevision,
                                    batchID: UUID(), deadline: fixture.deadline)
        try await store.close()

        let reopened = try await fixture.open()
        let restored = try await fixture.owner(reopened).historical(completed.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(restored?.record, .artifactOwnership(completed))
        let coverage = try await fixture.owner(reopened).inventory(fixture.query(reopened))
        XCTAssertEqual(coverage.entries.map(\.resource.reference), [.file(nextFile)])
        try await reopened.close()
    }

    func testOwnerAndReadHoldsPreventReleaseUntilExactDurableRetirement() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let (parent, file) = try await fixture.place(Data("immutable-inspected-input".utf8), operation: operation)
        let acquired = try ArtifactOwnershipRecord(subject: .acquired(parent), file: file)
        let first = try await owner.publish(acquired, operation: operation, expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        let acquiredRevision = try XCTUnwrap(first.resultingRevision).value
        let lease = try await owner.acquire(fixture.readRequest(parent, operation: operation))
        await assertFailure(.userRejected) {
            _ = try await owner.retire(acquired.key, operation: fixture.newOperation(), expected: fixture.revision(store),
                expectedRecordRevision: acquiredRevision, batchID: UUID(), deadline: fixture.deadline)
        }
        try await owner.release(lease)
        let manifest = try sampleManifest(parent)
        let inspected = try ArtifactOwnershipRecord(subject: .inspected(manifest, parent: parent), file: file)
        _ = try await owner.publish(inspected, operation: fixture.newOperation(), expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        await assertFailure(.userRejected) {
            _ = try await owner.retire(acquired.key, operation: fixture.newOperation(), expected: fixture.revision(store),
                expectedRecordRevision: acquiredRevision, batchID: UUID(), deadline: fixture.deadline)
        }
        let saved = try await owner.historical(inspected.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(saved?.record, .artifactOwnership(inspected))
        _ = try await owner.retire(inspected.key, operation: fixture.newOperation(), expected: fixture.revision(store),
            expectedRecordRevision: XCTUnwrap(saved).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        let tombstone = try await owner.historical(inspected.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        let emptied = try await owner.purgeRetired(inspected.key, operation: fixture.newOperation(), expected: fixture.revision(store),
            expectedRecordRevision: XCTUnwrap(tombstone).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(emptied.disposition, .committed)
        let stillOwned = try await owner.historical(acquired.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(stillOwned?.record, .artifactOwnership(acquired))
        let retired = try await owner.retire(acquired.key, operation: fixture.newOperation(), expected: fixture.revision(store),
            expectedRecordRevision: acquiredRevision, batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(retired.disposition, .committed)
        await assertFailure(.staleGeneration) {
            _ = try await owner.acquire(fixture.readRequest(parent, operation: operation))
        }
        try await store.close()
    }

    func testUnknownCommitReconcilesOnlyExactDurablePublication() async throws {
        for fault in [PrivateStoreFault.unknownBeforeSave, .unknownAfterSave] {
            let fixture = try ArtifactRepositoryFixture()
            defer { fixture.cleanup() }
            let store = try await fixture.open(fault: fault)
            let owner = fixture.owner(store)
            let operation = fixture.newOperation()
            let (artifact, file) = try await fixture.place(Data("private-uncertain-original".utf8), operation: operation)
            let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
            let initial = try await fixture.revision(store)
            let result = try await owner.publish(record, operation: operation, expected: initial,
                batchID: UUID(), deadline: fixture.deadline)
            let persisted = try await owner.historical(record.key, scope: fixture.scope,
                generations: fixture.generations, deadline: fixture.deadline)
            if fault == .unknownAfterSave {
                XCTAssertEqual(result.disposition, .committed)
                XCTAssertEqual(persisted?.record, .artifactOwnership(record))
            } else {
                guard case .unknown(let failure) = result.disposition else { return XCTFail("Expected uncertain outcome") }
                XCTAssertEqual(failure.retry, .afterReconciliation)
                XCTAssertNil(persisted)
                let revision = try await fixture.revision(store)
                XCTAssertEqual(revision, initial)
            }
            try await store.close()
        }
    }

    func testAbandonmentIsExactDurableAndIdempotentWithoutDeletingOriginal() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let base = try await fixture.configuration(store, owner: owner).snapshot(fixture.settings)
        let candidate = try fixture.candidate(base, operation: operation)
        let (artifact, file) = try await fixture.place(JSONEncoder().encode(candidate), operation: operation, kind: "cfg")
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        _ = try await owner.publish(record, operation: operation, expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        let lease = try await owner.acquire(fixture.readRequest(artifact, operation: operation))
        let request = try ConfigurationRetentionRequest(lease: lease, action: .retain, operation: operation,
            scope: fixture.settings, generations: fixture.generations)
        await assertFailure(.userRejected) { _ = try await owner.authorize(request) }
        _ = try await owner.readCandidate(lease)
        let approval = try await owner.authorize(request)
        let initial = try await owner.inventory(fixture.query(store, family: .configurationRetainedArtifacts))
        XCTAssertEqual(initial.entries.count, 1)
        try await owner.release(lease)
        try await owner.abandon(approval)
        let after = try await fixture.revision(store)
        try await owner.abandon(approval)
        let idempotent = try await fixture.revision(store)
        XCTAssertEqual(after, idempotent)
        let current = try await owner.inventory(fixture.query(store, family: .configurationRetainedArtifacts))
        XCTAssertTrue(current.entries.isEmpty)
        let original = try await owner.historical(record.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(original?.record, .artifactOwnership(record))
        let renewed = try await owner.acquire(fixture.readRequest(artifact, operation: operation))
        _ = try await owner.readCandidate(renewed)
        let retry = try ConfigurationRetentionRequest(lease: renewed, action: .retain, operation: operation,
            scope: fixture.settings, generations: fixture.generations)
        await assertFailure(.staleGeneration) { _ = try await owner.authorize(retry) }
        try await owner.release(renewed)
        for value in [String(describing: approval), String(reflecting: approval), String(reflecting: original)] {
            XCTAssertFalse(value.contains(file.id.uuidString))
            XCTAssertFalse(value.contains("private-complete-hold"))
        }
        try await store.close()
    }

    private func sampleManifest(_ artifact: ArtifactRef) throws -> BundleManifest {
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        let app = OriginalBundleID("org.example.privateartifact")
        let main = try ManifestTarget(path: path, kind: .mainApplication, originalBundleID: app,
            executablePath: .init(rawValue: "Payload/Private.app/Private"), executableDigest: digest(31),
            infoPlistDigest: digest(32), resources: [], byteCount: 12)
        return try BundleManifest(id: .init(digest: digest(33)), artifactID: artifact.id, revision: 1,
            originalMainBundleID: app, targets: [main], platform: .init("ios"), expandedByteCount: 12)
    }

    private func assertFailure(_ expected: FailureCode, _ call: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await call()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, expected, file: file, line: line)
        }
    }
}

private extension ArtifactRepositoryFixture {
    func candidate(_ base: ConfigSnapshot, operation: OperationIdentity) throws -> ConfigurationCandidate {
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: base.revision, generations: generations,
            deadline: .init(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        return try ConfigurationCandidate(scope: settings, baseSnapshotID: base.id,
            context: context, entries: [SettingCandidateEntry(identifier: settingID.rawValue, value: .string("admitted"))])
    }

    func readRequest(_ artifact: ArtifactRef, operation: OperationIdentity,
                     deadline: MonotonicDeadline? = nil) throws -> ConfigurationArtifactReadRequest {
        try ConfigurationArtifactReadRequest(artifact: artifact, operation: operation, scope: settings,
                                              generations: generations, deadline: deadline ?? self.deadline)
    }

    func query(_ store: PrivateStore, family: RecoveryResourceFamily = .artifactFiles,
               after: RecoveryInventoryCursor? = nil) async throws -> RecoveryInventoryRequest {
        let view = try await ResourceRecoveryView(id: UUID(), revision: store.recoveryStoreRevision(schema: schema), deadline: deadline)
        let partition = try RecoveryPartition(family: family, scope: scope, storage: .files(rootID: rootID))
        return try RecoveryInventoryRequest(query: .init(view: view, target: .owner(partition)), after: after)
    }
}

extension BSTART0001Tests {
    func testSameContentCanBelongToDistinctScopesWithoutCrossScopeRead() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let otherScope = try Scope(installationID: fixture.installation, accountID: .init(UUID()))
        let otherSettingScope = try SettingScope(identity: otherScope)
        let firstOperation = fixture.newOperation()
        let secondOperation = fixture.newOperation()
        let data = Data("same-bytes-two-authorizations".utf8)
        let (first, file) = try await fixture.place(data, operation: firstOperation)
        let (second, otherFile) = try await fixture.place(data, operation: secondOperation, in: otherScope)
        XCTAssertEqual(first.id, second.id)
        let firstRecord = try ArtifactOwnershipRecord(subject: .acquired(first), file: file)
        let secondRecord = try ArtifactOwnershipRecord(subject: .acquired(second), file: otherFile)
        XCTAssertNotEqual(firstRecord.key, secondRecord.key)
        _ = try await owner.publish(firstRecord, operation: firstOperation, expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        _ = try await owner.publish(secondRecord, operation: secondOperation,
            expected: store.revision(for: otherScope, generations: fixture.generations),
            batchID: UUID(), deadline: fixture.deadline)
        let wrong = try ConfigurationArtifactReadRequest(artifact: first, operation: firstOperation, scope: otherSettingScope,
            generations: fixture.generations, deadline: fixture.deadline)
        await assertFailure(.staleGeneration) { _ = try await owner.acquire(wrong) }
        let right = try ConfigurationArtifactReadRequest(artifact: second, operation: secondOperation, scope: otherSettingScope,
            generations: fixture.generations, deadline: fixture.deadline)
        let granted = try await owner.acquire(right)
        XCTAssertEqual(granted.protectedFile, otherFile)
        try await owner.release(granted)

        let expired = try fixture.readRequest(first, operation: firstOperation, deadline: .init(instant: fixture.clock.now()))
        await assertFailure(.deadlineExceeded) { _ = try await owner.acquire(expired) }
        let active = try await owner.acquire(fixture.readRequest(first, operation: firstOperation))
        await assertFailure(.invalidInput) { _ = try await owner.readCandidate(active) }
        try await owner.release(active)
        try await store.close()
    }

    func testConfigurationWriterRejectsApprovalWithoutOriginalDurableRecord() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let configuration = try fixture.configuration(store, owner: owner, authority: UnrecordedArtifactAuthority())
        let before = try await configuration.snapshot(fixture.settings)
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(JSONEncoder().encode(fixture.candidate(before, operation: operation)),
                                                       operation: operation, kind: "cfg")
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        _ = try await owner.publish(record, operation: operation, expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        let plan = try await configuration.importCandidate(artifact, scope: fixture.settings)
        let revision = try await fixture.revision(store)
        await assertFailure(.staleGeneration) { _ = try await configuration.commit(plan) }
        let lastGood = try await configuration.snapshot(fixture.settings)
        XCTAssertEqual(lastGood, before)
        let after = try await fixture.revision(store)
        XCTAssertEqual(after, revision)
        try await store.close()
    }
}

private struct UnrecordedArtifactAuthority: ConfigurationRetentionAuthority {
    func authorize(_ request: ConfigurationRetentionRequest) throws -> ConfigurationRetentionApproval {
        try ConfigurationRetentionApproval(id: UUID(), request: request,
            authorityRegistrationID: UUID(), authorityInstanceID: UUID(), authorityRevision: 1,
            expiresAt: Date().addingTimeInterval(60))
    }
    func abandon(_ approval: ConfigurationRetentionApproval) {}
}

extension BSTART0001Tests {
    func testVerifiedOutputReopensWithExactInputsAndRetainsItsOriginal() async throws {
        let fixture = try ArtifactRepositoryFixture(teamScoped: true)
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let sourceOperation = fixture.newOperation()
        let (source, sourceFile) = try await fixture.place(Data("original-bytes".utf8), operation: sourceOperation)
        let acquired = try ArtifactOwnershipRecord(subject: .acquired(source), file: sourceFile)
        _ = try await owner.publish(acquired, operation: sourceOperation, expected: fixture.revision(store),
                                    batchID: UUID(), deadline: fixture.deadline)
        let manifest = try sampleManifest(source)
        let inspected = try ArtifactOwnershipRecord(subject: .inspected(manifest, parent: source), file: sourceFile)
        _ = try await owner.publish(inspected, operation: fixture.newOperation(), expected: fixture.revision(store),
                                    batchID: UUID(), deadline: fixture.deadline)

        let operation = fixture.newOperation()
        let plan = try sampleSigningPlan(fixture, operation: operation, source: source, manifest: manifest)
        let inputs = ArtifactSigningInputs(plan)
        let outputManifest = try ManifestID(digest: digest(61))
        let (output, outputFile) = try await fixture.place(Data("signed-output".utf8), operation: operation,
                                                          kind: "signed-ipa", manifest: outputManifest)
        let id = SigningArtifactID(recordID: .init(UUID()), contentDigest: .init(digest: output.id.digest.digest))
        let pending = try SigningArtifact(id: id, artifact: output, plan: plan)
        let staged = try ArtifactOwnershipRecord(subject: .signed(pending, inputs: inputs, parent: sourceFile), file: outputFile)
        _ = try await owner.publish(staged, operation: operation, expected: fixture.revision(store),
                                    batchID: UUID(), deadline: fixture.deadline)
        let policy = try VerificationPolicy(revision: 1)
        let findings = try policy.requiredDimensions.map { dimension in
            try VerificationFinding(dimension: dimension, status: .passed,
                evidence: RedactedEvidence(level: .cryptographicallyVerified, actualDigest: outputFile.digest))
        }
        let report = try VerificationReport(artifact: output, policy: policy, findings: findings)
        let verified = try pending.recording(report)
        let final = try ArtifactOwnershipRecord(subject: .signed(verified, inputs: inputs, parent: sourceFile), file: outputFile)
        _ = try await owner.publish(final, operation: operation, expected: fixture.revision(store),
                                    batchID: UUID(), deadline: fixture.deadline)
        try await store.close()

        let reopened = try await fixture.open()
        let restored = fixture.owner(reopened)
        let historical = try await restored.historical(final.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertEqual(historical?.record, .artifactOwnership(final))
        XCTAssertEqual(verified.artifact.manifestID, outputManifest)
        XCTAssertNotEqual(outputManifest, verified.inputManifestID)
        XCTAssertTrue(verified.isLocallyVerified)
        let references = try await restored.inventory(fixture.query(reopened))
        XCTAssertEqual(references.entries.filter { $0.resource.reference == .file(sourceFile) }.count, 3)
        XCTAssertEqual(references.entries.filter { $0.resource.reference == .file(outputFile) }.count, 1)
        // Removing the inspection metadata does not remove the verified output's original.
        let prior = try await restored.historical(inspected.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        _ = try await restored.retire(inspected.key, operation: fixture.newOperation(), expected: fixture.revision(reopened),
            expectedRecordRevision: XCTUnwrap(prior).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        let tombstone = try await restored.historical(inspected.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        _ = try await restored.purgeRetired(inspected.key, operation: fixture.newOperation(), expected: fixture.revision(reopened),
            expectedRecordRevision: XCTUnwrap(tombstone).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        let original = try await restored.historical(acquired.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        await assertFailure(.userRejected) {
            _ = try await restored.retire(acquired.key, operation: fixture.newOperation(), expected: fixture.revision(reopened),
                expectedRecordRevision: XCTUnwrap(original).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        }
        try await reopened.close()
    }

    private func sampleSigningPlan(_ fixture: ArtifactRepositoryFixture, operation: OperationIdentity,
                                   source: ArtifactRef, manifest: BundleManifest) throws -> SigningPlan {
        let team = try XCTUnwrap(fixture.team)
        let key = AccountTeamKey(accountID: team.accountID, appleTeamID: try XCTUnwrap(team.teamID))
        let certificate = try CertificateID(digest: digest(62))
        let profileDigest = try ProfilePlanDigest(digest: digest(63))
        let artifactDigest = try ArtifactPlanDigest(digest: digest(64))
        let now = Date()
        let profileID = try ProfileID(digest: digest(65))
        let profile = try ProvisioningProfile(profileID: profileID, profileUUID: UUID(),
            accountTeam: key, bundlePattern: .exact(.init("org.example.privateartifact")), createdAt: now,
            expiresAt: now.addingTimeInterval(300), certificateIDs: [certificate], deviceIdentifiers: [],
            appGroups: [], capabilities: [], entitlements: .init(entries: []),
            signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: profileID, evidenceLevel: .cryptographicallyVerified, verifiedAt: now),
            externalRevision: nil)
        let effectID = EffectID(rawValue: UUID())
        let subjects: [EvidenceSubjectID] = [.team(key), .profile(profileID)]
        let intent = OperationEffectIntent(operationID: operation.operationID, effectID: effectID,
            attemptID: operation.attemptID, planVersion: .init(revision: 1, digest: profileDigest.digest),
            kind: .profileMutation, scope: fixture.scope, generations: fixture.generations, subjectIDs: subjects,
            desiredDigest: profileID.digest, priorDigest: nil, deadline: fixture.deadline, requiresObservation: true)
        let effect = EffectReceipt(operationID: operation.operationID, effectID: effectID,
            scope: fixture.scope, generations: fixture.generations, subjectIDs: subjects, recordedAt: now,
            certainty: .confirmed, evidence: .init(level: .serviceAcknowledged, actualDigest: profileID.digest))
        let observation = Observation(id: .init(rawValue: UUID()), operationID: operation.operationID,
            effectID: effectID, scope: fixture.scope, generations: fixture.generations, subjectIDs: subjects,
            observedAt: now, evidence: .init(level: .independentlyObserved, actualDigest: profileID.digest))
        let receipt = try ProvisioningReceipt(operation: operation, scope: team, outcome: .confirmed,
            certainty: .confirmed, recovery: .none, intents: [intent], effects: [effect], observations: [observation])
        let profiles = try ProfileSet(scope: team, operation: operation, planRevision: profileDigest, revision: 1,
            assignments: [.init(targetPath: manifest.targets[0].path, profile: profile)], receipt: receipt)
        let identity = try IdentitySelection(identityID: .init(UUID()), signingKey: SigningIdentityKey(
            certificateID: certificate, keyID: .init(UUID()), publicKeyFingerprint: .init(digest: digest(66)), accountTeam: key
        ), keyOwner: .team(key), keyGenerations: ContextGenerations(account: team.generations.account, team: team.generations.team),
            policy: .init(use: .appleService, requiresTrustedIssuer: false,
                          requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let context = try FrozenContext(operationID: operation.operationID, scope: fixture.scope,
            configurationRevision: .init(rawValue: 1), generations: fixture.generations,
            deadline: .init(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground,
            planDigests: .init(artifact: artifactDigest, profile: profileDigest))
        return try SigningPlan(operation: operation, context: context, originalArtifact: source, manifest: manifest,
            artifactPlanDigest: artifactDigest, profileSet: profiles, identitySelection: identity, enginePolicyRevision: 7)
    }

    func testJournalHoldAndStaleInventoryNeverAuthorizeCleanup() async throws {
        let fixture = try ArtifactRepositoryFixture(teamScoped: true)
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Data("pinned-before-dispatch".utf8), operation: operation)
        let acquired = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        _ = try await owner.publish(acquired, operation: operation, expected: fixture.revision(store),
            batchID: UUID(), deadline: fixture.deadline)
        let read = try await owner.historical(acquired.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        let scope = try await fixture.query(store)
        let before = try await owner.inventory(scope)
        XCTAssertEqual(before.entries.count, 1)
        let installer = fixture.newOperation()
        let context = try FrozenContext(operationID: installer.operationID, scope: fixture.scope,
            configurationRevision: .init(rawValue: 1), generations: fixture.generations,
            deadline: .init(instant: Date().addingTimeInterval(120)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .install, context: context, requestID: .init(UUID()),
            version: .init(revision: 1, digest: file.digest), deadline: fixture.deadline)
        let initial = try OperationSnapshot(plan: plan, attemptID: installer.attemptID)
        let partition = try RecoveryPartition(family: .artifactFiles, scope: fixture.scope, storage: .files(rootID: fixture.rootID))
        let resource = try RecoveryResource(partition: partition, reference: .file(file))
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement,
            recovery: JournalRecoveryMetadata(operationResources: .replace([resource])))
        await assertFailure(.staleGeneration) { _ = try await owner.inventory(scope) }
        await assertFailure(.userRejected) {
            _ = try await owner.retire(acquired.key, operation: fixture.newOperation(), expected: fixture.revision(store),
                expectedRecordRevision: XCTUnwrap(read).recordRevision, batchID: UUID(), deadline: fixture.deadline)
        }
        try await store.close()
    }
}

extension BSTART0001Tests {
    func testInventoryRequiresExactCursorAndTerminalCoverage() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let owner = fixture.owner(store)
        let capacity = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        for index in 0...capacity {
            let operation = fixture.newOperation()
            let (artifact, file) = try await fixture.place(Data("inventory-item-\(index)".utf8), operation: operation)
            let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
            _ = try await owner.publish(record, operation: operation, expected: fixture.revision(store),
                                        batchID: UUID(), deadline: fixture.deadline)
        }
        let first = try await fixture.query(store)
        let page = try await owner.inventory(first)
        XCTAssertEqual(page.entries.count, capacity)
        guard case .next(let continuation) = page.end else { return XCTFail("Expected continuation") }
        let repeatPage = try await owner.inventory(first)
        XCTAssertEqual(repeatPage, page)
        let forged = try RecoveryInventoryCursor(id: UUID(), query: first.query, scannedCount: UInt64(capacity),
                                                 inventoryRevision: first.query.view.revision.value)
        await assertFailure(.staleGeneration) {
            _ = try await owner.inventory(RecoveryInventoryRequest(query: first.query, after: forged))
        }
        let next = try RecoveryInventoryRequest(query: first.query, after: continuation)
        let last = try await owner.inventory(next)
        XCTAssertEqual(last.entries.count, 1)
        guard case .complete(let attestation) = last.end else { return XCTFail("Expected terminal coverage") }
        XCTAssertEqual(attestation.scannedCount, UInt64(capacity + 1))
        let repeatLast = try await owner.inventory(next)
        XCTAssertEqual(repeatLast, last)
        try await store.close()
    }
}

extension BSTART0001Tests {
    func testCancellationAndStoreRollbackPreserveOriginalWithoutPartialPublication() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open(fault: .failAfterFirstMutation)
        let owner = fixture.owner(store)
        let operation = fixture.newOperation()
        let (artifact, file) = try await fixture.place(Data("uncommitted-artifact".utf8), operation: operation)
        let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
        let revision = try await fixture.revision(store)
        await assertFailure(.cancelled) {
            _ = try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await owner.publish(record, operation: operation, expected: revision,
                                               batchID: UUID(), deadline: fixture.deadline)
            }.value
        }
        await assertFailure(.persistenceFailure) {
            _ = try await owner.publish(record, operation: operation, expected: revision,
                                        batchID: UUID(), deadline: fixture.deadline)
        }
        let last = try await fixture.revision(store)
        XCTAssertEqual(last, revision)
        let history = try await owner.historical(record.key, scope: fixture.scope,
            generations: fixture.generations, deadline: fixture.deadline)
        XCTAssertNil(history)
        let request = try await fixture.query(store)
        XCTAssertEqual(request.query.view.revision.value, 0)
        let snapshot = try await owner.inventory(request)
        XCTAssertTrue(snapshot.entries.isEmpty)
        guard case .complete(let summary) = snapshot.end else { return XCTFail("Expected complete empty inventory") }
        XCTAssertEqual(summary.query, request.query)
        XCTAssertEqual(summary.scannedCount, 0)
        XCTAssertGreaterThan(summary.inventoryRevision, 0)
        let retried = try await owner.publish(record, operation: operation, expected: revision,
                                             batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(retried.disposition, .committed)
        try await store.close()
    }
}

/// The catalog and artifact suites share real promoted-file and M17 fixtures.
@MainActor
final class BSTCAT0001Tests: XCTestCase {
    func testExactFeedIdentityImmutableSelectionAndTombstoneSurviveReopen() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        var store = try await fixture.open()
        var owner = try fixture.owner(store)
        let first = fixture.source()
        let other = fixture.source()
        try await fixture.add(first, to: owner, url: "https://first.example/private-source-token")
        try await fixture.add(other, to: owner, url: "https://other.example/private-source-token")
        let feed = try fixture.corpus(first, revision: 2)
        let sibling = try fixture.corpus(other, revision: 2)
        try await fixture.merge(feed, into: owner, previous: 1)
        try await fixture.merge(sibling, into: owner, previous: 1)

        let query = try fixture.query(feed)
        let matches = try await owner.releases(query)
        XCTAssertEqual(matches, feed.releases)
        let siblingQuery = try fixture.query(sibling)
        let neighboring = try await owner.releases(siblingQuery)
        XCTAssertEqual(neighboring, sibling.releases)
        XCTAssertEqual(neighboring.first?.key.sourceApplication.originalBundleID,
                       matches.first?.key.sourceApplication.originalBundleID)
        XCTAssertNotEqual(neighboring.first?.id, matches.first?.id)

        let release = try XCTUnwrap(matches.first)
        let selection = try TargetCompatibility(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS,
            platform: query.platform, catalogRevision: query.catalogRevision, context: query.context,
            download: DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: fixture.digest(17))))
        let spec = try await owner.select(release.id, target: selection, expected: fixture.revision(owner), batchID: UUID())
        XCTAssertEqual(spec.releaseID, release.id)
        XCTAssertEqual(spec.expectedDigest, release.contentDigest)
        let revised = try fixture.corpus(first, revision: 3, previous: feed, changedDescriptor: true)
        try await fixture.merge(revised, into: owner, previous: 2)
        await expect(.staleGeneration) { _ = try await owner.releases(query) }
        let current = try await owner.releases(fixture.query(revised))
        XCTAssertEqual(current, revised.releases)
        XCTAssertNotEqual(current.first?.key, release.key)
        let retireContext = try fixture.context(first)
        let removal = try await owner.remove(first, context: retireContext, expectedSourceRevision: 3,
                                             expected: fixture.revision(owner), batchID: UUID())
        XCTAssertEqual(removal.disposition, .committed)
        try await store.close()

        store = try await fixture.open()
        owner = try fixture.owner(store)
        let tombstone = try await owner.source(first, deadline: fixture.deadline)
        XCTAssertEqual(tombstone?.lastGood, revised.revision)
        XCTAssertEqual(tombstone?.tombstoned, true)
        XCTAssertEqual(tombstone?.generation.rawValue, 2)
        let recovered = try await owner.historicalSelection(operation: selection.context.operation, deadline: fixture.deadline)
        XCTAssertEqual(recovered, release)
        await expect(.unavailable) { _ = try await owner.releases(fixture.query(revised)) }
        let surviving = try await owner.releases(siblingQuery)
        XCTAssertEqual(surviving, sibling.releases)
        try await store.close()
    }

    func testRegistryConflictAndConcurrentCASPreserveOriginalIdentity() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let secondOwner = try fixture.owner(store)
        let first = fixture.source()
        let second = fixture.source()
        let base = try await fixture.revision(owner)
        async let left = captureCatalogResult { try await fixture.add(first, to: owner,
            url: "https://EXAMPLE.test:443/path/../feed?q=private-registry", expected: base) }
        async let right = captureCatalogResult { try await fixture.add(second, to: secondOwner,
            url: "https://example.test/feed?q=private-registry", expected: base) }
        let outcomes = await [left, right]
        XCTAssertEqual(outcomes.filter { if case .success = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(outcomes.compactMap { result -> FailureCode? in
            if case .failure(let failure) = result { return (failure as? Failure)?.code }
            return nil
        }, [.staleGeneration])
        let firstRecord = try await owner.source(first, deadline: fixture.deadline)
        let secondRecord = try await owner.source(second, deadline: fixture.deadline)
        XCTAssertNotEqual(firstRecord != nil, secondRecord != nil)
        let prior = try await fixture.revision(owner)
        await expect(.conflictingIdentity, excluding: ["private-registry"]) {
            try await fixture.add(fixture.source(), to: owner, url: "https://example.test/feed?q=private-registry")
        }
        let unchanged = try await fixture.revision(owner)
        XCTAssertEqual(prior, unchanged)
        let persisted = try XCTUnwrap(firstRecord ?? secondRecord)
        XCTAssertFalse(String(describing: persisted).contains("private-registry"))
        XCTAssertFalse(String(reflecting: persisted).contains("private-registry"))
        let context = try fixture.context(persisted.id)
        let noChange = try await owner.migrateURL(persisted.id, context: context, expectedSourceRevision: 1,
                                                 expected: prior, batchID: UUID())
        XCTAssertNil(noChange)
        try await store.close()
    }

    func testScopeGenerationCancellationAndDeadlineNeverPublish() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let id = fixture.source()
        try await fixture.add(id, to: owner)
        let corpus = try fixture.corpus(id, revision: 2)
        let base = try await fixture.revision(owner)
        let wrong = try Scope(installationID: .init(UUID()), sourceID: id)
        await expect(.staleGeneration) {
            _ = try await owner.merge(corpus, policy: FetchPolicy(context: fixture.context(id, scope: wrong), expectedRevision: 1),
                                      expected: base, batchID: UUID())
        }
        let stale = try fixture.context(id, generation: 8)
        await expect(.staleGeneration) {
            _ = try await owner.merge(corpus, policy: FetchPolicy(context: stale, expectedRevision: 1), expected: base, batchID: UUID())
        }
        let expired = try fixture.context(id, deadline: .init(instant: MonotonicInstant(uptimeNanoseconds: 10)))
        await expect(.deadlineExceeded) {
            _ = try await owner.merge(corpus, policy: FetchPolicy(context: expired, expectedRevision: 1), expected: base, batchID: UUID())
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await fixture.merge(corpus, into: owner, previous: 1)
        }
        await expect(.cancelled) { try await cancelled.value }
        let after = try await fixture.revision(owner)
        XCTAssertEqual(after, base)
        let source = try await owner.source(id, deadline: fixture.deadline)
        XCTAssertNil(source?.lastGood)
        try await store.close()
    }

    func testBadFeedAndMetadataOnlyTrustPreserveLastGood() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let id = fixture.source()
        try await fixture.add(id, to: owner, trust: .metadataOnly)
        let feed = try fixture.corpus(id, revision: 2)
        try await fixture.merge(feed, into: owner, previous: 1)
        let colliding = try fixture.corpus(id, revision: 3, previous: feed, changedURLWithoutDescriptor: true)
        await expect(.conflictingIdentity, excluding: ["private-feed-value"]) {
            try await fixture.merge(colliding, into: owner, previous: 2)
        }
        XCTAssertThrowsError(try CatalogCorpus(revision: feed.revision, schemaDigest: feed.schemaDigest,
            applications: feed.applications + feed.applications, releases: feed.releases))
        let context = try fixture.context(id)
        let failure = FailureClassification(domain: .transport, code: .transportFailure, phase: .acquiring,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead)
        let receipt = try await owner.recordFailure(failure, policy: FetchPolicy(context: context, expectedRevision: 2),
                                                    expected: fixture.revision(owner), batchID: UUID())
        XCTAssertEqual(receipt.disposition, .committed)
        let source = try await owner.source(id, deadline: fixture.deadline)
        XCTAssertEqual(source?.lastGood, feed.revision)
        XCTAssertEqual(source?.lastFailure, failure)
        let query = try fixture.query(feed)
        let fetched = try await owner.releases(query)
        XCTAssertEqual(fetched, feed.releases)
        let target = try TargetCompatibility(sourceApplication: query.sourceApplication, operatingSystem: query.targetOS,
            platform: query.platform, catalogRevision: query.catalogRevision, context: query.context,
            download: DownloadIdentity(downloadID: .init(UUID()), requestFingerprint: .init(digest: fixture.digest(17))))
        await expect(.userRejected) {
            _ = try await owner.select(feed.releases[0].id, target: target, expected: fixture.revision(owner), batchID: UUID())
        }
        try await store.close()
    }

    func testV19AppRequiresAuthoritativeFeedBeforeV20Adoption() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        let id = fixture.source()
        let feed = try fixture.corpus(id, revision: 2)
        let legacy = try fixture.corpus(id, revision: 1, previous: feed).applications[0]
        let previous = try await fixture.persistence.open()
        let scope = try fixture.context(id).scope
        let expected = try await previous.revision(for: scope, generations: ContextGenerations())
        let legacyBatch = try OwnerMutationPlan(id: UUID(), owner: .catalog, operation: fixture.persistence.newOperation(),
            scope: scope, generations: ContextGenerations(), deadline: fixture.deadline, mutations: [.upsert(.catalogApplication(legacy))])
        let initial = try await previous.commit(.ownerChanges(legacyBatch), expectedRevision: expected)
        XCTAssertEqual(initial.disposition, .committed)
        try await previous.close()

        let store = try await fixture.open()
        let owner = try fixture.owner(store)
        let absent = try await owner.source(id, deadline: fixture.deadline)
        XCTAssertNil(absent)
        try await fixture.add(id, to: owner)
        let wrongIdentity = try fixture.corpus(id, revision: 2)
        await expect(.conflictingIdentity) { try await fixture.merge(wrongIdentity, into: owner, previous: 1) }
        try await fixture.merge(feed, into: owner, previous: 1)
        let loaded = try await owner.application(legacy.key, context: fixture.context(id))
        XCTAssertEqual(loaded, feed.applications[0])
        let denied = try OwnerMutationPlan(id: UUID(), owner: .catalog, operation: fixture.persistence.newOperation(),
            scope: scope, generations: ContextGenerations(), deadline: fixture.deadline, mutations: [.upsert(.catalogApplication(legacy))])
        await expect(.userRejected) {
            _ = try await store.commit(.ownerChanges(denied), expectedRevision: store.revision(for: scope, generations: ContextGenerations()))
        }
        try await store.close()
    }

    func testCommitFaultsDoNotInventPublicationOrLoseTheOtherRows() async throws {
        for fault in [PrivateStoreFault.failAfterFirstMutation, .unknownBeforeSave, .unknownAfterSave] {
            let fixture = try CatalogRepositoryFixture()
            defer { fixture.persistence.cleanup() }
            let store = try await fixture.open(fault: fault)
            let owner = try fixture.owner(store)
            let id = fixture.source()
            switch fault {
            case .failAfterFirstMutation:
                await expect(.persistenceFailure) { try await fixture.add(id, to: owner) }
            case .unknownBeforeSave:
                let receipt = try await fixture.publish(id, to: owner)
                guard case .unknown(let failure) = receipt.disposition else { return XCTFail("Expected unknown outcome") }
                XCTAssertEqual(failure.retry, .afterReconciliation)
            default:
                try await fixture.add(id, to: owner)
            }
            let stored = try await owner.source(id, deadline: fixture.deadline)
            let revision = try await fixture.revision(owner)
            if fault == .unknownAfterSave {
                XCTAssertEqual(stored?.id, id)
                XCTAssertEqual(revision.value, 1)
            } else {
                XCTAssertNil(stored)
                XCTAssertEqual(revision.value, 0)
                try await fixture.add(id, to: owner)
            }
            try await store.close()
        }
    }

    func testCacheHoldReopensWithExactPhysicalBindingAndRefusesLiveRelease() async throws {
        let fixture = try CatalogRepositoryFixture()
        defer { fixture.persistence.cleanup() }
        var store = try await fixture.open()
        var owner = try fixture.owner(store)
        let id = fixture.source()
        try await fixture.add(id, to: owner)
        let feed = try fixture.corpus(id, revision: 2)
        try await fixture.merge(feed, into: owner, previous: 1)
        let primary = try fixture.context(id)
        let capacity = RecoveryInventoryPage<RecoveryOwnerReference>.capacity
        var references: [CatalogCacheReference] = []
        for iteration in 0...capacity / 2 {
            let request = try fixture.context(id)
            let (artifact, file) = try await fixture.persistence.place(Data("catalog-cache-private-\(iteration)".utf8),
                operation: request.operation, kind: "image", in: request.scope)
            let bound = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
            let acquisition = try await fixture.artifacts(store).publish(bound, operation: file.operation,
                expected: store.revision(for: file.scope, generations: file.generations), batchID: UUID(), deadline: fixture.deadline)
            XCTAssertEqual(acquisition.disposition, .committed)
            let input = try OriginalPayloadRequest(artifactID: artifact.id, byteCount: artifact.byteCount,
                operation: request.operation, scope: request.scope, generations: request.generations, deadline: fixture.deadline)
            let receipt = try await owner.holdCache(original: input, revision: feed.revision, heldRelease: feed.releases[0].key,
                context: request, expected: store.revision(for: file.scope, generations: file.generations), batchID: UUID())
            XCTAssertEqual(receipt.disposition, .committed)
            references.append(try CatalogCacheReference(sourceID: id, catalogRevision: feed.revision, artifact: artifact,
                                                       file: file, heldRelease: feed.releases[0].key))
        }
        let first = try XCTUnwrap(references.first)
        await expect(.userRejected) {
            _ = try await owner.releaseCache(first, context: primary,
                expected: store.revision(for: first.file.scope, generations: first.file.generations), batchID: UUID())
        }
        try await store.close()

        store = try await fixture.open()
        owner = try fixture.owner(store)
        let artifacts = fixture.artifacts(store)
        let view = try await ResourceRecoveryView(id: UUID(),
            revision: store.recoveryStoreRevision(schema: fixture.schema), deadline: fixture.deadline)
        let partition = try RecoveryPartition(family: .artifactFiles, scope: primary.scope,
                                              storage: .files(rootID: fixture.persistence.rootID))
        let request = try RecoveryInventoryRequest(query: .init(view: view, target: .owner(partition)))
        let page = try await artifacts.inventory(request)
        XCTAssertEqual(page.entries.count, capacity)
        guard case .next(let continuation) = page.end else { return XCTFail("Expected bounded traversal") }
        let last = try await artifacts.inventory(RecoveryInventoryRequest(query: request.query, after: continuation))
        guard case .complete(let attestation) = last.end else { return XCTFail("Expected complete owner coverage") }
        XCTAssertEqual(attestation.scannedCount, UInt64(references.count * 2))
        let all = page.entries + last.entries
        XCTAssertEqual(all.filter { $0.holder == .catalog }.count, references.count)
        XCTAssertEqual(all.filter { $0.holder == .artifacts }.count, references.count)
        for link in all where link.holder == .catalog {
            guard case .file(let physical) = link.resource.reference else { return XCTFail("Expected physical hold") }
            XCTAssertTrue(references.contains(where: { $0.file == physical }))
            XCTAssertEqual(link.committedRevision.scope, primary.scope)
        }

        let removal = try await owner.remove(id, context: primary, expectedSourceRevision: 2,
            expected: fixture.revision(owner), batchID: UUID())
        XCTAssertEqual(removal.disposition, .committed)
        await expect(.staleGeneration) { _ = try await artifacts.inventory(request) }
        let afterRemoval = try fixture.context(id, generation: 2)
        await expect(.unavailable) {
            let resolution = try await RecoveryHoldResolutionRequest(owner: .artifacts, resource: all[0].resource,
                subject: .operation(primary.operation), expectedStoreRevision: store.recoveryStoreRevision(schema: fixture.schema),
                resolutionAttemptID: UUID())
            _ = try await artifacts.authorizeHoldResolution(resolution)
        }
        let before = try await store.revision(for: first.file.scope, generations: first.file.generations)
        let released = try await owner.releaseCache(first, context: afterRemoval, expected: before, batchID: UUID())
        XCTAssertEqual(released.disposition, .committed)
        let remaining = try await artifacts.historical(.artifactOwner(scope: first.file.scope, generations: first.file.generations,
            subject: .acquired(first.artifact.id)), scope: first.file.scope, generations: first.file.generations, deadline: fixture.deadline)
        XCTAssertNotNil(remaining)
        try await store.close()
    }

    private func expect(_ code: FailureCode, excluding sentinel: [String] = [],
                        file: StaticString = #filePath, line: UInt = #line, _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected \(code)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            for value in sentinel {
                XCTAssertFalse(String(describing: failure).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: failure).contains(value), file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected untyped error \(error)", file: file, line: line)
        }
    }
}

private struct CatalogRepositoryFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let schema: StoreSchema
    var deadline: MonotonicDeadline { persistence.deadline }

    init() throws {
        persistence = try ArtifactRepositoryFixture()
        schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.catalogWriterSchemaVersion, minimumReadableVersion: 1)
    }

    func open(fault: PrivateStoreFault = .none) async throws -> PrivateStore {
        try await persistence.open(version: schema.version, fault: fault)
    }

    func artifacts(_ store: PrivateStore) -> ArtifactsRepository {
        ArtifactsRepository(store: store, schema: schema, files: persistence.files, rootID: persistence.rootID, clock: persistence.clock)
    }

    func owner(_ store: PrivateStore) throws -> CatalogRepository {
        try CatalogRepository(store: store, schema: schema, installationID: persistence.installation,
            artifacts: artifacts(store), clock: persistence.clock)
    }

    func revision(_ repository: CatalogRepository) async throws -> StoreRevision {
        try await repository.revision(deadline: deadline)
    }

    func source() -> SourceID { .init(UUID()) }

    func context(_ source: SourceID, scope: Scope? = nil, generation: UInt64 = 1,
                 deadline: MonotonicDeadline? = nil) throws -> CatalogRequestContext {
        try CatalogRequestContext(operation: persistence.newOperation(),
            scope: scope ?? Scope(installationID: persistence.installation, sourceID: source), generations: ContextGenerations(),
            sourceGeneration: .init(rawValue: generation), deadline: deadline ?? self.deadline)
    }

    func publish(_ id: SourceID, to owner: CatalogRepository, url: String = "https://example.test/feed",
                 trust: SourceTrustChoice = .metadataAndReleaseSelection, expected: StoreRevision? = nil) async throws -> CommitReceipt {
        let actual = try XCTUnwrap(URL(string: url))
        let normalized = try SourceURLIdentity(normalizing: actual)
        let request = try context(id)
        let candidate = try SourceCandidate(id: UUID(), revision: digest(1), requestIdentity: normalized, finalIdentity: normalized,
            redirects: [], schemaDigest: digest(2), declaredGroupID: SourceGroupID("example.group"),
            validation: SourceValidationReport(issues: []), context: request)
        let consent = try SourceConsent(decisionID: .init(UUID()), candidate: candidate, trustChoice: trust,
            context: request, expiresAt: deadline)
        let base: StoreRevision
        if let expected { base = expected } else { base = try await revision(owner) }
        return try await owner.add(id, originalURL: actual, candidate: candidate, consent: consent, expected: base, batchID: UUID())
    }

    func add(_ id: SourceID, to owner: CatalogRepository, url: String = "https://example.test/feed",
             trust: SourceTrustChoice = .metadataAndReleaseSelection, expected: StoreRevision? = nil) async throws {
        let result = try await publish(id, to: owner, url: url, trust: trust, expected: expected)
        if case .unknown(let error) = result.disposition { throw error }
    }

    func merge(_ corpus: CatalogCorpus, into owner: CatalogRepository, previous: UInt64) async throws {
        let request = try context(corpus.revision.sourceID)
        let receipt = try await owner.merge(corpus, policy: FetchPolicy(context: request, expectedRevision: previous),
                                            expected: revision(owner), batchID: UUID())
        if case .unknown(let error) = receipt.disposition { throw error }
    }

    func digest(_ value: UInt8) throws -> ByStoreDomain.SHA256Digest {
        try ByStoreDomain.SHA256Digest(bytes: Data(repeating: value, count: 32))
    }

    func corpus(_ source: SourceID, revision: UInt64, previous: CatalogCorpus? = nil, changedDescriptor: Bool = false,
                changedURLWithoutDescriptor: Bool = false) throws -> CatalogCorpus {
        let revision = try CatalogRevision(sourceID: source, revision: revision, sourceGeneration: .init(rawValue: 1),
                                           corpusDigest: digest(UInt8(revision)))
        let key = SourceApplicationKey(sourceID: source, originalBundleID: .init("example.catalog.same-bundle"))
        let app = try SourceApplication(id: previous?.applications.first?.id ?? .init(UUID()), key: key,
            revision: revision, name: CatalogText("Catalog Fixture"), pledge: CatalogPledgeMetadata(isRequired: true))
        let prior = previous?.releases.first
        let artifactURL = changedDescriptor || changedURLWithoutDescriptor
            ? "https://example.test/revised?q=private-feed-value" : "https://example.test/original?q=private-feed-value"
        let release = try ReleaseDescriptor(id: changedDescriptor ? .init(UUID()) : (prior?.id ?? .init(UUID())),
            sourceAppID: app.id, sourceApplication: key, track: .init("stable"), version: .init("1"), build: nil,
            platform: .init("ios"), descriptorDigest: ArtifactDescriptorDigest(digest: digest(changedDescriptor ? 6 : 5)),
            catalogRevision: revision, artifactURL: XCTUnwrap(URL(string: artifactURL)),
            contentDigest: ArtifactContentDigest(digest: digest(changedDescriptor ? 8 : 7)), expectedByteCount: 48,
            operatingSystems: CatalogOSRange(minimum: CatalogOSVersion("15")), feedOrder: 0)
        return try CatalogCorpus(revision: revision, schemaDigest: digest(2), applications: [app], releases: [release],
                                 validators: CatalogHTTPValidators(entityTag: "\"private-etag\"", lastModified: nil))
    }

    func query(_ corpus: CatalogCorpus) throws -> ReleaseQuery {
        let key = try XCTUnwrap(corpus.applications.first?.key)
        let scope = try Scope(installationID: persistence.installation, appID: .catalog(key), sourceID: key.sourceID)
        return try ReleaseQuery(sourceApplication: key, targetOS: CatalogOSVersion("15.0"), platform: .init("ios"),
                                catalogRevision: corpus.revision, context: context(key.sourceID, scope: scope))
    }
}

private func captureCatalogResult(_ action: @Sendable () async throws -> Void) async -> Result<Void, Error> {
    do {
        try await action()
        return .success(())
    } catch {
        return .failure(error)
    }
}
