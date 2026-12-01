import CoreData
import Foundation
import XCTest
@testable import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTAPP0006PersistenceTests: XCTestCase {
    func testM01LaunchStatePersistsAtomicallyThroughM02AndSurvivesReopen() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.installationScope)
        XCTAssertNil(empty.applicationLaunchState)
        let firstLaunch = Date(timeIntervalSince1970: 1_800_000_000)
        let initialState = try M01LaunchState(firstLaunch: firstLaunch, hasCompletedOnboarding: false)
        let firstCommit = try await repository.persistApplicationLaunchState(
            initialState,
            installationScope: fixture.installationScope,
            expectedSnapshotID: empty.id,
            context: try fixture.context(for: empty.id)
        )
        XCTAssertEqual(firstCommit.revision.rawValue, 1)
        XCTAssertEqual(firstCommit.applicationLaunchState, initialState)
        XCTAssertTrue(firstCommit.settings.isEmpty, "M01 state must remain outside the preference registry.")
        XCTAssertFalse(String(describing: firstCommit).contains(fixture.installationID.rawValue.uuidString))
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let restored = try await reopened.snapshot(fixture.installationScope)
        XCTAssertEqual(restored, firstCommit)

        let completed = try M01LaunchState(firstLaunch: firstLaunch, hasCompletedOnboarding: true)
        let secondCommit = try await reopened.persistApplicationLaunchState(
            completed,
            installationScope: fixture.installationScope,
            expectedSnapshotID: restored.id,
            context: try fixture.context(for: restored.id)
        )
        XCTAssertEqual(secondCommit.revision.rawValue, 2)
        XCTAssertEqual(secondCommit.applicationLaunchState, completed)
        try await reopenedStore.close()

        let finalStore = fixture.makeStore()
        let finalRepository = try fixture.makeRepository(store: finalStore)
        let finalSnapshot = try await finalRepository.snapshot(fixture.installationScope)
        XCTAssertEqual(finalSnapshot, secondCommit)
        try await finalStore.close()
    }

    func testFailedM01LifecycleMutationRollsBackMetadataAndRevisionAcrossReopen() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.installationScope)
        let firstLaunch = Date(timeIntervalSince1970: 1_800_000_040)
        let originalState = try M01LaunchState(
            firstLaunch: firstLaunch,
            hasCompletedOnboarding: false
        )
        let original = try await repository.persistApplicationLaunchState(
            originalState,
            installationScope: fixture.installationScope,
            expectedSnapshotID: empty.id,
            context: try fixture.context(for: empty.id)
        )
        let storeRevisionBeforeFailure = try await store.recoveryStoreRevision(schema: fixture.storeSchema)
        XCTAssertEqual(original.revision.rawValue, 1)
        XCTAssertEqual(original.applicationLaunchState, originalState)

        let updatedState = try M01LaunchState(
            firstLaunch: firstLaunch,
            hasCompletedOnboarding: true
        )
        await store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await repository.persistApplicationLaunchState(
                updatedState,
                installationScope: fixture.installationScope,
                expectedSnapshotID: original.id,
                context: try fixture.context(for: original.id)
            )
            XCTFail("The injected transactional save failure must reject the M01 metadata mutation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
            XCTAssertEqual(failure.effectCertainty, .unavailable)
        }

        let afterFailure = try await repository.snapshot(fixture.installationScope)
        let storeRevisionAfterFailure = try await store.recoveryStoreRevision(schema: fixture.storeSchema)
        XCTAssertEqual(afterFailure, original)
        XCTAssertEqual(afterFailure.applicationLaunchState, originalState)
        XCTAssertEqual(afterFailure.revision, original.revision)
        XCTAssertEqual(storeRevisionAfterFailure, storeRevisionBeforeFailure)
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let restored = try await reopened.snapshot(fixture.installationScope)
        XCTAssertEqual(restored, original)
        XCTAssertEqual(restored.applicationLaunchState, originalState)
        XCTAssertEqual(restored.revision, original.revision)

        let retried = try await reopened.persistApplicationLaunchState(
            updatedState,
            installationScope: fixture.installationScope,
            expectedSnapshotID: restored.id,
            context: try fixture.context(for: restored.id)
        )
        XCTAssertEqual(retried.revision.rawValue, original.revision.rawValue + 1)
        XCTAssertEqual(retried.applicationLaunchState, updatedState)
        try await reopenedStore.close()

        let finalStore = fixture.makeStore()
        let finalRepository = try fixture.makeRepository(store: finalStore)
        let finalSnapshot = try await finalRepository.snapshot(fixture.installationScope)
        XCTAssertEqual(finalSnapshot, retried)
        XCTAssertEqual(finalSnapshot.applicationLaunchState, updatedState)
        XCTAssertEqual(finalSnapshot.revision, retried.revision)
        try await finalStore.close()
    }

    func testUnrelatedGlobalPreferenceCommitPreservesM01MetadataAcrossReopen() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.installationScope)
        let launchState = try M01LaunchState(
            firstLaunch: Date(timeIntervalSince1970: 1_800_000_030),
            hasCompletedOnboarding: true
        )
        let initialized = try await repository.persistApplicationLaunchState(
            launchState,
            installationScope: fixture.installationScope,
            expectedSnapshotID: empty.id,
            context: try fixture.context(for: empty.id)
        )

        let draft = try ConfigDraft(
            scope: fixture.installationScope,
            baseSnapshotID: initialized.id,
            context: fixture.context(for: initialized.id),
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: fixture.settingID, scope: fixture.installationScope)
            )]
        )
        let plan = try await repository.preview(draft, expectedRevision: initialized.revision.rawValue)
        let preferenceCommit = try await repository.commit(plan)
        XCTAssertEqual(preferenceCommit.revision.rawValue, initialized.revision.rawValue + 1)
        XCTAssertEqual(preferenceCommit.applicationLaunchState, launchState)
        XCTAssertEqual(preferenceCommit.settings.count, 1)

        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let restored = try await reopened.snapshot(fixture.installationScope)
        XCTAssertEqual(restored, preferenceCommit)
        XCTAssertEqual(restored.applicationLaunchState, launchState)
        try await reopenedStore.close()
    }

    func testGenericConfigurationPreviewCannotWriteM01LaunchState() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let initial = try await repository.snapshot(fixture.installationScope)
        let launchState = try M01LaunchState(
            firstLaunch: Date(timeIntervalSince1970: 1_800_000_010),
            hasCompletedOnboarding: true
        )
        let draft = try ConfigDraft(
            scope: fixture.installationScope,
            baseSnapshotID: initial.id,
            context: fixture.context(for: initial.id),
            changes: [],
            applicationLaunchState: launchState
        )

        do {
            _ = try await repository.preview(draft, expectedRevision: initial.revision.rawValue)
            XCTFail("M01 launch metadata must not enter the ordinary M02 preference preview path.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertFalse(String(describing: failure).contains(fixture.installationID.rawValue.uuidString))
        }
        let unchanged = try await repository.snapshot(fixture.installationScope)
        XCTAssertEqual(unchanged, initial)
        try await store.close()
    }

    func testLastGoodScopeBindsExactSameInstallationSnapshotAndRejectsCrossInstallation() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let store = fixture.makeStore()
        let repository = try fixture.makeRepository(store: store)
        let target = try await fixture.commitAccountValue(through: repository)
        let global = try await repository.snapshot(fixture.installationScope)
        let reference = try M01LastGoodScope(
            settingScope: fixture.accountScope,
            schemaVersion: target.schemaVersion,
            revision: target.revision
        )
        let state = try M01LaunchState(
            firstLaunch: Date(timeIntervalSince1970: 1_800_000_020),
            hasCompletedOnboarding: false,
            lastGoodScope: reference
        )
        let committed = try await repository.persistApplicationLaunchState(
            state,
            installationScope: fixture.installationScope,
            expectedSnapshotID: global.id,
            context: try fixture.context(for: global.id)
        )
        XCTAssertEqual(committed.applicationLaunchState?.lastGoodScope, reference)

        // Last-good is a historical revision reference. A later target update does not rewrite
        // or authorize it; M01 must report it stale when it next validates availability.
        let changedTarget = try await fixture.commitAccountValue(through: repository, value: false)
        XCTAssertNotEqual(changedTarget.id, reference.snapshotID)
        let unchangedGlobal = try await repository.snapshot(fixture.installationScope)
        XCTAssertEqual(unchangedGlobal.applicationLaunchState?.lastGoodScope, reference)
        XCTAssertEqual(unchangedGlobal.id, committed.id)

        try await store.close()
        let reopenedStore = fixture.makeStore()
        let reopened = try fixture.makeRepository(store: reopenedStore)
        let reopenedGlobal = try await reopened.snapshot(fixture.installationScope)
        let reopenedTarget = try await reopened.snapshot(fixture.accountScope)
        XCTAssertEqual(reopenedGlobal.applicationLaunchState?.lastGoodScope, reference)
        XCTAssertNotEqual(reopenedTarget.id, reference.snapshotID)
        try await reopenedStore.close()

        let wrongInstallation = try SettingScope(installationID: InstallationID(UUID()))
        do {
            _ = try await reopened.persistApplicationLaunchState(
                state,
                installationScope: wrongInstallation,
                expectedSnapshotID: ConfigSnapshotID(
                    scope: wrongInstallation.identity,
                    schemaVersion: reopenedGlobal.schemaVersion,
                    revision: reopenedGlobal.revision
                ),
                context: try fixture.context(for: ConfigSnapshotID(
                    scope: wrongInstallation.identity,
                    schemaVersion: reopenedGlobal.schemaVersion,
                    revision: reopenedGlobal.revision
                ), scope: wrongInstallation)
            )
            XCTFail("A last-good reference cannot cross installations.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let current = try await reopened.snapshot(fixture.installationScope)
        XCTAssertEqual(current, reopenedGlobal, "Rejected scope association must leave M02 durable state unchanged.")
        try await reopenedStore.close()
    }

    private struct Fixture {
        let root: URL
        let installationID: InstallationID
        let installationScope: SettingScope
        let accountScope: SettingScope
        let settingSchema: SettingSchema
        let storeSchema: StoreSchema
        let settingID: SettingID
        let operationID: OperationID
        let clock = PersistenceClock()
        let generations = ContextGenerations()

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("BSTAPP0006-Persistence-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard let installationUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000601"),
                  let accountUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000602"),
                  let schemaUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000603"),
                  let operationUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000604") else {
                throw FixtureError.invalidFixture
            }
            installationID = InstallationID(installationUUID)
            operationID = OperationID(operationUUID)
            installationScope = try SettingScope(installationID: installationID)
            accountScope = try SettingScope(
                installationID: installationID,
                accountID: AccountID(accountUUID)
            )
            settingID = try SettingID("SET-999")
            let definition = try SettingDefinition(
                id: settingID,
                valueKind: .boolean,
                defaultValue: .absent,
                allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
                businessOwner: .application,
                scopes: [.global, .account],
                migration: .none,
                effect: .none,
                transition: .none,
                requiresExplicitAuthorization: false
            )
            settingSchema = try SettingSchema(descriptors: [SettingDescriptor(definition: definition)])
            storeSchema = try StoreSchema(
                id: StoreSchemaID(rawValue: schemaUUID),
                version: PrivateStore.configurationWriterSchemaVersion,
                minimumReadableVersion: 1
            )
        }

        func makeStore() -> PrivateStore {
            PrivateStore(rootURL: root, installationID: installationID, clock: clock, writerAuthorized: true)
        }

        func makeRepository(store: PrivateStore) throws -> ConfigurationRepository {
            ConfigurationRepository(
                store: store,
                schema: storeSchema,
                settingSchema: settingSchema,
                currentGenerations: generations,
                clock: clock,
                generationFence: ConfigurationGenerationFenceCoordinator(
                    initial: [installationScope.identity: generations, accountScope.identity: generations],
                    clock: clock
                )
            )
        }

        func context(for snapshotID: ConfigSnapshotID, scope: SettingScope? = nil) throws -> FrozenContext {
            let frozenScope = scope ?? installationScope
            return try FrozenContext(
                operationID: operationID,
                scope: frozenScope.identity,
                configurationRevision: snapshotID.revision,
                generations: generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 2_000_000_000)),
                interactionPolicy: .backgroundReadOnly
            )
        }

        func commitAccountValue(through repository: ConfigurationRepository, value: Bool = true) async throws -> ConfigSnapshot {
            let initial = try await repository.snapshot(accountScope)
            let draft = try ConfigDraft(
                scope: accountScope,
                baseSnapshotID: initial.id,
                context: context(for: initial.id, scope: accountScope),
                changes: [SettingChange.set(
                SettingValue(boolean: value),
                    for: SettingIdentity(id: settingID, scope: accountScope)
                )]
            )
            let plan = try await repository.preview(draft, expectedRevision: initial.revision.rawValue)
            return try await repository.commit(plan)
        }
    }
}

private struct PersistenceClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private enum FixtureError: Error {
    case invalidFixture
}
