@preconcurrency import CoreData
import Foundation
import XCTest
import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPST0008Tests: XCTestCase {
    func testVerifiedSnapshotResumesBeforeWriterUpgradeAndPreservesPrivateProjection() async throws {
        let fixture = try MigrationStartupFixture(version: PrivateStore.portalCertificateWriterSchemaVersion)
        let revision = try await fixture.writeProjection()
        let snapshot = try fixture.captureSnapshot()

        let binding = try PrivateStore.applicationStartup(rootURL: fixture.root, clock: fixture.clock)
        XCTAssertEqual(binding.installationID, fixture.installation)
        XCTAssertEqual(binding.schema.id, fixture.schema.id)
        guard case .ready(let upgraded) = try await binding.store.open(binding.schema) else {
            return XCTFail("An unchanged protected snapshot must be reconciled before the writer upgrade.")
        }
        XCTAssertEqual(upgraded.schemaVersion, PrivateStore.configurationWriterSchemaVersion)
        let steps = UInt64(upgraded.schemaVersion - fixture.schema.version)
        XCTAssertEqual(upgraded.value, revision.value + steps)
        let projection = try await binding.store.read(
            owner: .widgets, key: fixture.record.key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(projection, fixture.record)
        XCTAssertEqual(try Data(contentsOf: fixture.sharedProjection), fixture.sharedProjectionBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.fileURL.path))
        try await binding.store.close()

        let restarted = try PrivateStore.applicationStartup(rootURL: fixture.root, clock: fixture.clock)
        let readiness = try await restarted.store.open(restarted.schema)
        XCTAssertEqual(readiness.revision, upgraded)
        try await restarted.store.close()
    }

    func testUnchangedRevisionCannotProveChangedOwnerContentIsLastGood() async throws {
        let fixture = try MigrationStartupFixture(version: 1)
        _ = try await fixture.writeProjection()
        let snapshot = try fixture.captureSnapshot()
        let originalSnapshot = try Data(contentsOf: snapshot.fileURL)
        try fixture.changeOwnerPayloadWithoutChangingRevision()
        let changedStore = try Data(contentsOf: fixture.storeURL)

        let reopened = fixture.makeStore()
        let readiness = try await reopened.open(fixture.schema)
        XCTAssertEqual(readiness, .migrationRequired(actualVersion: fixture.schema.version))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: fixture.migrationDirectory)?.phase, .snapshotPrepared)
        XCTAssertEqual(try Data(contentsOf: fixture.storeURL), changedStore)
        XCTAssertEqual(try Data(contentsOf: snapshot.fileURL), originalSnapshot)
        try await reopened.close()
    }

    func testInterruptedMarkerCompletionRestoresScopeWithoutReapplyingUpgrade() async throws {
        let fixture = try MigrationStartupFixture(version: PrivateStore.portalCertificateWriterSchemaVersion)
        let initial = try await fixture.writeProjection()
        let destination = try StoreSchema(
            id: fixture.schema.id, version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1
        )
        let interrupted = fixture.makeStore(faults: StoreMigrationFaultPlan(point: .writerUpgradeAfterMarker))
        let result = try await interrupted.open(destination)
        XCTAssertNil(result.revision)
        XCTAssertEqual(try StoreMigrator.readAttempt(under: fixture.migrationDirectory)?.phase, .migrationInProgress)
        try await interrupted.close()

        let binding = try PrivateStore.applicationStartup(rootURL: fixture.root, clock: fixture.clock)
        let restored = try await binding.store.open(binding.schema)
        let steps = UInt64(destination.version - fixture.schema.version)
        XCTAssertEqual(restored.revision?.value, initial.value + steps)
        XCTAssertEqual(restored.revision?.scope, fixture.scope)
        XCTAssertEqual(restored.revision?.schemaVersion, destination.version)
        XCTAssertEqual(try StoreMigrator.readAttempt(under: fixture.migrationDirectory)?.phase, .completed)
        let projection = try await binding.store.read(
            owner: .widgets, key: fixture.record.key, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(projection, fixture.record)
        XCTAssertEqual(try Data(contentsOf: fixture.sharedProjection), fixture.sharedProjectionBytes)
        try await binding.store.close()
    }

    func testOlderWriterAndOtherInstallationCannotConsumePendingSnapshot() async throws {
        let fixture = try MigrationStartupFixture(version: PrivateStore.configurationWriterSchemaVersion)
        _ = try await fixture.writeProjection()
        _ = try fixture.captureSnapshot()
        let before = try StoreMigrator.readAttempt(under: fixture.migrationDirectory)
        let older = try StoreSchema(
            id: fixture.schema.id, version: PrivateStore.portalCertificateWriterSchemaVersion, minimumReadableVersion: 1
        )
        let downgraded = fixture.makeStore()
        let outcome = try await downgraded.open(older)
        XCTAssertEqual(outcome, .unsupportedSchema(actualVersion: fixture.schema.version))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: fixture.migrationDirectory), before)
        try await downgraded.close()

        let wrongInstallation = fixture.makeStore(installation: InstallationID(UUID()))
        guard case .corrupt(let failure) = try await wrongInstallation.open(fixture.schema) else {
            return XCTFail("An unrelated installation must never recover the stored projection.")
        }
        XCTAssertEqual(failure.code, .integrityFailure)
        XCTAssertFalse(String(reflecting: failure).contains(fixture.installation.rawValue.uuidString))
        XCTAssertEqual(try StoreMigrator.readAttempt(under: fixture.migrationDirectory), before)
        try await wrongInstallation.close()
    }
}

