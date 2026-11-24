import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0025PersistenceTests: XCTestCase {
    func testPublicCompatibilityInspectionUsesCompleteM02SnapshotValidation() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(80))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(81)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let unrelatedID = try SettingID("SET-997")
        let m18Descriptors = try M18Settings.configurationDescriptors()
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
        let writerSchema = try SettingSchema(descriptors: m18Descriptors + [writerUnrelatedDescriptor])
        let writerStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let writerRepository = ConfigurationRepository(
            store: writerStore,
            schema: storeSchema,
            settingSchema: writerSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )

        let initial = try await writerRepository.snapshot(scope)
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(82)),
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
                SettingValue(string: "valid under original writer schema"),
                for: SettingIdentity(id: unrelatedID, scope: scope)
            )]
        )
        let plan = try await writerRepository.preview(draft, expectedRevision: initial.revision.rawValue)
        let committed = try await writerRepository.commit(plan)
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
        let readerStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let readerRepository = ConfigurationRepository(
            store: readerStore,
            schema: storeSchema,
            settingSchema: readerSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )

        do {
            _ = try await readerRepository.snapshot(scope)
            XCTFail("M02 must reject an unrelated persisted setting invalid under the active schema.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        do {
            _ = try await UnconsumedCompatibilitySettings.inspect(
                configuration: readerRepository,
                expectedScope: scope,
                expectedRevision: committed.revision
            )
            XCTFail("The public compatibility view must use the M02 full-schema validation boundary.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await readerStore.close()
    }

    private static func integrationRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("BSTCFG0025-Integrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testSET011SurvivesM02CommitAndRepeatedPersistentReopen() async throws {
        let scope = try SettingScope(
            installationID: InstallationID(Self.uuid(1)),
            accountID: AccountID(Self.uuid(2)),
            providerID: ProviderID(rawValue: "cfg0025-provider")
        )
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        var descriptors = try ProviderSettings.configurationDescriptors()
        descriptors += try M05Settings.configurationDescriptors()
        // The existing SET-066 change requires explicit user authorization. This test-only
        // setting gives the unrelated M02 writer operation a live/no-effect contract without
        // manufacturing an authorization for another product setting.
        descriptors.append(try SettingDescriptor(
            id: SettingID("SET-999"),
            valueKind: .string,
            upstreamDefault: .absent,
            businessOwner: .application,
            writer: .configuration,
            scopes: [.accountProvider],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        ))
        let fixture = try PersistenceFixture(scope: scope, generations: generations, descriptors: descriptors)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let typed = try ConfigurationSetting(
            identity: SettingIdentity(id: SettingID("SET-011"), scope: scope),
            value: SettingValue(stringList: ["typed-anisette-entry"]),
            businessOwner: .anisette
        )
        let unrelatedActive = try ConfigurationSetting(
            identity: SettingIdentity(id: SettingID("SET-999"), scope: scope),
            value: SettingValue(string: "initial-test-only-value"),
            businessOwner: .application
        )
        let legacy = try ConfigurationCompatibilityEntry(
            legacyKey: "menuAnisetteServersList",
            value: SettingValue(stringList: ["legacy-anisette-entry"])
        )
        let unknown = try ConfigurationCompatibilityEntry(
            legacyKey: "opaque-provider-key-sentinel",
            value: try SettingValue(string: "opaque-provider-value-sentinel")
        )
        let initial = try fixture.snapshot(settings: [typed, unrelatedActive], entries: [legacy, unknown])
        try await fixture.seedLegacySnapshot(initial)

        let firstStore = fixture.makeStore()
        let firstRepository = fixture.makeRepository(store: firstStore)
        let firstRead = try await firstRepository.snapshot(scope)
        try Self.assertSET011Preserved(firstRead, scope: scope, typed: typed, entries: [legacy, unknown])
        let initialView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: firstRepository, expectedScope: scope, expectedRevision: firstRead.revision
        )
        XCTAssertEqual(initialView.settings.map(\.id.rawValue), ["SET-011", "SET-011"])
        XCTAssertTrue(initialView.settings.allSatisfy { !$0.isActive })

        let firstPlan = try await firstRepository.preview(
            fixture.draft(base: firstRead, settingID: "SET-999", value: try SettingValue(string: "first-update"), ordinal: 3),
            expectedRevision: firstRead.revision.rawValue
        )
        XCTAssertEqual(firstPlan.validation.changes.map { $0.identity.id.rawValue }, ["SET-999"])
        XCTAssertEqual(firstPlan.validation.effects, [.none])
        let firstCommit = try await firstRepository.commit(firstPlan)
        XCTAssertEqual(firstCommit.revision.rawValue, firstRead.revision.rawValue + 1)
        try Self.assertSET011Preserved(firstCommit, scope: scope, typed: typed, entries: [legacy, unknown])
        try await firstStore.close()

        let secondStore = fixture.makeStore()
        let secondRepository = fixture.makeRepository(store: secondStore)
        let reopened = try await secondRepository.snapshot(scope)
        try Self.assertSET011Preserved(reopened, scope: scope, typed: typed, entries: [legacy, unknown])
        let reopenedView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: secondRepository, expectedScope: scope, expectedRevision: reopened.revision
        )
        XCTAssertEqual(reopenedView.sourceSnapshot, reopened)
        XCTAssertEqual(reopenedView.settings.map(\.id.rawValue), ["SET-011", "SET-011"])

        let secondPlan = try await secondRepository.preview(
            fixture.draft(base: reopened, settingID: "SET-999", value: try SettingValue(string: "second-update"), ordinal: 4),
            expectedRevision: reopened.revision.rawValue
        )
        XCTAssertEqual(secondPlan.validation.changes.map { $0.identity.id.rawValue }, ["SET-999"])
        XCTAssertEqual(secondPlan.validation.effects, [.none])
        let secondCommit = try await secondRepository.commit(secondPlan)
        XCTAssertEqual(secondCommit.revision.rawValue, reopened.revision.rawValue + 1)
        try Self.assertSET011Preserved(secondCommit, scope: scope, typed: typed, entries: [legacy, unknown])
        try await secondStore.close()

        let finalStore = fixture.makeStore()
        let finalRepository = fixture.makeRepository(store: finalStore)
        let finalRead = try await finalRepository.snapshot(scope)
        XCTAssertEqual(finalRead.revision, secondCommit.revision)
        try Self.assertSET011Preserved(finalRead, scope: scope, typed: typed, entries: [legacy, unknown])
        let finalView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: finalRepository, expectedScope: scope, expectedRevision: finalRead.revision
        )
        XCTAssertEqual(finalView.sourceSnapshot, finalRead)
        XCTAssertEqual(Set(finalView.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
        try await finalStore.close()
    }

    func testSET037SurvivesM02CommitAndRepeatedPersistentReopen() async throws {
        let scope = try SettingScope(
            installationID: InstallationID(Self.uuid(11)),
            accountID: AccountID(Self.uuid(12)),
            teamID: AppleTeamID(rawValue: "TEAM000025")
        )
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 1),
            team: TeamGeneration(rawValue: 1)
        )
        var descriptors = try ProviderSettings.configurationDescriptors()
        descriptors += try M05Settings.configurationDescriptors()
        // This test-only descriptor drives an unrelated M02 commit at team scope. It is not
        // registered in product code and defines no byStore feature or user-visible behavior.
        descriptors.append(try SettingDescriptor(
            id: SettingID("SET-998"),
            valueKind: .string,
            upstreamDefault: .absent,
            businessOwner: .application,
            writer: .configuration,
            scopes: [.team],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        ))
        let fixture = try PersistenceFixture(scope: scope, generations: generations, descriptors: descriptors)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let typed = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-037"), scope: scope),
            value: SettingValue(boolean: true),
            businessOwner: .developerPortal
        )
        let unrelatedActive = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-998"), scope: scope),
            value: try SettingValue(string: "initial-test-only-value"),
            businessOwner: .application
        )
        let legacy = try ConfigurationCompatibilityEntry(
            legacyKey: "freeAcctAppIdDeletion",
            value: SettingValue(boolean: false)
        )
        let unknown = try ConfigurationCompatibilityEntry(
            legacyKey: "opaque-team-key-sentinel",
            value: try SettingValue(string: "opaque-team-value-sentinel")
        )
        let initial = try fixture.snapshot(settings: [typed, unrelatedActive], entries: [legacy, unknown])
        try await fixture.seedLegacySnapshot(initial)

        let firstStore = fixture.makeStore()
        let firstRepository = fixture.makeRepository(store: firstStore)
        let firstRead = try await firstRepository.snapshot(scope)
        try Self.assertSET037Preserved(firstRead, scope: scope, typed: typed, entries: [legacy, unknown])
        let firstView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: firstRepository, expectedScope: scope, expectedRevision: firstRead.revision
        )
        XCTAssertEqual(firstView.settings.map(\.id.rawValue), ["SET-037", "SET-037"])
        XCTAssertTrue(firstView.settings.allSatisfy { !$0.isActive })

        let firstPlan = try await firstRepository.preview(
            fixture.draft(base: firstRead, settingID: "SET-998", value: try SettingValue(string: "first-update"), ordinal: 13),
            expectedRevision: firstRead.revision.rawValue
        )
        XCTAssertEqual(firstPlan.validation.changes.map { $0.identity.id.rawValue }, ["SET-998"])
        XCTAssertEqual(firstPlan.validation.effects, [.none])
        let firstCommit = try await firstRepository.commit(firstPlan)
        XCTAssertEqual(firstCommit.revision.rawValue, firstRead.revision.rawValue + 1)
        try Self.assertSET037Preserved(firstCommit, scope: scope, typed: typed, entries: [legacy, unknown])
        try await firstStore.close()

        let secondStore = fixture.makeStore()
        let secondRepository = fixture.makeRepository(store: secondStore)
        let reopened = try await secondRepository.snapshot(scope)
        try Self.assertSET037Preserved(reopened, scope: scope, typed: typed, entries: [legacy, unknown])
        let reopenedView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: secondRepository, expectedScope: scope, expectedRevision: reopened.revision
        )
        XCTAssertEqual(reopenedView.sourceSnapshot, reopened)
        XCTAssertEqual(Set(reopenedView.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])

        let secondPlan = try await secondRepository.preview(
            fixture.draft(base: reopened, settingID: "SET-998", value: try SettingValue(string: "second-update"), ordinal: 14),
            expectedRevision: reopened.revision.rawValue
        )
        XCTAssertEqual(secondPlan.validation.changes.map { $0.identity.id.rawValue }, ["SET-998"])
        XCTAssertEqual(secondPlan.validation.effects, [.none])
        let secondCommit = try await secondRepository.commit(secondPlan)
        XCTAssertEqual(secondCommit.revision.rawValue, reopened.revision.rawValue + 1)
        try Self.assertSET037Preserved(secondCommit, scope: scope, typed: typed, entries: [legacy, unknown])
        try await secondStore.close()

        let finalStore = fixture.makeStore()
        let finalRepository = fixture.makeRepository(store: finalStore)
        let finalRead = try await finalRepository.snapshot(scope)
        XCTAssertEqual(finalRead.revision, secondCommit.revision)
        try Self.assertSET037Preserved(finalRead, scope: scope, typed: typed, entries: [legacy, unknown])
        let finalView = try await UnconsumedCompatibilitySettings.inspect(
            configuration: finalRepository, expectedScope: scope, expectedRevision: finalRead.revision
        )
        XCTAssertEqual(finalView.sourceSnapshot, finalRead)
        XCTAssertEqual(Set(finalView.settings.map(\.representation)), [.typedSetting, .retainedLegacyEntry])
        try await finalStore.close()
    }

    private static func assertSET011Preserved(
        _ snapshot: ConfigSnapshot,
        scope: SettingScope,
        typed: ConfigurationSetting,
        entries: [ConfigurationCompatibilityEntry],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(snapshot.scope, scope, file: file, line: line)
        XCTAssertEqual(snapshot.setting(try SettingID("SET-011")), typed, file: file, line: line)
        XCTAssertEqual(snapshot.compatibilityEntries, entries, file: file, line: line)
        XCTAssertEqual(snapshot.compatibilityEntries.first?.value, try SettingValue(stringList: ["legacy-anisette-entry"]), file: file, line: line)
    }

    private static func assertSET037Preserved(
        _ snapshot: ConfigSnapshot,
        scope: SettingScope,
        typed: ConfigurationSetting,
        entries: [ConfigurationCompatibilityEntry],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(snapshot.scope, scope, file: file, line: line)
        XCTAssertEqual(snapshot.setting(try SettingID("SET-037")), typed, file: file, line: line)
        XCTAssertEqual(snapshot.compatibilityEntries, entries, file: file, line: line)
        XCTAssertEqual(snapshot.compatibilityEntries.first?.value, SettingValue(boolean: false), file: file, line: line)
    }

    private static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct PersistenceFixture: Sendable {
    let scope: SettingScope
    let generations: ContextGenerations
    let rootURL: URL
    let storeSchema: StoreSchema
    let settingSchema: SettingSchema
    let clock = PersistenceTestClock()

    init(scope: SettingScope, generations: ContextGenerations, descriptors: [SettingDescriptor]) throws {
        self.scope = scope
        self.generations = generations
        self.rootURL = try Self.temporaryRoot()
        self.storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: UUID()),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        self.settingSchema = try SettingSchema(descriptors: descriptors)
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: scope.identity.installationID, clock: clock, writerAuthorized: true)
    }

    func makeRepository(store: PrivateStore) -> ConfigurationRepository {
        ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [scope.identity: generations], clock: clock
            )
        )
    }

    func snapshot(settings: [ConfigurationSetting], entries: [ConfigurationCompatibilityEntry]) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 1)
            ),
            scope: scope,
            settings: settings,
            compatibilityEntries: entries
        )
    }

    func draft(base: ConfigSnapshot, settingID rawID: String, value: SettingValue, ordinal: UInt8) throws -> ConfigDraft {
        let operation = Self.uuid(ordinal)
        let context = try FrozenContext(
            operationID: OperationID(rawValue: operation),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        return try ConfigDraft(
            scope: scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [SettingChange.set(value, for: SettingIdentity(id: SettingID(rawID), scope: scope))]
        )
    }

    func seedLegacySnapshot(_ snapshot: ConfigSnapshot) async throws {
        let store = makeStore()
        let legacySchema = try StoreSchema(id: storeSchema.id, version: 1, minimumReadableVersion: 1)
        guard case .ready = try await store.open(legacySchema) else {
            throw PersistenceFixtureError.storeNotReady
        }
        let current = try await store.revision(for: scope.identity, generations: generations)
        let id = Self.uuid(30)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(31)),
            attemptID: AttemptID(rawValue: Self.uuid(32))
        )
        let batch = try OwnerMutationPlan(
            id: id,
            owner: .configuration,
            operation: operation,
            scope: scope.identity,
            generations: generations,
            deadline: try MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: clock),
            mutations: [.upsert(.configuration(snapshot))]
        )
        _ = try await store.commit(.ownerChanges(batch), expectedRevision: current)
        try await store.close()
    }

    private static func temporaryRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("BSTCFG0025Persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct PersistenceTestClock: MonotonicClock, Sendable {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1_000) }
}

private enum PersistenceFixtureError: Error { case storeNotReady }
