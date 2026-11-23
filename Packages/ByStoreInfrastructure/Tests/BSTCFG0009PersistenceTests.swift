import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0009PersistenceTests: XCTestCase {
    func testM10AliasMigrationCommitsCanonicallyAndRestoresTypedSnapshotAfterReopen() async throws {
        let fixture = try M10PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let defaults = try M10DeviceConnectivityConfiguration(snapshot: empty, expectedScope: fixture.scope)
        XCTAssertEqual(empty.revision.rawValue, 0)
        XCTAssertFalse(defaults.isEMPForWireGuardEnabled)
        XCTAssertEqual(defaults.deviceProbeTimeoutMilliseconds, 250)

        let migration = try M10Settings.migrateConfiguration([
            .init(key: "enableEMPforWireguard", value: SettingValue(boolean: true)),
            .init(key: "remotePairingPortOverride", value: SettingValue(string: "")),
            .init(key: "deviceProbeTimeoutOverride", value: SettingValue(integer: 1_250)),
            .init(key: "TunnelOverridePeerIp", value: SettingValue(string: ""))
        ], sourceSchema: .unversionedUserDefaults, deviceScope: fixture.scope)
        let changes = migration.settings.map { setting in
            SettingChange.set(setting.value, for: setting.identity)
        }
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: fixture.context(revision: empty.revision),
            changes: changes
        )
        let plan = try await repository.preview(draft, expectedRevision: empty.revision.rawValue)
        XCTAssertEqual(plan.validation.affectedOwners, [.deviceConnectivity])
        XCTAssertEqual(plan.validation.effects, [.ownerManaged])
        XCTAssertEqual(plan.validation.transitions, [.drain])

        let committed = try await repository.commit(try fixture.authorize(plan))
        XCTAssertEqual(committed.revision.rawValue, 1)
        XCTAssertEqual(Set(committed.settings.map { $0.identity.id.rawValue }), Set([
            "SET-024", "SET-025", "SET-026", "SET-028", "SET-032", "SET-057", "SET-058",
            "SET-090", "SET-094", "SET-095"
        ]), "Only explicit values and non-absent descriptor defaults are materialized.")
        XCTAssertEqual(committed.setting(try SettingID("SET-026"))?.value.integerValue, 0)
        XCTAssertEqual(committed.setting(try SettingID("SET-032"))?.value.integerValue, 1_250)
        XCTAssertEqual(committed.setting(try SettingID("SET-095"))?.value.stringValue, "")
        let beforeClose = try M10DeviceConnectivityConfiguration(
            snapshot: committed,
            expectedScope: fixture.scope,
            expectedRevision: committed.revision
        )
        XCTAssertTrue(beforeClose.isEMPForWireGuardEnabled)
        XCTAssertNil(beforeClose.remotePairingPortOverride)
        XCTAssertNil(beforeClose.tunnelOverridePeerAddress)
        XCTAssertEqual(beforeClose.deviceProbeTimeoutMilliseconds, 1_250)
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        let restored = try await reopenedRepository.snapshot(fixture.scope)
        XCTAssertEqual(restored, committed)
        XCTAssertEqual(
            try M10DeviceConnectivityConfiguration(snapshot: restored, expectedScope: fixture.scope),
            beforeClose
        )

        let staleDraft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: fixture.context(revision: empty.revision),
            changes: [SettingChange.set(
                SettingValue(boolean: false),
                for: SettingIdentity(id: try SettingID("SET-024"), scope: fixture.scope)
            )]
        )
        do {
            _ = try await reopenedRepository.preview(staleDraft, expectedRevision: empty.revision.rawValue)
            XCTFail("A stale base revision must not create another M10 plan.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let afterStaleAttempt = try await reopenedRepository.snapshot(fixture.scope)
        XCTAssertEqual(afterStaleAttempt, committed)
        try await reopenedStore.close()
    }

    func testM10InvalidCandidateAndInjectedSaveFailurePreserveLastGoodSnapshot() async throws {
        let fixture = try M10PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let base = try await repository.snapshot(fixture.scope)
        let context = try fixture.context(revision: base.revision)

        let disabledIPv6 = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [SettingChange.set(
                try SettingValue(string: "2001:db8::9"),
                for: SettingIdentity(id: try SettingID("SET-096"), scope: fixture.scope)
            )]
        )
        do {
            _ = try await repository.preview(disabledIPv6, expectedRevision: base.revision.rawValue)
            XCTFail("The complete candidate must reject IPv6 when SET-090 is disabled before M02 creates a commit plan.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let afterDisabledIPv6 = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(afterDisabledIPv6, base)

        let leafOnlyValidation = try disabledIPv6.validate(
            against: base,
            definitions: Dictionary(uniqueKeysWithValues: fixture.settingSchema.registry.descriptors.map {
                ($0.id, $0.definition)
            }),
            expectedRevision: base.revision.rawValue,
            currentGenerations: fixture.generations,
            at: Date()
        )
        XCTAssertTrue(leafOnlyValidation.isValid, "The repository must independently revalidate owner cross-setting rules at commit.")
        let bypassPlan = try fixture.authorize(ChangePlan(id: UUID(), validation: leafOnlyValidation))
        do {
            _ = try await repository.commit(bypassPlan)
            XCTFail("A plan that bypassed schema preview must still be rejected by the commit boundary.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let afterCommitRevalidation = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(afterCommitRevalidation, base)

        let malformed = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [SettingChange.set(
                try SettingValue(string: "host.example"),
                for: SettingIdentity(id: try SettingID("SET-096"), scope: fixture.scope)
            )]
        )
        do {
            _ = try await repository.preview(malformed, expectedRevision: base.revision.rawValue)
            XCTFail("The M10 owner schema must reject hostnames for address fields.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }
        let afterInvalidCandidate = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(afterInvalidCandidate, base)

        let validDraft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: try SettingID("SET-024"), scope: fixture.scope)
            )]
        )
        let plan = try await repository.preview(validDraft, expectedRevision: base.revision.rawValue)
        await store.armFaultForTesting(.saveFailedBeforeCommit)
        do {
            _ = try await repository.commit(try fixture.authorize(plan))
            XCTFail("A failed durable save must not report a committed configuration.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .persistenceFailure)
        }
        let afterSaveFailure = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(afterSaveFailure, base)
        try await store.close()
    }

    func testCorruptM10SnapshotRemainsVisibleAfterStoreReopen() async throws {
        let fixture = try M10PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let base = try await repository.snapshot(fixture.scope)
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: base.id,
            context: fixture.context(revision: base.revision),
            changes: [SettingChange.set(
                SettingValue(boolean: true),
                for: SettingIdentity(id: try SettingID("SET-024"), scope: fixture.scope)
            )]
        )
        let plan = try await repository.preview(draft, expectedRevision: base.revision.rawValue)
        let committed = try await repository.commit(try fixture.authorize(plan))
        try await store.corruptRecordPayload(for: .configuration(committed.id), with: Data([0x00, 0xFF]))
        do {
            _ = try await repository.snapshot(fixture.scope)
            XCTFail("Corrupt persisted M10 state must not be replaced with defaults.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        do {
            _ = try await reopenedRepository.snapshot(fixture.scope)
            XCTFail("Corruption remains an explicit failure after restart.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await reopenedStore.close()
    }
}

private struct M10PersistenceFixture {
    let rootURL: URL
    let installationID: InstallationID
    let scope: SettingScope
    let generations: ContextGenerations
    let storeSchema: StoreSchema
    let settingSchema: SettingSchema
    let clock = M10PersistenceClock()

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTCFG0009-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: Self.uuid(1))
        scope = try SettingScope(
            installationID: installationID,
            deviceID: DeviceID(rawValue: Self.uuid(2))
        )
        generations = ContextGenerations(device: DeviceGeneration(rawValue: 3))
        storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(4)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        settingSchema = try M10Settings.configurationSchema()
    }

    func makeStore(fault: PrivateStoreFault = .none) -> PrivateStore {
        PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            fault: fault,
            writerAuthorized: true
        )
    }

    func makeRepository(store: PrivateStore) -> ConfigurationRepository {
        let fence = ConfigurationGenerationFenceCoordinator(
            initial: [scope.identity: generations],
            clock: clock
        )
        return ConfigurationRepository(
            store: store,
            schema: storeSchema,
            settingSchema: settingSchema,
            currentGenerations: { requested in
                guard requested == self.scope else { throw M10PersistenceFailure.unavailable }
                return try await fence.currentGenerations(for: requested.identity)
            },
            clock: clock,
            generationFence: fence
        )
    }

    func context(revision: ConfigurationRevision) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: UUID()),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date().addingTimeInterval(120)),
            interactionPolicy: .foreground
        )
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: UUID()),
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

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private struct M10PersistenceClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1_000) }
}

private enum M10PersistenceFailure: Error { case unavailable }
