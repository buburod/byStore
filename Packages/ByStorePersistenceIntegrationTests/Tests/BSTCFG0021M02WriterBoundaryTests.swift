import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0021M02WriterBoundaryTests: XCTestCase {
    func testM16SettingsAreAbsentFromM02DescriptorUnionAndAliases() throws {
        let registry = try SettingDescriptorRegistry(descriptors: Self.allCurrentM02Descriptors())
        let forbiddenIDs = ["SET-132", "SET-133", "SET-134"]
        let historicalKeys = [
            "SelectAppIntent.app",
            "WidgetUpdateIntent.ID",
            "PaginationIntent.direction"
        ]

        for rawID in forbiddenIDs {
            XCTAssertNil(registry.descriptor(for: try SettingID(rawID)), rawID)
        }
        for historicalKey in historicalKeys {
            XCTAssertNil(registry.resolve(historicalKey), historicalKey)
            XCTAssertThrowsError(try SettingID(historicalKey))
        }
    }

    func testM02WriterRejectsM16IDsAcrossSupportedScopesAndMixedDraftsAtomically() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bystore-cfg0021-m02-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(rawValue: Self.uuid(2101))
        let scopes = try Self.supportedScopes(installationID: installationID)
        let generations = ContextGenerations()
        let generationFence = ConfigurationGenerationFenceCoordinator(
            initial: Dictionary(uniqueKeysWithValues: scopes.map { ($0.identity, generations) })
        )
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(2102)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try SettingSchema(descriptors: Self.allCurrentM02Descriptors())
        let writerStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            writerAuthorized: true
        )
        let writer = ConfigurationRepository(
            store: writerStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: generationFence
        )

        let global = try XCTUnwrap(scopes.first(where: { $0.kind == .global }))
        let initial = try await writer.snapshot(global)
        let ordinarySettingID = try SettingID("SET-040")
        XCTAssertNil(initial.setting(ordinarySettingID))
        let acceptedDraft = try Self.draft(
            scope: global,
            base: initial,
            generations: generations,
            suffix: 1,
            changes: [.set(
                SettingValue(boolean: false),
                for: SettingIdentity(id: ordinarySettingID, scope: global)
            )]
        )
        let acceptedPlan = try await writer.preview(acceptedDraft, expectedRevision: initial.revision.rawValue)
        let accepted = try await writer.commit(Self.authorize(acceptedPlan, ordinal: 1))
        XCTAssertEqual(accepted.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(accepted.setting(ordinarySettingID)?.value, SettingValue(boolean: false))

        let values: [(String, SettingValue)] = [
            ("SET-132", try SettingValue(string: "opaque-installed-app-id")),
            ("SET-133", SettingValue(integer: 1)),
            ("SET-134", try SettingValue(string: "down"))
        ]
        var ordinal: UInt8 = 2
        for scope in scopes {
            let base = try await writer.snapshot(scope)
            for (rawID, value) in values {
                let identity = SettingIdentity(id: try SettingID(rawID), scope: scope)
                let draft = try Self.draft(
                    scope: scope,
                    base: base,
                    generations: generations,
                    suffix: ordinal,
                    changes: [.set(value, for: identity)]
                )
                ordinal &+= 1

                do {
                    _ = try await writer.preview(draft, expectedRevision: base.revision.rawValue)
                    XCTFail("M02 must reject \(rawID) in \(scope.kind.rawValue) scope.")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, .invalidInput)
                }
                let unchanged = try await writer.snapshot(scope)
                XCTAssertEqual(unchanged.revision, base.revision)
                XCTAssertNil(unchanged.setting(try SettingID(rawID)))
                XCTAssertEqual(unchanged.setting(ordinarySettingID), base.setting(ordinarySettingID))
            }
        }

        let globalBeforeMixed = try await writer.snapshot(global)
        for (index, (rawID, value)) in values.enumerated() {
            let forbidden = SettingIdentity(id: try SettingID(rawID), scope: global)
            let ordinary = SettingIdentity(id: ordinarySettingID, scope: global)
            let ordinarySet = SettingChange.set(SettingValue(boolean: true), for: ordinary)
            let forbiddenSet = SettingChange.set(value, for: forbidden)
            for changes in index.isMultiple(of: 2)
                ? [[ordinarySet, forbiddenSet], [forbiddenSet, ordinarySet]]
                : [[forbiddenSet, ordinarySet], [ordinarySet, forbiddenSet]] {
                let draft = try Self.draft(
                    scope: global,
                    base: globalBeforeMixed,
                    generations: generations,
                    suffix: ordinal,
                    changes: changes
                )
                ordinal &+= 1
                do {
                    _ = try await writer.preview(draft, expectedRevision: globalBeforeMixed.revision.rawValue)
                    XCTFail("A mixed candidate containing \(rawID) must not produce a ChangePlan.")
                } catch let failure as Failure {
                    XCTAssertEqual(failure.code, .invalidInput)
                }
                let unchanged = try await writer.snapshot(global)
                XCTAssertEqual(unchanged.revision, globalBeforeMixed.revision)
                XCTAssertEqual(unchanged.setting(ordinarySettingID), globalBeforeMixed.setting(ordinarySettingID))
                XCTAssertNil(unchanged.setting(try SettingID(rawID)))
            }
        }

        let ordinarySettingAfterRejections = try SettingID("SET-042")
        let validAfterRejectionsBase = try await writer.snapshot(global)
        let validAfterRejections = try Self.draft(
            scope: global,
            base: validAfterRejectionsBase,
            generations: generations,
            suffix: ordinal,
            changes: [.set(
                SettingValue(boolean: false),
                for: SettingIdentity(id: ordinarySettingAfterRejections, scope: global)
            )]
        )
        let validAfterRejectionsPlan = try await writer.preview(
            validAfterRejections,
            expectedRevision: validAfterRejectionsBase.revision.rawValue
        )
        let acceptedAfterRejections = try await writer.commit(
            Self.authorize(validAfterRejectionsPlan, ordinal: 99)
        )
        XCTAssertEqual(acceptedAfterRejections.revision.rawValue, validAfterRejectionsBase.revision.rawValue + 1)
        XCTAssertEqual(acceptedAfterRejections.setting(ordinarySettingAfterRejections)?.value, SettingValue(boolean: false))

        try await writerStore.close()

        let reopenedStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            writerAuthorized: true
        )
        let reopened = ConfigurationRepository(
            store: reopenedStore,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: Dictionary(uniqueKeysWithValues: scopes.map { ($0.identity, generations) })
            )
        )
        let persisted = try await reopened.snapshot(global)
        XCTAssertEqual(persisted.revision, acceptedAfterRejections.revision)
        XCTAssertEqual(persisted.setting(ordinarySettingID)?.value, SettingValue(boolean: false))
        XCTAssertEqual(persisted.setting(ordinarySettingAfterRejections)?.value, SettingValue(boolean: false))
        for rawID in values.map(\.0) {
            XCTAssertNil(persisted.setting(try SettingID(rawID)))
        }
        try await reopenedStore.close()
    }

    private static func allCurrentM02Descriptors() throws -> [SettingDescriptor] {
        // ConfigurationRepository receives the M02 descriptor union from application
        // composition. This enumerates every currently shipped configuration contribution;
        // owner-state, OS-owned and session-owned contracts are deliberately absent.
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

    private static func supportedScopes(installationID: InstallationID) throws -> [SettingScope] {
        let accountID = AccountID(rawValue: uuid(2110))
        let providerAccountID = AccountID(rawValue: uuid(2113))
        let teamAccountID = AccountID(rawValue: uuid(2114))
        let deviceID = DeviceID(rawValue: uuid(2111))
        let sourceID = SourceID(rawValue: uuid(2112))
        let installedKey = InstalledApplicationKey(
            deviceID: deviceID,
            effectiveBundleID: EffectiveBundleID(rawValue: "com.example.widget")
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
                teamID: AppleTeamID(rawValue: "TEAM000021")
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
        suffix: UInt8,
        changes: [SettingChange]
    ) throws -> ConfigDraft {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: uuid(UInt64(2200) + UInt64(suffix))),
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
            changes: changes
        )
    }

    private static func authorize(_ plan: ChangePlan, ordinal: UInt8) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let generations = plan.validation.context.generations
        let monotonicNow = MonotonicInstant(uptimeNanoseconds: 100)
        let decisionID = DecisionID(rawValue: uuid(UInt64(2300) + UInt64(ordinal)))
        let request = try DecisionRequest(
            id: decisionID,
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: decisionID,
            operationID: request.operationID,
            attemptID: attemptID,
            generations: generations,
            choice: .approve
        )
        let authorization = try ConfigurationChangeAuthorization(
            plan: plan,
            request: request,
            answer: answer,
            validationContext: DecisionValidationContext(
                operationID: request.operationID,
                attemptID: attemptID,
                generations: generations
            ),
            at: monotonicNow,
            expiresAt: plan.validation.context.deadline.instant.addingTimeInterval(-1)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func uuid(_ value: UInt64) -> UUID {
        let text = String(format: "00000000-0000-4000-8000-%012llx", value)
        return UUID(uuidString: text) ?? UUID()
    }
}
