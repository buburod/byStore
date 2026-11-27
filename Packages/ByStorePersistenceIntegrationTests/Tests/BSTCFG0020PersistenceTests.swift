import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0020PersistenceTests: XCTestCase {
    func testM09SourceInheritancePresencePersistsAcrossCommitReopenAndParentChanges() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(86))
        let globalScope = try SettingScope(installationID: installationID)
        let sourceScope = try SettingScope(
            installationID: installationID,
            sourceID: SourceID(rawValue: Self.uuid(87))
        )
        let generations = ContextGenerations()
        let clock = BSTCFG0020PersistenceClock()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(88)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try M09Settings.configurationSchema()
        let owner = RecordingM03OwnerPort()

        func makeService(store: PrivateStore) throws -> ConfigurationService {
            let repository = ConfigurationRepository(
                store: store,
                schema: storeSchema,
                settingSchema: settingSchema,
                currentGenerations: generations,
                clock: clock,
                generationFence: ConfigurationGenerationFenceCoordinator(
                    initial: [globalScope.identity: generations, sourceScope.identity: generations],
                    clock: clock
                )
            )
            return try ConfigurationService(
                repository: repository,
                schema: settingSchema,
                ownerPorts: [ConfigurationOwnerPortRegistration(owner: .sourcesAndCatalog, port: owner)]
            )
        }

        let initialStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
        let initialService = try makeService(store: initialStore)
        let initialGlobal = try await initialService.snapshot(globalScope)
        let initialSource = try await initialService.snapshot(sourceScope)
        let settingValues: [(String, SettingValue)] = [
            (M09Settings.set038, SettingValue(boolean: false)),
            (M09Settings.set079, try SettingValue(string: "nightly")),
            (M09Settings.set088, SettingValue(boolean: false))
        ]
        let laterGlobalValues: [(String, SettingValue)] = [
            (M09Settings.set038, SettingValue(boolean: true)),
            (M09Settings.set079, try SettingValue(string: "preview")),
            (M09Settings.set088, SettingValue(boolean: true))
        ]
        let settingIDs = try Set(settingValues.map { try SettingID($0.0) })

        let initialGlobalProjection = try await M09Settings.loadGlobalConfiguration(
            from: initialService,
            expectedScope: globalScope,
            expectedRevision: initialGlobal.revision
        )
        let initialSourceOverrides = try await M09Settings.loadSourceOverrides(
            from: initialService,
            expectedScope: sourceScope,
            expectedRevision: initialSource.revision
        )
        let initialResolved = try M09ResolvedSourceConfiguration(
            global: initialGlobalProjection,
            source: initialSourceOverrides
        )
        XCTAssertNil(initialSource.setting(try SettingID(M09Settings.set038)))
        XCTAssertNil(initialSource.setting(try SettingID(M09Settings.set079)))
        XCTAssertNil(initialSource.setting(try SettingID(M09Settings.set088)))
        XCTAssertFalse(initialResolved.isBetaUpdatesEnabled)
        XCTAssertEqual(initialResolved.betaUpdatesTrack, "nightly")
        XCTAssertFalse(initialResolved.responseCachingDisabled)

        let sourceIdentities = try settingValues.map {
            SettingIdentity(id: try SettingID($0.0), scope: sourceScope)
        }
        let equalToInheritedDraft = try Self.draft(
            scope: sourceScope,
            base: initialSource,
            generations: generations,
            changes: zip(settingValues, sourceIdentities).map { entry, identity in
                .set(entry.1, for: identity)
            },
            ordinal: 89
        )
        let equalToInheritedPlan = try await initialService.preview(
            equalToInheritedDraft,
            expectedRevision: initialSource.revision.rawValue
        )
        XCTAssertEqual(equalToInheritedPlan.validation.effectiveChangeIDs, settingIDs)
        XCTAssertEqual(equalToInheritedPlan.validation.affectedOwners, [.sourcesAndCatalog])
        XCTAssertEqual(equalToInheritedPlan.validation.effects, [.applyLive])
        XCTAssertEqual(equalToInheritedPlan.validation.transitions, [.none])

        let equalToInheritedResult = try await initialService.apply(
            Self.authorize(equalToInheritedPlan, ordinal: 90, generations: generations, clock: clock)
        )
        XCTAssertEqual(equalToInheritedResult.savedSnapshot.revision.rawValue, initialSource.revision.rawValue + 1)
        XCTAssertEqual(equalToInheritedResult.status, .effectsPending)
        XCTAssertNil(equalToInheritedResult.activeRevision)
        let firstOwnerSteps = await owner.steps
        XCTAssertEqual(firstOwnerSteps, [.apply])

        let repeatedSource = try await initialService.snapshot(sourceScope)
        let repeatedDraft = try Self.draft(
            scope: sourceScope,
            base: repeatedSource,
            generations: generations,
            changes: zip(settingValues, sourceIdentities).map { entry, identity in
                .set(entry.1, for: identity)
            },
            ordinal: 91
        )
        let repeatedPlan = try await initialService.preview(
            repeatedDraft,
            expectedRevision: repeatedSource.revision.rawValue
        )
        XCTAssertTrue(repeatedPlan.validation.effectiveChangeIDs.isEmpty)
        XCTAssertTrue(repeatedPlan.validation.effects.isEmpty)
        let repeatedResult = try await initialService.apply(
            Self.authorize(repeatedPlan, ordinal: 92, generations: generations, clock: clock)
        )
        XCTAssertEqual(repeatedResult.savedSnapshot.revision.rawValue, repeatedSource.revision.rawValue + 1)
        XCTAssertEqual(repeatedResult.status, .saved)
        XCTAssertNil(repeatedResult.activeRevision)
        let repeatedOwnerSteps = await owner.steps
        XCTAssertEqual(repeatedOwnerSteps, firstOwnerSteps, "An identical explicit override commits its revision without another owner effect.")

        try await initialStore.close()

        let reopenedStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
        let reopenedService = try makeService(store: reopenedStore)
        let persistedGlobal = try await reopenedService.snapshot(globalScope)
        let persistedSource = try await reopenedService.snapshot(sourceScope)
        XCTAssertEqual(persistedSource.id, repeatedResult.savedSnapshot.id)
        for (identifier, value) in settingValues {
            XCTAssertEqual(persistedSource.setting(try SettingID(identifier))?.value, value)
        }
        let persistedGlobalProjection = try await M09Settings.loadGlobalConfiguration(
            from: reopenedService,
            expectedScope: globalScope,
            expectedRevision: persistedGlobal.revision
        )
        let persistedSourceOverrides = try await M09Settings.loadSourceOverrides(
            from: reopenedService,
            expectedScope: sourceScope,
            expectedRevision: persistedSource.revision
        )
        let persistedResolved = try M09ResolvedSourceConfiguration(
            global: persistedGlobalProjection,
            source: persistedSourceOverrides
        )
        XCTAssertFalse(persistedResolved.isBetaUpdatesEnabled)
        XCTAssertEqual(persistedResolved.betaUpdatesTrack, "nightly")
        XCTAssertFalse(persistedResolved.responseCachingDisabled)

        let globalIdentities = try laterGlobalValues.map {
            SettingIdentity(id: try SettingID($0.0), scope: globalScope)
        }
        let globalDraft = try Self.draft(
            scope: globalScope,
            base: persistedGlobal,
            generations: generations,
            changes: zip(laterGlobalValues, globalIdentities).map { entry, identity in
                .set(entry.1, for: identity)
            },
            ordinal: 93
        )
        let globalPlan = try await reopenedService.preview(
            globalDraft,
            expectedRevision: persistedGlobal.revision.rawValue
        )
        XCTAssertEqual(globalPlan.validation.effectiveChangeIDs, settingIDs)
        XCTAssertEqual(globalPlan.validation.affectedOwners, [.sourcesAndCatalog])
        XCTAssertEqual(globalPlan.validation.effects, [.applyLive])
        let globalResult = try await reopenedService.apply(
            Self.authorize(globalPlan, ordinal: 94, generations: generations, clock: clock)
        )
        XCTAssertEqual(globalResult.savedSnapshot.revision.rawValue, persistedGlobal.revision.rawValue + 1)
        XCTAssertEqual(globalResult.status, .effectsPending)
        XCTAssertNil(globalResult.activeRevision)

        let sourceAfterParentChange = try await reopenedService.snapshot(sourceScope)
        XCTAssertEqual(sourceAfterParentChange.id, persistedSource.id, "Changing the parent scope must not mutate the persisted source override revision.")
        for (identifier, value) in settingValues {
            XCTAssertEqual(sourceAfterParentChange.setting(try SettingID(identifier))?.value, value)
        }
        let currentGlobalProjection = try await M09Settings.loadGlobalConfiguration(
            from: reopenedService,
            expectedScope: globalScope,
            expectedRevision: globalResult.savedSnapshot.revision
        )
        let currentSourceOverrides = try await M09Settings.loadSourceOverrides(
            from: reopenedService,
            expectedScope: sourceScope,
            expectedRevision: sourceAfterParentChange.revision
        )
        let currentResolved = try M09ResolvedSourceConfiguration(
            global: currentGlobalProjection,
            source: currentSourceOverrides
        )
        XCTAssertFalse(currentResolved.isBetaUpdatesEnabled)
        XCTAssertEqual(currentResolved.betaUpdatesTrack, "nightly")
        XCTAssertFalse(currentResolved.responseCachingDisabled)
        XCTAssertEqual(initialResolved.globalRevision, initialGlobal.revision)
        XCTAssertEqual(initialResolved.sourceRevision, initialSource.revision)
        XCTAssertEqual(persistedResolved.globalRevision, persistedGlobal.revision)
        XCTAssertEqual(persistedResolved.sourceRevision, persistedSource.revision)
        let parentOwnerSteps = await owner.steps
        XCTAssertEqual(parentOwnerSteps, [.apply, .apply])

        try await reopenedStore.close()

        let resetStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
        let resetService = try makeService(store: resetStore)
        let sourceToReset = try await resetService.snapshot(sourceScope)
        let resetDraft = try Self.draft(
            scope: sourceScope,
            base: sourceToReset,
            generations: generations,
            changes: sourceIdentities.map { .reset($0) },
            ordinal: 95
        )
        let resetPlan = try await resetService.preview(
            resetDraft,
            expectedRevision: sourceToReset.revision.rawValue
        )
        XCTAssertEqual(resetPlan.validation.effectiveChangeIDs, settingIDs)
        XCTAssertEqual(resetPlan.validation.effects, [.applyLive])
        let resetResult = try await resetService.apply(
            Self.authorize(resetPlan, ordinal: 96, generations: generations, clock: clock)
        )
        XCTAssertEqual(resetResult.savedSnapshot.revision.rawValue, sourceToReset.revision.rawValue + 1)
        XCTAssertEqual(resetResult.status, .effectsPending)
        XCTAssertNil(resetResult.activeRevision)
        for id in settingIDs {
            XCTAssertNil(resetResult.savedSnapshot.setting(id), "Reset restores inheritance by removing the source override.")
        }
        let resetOwnerSteps = await owner.steps
        XCTAssertEqual(resetOwnerSteps, [.apply, .apply, .apply])

        try await resetStore.close()

        let finalStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
        let finalService = try makeService(store: finalStore)
        let finalGlobal = try await finalService.snapshot(globalScope)
        let finalSource = try await finalService.snapshot(sourceScope)
        XCTAssertEqual(finalSource.id, resetResult.savedSnapshot.id)
        for id in settingIDs {
            XCTAssertNil(finalSource.setting(id))
        }
        let finalGlobalProjection = try await M09Settings.loadGlobalConfiguration(
            from: finalService,
            expectedScope: globalScope,
            expectedRevision: finalGlobal.revision
        )
        let finalSourceOverrides = try await M09Settings.loadSourceOverrides(
            from: finalService,
            expectedScope: sourceScope,
            expectedRevision: finalSource.revision
        )
        let finalResolved = try M09ResolvedSourceConfiguration(
            global: finalGlobalProjection,
            source: finalSourceOverrides
        )
        XCTAssertTrue(finalResolved.isBetaUpdatesEnabled)
        XCTAssertEqual(finalResolved.betaUpdatesTrack, "preview")
        XCTAssertTrue(finalResolved.responseCachingDisabled)
        XCTAssertEqual(initialResolved.globalRevision, initialGlobal.revision)
        XCTAssertEqual(initialResolved.sourceRevision, initialSource.revision)
        XCTAssertEqual(persistedResolved.globalRevision, persistedGlobal.revision)
        XCTAssertEqual(persistedResolved.sourceRevision, persistedSource.revision)
        try await finalStore.close()
    }

    func testSET086VirtualDefaultPresencePersistsAcrossCommitAndReopen() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(80))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let clock = BSTCFG0020PersistenceClock()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(81)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try M08Settings.configurationSchema()

        let initialStore = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let initialRepository = ConfigurationRepository(
            store: initialStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        )
        let initialService = try ConfigurationService(repository: initialRepository, schema: settingSchema, ownerPorts: [])
        let initial = try await initialService.snapshot(scope)
        let initialProjection = try await M08Settings.loadGlobalConfiguration(
            from: initialService,
            expectedScope: scope,
            expectedRevision: initial.revision
        )
        let fileSizeID = try SettingID("SET-086")
        let fileSizeIdentity = SettingIdentity(id: fileSizeID, scope: scope)
        XCTAssertNil(initial.setting(fileSizeID))
        XCTAssertTrue(initialProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let explicitFalseDraft = try Self.draft(
            scope: scope,
            base: initial,
            generations: generations,
            changes: [.set(SettingValue(boolean: false), for: fileSizeIdentity)],
            ordinal: 82
        )
        let explicitFalsePlan = try await initialService.preview(explicitFalseDraft, expectedRevision: initial.revision.rawValue)
        XCTAssertEqual(explicitFalsePlan.validation.effectiveChangeIDs, [fileSizeID])
        XCTAssertEqual(explicitFalsePlan.validation.effects, Set([ConfigurationEffect.nextOperation]))
        XCTAssertEqual(explicitFalsePlan.validation.transitions, Set([ConfigurationTransitionRequirement.none]))
        let explicitFalseResult = try await initialService.apply(
            Self.authorize(explicitFalsePlan, ordinal: 83, generations: generations, clock: clock)
        )
        XCTAssertEqual(explicitFalseResult.status, ConfigurationPlanApplyStatus.saved)
        XCTAssertEqual(explicitFalseResult.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(explicitFalseResult.ownerOutcomes.map(\.status), [ConfigurationOwnerApplyStatus.notRequired])
        XCTAssertNil(explicitFalseResult.activeRevision, "A next-operation preference change does not claim current activation.")
        XCTAssertEqual(explicitFalseResult.savedSnapshot.setting(fileSizeID)?.value, SettingValue(boolean: false))
        let explicitFalseProjection = try await M08Settings.loadGlobalConfiguration(
            from: initialService,
            expectedScope: scope,
            expectedRevision: explicitFalseResult.savedSnapshot.revision
        )
        XCTAssertFalse(explicitFalseProjection.shouldVerifyFileSize(expectedSizeAvailable: true))
        XCTAssertTrue(initialProjection.shouldVerifyFileSize(expectedSizeAvailable: true), "A retained projection remains immutable.")

        try await initialStore.close()
        let reopenedStore = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let reopenedRepository = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        )
        let reopenedService = try ConfigurationService(repository: reopenedRepository, schema: settingSchema, ownerPorts: [])
        let reopened = try await reopenedService.snapshot(scope)
        XCTAssertEqual(reopened.id, explicitFalseResult.savedSnapshot.id)
        XCTAssertEqual(reopened.setting(fileSizeID)?.value, SettingValue(boolean: false))
        let reopenedProjection = try await M08Settings.loadGlobalConfiguration(
            from: reopenedService,
            expectedScope: scope,
            expectedRevision: reopened.revision
        )
        XCTAssertFalse(reopenedProjection.shouldVerifyFileSize(expectedSizeAvailable: true))

        let resetDraft = try Self.draft(
            scope: scope,
            base: reopened,
            generations: generations,
            changes: [.reset(fileSizeIdentity)],
            ordinal: 84
        )
        let resetPlan = try await reopenedService.preview(resetDraft, expectedRevision: reopened.revision.rawValue)
        XCTAssertEqual(resetPlan.validation.effectiveChangeIDs, [fileSizeID])
        XCTAssertEqual(resetPlan.validation.effects, Set([ConfigurationEffect.nextOperation]))
        let resetResult = try await reopenedService.apply(
            Self.authorize(resetPlan, ordinal: 85, generations: generations, clock: clock)
        )
        XCTAssertEqual(resetResult.savedSnapshot.revision.rawValue, reopened.revision.rawValue + 1)
        XCTAssertNil(resetResult.savedSnapshot.setting(fileSizeID))
        XCTAssertFalse(reopenedProjection.shouldVerifyFileSize(expectedSizeAvailable: true))
        try await reopenedStore.close()

        let finalStore = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let finalRepository = ConfigurationRepository(
            store: finalStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        )
        let finalService = try ConfigurationService(repository: finalRepository, schema: settingSchema, ownerPorts: [])
        let finalSnapshot = try await finalService.snapshot(scope)
        XCTAssertEqual(finalSnapshot.id, resetResult.savedSnapshot.id)
        XCTAssertNil(finalSnapshot.setting(fileSizeID))
        let resetProjection = try await M08Settings.loadGlobalConfiguration(
            from: finalService,
            expectedScope: scope,
            expectedRevision: finalSnapshot.revision
        )
        XCTAssertTrue(resetProjection.shouldVerifyFileSize(expectedSizeAvailable: true))
        try await finalStore.close()
    }

    func testAppleheadersMigrationPersistsReopensAndSurvivesUnrelatedM03Change() async throws {
        let baseURL = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let rootURL = baseURL.appendingPathComponent("bystore-cfg0020-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(1))
        let scope = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(2)))
        let generations = ContextGenerations()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(3)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(registry: M03Settings.configurationRegistry())
        let migrationValues: [(String, String)] = [
            ("grandSlam.service", "persisted-service"),
            ("grandSlam.headerVersion", "persisted-header-version"),
            ("grandSlam.authApp", "persisted-auth-app"),
            ("grandSlam.userAgent", "persisted-grand-slam-agent"),
            ("appleAuth.appIDKey", String(repeating: "a", count: 64)),
            ("appleAuth.userAgent", "persisted-apple-auth-agent"),
            ("developerServices.clientID", "persisted-client-id"),
            ("developerServices.protocolVersion", "persisted-protocol"),
            ("developerServices.servicesProtocolVersion", "persisted-services-protocol"),
            ("developerServices.userAgent", "persisted-developer-services-agent")
        ]
        let legacyEntries = try migrationValues.map {
            try M03AppleheadersLegacyEntry(key: $0.0, value: SettingValue(string: $0.1))
        }
        let migrated = try AppleheadersSettings.migrateConfiguration(
            legacyEntries,
            sourceSchema: .version(SettingSchema.v1Version),
            sourceScopeProvenance: scope,
            destinationScope: scope
        )
        XCTAssertEqual(migrated.settings.count, 10)

        let writerStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let writer = ConfigurationRepository(
            store: writerStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
        let initial = try await writer.snapshot(scope)
        let initialProjection = try await AppleheadersSettings.loadConfiguration(
            from: writer,
            expectedScope: scope,
            expectedRevision: initial.revision
        )
        XCTAssertEqual(initialProjection.grandSlamService.rawValue, "iCloud")

        var changes = migrated.settings.map { setting in
            SettingChange.set(setting.value, for: setting.identity)
        }
        let keepHeadersID = try SettingID("SET-065")
        changes.append(.set(
            SettingValue(boolean: false),
            for: SettingIdentity(id: keepHeadersID, scope: scope)
        ))
        let firstContext = try Self.context(scope: scope, revision: initial.revision, suffix: 4)
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: initial.id, context: firstContext, changes: changes)
        let plan = try await writer.preview(draft, expectedRevision: initial.revision.rawValue)
        XCTAssertEqual(plan.validation.affectedOwners, [.accounts])
        XCTAssertEqual(plan.validation.effects, [.applyLive, .invalidateGeneration])
        XCTAssertEqual(plan.validation.transitions, [.drain, .none])
        let committed = try await writer.commit(Self.authorize(plan, suffix: 6))
        XCTAssertEqual(committed.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(committed.setting(keepHeadersID)?.value, SettingValue(boolean: false))
        try Self.assertHeaderValues(committed, scope: scope, expected: migrationValues)
        try await writerStore.close()

        let reopenedStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let reopenedWriter = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
        let reopened = try await reopenedWriter.snapshot(scope)
        XCTAssertEqual(reopened.id, committed.id)
        try Self.assertHeaderValues(reopened, scope: scope, expected: migrationValues)
        let reopenedProjection = try await AppleheadersSettings.loadConfiguration(
            from: reopenedWriter,
            expectedScope: scope,
            expectedRevision: reopened.revision
        )
        XCTAssertEqual(reopenedProjection.appleAuthAppIDKey.rawValue, String(repeating: "a", count: 64))
        XCTAssertEqual(reopenedProjection.developerServicesUserAgent.rawValue, "persisted-developer-services-agent")

        let unrelatedContext = try Self.context(scope: scope, revision: reopened.revision, suffix: 5)
        let unrelatedDraft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: reopened.id,
            context: unrelatedContext,
            changes: [.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: keepHeadersID, scope: scope)
            )]
        )
        let unrelatedPlan = try await reopenedWriter.preview(unrelatedDraft, expectedRevision: reopened.revision.rawValue)
        let afterUnrelatedChange = try await reopenedWriter.commit(Self.authorize(unrelatedPlan, suffix: 7))
        XCTAssertEqual(afterUnrelatedChange.revision.rawValue, reopened.revision.rawValue + 1)
        XCTAssertEqual(afterUnrelatedChange.setting(keepHeadersID)?.value, SettingValue(boolean: true))
        try Self.assertHeaderValues(afterUnrelatedChange, scope: scope, expected: migrationValues)
        try await reopenedStore.close()

        let finalStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let finalRepository = ConfigurationRepository(
            store: finalStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
        let finalSnapshot = try await finalRepository.snapshot(scope)
        XCTAssertEqual(finalSnapshot.id, afterUnrelatedChange.id)
        XCTAssertEqual(finalSnapshot.setting(keepHeadersID)?.value, SettingValue(boolean: true))
        try Self.assertHeaderValues(finalSnapshot, scope: scope, expected: migrationValues)
        try await finalStore.close()
    }

    func testAccountIsolationHistoricalProjectionAndRejectedMutationPreserveLastGood() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(41))
        let accountA = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(42)))
        let accountB = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(43)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        let clock = BSTCFG0020PersistenceClock()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(44)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let aKey = try SettingID("SET-119")
        let aInitialValue = String(repeating: "aB09", count: 16)
        let bInitialValue = String(repeating: "C0dE", count: 16)
        let aOpaque = try ConfigurationCompatibilityEntry(
            legacyKey: "private.account-a.opaque",
            value: SettingValue(string: "account-a-opaque-sentinel")
        )
        let bOpaque = try ConfigurationCompatibilityEntry(
            legacyKey: "private.account-b.opaque",
            value: SettingValue(string: "account-b-opaque-sentinel")
        )
        let initialA = try Self.snapshot(
            scope: accountA,
            revision: 1,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: aKey, scope: accountA),
                value: SettingValue(string: aInitialValue),
                businessOwner: .accounts
            )],
            entries: [aOpaque]
        )
        let initialB = try Self.snapshot(
            scope: accountB,
            revision: 1,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: aKey, scope: accountB),
                value: SettingValue(string: bInitialValue),
                businessOwner: .accounts
            )],
            entries: [bOpaque]
        )
        try await Self.seedSnapshot(
            initialA, rootURL: rootURL, installationID: installationID,
            storeSchemaID: storeSchema.id, generations: generations, ordinal: 45
        )
        try await Self.seedSnapshot(
            initialB, rootURL: rootURL, installationID: installationID,
            storeSchemaID: storeSchema.id, generations: generations, ordinal: 46
        )

        let store = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let repository = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: try SettingSchema(registry: M03Settings.configurationRegistry()),
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [
                accountA.identity: generations,
                accountB.identity: generations
            ], clock: clock)
        )
        let readA = try await repository.snapshot(accountA)
        let readB = try await repository.snapshot(accountB)
        XCTAssertEqual(readA.setting(aKey)?.value.stringValue, aInitialValue)
        XCTAssertEqual(readB.setting(aKey)?.value.stringValue, bInitialValue)
        XCTAssertEqual(readA.compatibilityEntries, [aOpaque])
        XCTAssertEqual(readB.compatibilityEntries, [bOpaque])
        let oldProjectionA = try await AppleheadersSettings.loadConfiguration(
            from: repository, expectedScope: accountA, expectedRevision: readA.revision
        )
        let initialProjectionB = try await AppleheadersSettings.loadConfiguration(
            from: repository, expectedScope: accountB, expectedRevision: readB.revision
        )
        XCTAssertEqual(oldProjectionA.appleAuthAppIDKey.rawValue, aInitialValue)
        XCTAssertEqual(initialProjectionB.appleAuthAppIDKey.rawValue, bInitialValue)

        XCTAssertThrowsError(try AppleheadersSettings.migrateConfiguration(
            [try M03AppleheadersLegacyEntry(key: "appleAuth.appIDKey", value: SettingValue(string: bInitialValue))],
            sourceSchema: .version(1), sourceScopeProvenance: accountA, destinationScope: accountB
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let badCandidate = try Self.draft(
            scope: accountA,
            base: readA,
            generations: generations,
            changes: [
                .set(SettingValue(string: "new-service"), for: SettingIdentity(id: try SettingID("SET-115"), scope: accountA)),
                .set(SettingValue(string: "not-hex"), for: SettingIdentity(id: aKey, scope: accountA))
            ],
            ordinal: 47
        )
        do {
            _ = try await repository.preview(badCandidate, expectedRevision: readA.revision.rawValue)
            XCTFail("A mixed valid and invalid candidate must be rejected as a whole.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let afterRejected = try await repository.snapshot(accountA)
        XCTAssertEqual(afterRejected.id, readA.id)
        XCTAssertEqual(afterRejected.setting(aKey)?.value.stringValue, aInitialValue)
        XCTAssertEqual(afterRejected.compatibilityEntries, [aOpaque])

        let newAValue = String(repeating: "dE09", count: 16)
        let validDraft = try Self.draft(
            scope: accountA,
            base: afterRejected,
            generations: generations,
            changes: [.set(SettingValue(string: newAValue), for: SettingIdentity(id: aKey, scope: accountA))],
            ordinal: 48
        )
        let plan = try await repository.preview(validDraft, expectedRevision: afterRejected.revision.rawValue)
        let committedA = try await repository.commit(Self.authorize(plan, ordinal: 59, generations: generations, clock: clock))
        XCTAssertEqual(committedA.revision.rawValue, afterRejected.revision.rawValue + 1)
        XCTAssertEqual(committedA.compatibilityEntries, [aOpaque])
        XCTAssertEqual(committedA.setting(aKey)?.value.stringValue, newAValue)
        XCTAssertEqual(oldProjectionA.revision, readA.revision)
        XCTAssertEqual(oldProjectionA.scope, accountA)
        XCTAssertEqual(oldProjectionA.appleAuthAppIDKey.rawValue, aInitialValue)

        let newProjectionA = try await AppleheadersSettings.loadConfiguration(
            from: repository, expectedScope: accountA, expectedRevision: committedA.revision
        )
        XCTAssertEqual(newProjectionA.appleAuthAppIDKey.rawValue, newAValue)
        XCTAssertEqual(initialProjectionB.appleAuthAppIDKey.rawValue, bInitialValue)
        let unchangedAccountB = try await repository.snapshot(accountB)
        XCTAssertEqual(unchangedAccountB.setting(aKey)?.value.stringValue, bInitialValue)

        let wrongInstallation = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(49)),
            accountID: AccountID(rawValue: Self.uuid(42))
        )
        do {
            _ = try await repository.snapshot(wrongInstallation)
            XCTFail("A PrivateStore opened for another installation must not read this account row.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        try await store.close()

        let reopenedStore = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let reopenedRepository = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: try SettingSchema(registry: M03Settings.configurationRegistry()),
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [
                accountA.identity: generations,
                accountB.identity: generations
            ], clock: clock)
        )
        let reopenedA = try await reopenedRepository.snapshot(accountA)
        let reopenedB = try await reopenedRepository.snapshot(accountB)
        XCTAssertEqual(reopenedA.setting(aKey)?.value.stringValue, newAValue)
        XCTAssertEqual(reopenedB.setting(aKey)?.value.stringValue, bInitialValue)
        XCTAssertEqual(reopenedA.compatibilityEntries, [aOpaque])
        XCTAssertEqual(reopenedB.compatibilityEntries, [bOpaque])
        let reopenedProjection = try await AppleheadersSettings.loadConfiguration(
            from: reopenedRepository, expectedScope: accountA, expectedRevision: reopenedA.revision
        )
        XCTAssertEqual(reopenedProjection.appleAuthAppIDKey.rawValue, newAValue)
        try await reopenedStore.close()
    }

    func testConfigurationServiceDrainsThenAppliesCoalescedM03EffectsWithoutClaimingActivation() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(50))
        let scope = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(51)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        let clock = BSTCFG0020PersistenceClock()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(52)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(registry: M03Settings.configurationRegistry())
        let store = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let repository = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        )
        let owner = RecordingM03OwnerPort()
        let service = try ConfigurationService(
            repository: repository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .accounts, port: owner)]
        )
        let initial = try await service.snapshot(scope)
        let changes = try (115...124).map { rawID -> SettingChange in
            let value = rawID == 119 ? String(repeating: "aB09", count: 16) : "service-value-\(rawID)"
            return .set(
                try SettingValue(string: value),
                for: SettingIdentity(id: try SettingID("SET-\(rawID)"), scope: scope)
            )
        } + [
            .set(SettingValue(boolean: false), for: SettingIdentity(id: try SettingID("SET-065"), scope: scope))
        ]
        let draft = try Self.draft(scope: scope, base: initial, generations: generations, changes: changes, ordinal: 53)
        let plan = try await service.preview(draft, expectedRevision: initial.revision.rawValue)
        XCTAssertEqual(plan.validation.affectedOwners, [.accounts])
        XCTAssertEqual(plan.validation.effects, [.invalidateGeneration, .applyLive])
        XCTAssertEqual(plan.validation.transitions, [.drain, .none])

        let result = try await service.apply(Self.authorize(plan, ordinal: 58, generations: generations, clock: clock))
        XCTAssertEqual(result.status, .effectsPending,
                       "The fake applies the request but does not implement the later exact activation/reprobe authority.")
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(result.ownerOutcomes.map(\.owner), [.accounts])
        XCTAssertEqual(result.ownerOutcomes.first?.status, .effectsPending)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)

        let steps = await owner.steps
        XCTAssertEqual(steps, [.drain, .apply])
        let requests = await owner.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.owner, .accounts)
            XCTAssertEqual(request.scope, scope)
            XCTAssertEqual(request.baseSnapshotID, initial.id)
            XCTAssertEqual(request.targetSnapshotID, result.savedSnapshot.id)
            XCTAssertEqual(Set(request.changes.map { $0.identity.id.rawValue }),
                           Set(["SET-065"] + (115...124).map { "SET-\($0)" }))
            XCTAssertEqual(request.effects, [.invalidateGeneration, .applyLive])
            XCTAssertEqual(request.transitions, [.drain, .none])
        }

        let persisted = try await repository.snapshot(scope)
        XCTAssertEqual(persisted.id, result.savedSnapshot.id)
        XCTAssertEqual(persisted.setting(try SettingID("SET-119"))?.value.stringValue, String(repeating: "aB09", count: 16))
        XCTAssertEqual(persisted.setting(try SettingID("SET-065"))?.value, SettingValue(boolean: false))

        let unchangedAppleheaders = try (115...124).map { rawID -> SettingChange in
            let id = try SettingID("SET-\(rawID)")
            let setting = try XCTUnwrap(persisted.setting(id))
            return .set(setting.value, for: setting.identity)
        }
        let noOpDraft = try Self.draft(
            scope: scope,
            base: persisted,
            generations: generations,
            changes: unchangedAppleheaders,
            ordinal: 54
        )
        let noOpPlan = try await service.preview(noOpDraft, expectedRevision: persisted.revision.rawValue)
        XCTAssertTrue(noOpPlan.validation.affectedOwners.isEmpty)
        XCTAssertTrue(noOpPlan.validation.effects.isEmpty)
        XCTAssertTrue(noOpPlan.validation.transitions.isEmpty)
        XCTAssertEqual(noOpPlan.proposedSnapshotID.revision.rawValue, persisted.revision.rawValue + 1)

        let noOpResult = try await service.apply(
            Self.authorize(noOpPlan, ordinal: 60, generations: generations, clock: clock)
        )
        XCTAssertEqual(noOpResult.status, .saved)
        XCTAssertTrue(noOpResult.ownerOutcomes.isEmpty)
        XCTAssertEqual(noOpResult.savedSnapshot.revision.rawValue, persisted.revision.rawValue + 1)
        let observedSteps = await owner.steps
        let observedRequests = await owner.requests
        XCTAssertEqual(observedSteps, [.drain, .apply])
        XCTAssertEqual(observedRequests.count, 2)

        let afterNoOp = try await repository.snapshot(scope)
        XCTAssertEqual(afterNoOp.id, noOpResult.savedSnapshot.id)
        XCTAssertEqual(afterNoOp.setting(try SettingID("SET-119"))?.value.stringValue, String(repeating: "aB09", count: 16))

        let unchangedIdentity = try XCTUnwrap(afterNoOp.setting(try SettingID("SET-115"))?.identity)
        let changingIdentity = try XCTUnwrap(afterNoOp.setting(try SettingID("SET-119"))?.identity)
        let changedAppID = try SettingValue(string: String(repeating: "C", count: 64))
        let mixedDraft = try Self.draft(
            scope: scope,
            base: afterNoOp,
            generations: generations,
            changes: [
                .set(try XCTUnwrap(afterNoOp.setting(unchangedIdentity.id)?.value), for: unchangedIdentity),
                .set(changedAppID, for: changingIdentity)
            ],
            ordinal: 61
        )
        let mixedPlan = try await service.preview(mixedDraft, expectedRevision: afterNoOp.revision.rawValue)
        XCTAssertEqual(mixedPlan.validation.effectiveChangeIDs, [changingIdentity.id])
        let mixedResult = try await service.apply(
            Self.authorize(mixedPlan, ordinal: 62, generations: generations, clock: clock)
        )
        XCTAssertEqual(mixedResult.status, .effectsPending)
        XCTAssertEqual(mixedResult.savedSnapshot.revision.rawValue, afterNoOp.revision.rawValue + 1)
        let observedMixedSteps = await owner.steps
        let observedMixedRequests = await owner.requests
        XCTAssertEqual(observedMixedSteps, [.drain, .apply, .drain, .apply])
        XCTAssertEqual(observedMixedRequests.count, 4)
        for request in observedMixedRequests.suffix(2) {
            XCTAssertEqual(request.changes.map { $0.identity.id }, [changingIdentity.id])
        }

        let afterMixed = try await repository.snapshot(scope)
        XCTAssertEqual(afterMixed.id, mixedResult.savedSnapshot.id)
        XCTAssertEqual(afterMixed.setting(changingIdentity.id)?.value, changedAppID)
        let forgedTarget = try SettingValue(string: String(repeating: "D", count: 64))
        let forgedBaseSettings = afterMixed.settings.map { setting in
            setting.identity.id == changingIdentity.id
                ? ConfigurationSetting(identity: setting.identity, value: forgedTarget, businessOwner: setting.businessOwner)
                : setting
        }
        let forgedBase = try ConfigSnapshot(
            id: afterMixed.id,
            scope: scope,
            settings: forgedBaseSettings,
            compatibilityEntries: afterMixed.compatibilityEntries,
            providerRegistry: afterMixed.providerRegistry
        )
        let forgedDraft = try Self.draft(
            scope: scope,
            base: afterMixed,
            generations: generations,
            changes: [.set(forgedTarget, for: changingIdentity)],
            ordinal: 63
        )
        let definitions = Dictionary(uniqueKeysWithValues: settingSchema.registry.descriptors.map {
            ($0.id, $0.definition)
        })
        let forgedValidation = try forgedDraft.validate(
            against: forgedBase,
            definitions: definitions,
            expectedRevision: afterMixed.revision.rawValue,
            currentGenerations: generations,
            at: Date()
        )
        XCTAssertTrue(forgedValidation.isValid)
        XCTAssertTrue(forgedValidation.effectiveChangeIDs.isEmpty)
        let forgedPlan = try ChangePlan(id: Self.uuid(64), validation: forgedValidation)
        do {
            _ = try await service.apply(
                Self.authorize(forgedPlan, ordinal: 65, generations: generations, clock: clock)
            )
            XCTFail("M02 must recompute no-op evidence against the authoritative base snapshot before saving.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let afterForgedRejection = try await repository.snapshot(scope)
        XCTAssertEqual(afterForgedRejection.id, afterMixed.id)
        XCTAssertEqual(afterForgedRejection.setting(changingIdentity.id)?.value, changedAppID)
        let finalSteps = await owner.steps
        let finalRequests = await owner.requests
        XCTAssertEqual(finalSteps, observedMixedSteps)
        XCTAssertEqual(finalRequests.count, observedMixedRequests.count)
        try await store.close()
    }

    func testM02RepositoryRejectsMalformedUnrelatedPersistedRowBeforeM03Projection() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(54))
        let scope = try SettingScope(installationID: installationID, accountID: AccountID(rawValue: Self.uuid(55)))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        let clock = BSTCFG0020PersistenceClock()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(56)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let malformedUnrelated = ConfigurationSetting(
            identity: SettingIdentity(id: try SettingID("SET-065"), scope: scope),
            value: try SettingValue(string: "wrong-type"),
            businessOwner: .accounts
        )
        let malformedSnapshot = try Self.snapshot(scope: scope, revision: 1, settings: [malformedUnrelated], entries: [])
        try await Self.seedSnapshot(
            malformedSnapshot, rootURL: rootURL, installationID: installationID,
            storeSchemaID: storeSchema.id, generations: generations, ordinal: 57
        )

        let store = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let repository = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: try SettingSchema(registry: M03Settings.configurationRegistry()),
            currentGenerations: generations,
            clock: clock,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        )
        do {
            _ = try await AppleheadersSettings.loadConfiguration(
                from: repository,
                expectedScope: scope,
                expectedRevision: malformedSnapshot.revision
            )
            XCTFail("M03 projection reads must pass the complete M02 schema boundary first.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await store.close()
    }

    private static func assertHeaderValues(
        _ snapshot: ConfigSnapshot,
        scope: SettingScope,
        expected: [(String, String)],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        for (offset, row) in expected.enumerated() {
            let id = try SettingID("SET-\(115 + offset)")
            let setting = snapshot.setting(id)
            XCTAssertEqual(setting?.identity.scope, scope, file: file, line: line)
            XCTAssertEqual(setting?.businessOwner, .accounts, file: file, line: line)
            XCTAssertEqual(setting?.value.stringValue, row.1, file: file, line: line)
        }
    }

    private static func context(
        scope: SettingScope,
        revision: ConfigurationRevision,
        suffix: UInt8
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: uuid(suffix)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
    }

    private static func authorize(_ plan: ChangePlan, suffix: UInt8) throws -> ChangePlan {
        let frozen = plan.validation.context
        let decisionID = DecisionID(rawValue: uuid(suffix))
        let attemptID = AttemptID(rawValue: uuid(suffix + 1))
        let monotonicNow = MonotonicInstant(uptimeNanoseconds: 100)
        let request = try DecisionRequest(
            id: decisionID,
            operationID: frozen.operationID,
            attemptID: attemptID,
            generations: frozen.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 500)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: decisionID,
            operationID: frozen.operationID,
            attemptID: attemptID,
            generations: frozen.generations,
            choice: .approve
        )
        let decisionContext = DecisionValidationContext(
            operationID: frozen.operationID,
            attemptID: attemptID,
            generations: frozen.generations
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: decisionContext,
            at: monotonicNow,
            expiresAt: frozen.deadline.instant.addingTimeInterval(-1)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }

    private static func integrationRoot() throws -> URL {
        let baseURL = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = baseURL.appendingPathComponent("bystore-cfg0020-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func snapshot(
        scope: SettingScope,
        revision: UInt64,
        settings: [ConfigurationSetting],
        entries: [ConfigurationCompatibilityEntry]
    ) throws -> ConfigSnapshot {
        try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: revision)
            ),
            scope: scope,
            settings: settings,
            compatibilityEntries: entries
        )
    }

    private static func seedSnapshot(
        _ snapshot: ConfigSnapshot,
        rootURL: URL,
        installationID: InstallationID,
        storeSchemaID: StoreSchemaID,
        generations: ContextGenerations,
        ordinal: UInt8
    ) async throws {
        let clock = BSTCFG0020PersistenceClock()
        let store = PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
        let legacySchema = try StoreSchema(id: storeSchemaID, version: 1, minimumReadableVersion: 1)
        guard case .ready = try await store.open(legacySchema) else {
            throw BSTCFG0020PersistenceTestError.seedNotReady
        }
        let currentRevision = try await store.revision(for: snapshot.scope.identity, generations: generations)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: uuid(ordinal &+ 1)),
            attemptID: AttemptID(rawValue: uuid(ordinal &+ 2))
        )
        let mutation = try OwnerMutationPlan(
            id: uuid(ordinal &+ 3),
            owner: .configuration,
            operation: operation,
            scope: snapshot.scope.identity,
            generations: generations,
            deadline: try MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: clock),
            mutations: [.upsert(.configuration(snapshot))]
        )
        _ = try await store.commit(.ownerChanges(mutation), expectedRevision: currentRevision)
        try await store.close()
    }

    private static func draft(
        scope: SettingScope,
        base: ConfigSnapshot,
        generations: ContextGenerations,
        changes: [SettingChange],
        ordinal: UInt8
    ) throws -> ConfigDraft {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: uuid(ordinal)),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        return try ConfigDraft(scope: scope, baseSnapshotID: base.id, context: context, changes: changes)
    }

    private static func authorize(
        _ plan: ChangePlan,
        ordinal: UInt8,
        generations: ContextGenerations,
        clock: BSTCFG0020PersistenceClock
    ) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: uuid(ordinal)),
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
            expiresAt: plan.validation.context.deadline.instant.addingTimeInterval(-1)
        )
        return try plan.authorizing(authorization, at: Date())
    }
}

private actor RecordingM03OwnerPort: ConfigurationOwnerTransitionPort {
    private(set) var steps: [ConfigurationOwnerTransitionStep] = []
    private(set) var requests: [ConfigurationOwnerChangeRequest] = []

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        steps.append(.drain)
        requests.append(request)
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        steps.append(.apply)
        requests.append(request)
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        steps.append(.restart)
        requests.append(request)
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        steps.append(.reprobe)
        requests.append(request)
        throw Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unavailable,
            phase: .observing,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}

private struct BSTCFG0020PersistenceClock: MonotonicClock, Sendable {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private enum BSTCFG0020PersistenceTestError: Error {
    case seedNotReady
}
