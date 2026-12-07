import CoreData
import Foundation
import XCTest
@testable import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0006PersistenceTests: XCTestCase {
    func testRegistryIsPersistedAsPairedType20WithoutChangingScalarCodecAndSurvivesRestart() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(empty.providerRegistry, .empty)
        let snapshots = try await repository.observeSnapshots(fixture.scope)
        var updates = snapshots.makeAsyncIterator()
        let observedInitial = try await updates.next()
        XCTAssertEqual(observedInitial, empty, "M02 observation begins with its validated current snapshot")

        let registry = try ProviderRegistrySnapshot(entries: [
            ProviderRegistryEntry(
                id: UUID(uuidString: "f47ac10b-58cc-4372-a567-0e02b2c3d479")!, name: "Primary",
                endpoint: ProviderRegistryEndpoint("https://provider.example/private-path")
            )
        ])
        let accepted = try await fixture.commit(registry, basedOn: empty, through: repository)
        XCTAssertEqual(accepted.providerRegistry, registry)
        XCTAssertEqual(accepted.revision.rawValue, 1)
        let observedCommit = try await updates.next()
        XCTAssertEqual(observedCommit, accepted, "Only the durable M02 commit is emitted")
        XCTAssertFalse(String(describing: accepted).contains("provider.example"))
        XCTAssertFalse(String(reflecting: accepted).contains("private-path"))

        let beforeClose = try XCTUnwrap(try fixture.configurationRows(type: 1).first)
        let companionBeforeClose = try XCTUnwrap(try fixture.configurationRows(type: 20).first)
        XCTAssertEqual(beforeClose.codecVersion, 1)
        XCTAssertEqual(companionBeforeClose.codecVersion, 1)
        XCTAssertEqual(companionBeforeClose.ownerCode, beforeClose.ownerCode)
        XCTAssertEqual(companionBeforeClose.scopeData, beforeClose.scopeData)
        XCTAssertEqual(companionBeforeClose.generationsData, beforeClose.generationsData)
        XCTAssertEqual(companionBeforeClose.operationData, beforeClose.operationData)
        XCTAssertEqual(companionBeforeClose.recordRevision, beforeClose.recordRevision)
        XCTAssertFalse(beforeClose.payload.range(of: Data("providerRegistry".utf8)) != nil,
                       "The CFG-v1 scalar payload must not gain registry fields.")
        XCTAssertFalse(String(decoding: beforeClose.payload, as: UTF8.self).contains("provider.example"))
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let restored = try await reopened.snapshot(fixture.scope)
        XCTAssertEqual(restored, accepted)
        XCTAssertEqual(try fixture.configurationRows(type: 1).first?.payload, beforeClose.payload)
        XCTAssertEqual(try fixture.configurationRows(type: 20).first?.payload, companionBeforeClose.payload)
        try await reopenedStore.close()
    }

    func testRegistryWriteFailureLeavesScalarSnapshotAndCompanionUnchanged() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let registry = try ProviderRegistrySnapshot(entries: [
            ProviderRegistryEntry.new(
                name: "Primary", endpoint: ProviderRegistryEndpoint("https://provider.example/")
            )
        ])
        let plan = try await fixture.preview(registry, basedOn: empty, through: repository)
        await store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await repository.commit(plan)
            XCTFail("A failed Core Data save must reject the paired update.")
        } catch {
            XCTAssertTrue(error is Failure)
        }

        let unchanged = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(unchanged, empty)
        XCTAssertTrue(try fixture.configurationRows(type: 1).isEmpty)
        XCTAssertTrue(try fixture.configurationRows(type: 20).isEmpty)
        try await store.close()
    }

    func testMissingOrCorruptRegistryCompanionFailsClosedWithoutRewritingScalarRecord() async throws {
        for corruption in CompanionCorruption.allCases {
            let fixture = try Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let store = fixture.makeStore()
            let repository = try fixture.makeRepository(store: store)
            let empty = try await repository.snapshot(fixture.scope)
            let registry = try ProviderRegistrySnapshot(entries: [
                ProviderRegistryEntry.new(
                    name: "Primary", endpoint: ProviderRegistryEndpoint("https://provider.example/")
                )
            ])
            _ = try await fixture.commit(registry, basedOn: empty, through: repository)
            let scalar = try XCTUnwrap(try fixture.configurationRows(type: 1).first)
            try await store.close()

            try fixture.corruptCompanion(corruption)
            let corruptedRows = try fixture.configurationRows(type: 20)
            switch corruption {
            case .missing:
                XCTAssertTrue(corruptedRows.isEmpty)
            case .malformed:
                XCTAssertEqual(corruptedRows.first?.payload, Data([0, 1, 2]))
            case .whitespaceOnlyName:
                XCTAssertEqual(corruptedRows.count, 1)
            }

            let reopenedStore = fixture.makeStore()
            let reopened = try fixture.makeRepository(store: reopenedStore)
            do {
                _ = try await reopened.snapshot(fixture.scope)
                XCTFail("A global scalar row without a valid type-20 companion must fail closed.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .integrityFailure)
            }
            XCTAssertEqual(try fixture.configurationRows(type: 1).first?.payload, scalar.payload)
            try await reopenedStore.close()
        }
    }

    func testOrphanType20CompanionIsRejectedOnOpenWithoutRewritingLastGoodSnapshot() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let registry = try ProviderRegistrySnapshot(entries: [
            ProviderRegistryEntry.new(
                name: "Primary", endpoint: ProviderRegistryEndpoint("https://provider.example/")
            )
        ])
        _ = try await fixture.commit(registry, basedOn: empty, through: repository)
        let lastGoodScalar = try XCTUnwrap(try fixture.configurationRows(type: 1).first?.payload)
        try await store.close()

        // Keep the valid pair and add a second well-formed type-20 row under an unrelated key.
        // ADR-029 requires unknown/orphan companions to fail closed, not to be ignored as inert.
        try fixture.addOrphanCompanion()
        let reopenedStore = fixture.makeStore()
        let opened = try await reopenedStore.open(fixture.schema(version: 4))
        if case .corrupt(let failure) = opened {
            XCTAssertEqual(failure.code, .integrityFailure)
        } else {
            XCTFail("An orphan type-20 companion must make V4 store opening fail closed; got \(opened).")
        }
        XCTAssertEqual(try fixture.configurationRows(type: 1).first?.payload, lastGoodScalar)
        XCTAssertEqual(try fixture.configurationRows(type: 20).count, 2)
        try await reopenedStore.close()
    }

    func testV1ThroughV4UpgradeCreatesEmptyCompanionAndPreservesV3AdmissionBytes() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        // Produce a genuine pre-registry scalar row with the V1 owner codec.
        let v1 = try fixture.schema(version: 1)
        let legacyStore = fixture.makeStore()
        guard case .ready = try await legacyStore.open(v1) else { return XCTFail("V1 store did not open.") }
        let legacySnapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(scope: fixture.scope.identity, schemaVersion: 1, revision: ConfigurationRevision(rawValue: 1)),
            scope: fixture.scope,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: fixture.settingID, scope: fixture.scope),
                value: try SettingValue(string: "v1-preserved"), businessOwner: .application
            )]
        )
        let operation = OperationIdentity(operationID: OperationID(fixture.id(1)), attemptID: AttemptID(rawValue: fixture.id(2)))
        let plan = try OwnerMutationPlan(
            id: operation.attemptID.rawValue, owner: .configuration, operation: operation,
            scope: fixture.scope.identity, generations: fixture.generations,
            deadline: MonotonicDeadline.after(nanoseconds: 10_000_000_000, using: fixture.clock),
            mutations: [.upsert(.configuration(legacySnapshot))]
        )
        let revision = try await legacyStore.revision(for: fixture.scope.identity, generations: fixture.generations)
        _ = try await legacyStore.commit(.ownerChanges(plan), expectedRevision: revision)
        try await legacyStore.close()
        let scalarPayloadBefore = try XCTUnwrap(try fixture.configurationRows(type: 1).first?.payload)

        // Migrate sequentially to V3, then seed a valid pending attempt and completed receipt
        // in the existing V3 control records. These records model evidence written by V3.
        let v3 = try fixture.schema(version: 3)
        let v3Store = fixture.makeStore()
        guard case .ready = try await v3Store.open(v3) else { return XCTFail("Sequential V1→V3 upgrade failed.") }
        try await v3Store.close()
        let v3Records = try fixture.seedV3AdmissionEvidence(schema: v3)
        XCTAssertEqual(v3Records.count, 2)

        // V4 open executes the canonical adjacent migration path and must not re-seed admission.
        let v4Store = fixture.makeStore()
        let v4Repository = try fixture.makeRepository(store: v4Store)
        let restored = try await v4Repository.snapshot(fixture.scope)
        XCTAssertEqual(restored.setting(fixture.settingID)?.value, try SettingValue(string: "v1-preserved"))
        XCTAssertEqual(restored.providerRegistry, .empty)
        XCTAssertNil(restored.applicationLaunchState, "Legacy V1 snapshots have no M01 launch metadata and remain readable.")
        let checkpoint = try await v4Store.configurationGenerationCheckpoint()
        XCTAssertEqual(checkpoint.state.writerVersion, 3)
        XCTAssertEqual(checkpoint.state.admissionRevision, 1)
        XCTAssertEqual(checkpoint.state.pending?.phase, .pending)
        XCTAssertEqual(checkpoint.state.pending?.intent.operation.attemptID, fixture.accountPendingAttempt)
        XCTAssertEqual(checkpoint.committedReceipts.count, 1)
        XCTAssertEqual(checkpoint.committedReceipts.first?.intent.operation.attemptID, fixture.deviceReceiptAttempt)

        let afterRows = try fixture.admissionRows()
        XCTAssertEqual(afterRows, v3Records, "V3 state and receipt bytes must remain exact through V3→V4.")
        XCTAssertEqual(try fixture.configurationRows(type: 1).first?.payload, scalarPayloadBefore)
        let scalarRow = try XCTUnwrap(try fixture.configurationRows(type: 1).first)
        let companion = try XCTUnwrap(try fixture.configurationRows(type: 20).first)
        XCTAssertEqual(companion.recordRevision, scalarRow.recordRevision)
        XCTAssertEqual(companion.scopeData, scalarRow.scopeData)
        XCTAssertEqual(companion.generationsData, scalarRow.generationsData)
        XCTAssertEqual(companion.operationData, scalarRow.operationData)

        let beforeDowngradeAttempt = try fixture.allRelevantRows()
        try await v4Store.close()
        let oldWriter = fixture.makeStore()
        let downgraded = try await oldWriter.open(v3)
        guard case .unsupportedSchema(actualVersion: 4) = downgraded else {
            return XCTFail("A V3 writer must refuse the V4 marker.")
        }
        XCTAssertEqual(try fixture.allRelevantRows(), beforeDowngradeAttempt)
        try await oldWriter.close()
    }

    func testV3ToV4PromotionInterruptionReconcilesExactAdmissionState() async throws {
        for faultPoint in [StoreMigrationFaultPoint.writerUpgradeBeforeMarker,
                           StoreMigrationFaultPoint.writerUpgradeAfterMarker] {
            let fixture = try Fixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }

            let v1 = try fixture.schema(version: 1)
            let legacyStore = fixture.makeStore()
            guard case .ready = try await legacyStore.open(v1) else {
                return XCTFail("V1 store did not open for \(faultPoint).")
            }
            let legacySnapshot = try ConfigSnapshot(
                id: ConfigSnapshotID(scope: fixture.scope.identity, schemaVersion: 1,
                                     revision: ConfigurationRevision(rawValue: 1)),
                scope: fixture.scope,
                settings: [ConfigurationSetting(
                    identity: SettingIdentity(id: fixture.settingID, scope: fixture.scope),
                    value: try SettingValue(string: "retained-before-interruption"), businessOwner: .application
                )]
            )
            let operation = OperationIdentity(
                operationID: OperationID(fixture.id(0x61)), attemptID: AttemptID(rawValue: fixture.id(0x62))
            )
            let plan = try OwnerMutationPlan(
                id: operation.attemptID.rawValue, owner: .configuration, operation: operation,
                scope: fixture.scope.identity, generations: fixture.generations,
                deadline: MonotonicDeadline.after(nanoseconds: 10_000_000_000, using: fixture.clock),
                mutations: [.upsert(.configuration(legacySnapshot))]
            )
            let revision = try await legacyStore.revision(for: fixture.scope.identity, generations: fixture.generations)
            _ = try await legacyStore.commit(.ownerChanges(plan), expectedRevision: revision)
            try await legacyStore.close()

            let v3 = try fixture.schema(version: 3)
            let v3Store = fixture.makeStore()
            guard case .ready = try await v3Store.open(v3) else {
                return XCTFail("V1→V3 upgrade failed for \(faultPoint).")
            }
            try await v3Store.close()
            let v3AdmissionRows = try fixture.seedV3AdmissionEvidence(schema: v3)

            let injected = fixture.makeStore(migrationFaults: StoreMigrationFaultPlan(point: faultPoint))
            guard case .migrationRequired = try await injected.open(fixture.schema(version: 4)) else {
                return XCTFail("The injected \(faultPoint) boundary must interrupt startup closed.")
            }
            try await injected.close()

            let inspection = try StoreMigrator.inspect(
                storeURL: fixture.root.appendingPathComponent(StoreMigrator.storeFileName),
                schema: fixture.schema(version: 4), installationID: fixture.installationID,
                model: PrivateStore.makeModel()
            )
            switch faultPoint {
            case .writerUpgradeBeforeMarker:
                guard case .versionMismatch(actualVersion: 3) = inspection else {
                    return XCTFail("Pre-marker interruption must leave the V3 marker authoritative.")
                }
            case .writerUpgradeAfterMarker:
                guard case .compatible = inspection else {
                    return XCTFail("Post-marker interruption must leave only the V4 marker promoted.")
                }
            default:
                XCTFail("Unexpected fault point.")
            }
            XCTAssertEqual(try fixture.admissionRows(), v3AdmissionRows)

            let recovered = fixture.makeStore()
            let repository = try fixture.makeRepository(store: recovered)
            let snapshot = try await repository.snapshot(fixture.scope)
            XCTAssertEqual(snapshot.setting(fixture.settingID)?.value,
                           try SettingValue(string: "retained-before-interruption"))
            XCTAssertEqual(snapshot.providerRegistry, .empty)
            let checkpoint = try await recovered.configurationGenerationCheckpoint()
            XCTAssertEqual(checkpoint.state.writerVersion, 3)
            XCTAssertEqual(checkpoint.state.admissionRevision, 1)
            XCTAssertEqual(checkpoint.state.pending?.phase, .pending)
            XCTAssertEqual(checkpoint.state.pending?.intent.operation.attemptID, fixture.accountPendingAttempt)
            XCTAssertEqual(checkpoint.committedReceipts.map { $0.intent.operation.attemptID },
                           [fixture.deviceReceiptAttempt])
            XCTAssertEqual(try fixture.admissionRows(), v3AdmissionRows)
            try await recovered.close()

            let oldWriter = fixture.makeStore()
            guard case .unsupportedSchema(actualVersion: 4) = try await oldWriter.open(v3) else {
                return XCTFail("V3 writer must remain excluded after recovery from \(faultPoint).")
            }
            try await oldWriter.close()
        }
    }
}

