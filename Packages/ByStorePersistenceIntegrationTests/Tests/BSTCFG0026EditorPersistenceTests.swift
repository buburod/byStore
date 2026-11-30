import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0026EditorPersistenceTests: XCTestCase {
    func testAnisetteEditorCommitSurvivesPrivateStoreReopen() async throws {
        let scope = try SettingScope(
            installationID: InstallationID(Self.uuid(1)),
            accountID: AccountID(Self.uuid(2)),
            providerID: ProviderID(rawValue: "anisette")
        )
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        try await assertEditorRoundTrip(
            editor: .anisette,
            field: .anisetteClientInfo,
            settingID: "SET-012",
            value: "persisted-anisette-client",
            json: Data(#"{"clientInfo":"persisted-anisette-client"}"#.utf8),
            scope: scope,
            generations: generations,
            descriptors: try ProviderSettings.configurationDescriptors()
        )
    }

    func testSideSignEditorCommitSurvivesPrivateStoreReopen() async throws {
        let scope = try SettingScope(
            installationID: InstallationID(Self.uuid(11)),
            accountID: AccountID(Self.uuid(12))
        )
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let json = Data(#"{"grandSlam":{"service":"persisted-service","headerVersion":"1.0.1","authApp":"com.example.auth","userAgent":"Persisted/1"},"appleAuth":{"appIDKey":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","userAgent":"Persisted/1"},"developerServices":{"clientID":"persisted-client","protocolVersion":"QH65B2","servicesProtocolVersion":"v1","userAgent":"Persisted/1"}}"#.utf8)

        try await assertEditorRoundTrip(
            editor: .sideSign,
            field: .sideSignGrandSlamService,
            settingID: "SET-115",
            value: "persisted-service",
            json: json,
            scope: scope,
            generations: generations,
            descriptors: try AppleheadersSettings.configurationDescriptors()
        )
    }

    func testInteractiveAndRawJSONCommitsAreEquivalentForBothEditors() async throws {
        let cases: [(ConfigurationEditorKind, SettingScope, ContextGenerations, ConfigurationEditorField, String, Data, [SettingDescriptor])] = [
            (
                .anisette,
                try SettingScope(
                    installationID: InstallationID(Self.uuid(21)),
                    accountID: AccountID(Self.uuid(22)),
                    providerID: ProviderID(rawValue: "anisette")
                ),
                ContextGenerations(account: AccountGeneration(rawValue: 4)),
                .anisetteClientInfo,
                "equivalent-client",
                Data(#"{"clientInfo":"equivalent-client"}"#.utf8),
                try ProviderSettings.configurationDescriptors()
            ),
            (
                .sideSign,
                try SettingScope(
                    installationID: InstallationID(Self.uuid(31)),
                    accountID: AccountID(Self.uuid(32))
                ),
                ContextGenerations(account: AccountGeneration(rawValue: 5)),
                .sideSignGrandSlamService,
                "equivalent-service",
                try Self.sideSignJSON(service: "equivalent-service"),
                try AppleheadersSettings.configurationDescriptors()
            )
        ]

        for (editor, scope, generations, field, value, json, descriptors) in cases {
            let interactive = try await runEditorCommit(
                editor: editor,
                route: .interactive,
                field: field,
                value: value,
                json: json,
                scope: scope,
                generations: generations,
                descriptors: descriptors
            )
            let raw = try await runEditorCommit(
                editor: editor,
                route: .rawJSON,
                field: field,
                value: value,
                json: json,
                scope: scope,
                generations: generations,
                descriptors: descriptors
            )

            XCTAssertEqual(interactive.initialSnapshot.scope, raw.initialSnapshot.scope)
            XCTAssertEqual(interactive.initialSnapshot.revision, raw.initialSnapshot.revision)
            XCTAssertEqual(interactive.initialSnapshot.schemaVersion, raw.initialSnapshot.schemaVersion)
            XCTAssertEqual(interactive.schemaID, raw.schemaID)
            XCTAssertEqual(interactive.candidate.entries, raw.candidate.entries)
            XCTAssertEqual(interactive.candidate.scope, raw.candidate.scope)
            XCTAssertEqual(interactive.candidate.baseSnapshotID, raw.candidate.baseSnapshotID)
            XCTAssertEqual(interactive.candidate.context?.generations, raw.candidate.context?.generations)
            XCTAssertEqual(interactive.plan.validation.changes, raw.plan.validation.changes)
            XCTAssertEqual(interactive.plan.validation.effectiveChangeIDs, raw.plan.validation.effectiveChangeIDs)
            XCTAssertEqual(interactive.plan.validation.affectedOwners, raw.plan.validation.affectedOwners)
            XCTAssertEqual(interactive.plan.validation.effects, raw.plan.validation.effects)
            XCTAssertEqual(interactive.plan.validation.transitions, raw.plan.validation.transitions)
            XCTAssertEqual(interactive.plan.requiresExplicitAuthorization, raw.plan.requiresExplicitAuthorization)
            XCTAssertEqual(interactive.plan.proposedSnapshotID.revision, raw.plan.proposedSnapshotID.revision)
            XCTAssertEqual(interactive.savedSnapshot.settings, raw.savedSnapshot.settings)
            XCTAssertEqual(interactive.savedSnapshot.revision, raw.savedSnapshot.revision)
            XCTAssertEqual(interactive.savedSnapshot.compatibilityEntries, raw.savedSnapshot.compatibilityEntries)
            XCTAssertEqual(interactive.ownerSteps, raw.ownerSteps)
            XCTAssertEqual(interactive.applied.status, raw.applied.status)
            XCTAssertEqual(interactive.applied.activeRevision, raw.applied.activeRevision)
            XCTAssertEqual(interactive.restoredSnapshot, interactive.savedSnapshot)
            XCTAssertEqual(raw.restoredSnapshot, raw.savedSnapshot)
            XCTAssertEqual(interactive.restoredCandidate.entries, raw.restoredCandidate.entries)
            XCTAssertEqual(interactive.reopenedMode, .interactive)
            XCTAssertEqual(raw.reopenedMode, .interactive)
            XCTAssertNil(interactive.reopenedRawText)
            XCTAssertNil(raw.reopenedRawText)
            XCTAssertEqual(interactive.presentationRows.count, 0)
            XCTAssertEqual(raw.presentationRows.count, 0)
        }
    }

    func testResetRoutesPersistThroughPrivateStoreAndReopenForBothEditors() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            for route in [EditorResetRoute.interactive, .raw, .interactiveToRaw, .rawToInteractive] {
                try await assertPersistedReset(editor: editor, route: route)
            }
        }
    }

    func testAbsentOverridesResolveCanonicalDefaultsThroughResetAndReopen() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            try await assertAbsentReset(editor: editor)
        }
    }

    func testExplicitSideSignDefaultRemainsSetThroughRawCommit() async throws {
        let editor = ConfigurationEditorKind.sideSign
        let scope = try Self.scope(for: editor, seed: 101)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 10))
        let descriptors = try Self.descriptors(for: editor)
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let first = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let empty = try await first.repository.snapshot(scope)
        let initial = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: first.service,
            scope: scope,
            context: Self.context(scope: scope, revision: empty.revision, generations: generations)
        )
        _ = try await initial.updateInteractive(field: .sideSignGrandSlamService, value: "explicit-default-seed")
        let initialState = await initial.state()
        let seeded = try await initial.save(authorizedPlan: Self.authorize(initialState.changePlan))
        try await first.store.close()

        let second = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let base = try await second.repository.snapshot(scope)
        let session = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: second.service,
            scope: scope,
            context: Self.context(scope: scope, revision: base.revision, generations: generations)
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        let generated = try XCTUnwrap(reset.rawJSONText)
        let defaults = Dictionary(uniqueKeysWithValues: descriptors.compactMap { descriptor -> (String, String)? in
            guard case .value(let value) = descriptor.effectiveDefault,
                  let string = value.stringValue else { return nil }
            return (descriptor.id.rawValue, string)
        })
        XCTAssertEqual(reset.candidate.entries.first(where: { $0.identifier == "SET-115" })?.action, .reset)

        _ = try await session.editRawJSON(generated)
        let explicit = try await session.decodeRawJSON()
        XCTAssertTrue(explicit.candidate.entries.allSatisfy { entry in
            if case .set = entry.action { return true }
            return false
        })
        XCTAssertNotEqual(explicit.candidate, reset.candidate)
        let actions = Dictionary(uniqueKeysWithValues: explicit.candidate.entries.map { ($0.identifier, $0.action) })
        for (identifier, value) in defaults {
            XCTAssertEqual(actions[identifier], .set(.string(value)))
        }
        let applied = try await session.save(authorizedPlan: Self.authorize(explicit.changePlan))
        XCTAssertEqual(applied.savedSnapshot.revision.rawValue, base.revision.rawValue + 1)
        XCTAssertEqual(applied.savedSnapshot.settings.count, descriptors.count)
        XCTAssertEqual(applied.savedSnapshot.setting(try SettingID("SET-115"))?.value.stringValue,
                       defaults["SET-115"])
        try await second.store.close()

        let third = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let reopened = try await third.repository.snapshot(scope)
        XCTAssertEqual(reopened, applied.savedSnapshot)
        XCTAssertEqual(reopened.revision.rawValue, seeded.savedSnapshot.revision.rawValue + 1)
        let ownerSteps = await second.owner.completedSteps()
        XCTAssertEqual(ownerSteps, [.drain, .apply])
        try await third.store.close()
    }

    func testInvalidRawSaveAfterResetPreservesPrivateStoreStateForBothEditors() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            try await assertInvalidRawResetSave(editor: editor)
        }
    }

    func testStaleResetCompareAndSwapCannotOverwriteConcurrentCommitForBothEditors() async throws {
        for editor in [ConfigurationEditorKind.anisette, .sideSign] {
            try await assertStaleReset(editor: editor)
        }
    }

    @discardableResult
    private func assertEditorRoundTrip(
        editor: ConfigurationEditorKind,
        field: ConfigurationEditorField,
        settingID rawSettingID: String,
        value: String,
        json: Data,
        scope: SettingScope,
        generations: ContextGenerations,
        descriptors: [SettingDescriptor],
        route: EditorPersistenceRoute = .rawJSON,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> EditorPersistenceObservation {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(80)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(descriptors: descriptors)
        let monotonicClock = EditorPersistenceMonotonicClock()
        let generationFence = ConfigurationGenerationFenceCoordinator(
            initial: [scope.identity: generations],
            clock: monotonicClock
        )
        let firstStore = PrivateStore(
            rootURL: rootURL,
            installationID: scope.identity.installationID,
            clock: monotonicClock,
            writerAuthorized: true
        )
        let firstRepository = ConfigurationRepository(
            store: firstStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: monotonicClock,
            generationFence: generationFence
        )
        let firstOwner = EditorPersistenceOwner()
        let firstService = try ConfigurationService(
            repository: firstRepository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(
                owner: editor == .anisette ? .anisette : .accounts,
                port: firstOwner
            )]
        )
        let initial = try await firstRepository.snapshot(scope)
        let initialContext = try Self.context(scope: scope, revision: initial.revision, generations: generations)
        let session = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: firstService,
            scope: scope,
            context: initialContext
        )
        switch route {
        case .rawJSON:
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
            _ = try await session.importRawJSON(json)
        case .interactive:
            try await applyInteractiveValues(
                session: session,
                editor: editor,
                field: field,
                value: value,
                json: json
            )
        }
        let pending = await session.state()
        let settingID = try SettingID(rawSettingID)
        XCTAssertTrue(pending.changePlan.validation.changes.contains { $0.identity.id == settingID }, file: file, line: line)
        XCTAssertTrue(pending.changePlan.requiresExplicitAuthorization, file: file, line: line)

        let authorizedPlan = try Self.authorize(pending.changePlan)
        let applied = try await session.save(authorizedPlan: authorizedPlan)
        XCTAssertEqual(applied.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1, file: file, line: line)
        XCTAssertEqual(applied.savedSnapshot.setting(settingID)?.value, try SettingValue(string: value), file: file, line: line)
        try await firstStore.close()
        let completedInitialTransitions = await firstOwner.completedSteps()
        XCTAssertEqual(completedInitialTransitions, [.drain, .apply], file: file, line: line)

        let reopenedStore = PrivateStore(
            rootURL: rootURL,
            installationID: scope.identity.installationID,
            clock: monotonicClock,
            writerAuthorized: true
        )
        let reopenedRepository = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: monotonicClock,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [scope.identity: generations],
                clock: monotonicClock
            )
        )
        let reopenedOwner = EditorPersistenceOwner()
        let reopenedService = try ConfigurationService(
            repository: reopenedRepository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(
                owner: editor == .anisette ? .anisette : .accounts,
                port: reopenedOwner
            )]
        )
        let restored = try await reopenedRepository.snapshot(scope)
        XCTAssertEqual(restored.revision, applied.savedSnapshot.revision, file: file, line: line)
        XCTAssertEqual(restored.setting(settingID)?.value, try SettingValue(string: value), file: file, line: line)

        let restoredContext = try Self.context(scope: scope, revision: restored.revision, generations: generations)
        let restoredSession = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: reopenedService,
            scope: scope,
            context: restoredContext
        )
        let restoredState = await restoredSession.state()
        let restoredEntry = try XCTUnwrap(restoredState.candidate.entries.first { $0.identifier == rawSettingID }, file: file, line: line)
        guard case .set(.string(let restoredValue)) = restoredEntry.action else {
            XCTFail("Reopened editor must reconstruct the exact committed typed value.", file: file, line: line)
            try await reopenedStore.close()
            throw NSError(domain: "BSTCFG0026EditorPersistenceTests", code: 1)
        }
        XCTAssertEqual(restoredValue, value, file: file, line: line)
        let completedRestorationTransitions = await reopenedOwner.completedSteps()
        XCTAssertEqual(completedRestorationTransitions, [], file: file, line: line)
        let observation = EditorPersistenceObservation(
            schemaID: storeSchema.id,
            initialSnapshot: initial,
            candidate: pending.candidate,
            plan: pending.changePlan,
            applied: applied,
            savedSnapshot: applied.savedSnapshot,
            restoredSnapshot: restored,
            restoredCandidate: restoredState.candidate,
            ownerSteps: completedInitialTransitions,
            reopenedMode: restoredState.viewMode,
            reopenedRawText: restoredState.rawJSONText,
            presentationRows: restored.settings.filter {
                $0.identity.id.rawValue == "SET-186" || $0.identity.id.rawValue == "SET-187"
            }.map(\.identity.id.rawValue)
        )
        try await reopenedStore.close()
        return observation
    }

    private func runEditorCommit(
        editor: ConfigurationEditorKind,
        route: EditorPersistenceRoute,
        field: ConfigurationEditorField,
        value: String,
        json: Data,
        scope: SettingScope,
        generations: ContextGenerations,
        descriptors: [SettingDescriptor]
    ) async throws -> EditorPersistenceObservation {
        try await assertEditorRoundTrip(
            editor: editor,
            field: field,
            settingID: editor == .anisette ? "SET-012" : "SET-115",
            value: value,
            json: json,
            scope: scope,
            generations: generations,
            descriptors: descriptors,
            route: route
        )
    }

    private func assertPersistedReset(
        editor: ConfigurationEditorKind,
        route: EditorResetRoute
    ) async throws {
        let scope = try Self.scope(for: editor, seed: editor == .anisette ? 41 : 51)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: editor == .anisette ? 6 : 7))
        let descriptors = try Self.descriptors(for: editor)
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let first = try makeStack(
            rootURL: rootURL,
            editor: editor,
            scope: scope,
            generations: generations,
            descriptors: descriptors
        )
        let empty = try await first.repository.snapshot(scope)
        let seedSession = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: first.service,
            scope: scope,
            context: Self.context(scope: scope, revision: empty.revision, generations: generations)
        )
        _ = try await seedSession.updateInteractive(field: Self.field(for: editor), value: "seed-nondefault")
        let seedState = await seedSession.state()
        let seedResult = try await seedSession.save(authorizedPlan: Self.authorize(seedState.changePlan))
        let seeded = try await first.repository.snapshot(scope)
        let settingID = try Self.settingID(for: editor)
        XCTAssertEqual(seeded.revision.rawValue, empty.revision.rawValue + 1)
        XCTAssertEqual(seeded.setting(settingID)?.value.stringValue, "seed-nondefault")
        try await first.store.close()

        let second = try makeStack(
            rootURL: rootURL,
            editor: editor,
            scope: scope,
            generations: generations,
            descriptors: descriptors
        )
        let resetBase = try await second.repository.snapshot(scope)
        XCTAssertEqual(resetBase, seedResult.savedSnapshot)
        let session = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: second.service,
            scope: scope,
            context: Self.context(scope: scope, revision: resetBase.revision, generations: generations)
        )
        if route == .raw || route == .rawToInteractive {
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        }
        let reset = try await session.resetCandidate()
        XCTAssertTrue(reset.candidate.entries.allSatisfy { $0.action == .reset })
        if route == .interactiveToRaw {
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        } else if route == .rawToInteractive {
            _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.interactive.rawValue)
        }
        let pending = await session.state()
        XCTAssertTrue(pending.candidate.entries.allSatisfy { $0.action == .reset })
        XCTAssertEqual(pending.baseSnapshotID, resetBase.id)
        XCTAssertEqual(pending.changePlan.validation.effectiveChangeIDs, [settingID])
        XCTAssertEqual(pending.changePlan.validation.affectedOwners,
                       [editor == .anisette ? .anisette : .accounts])
        XCTAssertEqual(pending.changePlan.validation.transitions, [.drain])

        let applied = try await session.save(authorizedPlan: Self.authorize(pending.changePlan))
        XCTAssertEqual(applied.savedSnapshot.revision.rawValue, resetBase.revision.rawValue + 1)
        let expectedResetSettings = descriptors.compactMap { descriptor -> ConfigurationSetting? in
            guard descriptor.materializesDefault(in: scope.kind),
                  case .value(let value) = descriptor.effectiveDefault else { return nil }
            return ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: scope),
                value: value,
                businessOwner: descriptor.businessOwner
            )
        }.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        XCTAssertEqual(
            applied.savedSnapshot.settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue },
            expectedResetSettings
        )
        if editor == .anisette {
            XCTAssertNil(applied.savedSnapshot.setting(settingID))
        } else {
            let defaultValue = descriptors.first { $0.id == settingID }?.effectiveDefault
            guard case .value(let expectedValue)? = defaultValue else {
                XCTFail("SideSign must expose its accepted materialized reset default.")
                try await second.store.close()
                return
            }
            XCTAssertEqual(applied.savedSnapshot.setting(settingID)?.value, expectedValue)
        }
        XCTAssertNil(applied.activeRevision)
        XCTAssertEqual(applied.status, .effectsPending)
        let resetOwnerSteps = await second.owner.completedSteps()
        XCTAssertEqual(resetOwnerSteps, [.drain, .apply])
        try await second.store.close()

        let third = try makeStack(
            rootURL: rootURL,
            editor: editor,
            scope: scope,
            generations: generations,
            descriptors: descriptors
        )
        let restored = try await third.repository.snapshot(scope)
        XCTAssertEqual(restored, applied.savedSnapshot)
        XCTAssertEqual(restored.revision, applied.savedSnapshot.revision)
        XCTAssertEqual(
            restored.settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue },
            expectedResetSettings
        )
        let reopened = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: third.service,
            scope: scope,
            context: Self.context(scope: scope, revision: restored.revision, generations: generations)
        )
        let reopenedState = await reopened.state()
        XCTAssertEqual(reopenedState.viewMode, .interactive)
        XCTAssertNil(reopenedState.rawJSONText)
        if editor == .anisette {
            XCTAssertTrue(reopenedState.candidate.entries.allSatisfy { $0.action == .reset })
        } else {
            let expectedActionEntries = try expectedResetSettings.map { setting -> (String, SettingCandidateAction) in
                (setting.identity.id.rawValue, .set(try SettingCandidateValue(settingValue: setting.value)))
            }
            let expectedActions = Dictionary(uniqueKeysWithValues: expectedActionEntries)
            XCTAssertEqual(
                Dictionary(uniqueKeysWithValues: reopenedState.candidate.entries.map { ($0.identifier, $0.action) }),
                expectedActions
            )
        }
        XCTAssertNil(third.settingSchema.registry.resolve("SET-186"))
        XCTAssertNil(third.settingSchema.registry.resolve("SET-187"))
        let restoredOwnerSteps = await third.owner.completedSteps()
        XCTAssertEqual(restoredOwnerSteps, [])
        try await third.store.close()
    }

    private func assertInvalidRawResetSave(editor: ConfigurationEditorKind) async throws {
        let scope = try Self.scope(for: editor, seed: editor == .anisette ? 61 : 71)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 8))
        let descriptors = try Self.descriptors(for: editor)
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let first = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let initial = try await first.repository.snapshot(scope)
        let seed = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: first.service,
            scope: scope,
            context: Self.context(scope: scope, revision: initial.revision, generations: generations)
        )
        _ = try await seed.updateInteractive(field: Self.field(for: editor), value: "last-good-before-invalid-raw")
        let seedState = await seed.state()
        let seedResult = try await seed.save(authorizedPlan: Self.authorize(seedState.changePlan))
        try await first.store.close()

        let second = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let base = try await second.repository.snapshot(scope)
        let session = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: second.service,
            scope: scope,
            context: Self.context(scope: scope, revision: base.revision, generations: generations)
        )
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        let invalidRaw = editor == .anisette ? #"{"unknownPrivateKey":"sentinel"}"# : #"{"wrong":{}}"#
        _ = try await session.editRawJSON(invalidRaw)
        do {
            _ = try await session.save(authorizedPlan: Self.authorize(reset.changePlan))
            XCTFail("An invalid raw buffer must not persist a previously valid reset candidate implicitly.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let rejectedState = await session.state()
        XCTAssertEqual(rejectedState.candidate, reset.candidate)
        XCTAssertEqual(rejectedState.rawJSONText, invalidRaw)
        XCTAssertFalse(rejectedState.isClosed)
        let stillSaved = try await second.repository.snapshot(scope)
        let ownerSteps = await second.owner.completedSteps()
        XCTAssertEqual(stillSaved, seedResult.savedSnapshot)
        XCTAssertEqual(stillSaved.revision, base.revision)
        XCTAssertEqual(stillSaved.setting(try Self.settingID(for: editor))?.value.stringValue,
                       "last-good-before-invalid-raw")
        XCTAssertTrue(ownerSteps.isEmpty)
        try await second.store.close()

        let third = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let reopened = try await third.repository.snapshot(scope)
        XCTAssertEqual(reopened, seedResult.savedSnapshot)
        XCTAssertEqual(reopened.revision, base.revision)
        let reopenedOwnerSteps = await third.owner.completedSteps()
        XCTAssertEqual(reopenedOwnerSteps, [])
        try await third.store.close()
    }

    private func assertAbsentReset(editor: ConfigurationEditorKind) async throws {
        let scope = try Self.scope(for: editor, seed: editor == .anisette ? 111 : 121)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 11))
        let descriptors = try Self.descriptors(for: editor)
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let first = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let initial = try await first.repository.snapshot(scope)
        XCTAssertTrue(initial.settings.isEmpty)
        let session = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: first.service,
            scope: scope,
            context: Self.context(scope: scope, revision: initial.revision, generations: generations)
        )
        let initialState = await session.state()
        XCTAssertTrue(initialState.candidate.entries.allSatisfy { $0.action == .reset })
        _ = try await session.selectViewMode(rawValue: ConfigurationEditorViewMode.rawJSON.rawValue)
        let reset = try await session.resetCandidate()
        XCTAssertTrue(reset.candidate.entries.allSatisfy { $0.action == .reset })
        XCTAssertTrue(reset.changePlan.validation.effectiveChangeIDs.isEmpty)
        let authorizedPlan = reset.changePlan.requiresExplicitAuthorization
            ? try Self.authorize(reset.changePlan)
            : reset.changePlan
        let applied = try await session.save(authorizedPlan: authorizedPlan)
        XCTAssertEqual(applied.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(applied.status, .saved)
        XCTAssertNil(applied.activeRevision)
        let expectedMaterializedDefaults = descriptors.compactMap { descriptor -> ConfigurationSetting? in
            guard descriptor.materializesDefault(in: scope.kind),
                  case .value(let value) = descriptor.effectiveDefault else { return nil }
            return ConfigurationSetting(
                identity: SettingIdentity(id: descriptor.id, scope: scope),
                value: value,
                businessOwner: descriptor.businessOwner
            )
        }.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue }
        XCTAssertEqual(
            applied.savedSnapshot.settings.sorted { $0.identity.id.rawValue < $1.identity.id.rawValue },
            expectedMaterializedDefaults
        )
        if editor == .anisette {
            for identifier in 12...20 {
                XCTAssertNil(applied.savedSnapshot.setting(try SettingID(String(format: "SET-%03d", identifier))))
            }
        }
        let ownerSteps = await first.owner.completedSteps()
        XCTAssertTrue(ownerSteps.isEmpty)
        try await first.store.close()

        let reopenedStack = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let restored = try await reopenedStack.repository.snapshot(scope)
        XCTAssertEqual(restored, applied.savedSnapshot)
        let reopened = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: reopenedStack.service,
            scope: scope,
            context: Self.context(scope: scope, revision: restored.revision, generations: generations)
        )
        let state = await reopened.state()
        XCTAssertEqual(state.viewMode, .interactive)
        XCTAssertNil(state.rawJSONText)
        if editor == .anisette {
            XCTAssertTrue(state.candidate.entries.allSatisfy { $0.action == .reset })
        } else {
            let defaultByID = Dictionary(uniqueKeysWithValues: descriptors.compactMap { descriptor -> (String, SettingValue)? in
                guard case .value(let value) = descriptor.effectiveDefault else { return nil }
                return (descriptor.id.rawValue, value)
            })
            let actualActions = Dictionary(uniqueKeysWithValues: state.candidate.entries.map { ($0.identifier, $0.action) })
            for (identifier, value) in defaultByID {
                let expectedValue = try SettingCandidateValue(settingValue: value)
                XCTAssertEqual(actualActions[identifier], .set(expectedValue))
            }
        }
        XCTAssertNil(reopenedStack.settingSchema.registry.resolve("SET-186"))
        XCTAssertNil(reopenedStack.settingSchema.registry.resolve("SET-187"))
        let reopenedOwnerSteps = await reopenedStack.owner.completedSteps()
        XCTAssertTrue(reopenedOwnerSteps.isEmpty)
        try await reopenedStack.store.close()
    }

    private func assertStaleReset(editor: ConfigurationEditorKind) async throws {
        let scope = try Self.scope(for: editor, seed: editor == .anisette ? 81 : 91)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 9))
        let descriptors = try Self.descriptors(for: editor)
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let stack = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let initial = try await stack.repository.snapshot(scope)
        let staleResetSession = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: stack.service,
            scope: scope,
            context: Self.context(scope: scope, revision: initial.revision, generations: generations)
        )
        let staleReset = try await staleResetSession.resetCandidate()
        let winningSession = try await ConfigurationEditorSession.open(
            editor: editor,
            configuration: stack.service,
            scope: scope,
            context: Self.context(scope: scope, revision: initial.revision, generations: generations)
        )
        _ = try await winningSession.updateInteractive(field: Self.field(for: editor), value: "concurrent-winner")
        let winningState = await winningSession.state()
        let winner = try await winningSession.save(authorizedPlan: Self.authorize(winningState.changePlan))
        do {
            _ = try await staleResetSession.save(authorizedPlan: Self.authorize(staleReset.changePlan))
            XCTFail("A reset based on the previous revision must lose the durable CAS.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterLoser = try await stack.repository.snapshot(scope)
        XCTAssertEqual(afterLoser, winner.savedSnapshot)
        XCTAssertEqual(afterLoser.setting(try Self.settingID(for: editor))?.value.stringValue, "concurrent-winner")
        let ownerSteps = await stack.owner.completedSteps()
        XCTAssertEqual(ownerSteps, [.drain, .apply])
        try await stack.store.close()

        let reopenedStack = try makeStack(rootURL: rootURL, editor: editor, scope: scope, generations: generations, descriptors: descriptors)
        let afterRestart = try await reopenedStack.repository.snapshot(scope)
        XCTAssertEqual(afterRestart, winner.savedSnapshot)
        XCTAssertEqual(afterRestart.setting(try Self.settingID(for: editor))?.value.stringValue, "concurrent-winner")
        let reopenedOwnerSteps = await reopenedStack.owner.completedSteps()
        XCTAssertEqual(reopenedOwnerSteps, [])
        try await reopenedStack.store.close()
    }

    private func makeStack(
        rootURL: URL,
        editor: ConfigurationEditorKind,
        scope: SettingScope,
        generations: ContextGenerations,
        descriptors: [SettingDescriptor]
    ) throws -> EditorPersistenceStack {
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(80)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(descriptors: descriptors)
        let clock = EditorPersistenceMonotonicClock()
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [scope.identity: generations],
            clock: clock
        )
        let store = PrivateStore(
            rootURL: rootURL,
            installationID: scope.identity.installationID,
            clock: clock,
            writerAuthorized: true
        )
        let repository = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            clock: clock,
            generationFence: fence
        )
        let owner = EditorPersistenceOwner()
        let service = try ConfigurationService(
            repository: repository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(
                owner: editor == .anisette ? .anisette : .accounts,
                port: owner
            )]
        )
        return EditorPersistenceStack(
            storeSchema: storeSchema,
            settingSchema: settingSchema,
            store: store,
            repository: repository,
            service: service,
            owner: owner
        )
    }

    private static func scope(for editor: ConfigurationEditorKind, seed: UInt8) throws -> SettingScope {
        let installation = InstallationID(uuid(seed))
        let account = AccountID(uuid(seed &+ 1))
        switch editor {
        case .anisette:
            return try SettingScope(
                installationID: installation,
                accountID: account,
                providerID: ProviderID(rawValue: "anisette")
            )
        case .sideSign:
            return try SettingScope(installationID: installation, accountID: account)
        }
    }

    private static func descriptors(for editor: ConfigurationEditorKind) throws -> [SettingDescriptor] {
        switch editor {
        case .anisette: try ProviderSettings.configurationDescriptors()
        case .sideSign: try AppleheadersSettings.configurationDescriptors()
        }
    }

    private static func field(for editor: ConfigurationEditorKind) -> ConfigurationEditorField {
        editor == .anisette ? .anisetteClientInfo : .sideSignGrandSlamService
    }

    private static func settingID(for editor: ConfigurationEditorKind) throws -> SettingID {
        try SettingID(editor == .anisette ? "SET-012" : "SET-115")
    }

    private func applyInteractiveValues(
        session: ConfigurationEditorSession,
        editor: ConfigurationEditorKind,
        field: ConfigurationEditorField,
        value: String,
        json: Data
    ) async throws {
        switch editor {
        case .anisette:
            _ = try await session.updateInteractive(field: field, value: value)
        case .sideSign:
            guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
                XCTFail("SideSign persistence fixture must be a JSON object.")
                return
            }
            let fields: [(ConfigurationEditorField, String, String)] = [
                (.sideSignGrandSlamService, "grandSlam", "service"),
                (.sideSignGrandSlamHeaderVersion, "grandSlam", "headerVersion"),
                (.sideSignGrandSlamAuthApp, "grandSlam", "authApp"),
                (.sideSignGrandSlamUserAgent, "grandSlam", "userAgent"),
                (.sideSignAppleAuthAppIDKey, "appleAuth", "appIDKey"),
                (.sideSignAppleAuthUserAgent, "appleAuth", "userAgent"),
                (.sideSignDeveloperServicesClientID, "developerServices", "clientID"),
                (.sideSignDeveloperServicesProtocolVersion, "developerServices", "protocolVersion"),
                (.sideSignDeveloperServicesServicesProtocolVersion, "developerServices", "servicesProtocolVersion"),
                (.sideSignDeveloperServicesUserAgent, "developerServices", "userAgent")
            ]
            for (setting, groupName, key) in fields {
                guard let group = root[groupName] as? [String: Any],
                      let fieldValue = group[key] as? String else {
                    XCTFail("SideSign persistence fixture is missing an expected string field.")
                    return
                }
                _ = try await session.updateInteractive(field: setting, value: fieldValue)
            }
        }
    }

    private static func sideSignJSON(service: String) throws -> Data {
        let object: [String: Any] = [
            "grandSlam": [
                "service": service,
                "headerVersion": "1.0.1",
                "authApp": "com.example.auth",
                "userAgent": "Persisted/1"
            ],
            "appleAuth": [
                "appIDKey": String(repeating: "0123456789abcdef", count: 4),
                "userAgent": "Persisted/1"
            ],
            "developerServices": [
                "clientID": "persisted-client",
                "protocolVersion": "QH65B2",
                "servicesProtocolVersion": "v1",
                "userAgent": "Persisted/1"
            ]
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func context(
        scope: SettingScope,
        revision: ConfigurationRevision,
        generations: ContextGenerations
    ) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: uuid(81)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
    }

    private static func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let now = MonotonicInstant(uptimeNanoseconds: 10_000)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: uuid(82)),
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: plan.validation.context.generations,
            deadline: MonotonicDeadline(instant: try now.advanced(byNanoseconds: 10_000_000_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
            operationID: request.operationID,
            attemptID: attemptID,
            generations: request.generations,
            choice: .approve
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: DecisionValidationContext(
                operationID: request.operationID,
                attemptID: attemptID,
                generations: request.generations
            ),
            at: now,
            expiresAt: min(Date().addingTimeInterval(60), plan.validation.context.deadline.instant)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func integrationRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("BSTCFG0026-Editor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func uuid(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct EditorPersistenceMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 10_000) }
}

private enum EditorPersistenceRoute {
    case interactive
    case rawJSON
}

private enum EditorResetRoute {
    case interactive
    case raw
    case interactiveToRaw
    case rawToInteractive
}

private struct EditorPersistenceStack {
    let storeSchema: StoreSchema
    let settingSchema: SettingSchema
    let store: PrivateStore
    let repository: ConfigurationRepository
    let service: ConfigurationService
    let owner: EditorPersistenceOwner
}

private struct EditorPersistenceObservation {
    let schemaID: StoreSchemaID
    let initialSnapshot: ConfigSnapshot
    let candidate: ConfigurationCandidate
    let plan: ChangePlan
    let applied: ConfigurationPlanApplyResult
    let savedSnapshot: ConfigSnapshot
    let restoredSnapshot: ConfigSnapshot
    let restoredCandidate: ConfigurationCandidate
    let ownerSteps: [ConfigurationOwnerTransitionStep]
    let reopenedMode: ConfigurationEditorViewMode
    let reopenedRawText: String?
    let presentationRows: [String]
}

private actor EditorPersistenceOwner: ConfigurationOwnerTransitionPort {
    private var steps: [ConfigurationOwnerTransitionStep] = []

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { steps.append(.drain) }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { steps.append(.apply) }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { steps.append(.restart) }
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        throw Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unavailable,
            phase: .observing,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .chooseSupportedCapability
        ))
    }
    func completedSteps() -> [ConfigurationOwnerTransitionStep] { steps }
}
