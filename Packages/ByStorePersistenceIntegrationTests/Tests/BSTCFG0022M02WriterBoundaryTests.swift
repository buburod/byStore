import Foundation
import XCTest
import ByStoreDomain
import ByStoreWorkflows
@testable import ByStoreInfrastructure

final class BSTCFG0022M02WriterBoundaryTests: XCTestCase {
    func testOperationPreferencesCommitReopenAndRemainMasterGated() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bystore-cfg0022-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(Self.uuid(2201))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let descriptors = try M18Settings.configurationDescriptors()
        XCTAssertEqual(descriptors.count, 47)
        let settingSchema = try SettingSchema(descriptors: descriptors)
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(2202)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let firstStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let firstRepository = Self.makeRepository(
            store: firstStore,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )

        let initial = try await firstRepository.snapshot(scope)
        let committed = try await Self.commit(
            [
                ("SET-053", true),
                ("SET-146", true)
            ],
            basedOn: initial,
            repository: firstRepository,
            generations: generations,
            ordinal: 1
        )
        XCTAssertEqual(committed.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertEqual(committed.setting(try SettingID("SET-146"))?.value, SettingValue(boolean: true))
        try await firstStore.close()

        let secondStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let secondRepository = Self.makeRepository(
            store: secondStore,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )
        let reopened = try await secondRepository.snapshot(scope)
        XCTAssertEqual(reopened, committed)
        let active = try M18GlobalConfiguration(
            snapshot: reopened,
            expectedScope: scope,
            expectedRevision: reopened.revision
        )
        XCTAssertTrue(active.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertFalse(active.operationLogging.isOperationLoggingEnabled(for: .unknown))

        let masterDisabled = try await Self.commit(
            [("SET-053", false)],
            basedOn: reopened,
            repository: secondRepository,
            generations: generations,
            ordinal: 2
        )
        XCTAssertEqual(masterDisabled.setting(try SettingID("SET-146"))?.value, SettingValue(boolean: true))
        try await secondStore.close()

        let thirdStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let thirdRepository = Self.makeRepository(
            store: thirdStore,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )
        let finalSnapshot = try await thirdRepository.snapshot(scope)
        XCTAssertEqual(finalSnapshot, masterDisabled)
        let finalProjection = try M18GlobalConfiguration(
            snapshot: finalSnapshot,
            expectedScope: scope,
            expectedRevision: finalSnapshot.revision
        )
        XCTAssertTrue(finalProjection.operationLogging.enabledSteps.contains(.installApp))
        XCTAssertFalse(finalProjection.operationLogging.masterSwitchEnabled)
        XCTAssertFalse(finalProjection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertFalse(finalProjection.operationLogging.enabledSteps.contains(.preflightChecks))

        let resetSnapshot = try await Self.reset(
            "SET-146",
            basedOn: finalSnapshot,
            repository: thirdRepository,
            generations: generations,
            ordinal: 3
        )
        XCTAssertEqual(resetSnapshot.revision.rawValue, finalSnapshot.revision.rawValue + 1)
        XCTAssertEqual(resetSnapshot.setting(try SettingID("SET-146"))?.value, SettingValue(boolean: false))
        XCTAssertEqual(finalSnapshot.setting(try SettingID("SET-146"))?.value, SettingValue(boolean: true))
        try await thirdStore.close()

        let fourthStore = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let fourthRepository = Self.makeRepository(
            store: fourthStore,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )
        let reopenedAfterReset = try await fourthRepository.snapshot(scope)
        XCTAssertEqual(reopenedAfterReset, resetSnapshot)
        let resetProjection = try M18GlobalConfiguration(
            snapshot: reopenedAfterReset,
            expectedScope: scope,
            expectedRevision: reopenedAfterReset.revision
        )
        XCTAssertTrue(resetProjection.operationLogging.enabledSteps.isEmpty)
        XCTAssertFalse(resetProjection.operationLogging.masterSwitchEnabled)
        XCTAssertFalse(resetProjection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        try await fourthStore.close()
    }

    func testConfigurationServiceDeliversExactDiagnosticsChangesAndPreservesSavedVersusActiveRevision() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bystore-cfg0022-service-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(Self.uuid(2231))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let settingSchema = try SettingSchema(descriptors: M18Settings.configurationDescriptors())
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(2232)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let repository = Self.makeRepository(
            store: store,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )
        let owner = RecordingDiagnosticsConfigurationOwner()
        let service = try ConfigurationService(
            repository: repository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .diagnostics, port: owner)]
        )

        let initial = try await service.snapshot(scope)
        await owner.setActiveRevision(initial.revision)
        let firstPlan = try await Self.preview(
            [
                ("SET-053", true),
                ("SET-139", true),
                ("SET-146", true)
            ],
            basedOn: initial,
            service: service,
            generations: generations,
            ordinal: 1
        )
        let firstResult = try await service.apply(Self.authorize(firstPlan, ordinal: 1))

        XCTAssertEqual(firstResult.status, .effectsPending)
        XCTAssertEqual(firstResult.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertNil(firstResult.activeRevision, "An apply acknowledgement without reprobe must not claim an active revision.")
        XCTAssertEqual(firstResult.ownerOutcomes.map(\.owner), [.diagnostics])
        XCTAssertEqual(firstResult.ownerOutcomes.first?.status, .effectsPending)
        XCTAssertEqual(firstResult.ownerOutcomes.first?.lastCompletedStep, .apply)
        XCTAssertNil(firstResult.ownerOutcomes.first?.activeRevision)
        XCTAssertNil(firstResult.failure)

        let firstRequests = await owner.requests()
        let firstRequest = try XCTUnwrap(firstRequests.first)
        XCTAssertEqual(firstRequest.owner, .diagnostics)
        XCTAssertEqual(firstRequest.scope, scope)
        XCTAssertEqual(firstRequest.context.scope, scope.identity)
        XCTAssertEqual(firstRequest.context.generations, generations)
        XCTAssertEqual(firstRequest.baseSnapshotID, initial.id)
        XCTAssertEqual(firstRequest.targetSnapshotID, firstResult.savedSnapshot.id)
        XCTAssertEqual(firstRequest.targetSnapshotID.revision, firstResult.savedSnapshot.revision)
        XCTAssertEqual(Set(firstRequest.changes.map { $0.identity.id.rawValue }), ["SET-053", "SET-139", "SET-146"])
        XCTAssertEqual(firstRequest.effects, [.applyLive])
        XCTAssertEqual(firstRequest.transitions, [.none])
        let firstEvents = await owner.events()
        XCTAssertEqual(firstEvents, [.apply])
        let firstActiveRevision = await owner.activeRevision()
        XCTAssertEqual(firstActiveRevision, firstResult.savedSnapshot.revision)

        let reopened = try await repository.snapshot(scope)
        XCTAssertEqual(reopened, firstResult.savedSnapshot)
        let firstProjection = try M18GlobalConfiguration(
            snapshot: reopened,
            expectedScope: scope,
            expectedRevision: reopened.revision
        )
        XCTAssertTrue(firstProjection.operationLogging.isOperationLoggingEnabled(for: .backupAppData))
        XCTAssertTrue(firstProjection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        XCTAssertFalse(firstProjection.operationLogging.isOperationLoggingEnabled(for: .cacheApp))

        let noOpPlan = try await Self.preview(
            [("SET-146", true)],
            basedOn: reopened,
            service: service,
            generations: generations,
            ordinal: 2
        )
        let noOpResult = try await service.apply(Self.authorize(noOpPlan, ordinal: 2))
        XCTAssertEqual(noOpResult.status, .saved)
        XCTAssertEqual(noOpResult.savedSnapshot.revision.rawValue, reopened.revision.rawValue + 1)
        XCTAssertTrue(noOpResult.ownerOutcomes.isEmpty)
        let eventsAfterNoOp = await owner.events()
        XCTAssertEqual(eventsAfterNoOp, [.apply])

        let disableMasterPlan = try await Self.preview(
            [("SET-053", false)],
            basedOn: noOpResult.savedSnapshot,
            service: service,
            generations: generations,
            ordinal: 3
        )
        let disabledResult = try await service.apply(Self.authorize(disableMasterPlan, ordinal: 3))
        XCTAssertEqual(disabledResult.status, .effectsPending)
        let eventsAfterDisable = await owner.events()
        XCTAssertEqual(eventsAfterDisable, [.apply, .apply])
        let disabledSnapshot = try await repository.snapshot(scope)
        let disabledProjection = try M18GlobalConfiguration(
            snapshot: disabledSnapshot,
            expectedScope: scope,
            expectedRevision: disabledSnapshot.revision
        )
        XCTAssertTrue(disabledProjection.operationLogging.enabledSteps.contains(.backupAppData))
        XCTAssertTrue(disabledProjection.operationLogging.enabledSteps.contains(.installApp))
        XCTAssertFalse(disabledProjection.operationLogging.isOperationLoggingEnabled(for: .backupAppData))
        XCTAssertFalse(disabledProjection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        let requestsAfterDisable = await owner.requests()
        let disableRequest = try XCTUnwrap(requestsAfterDisable.last)
        XCTAssertEqual(Set(disableRequest.changes.map { $0.identity.id.rawValue }), ["SET-053"])

        let reenableMasterPlan = try await Self.preview(
            [("SET-053", true)],
            basedOn: disabledSnapshot,
            service: service,
            generations: generations,
            ordinal: 4
        )
        let reenabledResult = try await service.apply(Self.authorize(reenableMasterPlan, ordinal: 4))
        XCTAssertEqual(reenabledResult.status, .effectsPending)
        let reenabledSnapshot = try await repository.snapshot(scope)
        let reenabledProjection = try M18GlobalConfiguration(
            snapshot: reenabledSnapshot,
            expectedScope: scope,
            expectedRevision: reenabledSnapshot.revision
        )
        XCTAssertTrue(reenabledProjection.operationLogging.isOperationLoggingEnabled(for: .backupAppData))
        XCTAssertTrue(reenabledProjection.operationLogging.isOperationLoggingEnabled(for: .installApp))
        let finalEvents = await owner.events()
        XCTAssertEqual(finalEvents, [.apply, .apply, .apply])
        XCTAssertFalse(finalEvents.contains(.drain))
        XCTAssertFalse(finalEvents.contains(.restart))
        XCTAssertFalse(finalEvents.contains(.reprobe))
        try await store.close()
    }

    func testConfigurationServiceOwnerActivationFailureKeepsSavedRevisionAndDoesNotClaimActivation() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bystore-cfg0022-service-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let installationID = InstallationID(Self.uuid(2241))
        let scope = try SettingScope(installationID: installationID)
        let generations = ContextGenerations()
        let settingSchema = try SettingSchema(descriptors: M18Settings.configurationDescriptors())
        let storeSchema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.uuid(2242)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
        let store = Self.makeStore(rootURL: rootURL, installationID: installationID)
        let repository = Self.makeRepository(
            store: store,
            scope: scope,
            generations: generations,
            schema: storeSchema,
            settingSchema: settingSchema
        )
        let owner = RecordingDiagnosticsConfigurationOwner(rejectApply: true)
        let service = try ConfigurationService(
            repository: repository,
            schema: settingSchema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .diagnostics, port: owner)]
        )

        let initial = try await service.snapshot(scope)
        await owner.setActiveRevision(initial.revision)
        let plan = try await Self.preview(
            [("SET-146", true)],
            basedOn: initial,
            service: service,
            generations: generations,
            ordinal: 5
        )
        let result = try await service.apply(Self.authorize(plan, ordinal: 5))

        XCTAssertEqual(result.status, .unknown)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, initial.revision.rawValue + 1)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.owner, .diagnostics)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .unknown)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)
        XCTAssertEqual(result.failure?.code, .backendFailure)
        XCTAssertFalse(String(describing: result).contains("diagnostic-owner-private-sentinel"))
        XCTAssertFalse(String(reflecting: result).contains("diagnostic-owner-private-sentinel"))
        let failedOwnerRevision = await owner.activeRevision()
        XCTAssertEqual(failedOwnerRevision, initial.revision)
        let failureEvents = await owner.events()
        XCTAssertEqual(failureEvents, [.apply])

        let persistedAfterFailure = try await repository.snapshot(scope)
        XCTAssertEqual(persistedAfterFailure, result.savedSnapshot)
        XCTAssertEqual(persistedAfterFailure.setting(try SettingID("SET-146"))?.value, SettingValue(boolean: true))
        XCTAssertFalse(failureEvents.contains(.restart))
        XCTAssertFalse(failureEvents.contains(.reprobe))
        try await store.close()
    }

    private static func makeStore(rootURL: URL, installationID: InstallationID) -> PrivateStore {
        PrivateStore(rootURL: rootURL, installationID: installationID, writerAuthorized: true)
    }

    private static func makeRepository(
        store: PrivateStore,
        scope: SettingScope,
        generations: ContextGenerations,
        schema: StoreSchema,
        settingSchema: SettingSchema
    ) -> ConfigurationRepository {
        ConfigurationRepository(
            store: store,
            schema: schema,
            settingSchema: settingSchema,
            currentGenerations: generations,
            generationFence: ConfigurationGenerationFenceCoordinator(initial: [scope.identity: generations])
        )
    }

    private static func commit(
        _ values: [(String, Bool)],
        basedOn snapshot: ConfigSnapshot,
        repository: ConfigurationRepository,
        generations: ContextGenerations,
        ordinal: UInt8
    ) async throws -> ConfigSnapshot {
        let operationID = OperationID(rawValue: uuid(UInt64(2210) + UInt64(ordinal)))
        let context = try FrozenContext(
            operationID: operationID,
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        let changes = try values.map { rawID, value in
            SettingChange.set(
                SettingValue(boolean: value),
                for: SettingIdentity(id: try SettingID(rawID), scope: snapshot.scope)
            )
        }
        let draft = try ConfigDraft(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context,
            changes: changes
        )
        let plan = try await repository.preview(draft, expectedRevision: snapshot.revision.rawValue)
        return try await repository.commit(try authorize(plan, ordinal: ordinal))
    }

    private static func reset(
        _ rawID: String,
        basedOn snapshot: ConfigSnapshot,
        repository: ConfigurationRepository,
        generations: ContextGenerations,
        ordinal: UInt8
    ) async throws -> ConfigSnapshot {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: uuid(UInt64(2260) + UInt64(ordinal))),
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        let identity = SettingIdentity(id: try SettingID(rawID), scope: snapshot.scope)
        let draft = try ConfigDraft(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context,
            changes: [SettingChange.reset(identity)]
        )
        let plan = try await repository.preview(draft, expectedRevision: snapshot.revision.rawValue)
        return try await repository.commit(try authorize(plan, ordinal: ordinal))
    }

    private static func preview(
        _ values: [(String, Bool)],
        basedOn snapshot: ConfigSnapshot,
        service: ConfigurationService,
        generations: ContextGenerations,
        ordinal: UInt8
    ) async throws -> ChangePlan {
        let context = try FrozenContext(
            operationID: OperationID(rawValue: uuid(UInt64(2250) + UInt64(ordinal))),
            scope: snapshot.scope.identity,
            configurationRevision: snapshot.revision,
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSinceNow: 60)),
            interactionPolicy: .foreground
        )
        let changes = try values.map { rawID, value in
            SettingChange.set(
                SettingValue(boolean: value),
                for: SettingIdentity(id: try SettingID(rawID), scope: snapshot.scope)
            )
        }
        let draft = try ConfigDraft(
            scope: snapshot.scope,
            baseSnapshotID: snapshot.id,
            context: context,
            changes: changes
        )
        return try await service.preview(draft, expectedRevision: snapshot.revision.rawValue)
    }

    private static func authorize(_ plan: ChangePlan, ordinal: UInt8) throws -> ChangePlan {
        let attemptID = AttemptID(rawValue: plan.id)
        let generations = plan.validation.context.generations
        let request = try DecisionRequest(
            id: DecisionID(rawValue: uuid(UInt64(2220) + UInt64(ordinal))),
            operationID: plan.validation.context.operationID,
            attemptID: attemptID,
            generations: generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000)),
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
            at: MonotonicInstant(uptimeNanoseconds: 100),
            expiresAt: plan.validation.context.deadline.instant.addingTimeInterval(-1)
        )
        return try plan.authorizing(authorization, at: Date())
    }

    private static func uuid(_ value: UInt64) -> UUID {
        UUID(uuid: (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ))
    }
}

