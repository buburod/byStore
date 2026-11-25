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

    func testSET086AbsenceAndExplicitFalseSurviveM02CommitAndPersistentReopen() async throws {
        let scope = try SettingScope(installationID: InstallationID(Self.uuid(83)))
        let generations = ContextGenerations()
        let unrelatedID = try SettingID("SET-996")
        var descriptors = try M08Settings.configurationDescriptors()
        descriptors.append(try SettingDescriptor(
            id: unrelatedID,
            valueKind: .string,
            upstreamDefault: .absent,
            businessOwner: .application,
            writer: .configuration,
            scopes: [.global],
            migration: .versionedRevalidation,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        ))
        let fixture = try PersistenceFixture(scope: scope, generations: generations, descriptors: descriptors)
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }
        let fileSizeID = try SettingID("SET-086")

        let firstStore = fixture.makeStore()
        let firstRepository = fixture.makeRepository(store: firstStore)
        let initial = try await firstRepository.snapshot(scope)
        XCTAssertNil(initial.setting(fileSizeID), "M02 must not materialize the upstream false default as explicit intent.")
        let initialProjection = try await M08Settings.loadGlobalConfiguration(
            from: firstRepository,
            expectedScope: scope,
            expectedRevision: initial.revision
        )
        XCTAssertFalse(initialProjection.isFileSizeVerificationEnabled)
        XCTAssertTrue(initialProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let unrelatedPlan = try await firstRepository.preview(
            fixture.draft(
                base: initial,
                settingID: unrelatedID.rawValue,
                value: try SettingValue(string: "unrelated-update"),
                ordinal: 84
            ),
            expectedRevision: initial.revision.rawValue
        )
        let afterUnrelated = try await firstRepository.commit(unrelatedPlan)
        XCTAssertNil(afterUnrelated.setting(fileSizeID))
        try await firstStore.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        let reopened = try await reopenedRepository.snapshot(scope)
        XCTAssertNil(reopened.setting(fileSizeID))
        let reopenedProjection = try await M08Settings.loadGlobalConfiguration(
            from: reopenedRepository,
            expectedScope: scope,
            expectedRevision: reopened.revision
        )
        XCTAssertTrue(reopenedProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let falsePlan = try await reopenedRepository.preview(
            fixture.draft(
                base: reopened,
                settingID: fileSizeID.rawValue,
                value: SettingValue(boolean: false),
                ordinal: 85
            ),
            expectedRevision: reopened.revision.rawValue
        )
        let falseCommit = try await reopenedRepository.commit(try fixture.authorize(falsePlan, ordinal: 86))
        XCTAssertEqual(falseCommit.setting(fileSizeID)?.value, SettingValue(boolean: false))
        try await reopenedStore.close()

        let falseReopenStore = fixture.makeStore()
        let falseReopenRepository = fixture.makeRepository(store: falseReopenStore)
        let explicitFalse = try await falseReopenRepository.snapshot(scope)
        XCTAssertEqual(explicitFalse.setting(fileSizeID)?.value, SettingValue(boolean: false))
        let explicitFalseProjection = try await M08Settings.loadGlobalConfiguration(
            from: falseReopenRepository,
            expectedScope: scope,
            expectedRevision: explicitFalse.revision
        )
        XCTAssertFalse(explicitFalseProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let nextUnrelatedPlan = try await falseReopenRepository.preview(
            fixture.draft(
                base: explicitFalse,
                settingID: unrelatedID.rawValue,
                value: try SettingValue(string: "second-unrelated-update"),
                ordinal: 87
            ),
            expectedRevision: explicitFalse.revision.rawValue
        )
        let secondUnrelatedCommit = try await falseReopenRepository.commit(nextUnrelatedPlan)
        XCTAssertEqual(secondUnrelatedCommit.setting(fileSizeID)?.value, SettingValue(boolean: false))
        try await falseReopenStore.close()

        let finalStore = fixture.makeStore()
        let finalRepository = fixture.makeRepository(store: finalStore)
        let finalRead = try await finalRepository.snapshot(scope)
        XCTAssertEqual(finalRead.setting(fileSizeID)?.value, SettingValue(boolean: false))
        let finalProjection = try await M08Settings.loadGlobalConfiguration(
            from: finalRepository,
            expectedScope: scope,
            expectedRevision: finalRead.revision
        )
        XCTAssertFalse(finalProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let truePlan = try await finalRepository.preview(
            fixture.draft(
                base: finalRead,
                settingID: fileSizeID.rawValue,
                value: SettingValue(boolean: true),
                ordinal: 88
            ),
            expectedRevision: finalRead.revision.rawValue
        )
        let trueCommit = try await finalRepository.commit(try fixture.authorize(truePlan, ordinal: 89))
        XCTAssertEqual(trueCommit.setting(fileSizeID)?.value, SettingValue(boolean: true))
        try await finalStore.close()

        let trueReopenStore = fixture.makeStore()
        let trueReopenRepository = fixture.makeRepository(store: trueReopenStore)
        let explicitTrue = try await trueReopenRepository.snapshot(scope)
        let explicitTrueProjection = try await M08Settings.loadGlobalConfiguration(
            from: trueReopenRepository,
            expectedScope: scope,
            expectedRevision: explicitTrue.revision
        )
        XCTAssertEqual(explicitTrue.setting(fileSizeID)?.value, SettingValue(boolean: true))
        XCTAssertTrue(explicitTrueProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let resetPlan = try await trueReopenRepository.preview(
            fixture.resetDraft(base: explicitTrue, settingID: fileSizeID.rawValue, ordinal: 90),
            expectedRevision: explicitTrue.revision.rawValue
        )
        let resetCommit = try await trueReopenRepository.commit(try fixture.authorize(resetPlan, ordinal: 91))
        XCTAssertNil(resetCommit.setting(fileSizeID), "Reset must restore absence, not materialize the source default.")
        try await trueReopenStore.close()

        let resetReopenStore = fixture.makeStore()
        let resetReopenRepository = fixture.makeRepository(store: resetReopenStore)
        let resetReopened = try await resetReopenRepository.snapshot(scope)
        XCTAssertEqual(resetReopened.revision, resetCommit.revision)
        XCTAssertNil(resetReopened.setting(fileSizeID))
        let resetProjection = try await M08Settings.loadGlobalConfiguration(
            from: resetReopenRepository,
            expectedScope: scope,
            expectedRevision: resetReopened.revision
        )
        XCTAssertFalse(resetProjection.isFileSizeVerificationEnabled)
        XCTAssertTrue(resetProjection.shouldVerifyFileSize(expectedSizeAvailable: true))
        try await resetReopenStore.close()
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

    func resetDraft(base: ConfigSnapshot, settingID rawID: String, ordinal: UInt8) throws -> ConfigDraft {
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
            changes: [SettingChange.reset(SettingIdentity(id: SettingID(rawID), scope: scope))]
        )
    }

    func authorize(_ plan: ChangePlan, ordinal: UInt8) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(ordinal)),
            operationID: plan.validation.context.operationID,
            attemptID: attempt,
            generations: generations,
            deadline: MonotonicDeadline(instant: try now.advanced(byNanoseconds: 10_000_000_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: attempt,
            generations: generations,
            choice: .approve
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: DecisionValidationContext(
                operationID: request.operationID,
                attemptID: attempt,
                generations: generations
            ),
            at: now,
            expiresAt: Date().addingTimeInterval(30)
        )
        return try plan.authorizing(authorization, at: Date())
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
