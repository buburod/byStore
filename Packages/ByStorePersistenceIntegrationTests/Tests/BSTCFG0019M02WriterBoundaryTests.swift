import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0019M02WriterBoundaryTests: XCTestCase {
    func testM02WriterRejectsSET072AtomicallyAndKeepsUnrelatedConfigurationWritable() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bystore-cfg0019-m02-writer-\(UUID().uuidString)", isDirectory: true)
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
        var descriptors = try M18Settings.configurationDescriptors()
        let fixtureSettingID = try SettingID("SET-998")
        descriptors.append(try SettingDescriptor(
            id: fixtureSettingID,
            valueKind: .boolean,
            upstreamDefault: .value(SettingValue(boolean: false)),
            allowedValues: [SettingValue(boolean: false), SettingValue(boolean: true)],
            businessOwner: .diagnostics,
            writer: .configuration,
            scopes: [.global],
            migration: .explicitAliasMapping,
            effect: .none,
            transition: .none,
            requiresExplicitAuthorization: false
        ))
        // The repository has no canonical application-wide M02 composition yet. This fixture
        // combines the complete existing M18 registry with one inert, test-only M02-writable
        // leaf so that the actual repository writer and persistent reopen boundary are exercised.
        let writerSchema = try SettingSchema(descriptors: descriptors)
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
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [scope.identity: generations]
            )
        )

        let initial = try await writerRepository.snapshot(scope)
        let diagnosticID = try SettingID(M18Settings.verboseOperationsLoggingSettingID)
        XCTAssertNil(initial.setting(diagnosticID))
        XCTAssertNil(initial.setting(try SettingID(M15Settings.set072)))

        let unauthorizedID = try SettingID(M15Settings.set072)
        let rejectedContext = try Self.context(scope: scope, revision: initial.revision, suffix: 1)
        let rejectedMixedDraft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: initial.id,
            context: rejectedContext,
            changes: [
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: diagnosticID, scope: scope)
                ),
                SettingChange.set(
                    SettingValue(boolean: true),
                    for: SettingIdentity(id: unauthorizedID, scope: scope)
                )
            ]
        )
        do {
            _ = try await writerRepository.preview(
                rejectedMixedDraft,
                expectedRevision: initial.revision.rawValue
            )
            XCTFail("M02 must not produce a ChangePlan for a mixed draft containing M15-owned SET-072.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let unchanged = try await writerRepository.snapshot(scope)
        XCTAssertEqual(unchanged.revision, initial.revision)
        XCTAssertNil(unchanged.setting(diagnosticID))
        XCTAssertNil(unchanged.setting(unauthorizedID))

        let rejectedResetDraft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: unchanged.id,
            context: Self.context(scope: scope, revision: unchanged.revision, suffix: 3),
            changes: [SettingChange.reset(SettingIdentity(id: unauthorizedID, scope: scope))]
        )
        do {
            _ = try await writerRepository.preview(
                rejectedResetDraft,
                expectedRevision: unchanged.revision.rawValue
            )
            XCTFail("M02 must not produce a ChangePlan for resetting M15-owned SET-072.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let unchangedAfterReset = try await writerRepository.snapshot(scope)
        XCTAssertEqual(unchangedAfterReset.revision, initial.revision)
        XCTAssertNil(unchangedAfterReset.setting(unauthorizedID))

        let acceptedContext = try Self.context(scope: scope, revision: unchangedAfterReset.revision, suffix: 2)
        let acceptedDraft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: unchangedAfterReset.id,
            context: acceptedContext,
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: fixtureSettingID, scope: scope)
            )]
        )
        let plan = try await writerRepository.preview(
            acceptedDraft,
            expectedRevision: unchangedAfterReset.revision.rawValue
        )
        let committed = try await writerRepository.commit(plan)
        XCTAssertEqual(committed.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(committed.setting(fixtureSettingID)?.value, SettingValue(boolean: true))
        XCTAssertNil(committed.setting(unauthorizedID))
        try await writerStore.close()

        let readerStore = PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            writerAuthorized: true
        )
        let readerRepository = ConfigurationRepository(
            store: readerStore,
            schema: storeSchema,
            settingSchema: writerSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(
                initial: [scope.identity: generations]
            )
        )
        let reopened = try await readerRepository.snapshot(scope)
        XCTAssertEqual(reopened.id, committed.id)
        XCTAssertEqual(reopened.setting(fixtureSettingID)?.value, SettingValue(boolean: true))
        XCTAssertNil(reopened.setting(unauthorizedID))
        try await readerStore.close()
    }

    private static func context(
        scope: SettingScope,
        revision: ConfigurationRevision,
        suffix: UInt8
    ) throws -> FrozenContext {
        let operationUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
        return try FrozenContext(
            operationID: OperationID(rawValue: operationUUID),
            scope: scope.identity,
            configurationRevision: revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
    }
}
