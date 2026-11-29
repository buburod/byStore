import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0023SessionWriterBoundaryTests: XCTestCase {
    /// Independent literal oracle from the SET crosswalk. SET-183 intentionally has no
    /// SettingValue encoding: ConsoleLogSource is a Domain enum, not durable CFG-v1 data.
    private struct ExpectedSessionWriterContract {
        let id: String
        let sourceSymbol: String
        let durableProbe: SettingValue
        let probeUsesCanonicalValueRepresentation: Bool
    }

    private static func expectedSessionWriterContracts() throws -> [ExpectedSessionWriterContract] {
        [
            .init(id: "SET-179", sourceSymbol: "StorageExplorer.sortOption",
                  durableProbe: try SettingValue(string: "Size"), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-180", sourceSymbol: "StorageExplorer.sortAscending",
                  durableProbe: SettingValue(boolean: false), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-181", sourceSymbol: "StorageExplorer.groupFoldersFirst",
                  durableProbe: SettingValue(boolean: false), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-182", sourceSymbol: "StorageExplorer.isTextWrapEnabled",
                  durableProbe: SettingValue(boolean: false), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-183", sourceSymbol: "ConsoleLog.activeSource",
                  durableProbe: try SettingValue(string: "unrepresentable-session-source-probe"),
                  probeUsesCanonicalValueRepresentation: false),
            .init(id: "SET-184", sourceSymbol: "ConsoleLog.showTimestamp",
                  durableProbe: SettingValue(boolean: true), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-185", sourceSymbol: "ConsoleLog.fontSize",
                  durableProbe: try SettingValue(decimal: 13.5), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-186", sourceSymbol: "AnisetteEditor.viewMode",
                  durableProbe: SettingValue(integer: 1), probeUsesCanonicalValueRepresentation: true),
            .init(id: "SET-187", sourceSymbol: "SideSignEditor.viewMode",
                  durableProbe: SettingValue(integer: 1), probeUsesCanonicalValueRepresentation: true)
        ]
    }

    func testPrivateStoreRejectsSessionSettingsAcrossM02ScopesAndMixedDrafts() async throws {
        let rootURL = try Self.temporaryRoot("session-writer")
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(try Self.uuid(2301))
        let scopes = try Self.supportedScopes(installationID: installationID)
        let global = try XCTUnwrap(scopes.first(where: { $0.kind == .global }))
        let sessionContracts = try Self.expectedSessionWriterContracts()
        let forbiddenIDs = try sessionContracts.map { try SettingID($0.id) }
        let generations = ContextGenerations()
        let generationFence = ConfigurationGenerationFenceCoordinator(
            initial: Dictionary(uniqueKeysWithValues: scopes.map { ($0.identity, generations) })
        )
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: try Self.uuid(2302)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(descriptors: Self.allCurrentM02Descriptors())
        // The exact immutable registry value passed to ConfigurationRepository is the writer's
        // identity authority. Session IDs and source property names are deliberately absent.
        for contract in sessionContracts {
            let id = try SettingID(contract.id)
            XCTAssertNil(settingSchema.registry.descriptor(for: id), contract.id)
            XCTAssertNil(settingSchema.registry.resolve(contract.id), contract.id)
            XCTAssertNil(settingSchema.registry.resolve(contract.sourceSymbol), contract.sourceSymbol)
            XCTAssertThrowsError(try SettingID(contract.sourceSymbol), contract.sourceSymbol)
        }
        let store = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let writer = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: generationFence
        )
        let transitionProbe = SessionOwnerTransitionProbe()
        let service = try ConfigurationService(
            repository: writer,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .diagnostics, port: transitionProbe)]
        )

        let initial = try await writer.snapshot(global)
        let ordinarySettingID = try SettingID("SET-040")
        let acceptedPlan = try await writer.preview(
            Self.draft(
                scope: global,
                base: initial,
                generations: generations,
                ordinal: 1,
                changes: [
                    .set(
                        SettingValue(boolean: false),
                        for: SettingIdentity(id: ordinarySettingID, scope: global)
                    )
                ]
            ),
            expectedRevision: initial.revision.rawValue
        )
        let accepted = try await writer.commit(Self.authorize(acceptedPlan, ordinal: 2))
        XCTAssertEqual(accepted.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(accepted.setting(ordinarySettingID)?.value, SettingValue(boolean: false))

        var ordinal: UInt64 = 3
        for scope in scopes {
            let base = try await writer.snapshot(scope)
            let controlChange = Self.validControlChange(
                in: scope,
                snapshot: base,
                registry: settingSchema.registry
            )
            if let controlChange {
                let controlDraft = try Self.draft(
                    scope: scope,
                    base: base,
                    generations: generations,
                    ordinal: ordinal,
                    changes: [controlChange]
                )
                ordinal += 1
                let validControl = try settingSchema.validate(
                    ConfigurationCandidate(draft: controlDraft),
                    against: base,
                    expectedRevision: base.revision.rawValue,
                    currentGenerations: generations,
                    at: Date()
                )
                XCTAssertTrue(validControl.isValid, "The mixed-draft control must be valid in \(scope.kind.rawValue).")
            } else {
                XCTAssertTrue(
                    settingSchema.registry.descriptors.filter { $0.scopes.contains(scope.kind) }.isEmpty,
                    "This scope has no durable M02 descriptor to serve as a valid mixed-draft control."
                )
            }

            for contract in sessionContracts {
                let identity = SettingIdentity(id: try SettingID(contract.id), scope: scope)
                for action in [
                    SettingChange.set(contract.durableProbe, for: identity),
                    SettingChange.reset(identity)
                ] {
                    let draft = try Self.draft(
                        scope: scope,
                        base: base,
                        generations: generations,
                        ordinal: ordinal,
                        changes: [action]
                    )
                    ordinal += 1

                    let validation = try settingSchema.validate(
                        ConfigurationCandidate(draft: draft),
                        against: base,
                        expectedRevision: base.revision.rawValue,
                        currentGenerations: generations,
                        at: Date()
                    )
                    XCTAssertFalse(validation.isValid, contract.id)
                    XCTAssertEqual(validation.issues.map(\.code), [.unknownIdentifier], contract.id)
                    if contract.probeUsesCanonicalValueRepresentation {
                        XCTAssertTrue(
                            validation.issues.allSatisfy { $0.code != .wrongValueType },
                            "\(contract.id) must be rejected as an unregistered identity, not by its payload type."
                        )
                    }

                    do {
                        _ = try await service.preview(draft, expectedRevision: base.revision.rawValue)
                        XCTFail("M02 must reject session-only \(contract.id) set/reset in \(scope.kind.rawValue) scope.")
                    } catch let failure as Failure {
                        XCTAssertEqual(failure.domain, .configuration, contract.id)
                        XCTAssertEqual(failure.code, .invalidInput, contract.id)
                    }
                    let unchanged = try await writer.snapshot(scope)
                    XCTAssertEqual(unchanged, base, "Rejected \(contract.id) must preserve every field and revision.")
                    XCTAssertEqual(unchanged.revision, base.revision)
                    XCTAssertTrue(forbiddenIDs.allSatisfy { unchanged.setting($0) == nil })
                }

                // A valid durable change in this same scope must not partially survive when
                // combined with an unauthorized session row, regardless of input order.
                if let controlChange {
                    let forbiddenChange = SettingChange.set(contract.durableProbe, for: identity)
                    for changes in [[controlChange, forbiddenChange], [forbiddenChange, controlChange]] {
                        let draft = try Self.draft(
                            scope: scope,
                            base: base,
                            generations: generations,
                            ordinal: ordinal,
                            changes: changes
                        )
                        ordinal += 1
                        let validation = try settingSchema.validate(
                            ConfigurationCandidate(draft: draft),
                            against: base,
                            expectedRevision: base.revision.rawValue,
                            currentGenerations: generations,
                            at: Date()
                        )
                        XCTAssertFalse(validation.isValid, contract.id)
                        XCTAssertEqual(validation.issues.map(\.code), [.unknownIdentifier], contract.id)
                        do {
                            _ = try await service.preview(draft, expectedRevision: base.revision.rawValue)
                            XCTFail("A mixed M02 candidate containing \(contract.id) must be rejected atomically.")
                        } catch let failure as Failure {
                            XCTAssertEqual(failure.domain, .configuration)
                            XCTAssertEqual(failure.code, .invalidInput)
                        }
                        let unchanged = try await writer.snapshot(scope)
                        XCTAssertEqual(unchanged, base)
                    }
                }
            }
        }
        let ownerDeliveryCount = await transitionProbe.callCount
        XCTAssertEqual(ownerDeliveryCount, 0, "Rejected service previews must not deliver an owner transition.")

        let globalBeforeMixed = try await writer.snapshot(global)
        let unrelatedSettingID = try SettingID("SET-042")
        let mixedChanges = [
            [
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: unrelatedSettingID, scope: global)
                ),
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: try SettingID("SET-179"), scope: global)
                )
            ],
            [
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: try SettingID("SET-179"), scope: global)
                ),
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: unrelatedSettingID, scope: global)
                )
            ]
        ]
        for changes in mixedChanges {
            let draft = try Self.draft(
                scope: global,
                base: globalBeforeMixed,
                generations: generations,
                ordinal: ordinal,
                changes: changes
            )
            ordinal += 1
            do {
                _ = try await writer.preview(draft, expectedRevision: globalBeforeMixed.revision.rawValue)
                XCTFail("A mixed M02 candidate containing SET-179 must be rejected atomically.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.domain, .configuration)
                XCTAssertEqual(failure.code, .invalidInput)
            }
            let unchanged = try await writer.snapshot(global)
            XCTAssertEqual(unchanged, globalBeforeMixed)
        }

        try await store.close()
        let reopenedStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let reopened = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: Dictionary(uniqueKeysWithValues: scopes.map { ($0.identity, generations) })
            )
        )
        let restored = try await reopened.snapshot(global)
        XCTAssertEqual(restored, accepted)
        XCTAssertEqual(restored.setting(ordinarySettingID)?.value, SettingValue(boolean: false))
        for contract in sessionContracts {
            XCTAssertNil(restored.setting(try SettingID(contract.id)), contract.id)
        }
        try await reopenedStore.close()
    }

    func testHistoricalSessionKeysRemainInertCompatibilityMetadataAfterReopen() async throws {
        let rootURL = try Self.temporaryRoot("session-compatibility")
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let contracts = try Self.expectedSessionWriterContracts()
        let installationID = InstallationID(try Self.uuid(2601))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: try Self.uuid(2602)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(descriptors: Self.allCurrentM02Descriptors())
        var entries: [ConfigurationCompatibilityEntry] = []
        for contract in contracts {
            for key in [contract.id, contract.sourceSymbol] {
                entries.append(try ConfigurationCompatibilityEntry(legacyKey: key, value: contract.durableProbe))
            }
        }
        let historicalSnapshot = try ConfigSnapshot(
            id: ConfigSnapshotID(
                scope: scope.identity,
                schemaVersion: SettingSchema.v1Version,
                revision: ConfigurationRevision(rawValue: 1)
            ),
            scope: scope,
            settings: [],
            compatibilityEntries: entries
        )

        // Seed a version-1 snapshot through the existing PrivateStore fixture boundary. This
        // models already-retained opaque metadata; it does not assert an unimplemented adapter
        // from any owner migrator into compatibilityEntries.
        let legacyStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: SessionWriterClock(),
            writerAuthorized: true
        )
        let legacySchema = try StoreSchema(id: storeSchema.id, version: 1, minimumReadableVersion: 1)
        guard case .ready = try await legacyStore.open(legacySchema) else {
            XCTFail("The historical fixture store must open.")
            return
        }
        let expectedStoreRevision = try await legacyStore.revision(for: scope.identity, generations: generations)
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: try Self.uuid(2603)),
            attemptID: AttemptID(rawValue: try Self.uuid(2604))
        )
        let seed = try OwnerMutationPlan(
            id: try Self.uuid(2605),
            owner: .configuration,
            operation: operation,
            scope: scope.identity,
            generations: generations,
            deadline: try MonotonicDeadline.after(nanoseconds: 1_000_000_000, using: SessionWriterClock()),
            mutations: [.upsert(.configuration(historicalSnapshot))]
        )
        _ = try await legacyStore.commit(.ownerChanges(seed), expectedRevision: expectedStoreRevision)
        try await legacyStore.close()

        let store = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let repository = ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
        let restored = try await repository.snapshot(scope)
        XCTAssertEqual(restored.compatibilityEntries, entries)
        let sessionIDs = try contracts.map { try SettingID($0.id) }
        XCTAssertTrue(sessionIDs.allSatisfy { restored.setting($0) == nil })

        let sessionDefaults = Self.newSessionDefaults()
        XCTAssertEqual(sessionDefaults.storageExplorer, StorageExplorerSessionSettings())
        XCTAssertEqual(sessionDefaults.consoleLog, ConsoleLogSessionSettings())
        XCTAssertEqual(sessionDefaults.anisetteEditor, AnisetteEditorSessionSettings())
        XCTAssertEqual(sessionDefaults.sideSignEditor, SideSignEditorSessionSettings())

        let controlID = try SettingID("SET-040")
        let controlDraft = try Self.draft(
            scope: scope,
            base: restored,
            generations: generations,
            ordinal: 1,
            changes: [.set(SettingValue(boolean: false), for: SettingIdentity(id: controlID, scope: scope))]
        )
        let plan = try await repository.preview(controlDraft, expectedRevision: restored.revision.rawValue)
        let committed = try await repository.commit(Self.authorize(plan, ordinal: 2))
        XCTAssertEqual(committed.compatibilityEntries, entries)
        XCTAssertNil(committed.setting(try SettingID("SET-179")))

        try await store.close()
        let reopenedStore = PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
        let reopenedRepository = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
        let reopened = try await reopenedRepository.snapshot(scope)
        XCTAssertEqual(reopened.compatibilityEntries, entries)
        XCTAssertEqual(reopened.revision, committed.revision)
        XCTAssertTrue(sessionIDs.allSatisfy { reopened.setting($0) == nil })
        XCTAssertEqual(Self.newSessionDefaults(), sessionDefaults)
        try await reopenedStore.close()
    }

    private static func allCurrentM02Descriptors() throws -> [SettingDescriptor] {
        try M01Settings.configurationDescriptors()
            + M03Settings.configurationDescriptors()
            + ProviderSettings.configurationDescriptors()
            + M05Settings.configurationDescriptors()
            + M06Settings.configurationDescriptors()
            + M07Settings.configurationDescriptors()
            + M08Settings.configurationDescriptors()
            + M09Settings.configurationDescriptors()
            + M10Settings.configurationDescriptors()
            + M11Settings.configurationDescriptors()
            + M12Settings.configurationDescriptors()
            + M13Settings.configurationDescriptors()
            + M14Settings.configurationDescriptors()
            + M18Settings.configurationDescriptors()
    }

    private static func validControlChange(
        in scope: SettingScope,
        snapshot: ConfigSnapshot,
        registry: SettingDescriptorRegistry
    ) -> SettingChange? {
        for descriptor in registry.descriptors {
            guard descriptor.writer == .configuration,
                  descriptor.scopes.contains(scope.kind),
                  descriptor.crossFieldConstraints.isEmpty,
                  descriptor.valueKind == .boolean,
                  let allowed = descriptor.definition.allowedValues,
                  allowed.contains(SettingValue(boolean: false)),
                  allowed.contains(SettingValue(boolean: true)),
                  case .value(let defaultValue) = descriptor.effectiveDefault,
                  let fallback = defaultValue.booleanValue else {
                continue
            }
            let identity = SettingIdentity(id: descriptor.id, scope: scope)
            let currentValue = snapshot.setting(descriptor.id)?.value.booleanValue ?? fallback
            let replacement = !currentValue
            guard descriptor.accepts(identity, action: .set(SettingValue(boolean: replacement))) == nil else {
                continue
            }
            return .set(SettingValue(boolean: replacement), for: identity)
        }
        return nil
    }

    private static func temporaryRoot(_ label: String) throws -> URL {
        let baseURL = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let rootURL = baseURL.appendingPathComponent(
            "BSTCFG0023-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        return rootURL
    }

    private struct SessionModelDefaults: Equatable {
        let storageExplorer: StorageExplorerSessionSettings
        let consoleLog: ConsoleLogSessionSettings
        let anisetteEditor: AnisetteEditorSessionSettings
        let sideSignEditor: SideSignEditorSessionSettings
    }

    private static func newSessionDefaults() -> SessionModelDefaults {
        SessionModelDefaults(
            storageExplorer: StorageExplorerSessionSettings(),
            consoleLog: ConsoleLogSessionSettings(),
            anisetteEditor: AnisetteEditorSessionSettings(),
            sideSignEditor: SideSignEditorSessionSettings()
        )
    }

    private static func supportedScopes(installationID: InstallationID) throws -> [SettingScope] {
        let accountID = AccountID(rawValue: try uuid(2310))
        let providerAccountID = AccountID(rawValue: try uuid(2313))
        let teamAccountID = AccountID(rawValue: try uuid(2314))
        let deviceID = DeviceID(rawValue: try uuid(2311))
        let sourceID = SourceID(rawValue: try uuid(2312))
        let installedKey = InstalledApplicationKey(
            deviceID: deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "com.example.cfg0023")
        )
        return [
            try SettingScope(installationID: installationID),
            try SettingScope(installationID: installationID, accountID: accountID),
            try SettingScope(
                installationID: installationID,
                accountID: providerAccountID,
                providerID: ProviderID(rawValue: "provider.example")
            ),
            try SettingScope(
                installationID: installationID,
                accountID: teamAccountID,
                teamID: AppleTeamID(rawValue: "TEAM000023")
            ),
            try SettingScope(installationID: installationID, deviceID: deviceID),
            try SettingScope(installationID: installationID, sourceID: sourceID),
            try SettingScope(
                identity: Scope(
                    installationID: installationID,
                    deviceID: deviceID,
                    appID: .installed(installedKey)
                )
            )
        ]
    }

    private static func draft(
        scope: SettingScope,
        base: ConfigSnapshot,
        generations: ContextGenerations,
        ordinal: UInt64,
        changes: [SettingChange]
    ) throws -> ConfigDraft {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: try uuid(2400 + ordinal)),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        return try ConfigDraft(scope: scope, baseSnapshotID: base.id, context: context, changes: changes)
    }

    private static func authorize(_ plan: ChangePlan, ordinal: UInt64) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let decisionID = DecisionID(rawValue: try uuid(2500 + ordinal))
        let request = try DecisionRequest(
            id: decisionID,
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: plan.validation.context.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: decisionID,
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
            at: MonotonicInstant(uptimeNanoseconds: 100),
            expiresAt: plan.validation.context.deadline.instant.addingTimeInterval(-1)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func uuid(_ value: UInt64) throws -> UUID {
        let text = String(format: "00000000-0000-4000-8000-%012llx", value)
        return try XCTUnwrap(UUID(uuidString: text))
    }
}

private struct SessionWriterClock: MonotonicClock, Sendable {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1_000) }
}

private actor SessionOwnerTransitionProbe: ConfigurationOwnerTransitionPort {
    private(set) var callCount = 0

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { callCount += 1 }
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws { callCount += 1 }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { callCount += 1 }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        callCount += 1
        return try ConfigurationObservation(
            scope: request.scope,
            snapshotID: request.targetSnapshotID,
            sequence: EventSequence(rawValue: 1),
            phase: .active,
            activeRevision: request.targetSnapshotID.revision,
            effectCertainty: .confirmed
        )
    }
}
