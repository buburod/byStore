import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0012SnapshotIntegrityTests: XCTestCase {
    func testM02RejectsPersistedSnapshotWithInvalidUnrelatedSettingBeforeProjection() async throws {
        let temporaryRoot = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let rootURL = temporaryRoot.appendingPathComponent("BSTCFG0012Snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: UUID())
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let unrelatedID = try SettingID("SET-997")
        let writerUnrelatedDescriptor = try SettingDescriptor(
            id: unrelatedID,
            valueKind: .string,
            businessOwner: .application,
            scopes: [.global],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        )
        let m18Descriptors = try M18Settings.configurationDescriptors()
        let writerSchema = try SettingSchema(descriptors: m18Descriptors + [writerUnrelatedDescriptor])
        let writerStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            writerAuthorized: true
        )
        let writerRepository = ConfigurationRepository(
            store: writerStore,
            schema: storeSchema,
            settingSchema: writerSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )

        let initial = try await writerRepository.snapshot(scope)
        let operationID = OperationID(rawValue: UUID())
        let context = try FrozenContext(
            operationID: operationID,
            scope: scope.identity,
            configurationRevision: initial.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        let draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: initial.id,
            context: context,
            changes: [SettingChange.set(
                SettingValue(string: "historical-valid-under-writer-schema"),
                for: SettingIdentity(id: unrelatedID, scope: scope)
            )]
        )
        let plan = try await writerRepository.preview(draft, expectedRevision: initial.revision.rawValue)
        let committed = try await writerRepository.commit(plan)
        XCTAssertEqual(committed.settings.count, m18Descriptors.count + 1)
        XCTAssertNoThrow(try M18GlobalConfiguration(
            snapshot: committed,
            expectedScope: scope,
            expectedRevision: committed.revision
        ), "The M18 projection reads its own valid values and cannot validate unrelated families.")
        try await writerStore.close()

        let readerUnrelatedDescriptor = try SettingDescriptor(
            id: unrelatedID,
            valueKind: .boolean,
            businessOwner: .application,
            scopes: [.global],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        )
        let readerSchema = try SettingSchema(descriptors: m18Descriptors + [readerUnrelatedDescriptor])
        let readerStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            writerAuthorized: true
        )
        let readerRepository = ConfigurationRepository(
            store: readerStore,
            schema: storeSchema,
            settingSchema: readerSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )

        do {
            _ = try await readerRepository.snapshot(scope)
            XCTFail("M02 must reject a persisted snapshot with an unrelated setting invalid under the active schema.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }

        let rawPersistedOptional = try await readerStore.readLatestConfiguration(
            scope: scope,
            generations: generations,
            schema: storeSchema
        )
        let rawPersisted = try XCTUnwrap(rawPersistedOptional)
        XCTAssertEqual(rawPersisted.settings.count, m18Descriptors.count + 1)
        XCTAssertNoThrow(try M18GlobalConfiguration(
            snapshot: rawPersisted,
            expectedScope: scope,
            expectedRevision: rawPersisted.revision
        ))
        try await readerStore.close()
    }
}
