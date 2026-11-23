import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTCFG0008PersistenceTests: XCTestCase {
    func testCorruptPersistedM14SnapshotFailsClosedWithoutAdvancingStoreRevision() async throws {
        let fixture = try M14PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let now = Date()
        let context = try fixture.context(revision: empty.revision, at: now)
        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            entries: [try SettingCandidateEntry(identifier: "SET-021", value: .boolean(false))]
        )
        let validation = try fixture.settingSchema.validate(
            candidate,
            against: empty,
            currentGenerations: fixture.generations,
            at: now
        )
        XCTAssertTrue(validation.isValid)
        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            changes: validation.normalizedChanges
        )
        let plan = try await repository.preview(draft, expectedRevision: empty.revision.rawValue)
        let committed = try await repository.commit(try fixture.authorize(plan))
        XCTAssertEqual(committed.revision.rawValue, 1)
        XCTAssertEqual(committed.setting(try SettingID("SET-021"))?.value.booleanValue, false)

        let storeRevisionBeforeCorruption = try await store.recoveryStoreRevision(schema: fixture.schema)
        try await store.corruptRecordPayload(for: .configuration(committed.id), with: Data([0x00, 0xFF]))

        do {
            _ = try await repository.snapshot(fixture.scope)
            XCTFail("A malformed persisted M14 snapshot must fail closed instead of projecting defaults.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        let storeRevisionAfterCorruptionRead = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(
            storeRevisionAfterCorruptionRead,
            storeRevisionBeforeCorruption,
            "A rejected snapshot read must not advance the authoritative store revision."
        )
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        do {
            _ = try await reopenedRepository.snapshot(fixture.scope)
            XCTFail("Corruption must remain visible after closing and reopening the private store.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        try await reopenedStore.close()
    }

    func testM14AliasesPersistAsCanonicalRowsAndReopenAtTheCommittedRevision() async throws {
        let fixture = try M14PersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.rootURL) }

        let store = fixture.makeStore()
        let repository = fixture.makeRepository(store: store)
        let empty = try await repository.snapshot(fixture.scope)
        let defaults = try M14BackgroundConfiguration(snapshot: empty, expectedScope: fixture.scope)
        XCTAssertEqual(empty.revision.rawValue, 0)
        XCTAssertTrue(defaults.isBackgroundRefreshEnabled)
        XCTAssertTrue(defaults.isBackgroundServiceEnabled)
        XCTAssertEqual(defaults.backgroundServiceMode, .audio)
        XCTAssertFalse(defaults.isCellularRefreshEnabled)

        let entries = [
            try SettingCandidateEntry(identifier: "isBackgroundRefreshEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "isBackgroundServiceEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "backgroundServiceMode", value: .string("location")),
            try SettingCandidateEntry(identifier: "isIdleTimeoutDisableEnabled", value: .boolean(false)),
            try SettingCandidateEntry(identifier: "turnOffDataShortcutName", value: .string(" Off/Cellular: " )),
            try SettingCandidateEntry(identifier: "turnOnDataShortcutName", value: .string(" On/Cellular: " )),
            try SettingCandidateEntry(identifier: "isCellularRefreshEnabled", value: .boolean(true)),
            try SettingCandidateEntry(identifier: "turnOffDataBaseDelayOverride", value: .decimal(-0.25)),
            try SettingCandidateEntry(identifier: "turnOnDataBaseDelayOverride", value: .decimal(2.75))
        ]
        let now = Date()
        let context = try fixture.context(revision: empty.revision, at: now)
        let invalidAliasCandidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            entries: [
                try SettingCandidateEntry(identifier: "isBackgroundRefreshEnabled", value: .boolean(false)),
                try SettingCandidateEntry(identifier: "backgroundServiceMode", value: .string("unsupported"))
            ]
        )
        let rejectedAliases = try fixture.settingSchema.validate(
            invalidAliasCandidate,
            against: empty,
            expectedRevision: empty.revision.rawValue,
            currentGenerations: fixture.generations,
            at: now
        )
        XCTAssertFalse(rejectedAliases.isValid)
        XCTAssertNil(rejectedAliases.proposedSnapshot)
        XCTAssertTrue(rejectedAliases.normalizedChanges.isEmpty)
        let unchangedAfterRejectedAliases = try await repository.snapshot(fixture.scope)
        XCTAssertEqual(unchangedAfterRejectedAliases, empty)

        let candidate = try ConfigurationCandidate(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            entries: entries
        )
        let normalized = try fixture.settingSchema.validate(
            candidate,
            against: empty,
            expectedRevision: empty.revision.rawValue,
            currentGenerations: fixture.generations,
            at: now
        )
        XCTAssertTrue(normalized.isValid)
        XCTAssertEqual(Set(normalized.normalizedChanges.map { $0.identity.id.rawValue }), Set(M14PersistenceFixture.settingIDs))

        let draft = try ConfigDraft(
            scope: fixture.scope,
            baseSnapshotID: empty.id,
            context: context,
            changes: normalized.normalizedChanges
        )
        let plan = try await repository.preview(draft, expectedRevision: empty.revision.rawValue)
        XCTAssertEqual(plan.validation.affectedOwners, [.background])
        XCTAssertTrue(plan.validation.effects.contains(.applyLive))
        XCTAssertTrue(plan.validation.effects.contains(.restartOwnerService))
        XCTAssertTrue(plan.validation.effects.contains(.nextOperation))
        XCTAssertEqual(plan.validation.transitions, [.none])

        let committed = try await repository.commit(try fixture.authorize(plan))
        XCTAssertEqual(committed.revision.rawValue, 1)
        XCTAssertEqual(Set(committed.settings.map { $0.identity.id.rawValue }), Set(M14PersistenceFixture.settingIDs))
        XCTAssertEqual(committed.setting(try SettingID("SET-046"))?.value.stringValue, "OffCellular")
        XCTAssertEqual(committed.setting(try SettingID("SET-047"))?.value.stringValue, "OnCellular")
        XCTAssertEqual(committed.setting(try SettingID("SET-101"))?.value.decimalValue, 0)

        let projection = try M14BackgroundConfiguration(snapshot: committed, expectedScope: fixture.scope)
        XCTAssertFalse(projection.isBackgroundRefreshEnabled)
        XCTAssertFalse(projection.isBackgroundServiceEnabled)
        XCTAssertEqual(projection.backgroundServiceMode, .location)
        XCTAssertFalse(projection.isIdleTimeoutDisableEnabled)
        XCTAssertEqual(projection.turnOffDataShortcutName.value, "OffCellular")
        XCTAssertEqual(projection.turnOnDataShortcutName.value, "OnCellular")
        XCTAssertTrue(projection.isCellularRefreshEnabled)
        XCTAssertEqual(projection.turnOffDataBaseDelayOverride, 0)
        XCTAssertEqual(projection.turnOnDataBaseDelayOverride, 2.75)
        try await store.close()

        let reopenedStore = fixture.makeStore()
        let reopenedRepository = fixture.makeRepository(store: reopenedStore)
        let restored = try await reopenedRepository.snapshot(fixture.scope)
        XCTAssertEqual(restored, committed)
        let restoredProjection = try M14BackgroundConfiguration(
            snapshot: restored,
            expectedScope: fixture.scope,
            expectedRevision: committed.revision
        )
        XCTAssertEqual(restoredProjection, projection)
        try await reopenedStore.close()
    }
}