private enum CompanionCorruption: CaseIterable {
    case missing
    case malformed
    case whitespaceOnlyName
}

private struct StoredRow: Equatable {
    let key: String
    let ownerCode: Int16
    let type: Int16
    let scopeData: Data
    let generationsData: Data
    let operationData: Data
    let recordRevision: String
    let codecVersion: Int64
    let payload: Data
}

private struct Fixture {
    let root: URL
    let installationID = InstallationID(UUID(uuidString: "00000000-0000-0000-0000-000000000101")!)
    let scope: SettingScope
    let settingID = try! SettingID("SET-001")
    let generations = ContextGenerations()
    let operationID = OperationID(UUID(uuidString: "00000000-0000-0000-0000-000000000102")!)
    let settingSchema: SettingSchema
    let clock = FixtureClock()
    let accountPendingAttempt = AttemptID(UUID(uuidString: "00000000-0000-0000-0000-000000000201")!)
    let deviceReceiptAttempt = AttemptID(UUID(uuidString: "00000000-0000-0000-0000-000000000202")!)

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTCFG0006-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        scope = try SettingScope(installationID: installationID)
        let descriptor = try SettingDescriptor(definition: SettingDefinition(
            id: settingID,
            valueKind: .string,
            defaultValue: .value(try SettingValue(string: "default")),
            businessOwner: .application,
            scopes: [.global],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        ))
        settingSchema = try SettingSchema(descriptors: [descriptor])
    }

    func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    func schema(version: UInt32) throws -> StoreSchema {
        try StoreSchema(id: StoreSchemaID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000103")!),
                        version: version, minimumReadableVersion: 1)
    }

    func makeStore(migrationFaults: StoreMigrationFaultPlan = .none) -> PrivateStore {
        PrivateStore(rootURL: root, installationID: installationID, clock: clock, writerAuthorized: true,
                     migrationFaults: migrationFaults)
    }

    func makeRepository(store: PrivateStore) throws -> ConfigurationRepository {
        let currentSchema = try schema(version: 4)
        return ConfigurationRepository(
            store: store,
            schema: currentSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [scope.identity: generations], clock: clock
            )
        )
    }

    func preview(
        _ registry: ProviderRegistrySnapshot, basedOn snapshot: ConfigSnapshot,
        through repository: ConfigurationRepository
    ) async throws -> ChangePlan {
        try await repository.preview(draft(registry, basedOn: snapshot), expectedRevision: snapshot.revision.rawValue)
    }

    func commit(
        _ registry: ProviderRegistrySnapshot, basedOn snapshot: ConfigSnapshot,
        through repository: ConfigurationRepository
    ) async throws -> ConfigSnapshot {
        let plan = try await preview(registry, basedOn: snapshot, through: repository)
        return try await repository.commit(plan)
    }

    func draft(_ registry: ProviderRegistrySnapshot, basedOn snapshot: ConfigSnapshot) throws -> ConfigDraft {
        let context = try FrozenContext(
            operationID: operationID,
            scope: scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 30)),
            interactionPolicy: .foreground
        )
        return try ConfigDraft(
            scope: scope, baseSnapshotID: snapshot.id, context: context,
            changes: [], providerRegistry: registry
        )
    }

    func configurationRows(type: Int16) throws -> [StoredRow] {
        try withContext { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "ownerCode == %d AND recordTypeCode == %d", 1, type)
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            return try context.fetch(request).map(Self.storedRow)
        }
    }

    func admissionRows() throws -> [StoredRow] {
        try withContext { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "recordTypeCode == 117 OR recordTypeCode == 118")
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            return try context.fetch(request).map(Self.storedRow)
        }
    }

    func allRelevantRows() throws -> [StoredRow] {
        try withContext { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            return try context.fetch(request).map(Self.storedRow)
        }
    }

    func corruptCompanion(_ corruption: CompanionCorruption) throws {
        try withContext { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "ownerCode == %d AND recordTypeCode == 20", 1)
            let rows = try context.fetch(request)
            guard rows.count == 1, let row = rows.first else { throw FixtureError.invalidRows }
            switch corruption {
            case .missing: context.delete(row)
            case .malformed: row.setValue(Data([0, 1, 2]), forKey: "payload")
            case .whitespaceOnlyName:
                guard let payload = row.value(forKey: "payload") as? Data,
                      let envelopeJSON = String(data: payload, encoding: .utf8),
                      let envelope = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      let encodedContent = envelope["payload"] as? String,
                      let content = Data(base64Encoded: encodedContent),
                      let contentJSON = String(data: content, encoding: .utf8) else {
                    throw FixtureError.invalidRows
                }
                let changedContentJSON = contentJSON.replacingOccurrences(of: "Primary", with: "   ")
                guard changedContentJSON != contentJSON else { throw FixtureError.invalidRows }
                let changedContent = Data(changedContentJSON.utf8).base64EncodedString()
                let changedEnvelopeJSON = envelopeJSON.replacingOccurrences(of: encodedContent, with: changedContent)
                guard changedEnvelopeJSON != envelopeJSON else { throw FixtureError.invalidRows }
                row.setValue(Data(changedEnvelopeJSON.utf8), forKey: "payload")
            }
            try context.save()
        }
    }

    func addOrphanCompanion() throws {
        try withContext { context in
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "ownerCode == %d AND recordTypeCode == 20", 1)
            let rows = try context.fetch(request)
            guard rows.count == 1, let source = rows.first else { throw FixtureError.invalidRows }
            let orphanKey = String(repeating: "f", count: 64)
            guard orphanKey != source.value(forKey: "keyFingerprint") as? String else {
                throw FixtureError.invalidRows
            }
            let orphan = NSEntityDescription.insertNewObject(forEntityName: "OwnerRecord", into: context)
            orphan.setValue(orphanKey, forKey: "keyFingerprint")
            for key in ["ownerCode", "recordTypeCode", "codecVersion", "scopeData", "generationsData",
                        "operationData", "recordRevision", "payload"] {
                orphan.setValue(source.value(forKey: key), forKey: key)
            }
            try context.save()
        }
    }

    func seedV3AdmissionEvidence(schema: StoreSchema) throws -> [StoredRow] {
        try withContext { context in
            let metadata = NSFetchRequest<NSManagedObject>(entityName: "StoreMetadata")
            metadata.fetchLimit = 2
            let rows = try context.fetch(metadata)
            guard rows.count == 1,
                  let revisionText = rows[0].value(forKey: "revisionValue") as? String,
                  let storeRevision = UInt64(revisionText) else { throw FixtureError.invalidRows }

            let account = AccountID(id(0x31))
            let accountScope = try Scope(installationID: installationID, accountID: account)
            let accountPrevious = ConfigurationGenerationOwnerState(
                scope: accountScope, generations: ContextGenerations(account: AccountGeneration(rawValue: 1)), ownerRevision: 0
            )
            let accountProposed = ConfigurationGenerationOwnerState(
                scope: accountScope, generations: ContextGenerations(account: AccountGeneration(rawValue: 2)), ownerRevision: 1
            )
            let pendingOperation = OperationIdentity(
                operationID: OperationID(id(0x32)), attemptID: accountPendingAttempt
            )
            let pendingIntent = ConfigurationGenerationIntent(
                schemaID: schema.id.rawValue, writerVersion: 3,
                registration: ConfigurationGenerationRegistration(
                    owner: .accounts, authorityID: id(0x33), instanceID: id(0x34)
                ),
                operation: pendingOperation, previous: accountPrevious, proposed: accountProposed,
                expectedStoreRevision: max(0, storeRevision - 2), expectedAdmissionRevision: 0
            )
            var state = try ConfigurationGenerationAdmissionStorage.read(
                schema: schema, installation: installationID, storeRevision: storeRevision, in: context
            )
            state.admissionRevision = 1
            state.recordedAtStoreRevision = storeRevision
            state.pending = ConfigurationGenerationPending(
                intent: pendingIntent, phase: .pending, dispatchRevision: nil, ownerCommit: nil
            )

            let deviceScope = try Scope(installationID: installationID, deviceID: DeviceID(id(0x41)))
            let devicePrevious = ConfigurationGenerationOwnerState(
                scope: deviceScope, generations: ContextGenerations(device: DeviceGeneration(rawValue: 1)), ownerRevision: 0
            )
            let deviceProposed = ConfigurationGenerationOwnerState(
                scope: deviceScope, generations: ContextGenerations(device: DeviceGeneration(rawValue: 2)), ownerRevision: 1
            )
            let receiptOperation = OperationIdentity(
                operationID: OperationID(id(0x42)), attemptID: deviceReceiptAttempt
            )
            let receiptIntent = ConfigurationGenerationIntent(
                schemaID: schema.id.rawValue, writerVersion: 3,
                registration: ConfigurationGenerationRegistration(
                    owner: .devices, authorityID: id(0x43), instanceID: id(0x44)
                ),
                operation: receiptOperation, previous: devicePrevious, proposed: deviceProposed,
                expectedStoreRevision: max(0, storeRevision - 3), expectedAdmissionRevision: 0
            )
            let witness = ConfigurationGenerationCommitWitness(
                batchID: id(0x45), scope: deviceProposed.scope, generations: deviceProposed.generations,
                scopedRevision: 1, storeRevision: storeRevision - 1,
                mutationDigest: String(repeating: "a", count: 64)
            )
            let receipt = ConfigurationGenerationReceipt(
                intent: receiptIntent, ownerCommit: witness, observationDigest: String(repeating: "b", count: 64),
                admissionRevision: 1, recordedAtStoreRevision: storeRevision
            )
            state.devicesReceipt = deviceReceiptAttempt
            try ConfigurationGenerationAdmissionStorage.insert(receipt, in: context)
            try ConfigurationGenerationAdmissionStorage.write(state, in: context)
            try context.save()
            let request = NSFetchRequest<NSManagedObject>(entityName: "OwnerRecord")
            request.predicate = NSPredicate(format: "recordTypeCode == 117 OR recordTypeCode == 118")
            request.sortDescriptors = [NSSortDescriptor(key: "keyFingerprint", ascending: true)]
            return try context.fetch(request).map(Self.storedRow)
        }
    }

    private func withContext<Value: Sendable>(
        _ work: @Sendable (NSManagedObjectContext) throws -> Value
    ) throws -> Value {
        let model = PrivateStore.makeModel()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let url = root.appendingPathComponent(StoreMigrator.storeFileName)
        let persistentStore = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: url,
            options: [NSSQLitePragmasOption: ["journal_mode": "WAL", "synchronous": "FULL"]]
        )
        defer { try? coordinator.remove(persistentStore) }
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait { try work(context) }
    }

    private static func storedRow(_ row: NSManagedObject) throws -> StoredRow {
        guard let key = row.value(forKey: "keyFingerprint") as? String,
              let owner = row.value(forKey: "ownerCode") as? Int16,
              let type = row.value(forKey: "recordTypeCode") as? Int16,
              let scope = row.value(forKey: "scopeData") as? Data,
              let generations = row.value(forKey: "generationsData") as? Data,
              let operation = row.value(forKey: "operationData") as? Data,
              let revision = row.value(forKey: "recordRevision") as? String,
              let codec = row.value(forKey: "codecVersion") as? Int64,
              let payload = row.value(forKey: "payload") as? Data else { throw FixtureError.invalidRows }
        return StoredRow(
            key: key, ownerCode: owner, type: type, scopeData: scope,
            generationsData: generations, operationData: operation,
            recordRevision: revision, codecVersion: codec, payload: payload
        )
    }
}

private struct FixtureClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private enum FixtureError: Error {
    case invalidRows
}