private final class MigrationStartupFixture {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("BSTPST0008-\(UUID().uuidString)", isDirectory: true)
    let installation = InstallationID(UUID())
    let generations = ContextGenerations()
    let clock = DeterministicTestClock(instant: MonotonicInstant(uptimeNanoseconds: 20))
    let schema: StoreSchema
    let scope: Scope
    let record: OwnerStoreRecord
    let sharedProjectionBytes = Data(#"{"schemaVersion":1,"applications":[]}"#.utf8)

    var root: URL { directory.appendingPathComponent("ApplicationSupport", isDirectory: true) }
    var storeURL: URL { root.appendingPathComponent(StoreMigrator.storeFileName) }
    var migrationDirectory: URL { root.appendingPathComponent(StoreMigrator.snapshotDirectoryName, isDirectory: true) }
    var sharedProjection: URL { directory.appendingPathComponent("WidgetGroup", isDirectory: true)
        .appendingPathComponent("projection.json") }

    init(version: UInt32) throws {
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: version, minimumReadableVersion: 1)
        scope = try Scope(installationID: installation)
        let generatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        record = .widgetProjection(try WidgetProjection(
            identity: WidgetProjectionIdentity(revision: ProjectionRevision(rawValue: 1), schemaVersion: 1),
            context: WidgetProjectionContext(
                scope: scope, scopeGeneration: ScopeGeneration(rawValue: 1), generations: generations
            ),
            generatedAt: generatedAt, expiresAt: generatedAt.addingTimeInterval(60), condition: .current,
            applications: [], operations: [], refresh: WidgetRefreshSummary(schedulingState: .notScheduled),
            supportedActions: []
        ))
        try FileManager.default.createDirectory(at: sharedProjection.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sharedProjectionBytes.write(to: sharedProjection)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func makeStore(installation: InstallationID? = nil, faults: StoreMigrationFaultPlan = .none) -> PrivateStore {
        PrivateStore(rootURL: root, installationID: installation ?? self.installation, clock: clock, migrationFaults: faults)
    }

    func writeProjection() async throws -> StoreRevision {
        let store = makeStore()
        let opened = try await store.open(schema)
        let initial = try XCTUnwrap(opened.revision)
        let batch = try OwnerMutationPlan(
            id: UUID(), owner: .widgets, operation: OperationIdentity(
                operationID: OperationID(UUID()), attemptID: AttemptID(UUID())
            ),
            scope: scope, generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100)),
            mutations: [.upsert(record)]
        )
        let committed = try await store.commit(.ownerChanges(batch), expectedRevision: initial)
        try await store.close()
        return try XCTUnwrap(committed.resultingRevision)
    }

    func captureSnapshot() throws -> StoreMigrationSnapshot {
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: root)
        defer { authority.close() }
        return try StoreMigrator.createProtectedSnapshot(
            of: storeURL, under: migrationDirectory, installationID: installation,
            schema: schema, model: PrivateStore.makeModel(), authority: authority
        )
    }

    /// Simulates conflicting on-disk fixture evidence while keeping the store revision unchanged.
    func changeOwnerPayloadWithoutChangingRevision() throws {
        let authority = try StoreMigrator.acquireExclusiveAuthority(in: root)
        defer { authority.close() }
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: PrivateStore.makeModel())
        let store = try coordinator.addPersistentStore(type: .sqlite, at: storeURL)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            let row = try XCTUnwrap(context.fetch(request).first)
            var payload = try XCTUnwrap(row.value(forKey: "payload") as? Data)
            payload.append(0x20)
            row.setValue(payload, forKey: "payload")
            try context.save()
            context.reset()
        }
        try coordinator.remove(store)
    }
}
