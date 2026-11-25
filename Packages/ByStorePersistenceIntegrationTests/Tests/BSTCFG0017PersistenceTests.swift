import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0017PersistenceTests: XCTestCase {
    func testSET061ProjectionRemainsFrozenAcrossAuthorizedPersistentRevisions() async throws {
        let rootURL = try Self.integrationRoot()
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(Self.uuid(1))
        let accountID = AccountID(Self.uuid(2))
        let scope = try SettingScope(installationID: installationID, accountID: accountID)
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(3)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let settingSchema = try M06Settings.configurationSchema()

        let firstStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let firstRepository = Self.makeRepository(
            store: firstStore,
            storeSchema: storeSchema,
            settingSchema: settingSchema,
            scope: scope,
            generations: generations
        )
        let initial = try await firstRepository.snapshot(scope)
        let initialProjection = try await M06Settings.loadAccountConfiguration(
            from: firstRepository,
            expectedScope: scope,
            expectedRevision: initial.revision
        )
        XCTAssertTrue(initialProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(initialProjection.revision, initial.revision)

        let falsePlan = try await firstRepository.preview(
            Self.draft(base: initial, scope: scope, generations: generations, value: false, ordinal: 4),
            expectedRevision: initial.revision.rawValue
        )
        XCTAssertEqual(falsePlan.validation.effects, [.nextOperation])
        XCTAssertEqual(falsePlan.validation.transitions, [.none])
        let falseSaved = try await firstRepository.commit(try Self.authorize(falsePlan, generations: generations, ordinal: 6))
        XCTAssertGreaterThan(falseSaved.revision.rawValue, initial.revision.rawValue)
        XCTAssertTrue(initialProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(initialProjection.revision, initial.revision)
        let falseProjection = try await M06Settings.loadAccountConfiguration(
            from: firstRepository,
            expectedScope: scope,
            expectedRevision: falseSaved.revision
        )
        XCTAssertFalse(falseProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(falseProjection.revision, falseSaved.revision)
        try await firstStore.close()

        let reopenedStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let reopenedRepository = Self.makeRepository(
            store: reopenedStore,
            storeSchema: storeSchema,
            settingSchema: settingSchema,
            scope: scope,
            generations: generations
        )
        let reopenedFalse = try await reopenedRepository.snapshot(scope)
        let reopenedFalseProjection = try await M06Settings.loadAccountConfiguration(
            from: reopenedRepository,
            expectedScope: scope,
            expectedRevision: reopenedFalse.revision
        )
        XCTAssertEqual(reopenedFalse.revision, falseSaved.revision)
        XCTAssertFalse(reopenedFalseProjection.keepSigningCertificatesAfterLogout)
        XCTAssertTrue(initialProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(initialProjection.revision, initial.revision)

        let truePlan = try await reopenedRepository.preview(
            Self.draft(base: reopenedFalse, scope: scope, generations: generations, value: true, ordinal: 5),
            expectedRevision: reopenedFalse.revision.rawValue
        )
        XCTAssertEqual(truePlan.validation.effects, [.nextOperation])
        XCTAssertEqual(truePlan.validation.transitions, [.none])
        let trueSaved = try await reopenedRepository.commit(try Self.authorize(truePlan, generations: generations, ordinal: 7))
        XCTAssertGreaterThan(trueSaved.revision.rawValue, reopenedFalse.revision.rawValue)
        XCTAssertFalse(falseProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(falseProjection.revision, falseSaved.revision)
        let trueProjection = try await M06Settings.loadAccountConfiguration(
            from: reopenedRepository,
            expectedScope: scope,
            expectedRevision: trueSaved.revision
        )
        XCTAssertTrue(trueProjection.keepSigningCertificatesAfterLogout)
        XCTAssertEqual(trueProjection.revision, trueSaved.revision)
        try await reopenedStore.close()

        let finalStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let finalRepository = Self.makeRepository(
            store: finalStore,
            storeSchema: storeSchema,
            settingSchema: settingSchema,
            scope: scope,
            generations: generations
        )
        let finalSnapshot = try await finalRepository.snapshot(scope)
        let finalProjection = try await M06Settings.loadAccountConfiguration(
            from: finalRepository,
            expectedScope: scope,
            expectedRevision: finalSnapshot.revision
        )
        XCTAssertEqual(finalSnapshot.revision, trueSaved.revision)
        XCTAssertTrue(finalProjection.keepSigningCertificatesAfterLogout)
        XCTAssertTrue(initialProjection.keepSigningCertificatesAfterLogout)
        XCTAssertFalse(falseProjection.keepSigningCertificatesAfterLogout)
        try await finalStore.close()
    }

    private static func makeStore(rootURL: URL, installationID: InstallationID) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
    }

    private static func makeRepository(
        store: PrivateStore,
        storeSchema: StoreSchema,
        settingSchema: SettingSchema,
        scope: SettingScope,
        generations: ContextGenerations
    ) -> ConfigurationRepository {
        ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
    }

    private static func draft(
        base: ConfigSnapshot,
        scope: SettingScope,
        generations: ContextGenerations,
        value: Bool,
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
        return try ConfigDraft(
            scope: scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [.set(
                SettingValue(boolean: value),
                for: SettingIdentity(id: SettingID(M06Settings.keepSigningCertificatesAfterLogoutSettingID), scope: scope)
            )]
        )
    }

    private static func authorize(
        _ plan: ChangePlan,
        generations: ContextGenerations,
        ordinal: UInt8
    ) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let now = M06PersistenceClock().now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: uuid(ordinal)),
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: try now.advanced(byNanoseconds: 10_000_000_000)),
            choices: [.approve, .reject]
        )
        let answer = DecisionAnswer(
            requestID: request.id,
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
            at: now,
            expiresAt: Date().addingTimeInterval(30)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func integrationRoot() throws -> URL {
        let base = ProcessInfo.processInfo.environment["BYSTORE_TASK_TMP_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("BSTCFG0017Persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private struct M06PersistenceClock: MonotonicClock, Sendable {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1_000) }
}