private enum DiagnosticsOwnerEvent: Equatable {
    case drain
    case apply
    case restart
    case reprobe
}

private actor RecordingDiagnosticsConfigurationOwner: ConfigurationOwnerTransitionPort {
    private(set) var recordedRequests: [ConfigurationOwnerChangeRequest] = []
    private(set) var recordedEvents: [DiagnosticsOwnerEvent] = []
    private var currentActiveRevision: ConfigurationRevision?
    private let rejectApply: Bool

    init(rejectApply: Bool = false) {
        self.rejectApply = rejectApply
    }

    func setActiveRevision(_ revision: ConfigurationRevision) {
        currentActiveRevision = revision
    }

    func activeRevision() -> ConfigurationRevision? { currentActiveRevision }
    func requests() -> [ConfigurationOwnerChangeRequest] { recordedRequests }
    func events() -> [DiagnosticsOwnerEvent] { recordedEvents }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        recordedEvents.append(.drain)
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        recordedEvents.append(.apply)
        recordedRequests.append(request)
        if rejectApply {
            throw Failure(classification: FailureClassification(
                domain: .configuration,
                code: .backendFailure,
                phase: .unknown,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .startNewAttempt
            ))
        }
        currentActiveRevision = request.targetSnapshotID.revision
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        recordedEvents.append(.restart)
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        recordedEvents.append(.reprobe)
        throw Failure(classification: FailureClassification(
            domain: .configuration,
            code: .unavailable,
            phase: .observing,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .chooseSupportedCapability
        ))
    }
}