private struct M14PersistenceFixture {
    static let settingIDs = ["SET-021", "SET-022", "SET-023", "SET-034", "SET-046", "SET-047", "SET-093", "SET-101", "SET-102"]

    let rootURL: URL
    let installationID: InstallationID
    let scope: SettingScope
    let generations = ContextGenerations()
    let schema: StoreSchema
    let settingSchema: SettingSchema
    let clock = M14PersistenceClock()

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTCFG0008-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: Self.uuid(1))
        scope = try SettingScope(installationID: installationID)
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(2)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        settingSchema = try M14Settings.configurationSchema()
    }

    func makeStore() -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, clock: clock, writerAuthorized: true)
    }

    func makeRepository(store: PrivateStore) -> ConfigurationRepository {
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations], clock: clock)
        return ConfigurationRepository(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: { requested in
                guard requested == self.scope else { throw M14PersistenceFailure.unavailable }
                return try await fence.currentGenerations(for: requested.identity)
            },
            clock: clock,
            generationFence: fence
        )
    }

    func context(revision: ConfigurationRevision, at now: Date) throws -> FrozenContext {
        try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(120)),
            interactionPolicy: .foreground
        )
    }

    func authorize(_ plan: ChangePlan) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let now = clock.now()
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(4)),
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

private struct M14PersistenceClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 1_000) }
}

private enum M14PersistenceFailure: Error {
    case unavailable
}
