import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTCFG0008WorkflowTests: XCTestCase {
    func testM14ApplyLiveAcknowledgementDispatchesExactBackgroundRequestWithoutClaimingActiveRevision() async throws {
        let fixture = try M14SuccessWorkflowFixture(settingID: "SET-021")
        let repository = M14WorkflowConfigurationRepository(
            initial: fixture.base, saved: fixture.saved, plan: fixture.plan
        )
        let background = M14RecordingOwner(observation: try fixture.activeObservation())
        let unrelated = M14RecordingOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [
                .init(owner: .background, port: background),
                .init(owner: .accounts, port: unrelated)
            ],
            clock: M14WorkflowClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot, fixture.saved)
        XCTAssertEqual(result.savedSnapshot.revision.rawValue, fixture.base.revision.rawValue + 1)
        XCTAssertEqual(result.status, .effectsPending, "An apply acknowledgement is not independent activation evidence.")
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .effectsPending)
        XCTAssertEqual(result.ownerOutcomes.first?.savedSnapshotID, fixture.saved.id)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)

        let events = await background.steps()
        let optionalRequest = await background.lastRequest()
        let request = try XCTUnwrap(optionalRequest)
        let unrelatedEvents = await unrelated.steps()
        XCTAssertEqual(events, [.apply])
        XCTAssertEqual(request.idempotencyKey, fixture.plan.id)
        XCTAssertEqual(request.owner, .background)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.baseSnapshotID, fixture.base.id)
        XCTAssertEqual(request.targetSnapshotID, fixture.saved.id)
        XCTAssertEqual(request.context, fixture.plan.validation.context)
        XCTAssertEqual(request.changes, fixture.plan.validation.changes)
        XCTAssertEqual(request.effects, [.applyLive])
        XCTAssertEqual(request.transitions, [.none])
        XCTAssertTrue(unrelatedEvents.isEmpty)
    }

    func testM14RestartAcknowledgementDrainsThenRestartsAndRemainsUnverified() async throws {
        let fixture = try M14SuccessWorkflowFixture(settingID: "SET-022")
        let repository = M14WorkflowConfigurationRepository(
            initial: fixture.base, saved: fixture.saved, plan: fixture.plan
        )
        let background = M14RecordingOwner(observation: try fixture.activeObservation())
        let unrelated = M14RecordingOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [
                .init(owner: .background, port: background),
                .init(owner: .accounts, port: unrelated)
            ],
            clock: M14WorkflowClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot, fixture.saved)
        XCTAssertEqual(result.status, .effectsPending, "A restart acknowledgement is not an active-revision observation.")
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.lastCompletedStep, .restart)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)

        let events = await background.steps()
        let optionalRequest = await background.lastRequest()
        let request = try XCTUnwrap(optionalRequest)
        let unrelatedEvents = await unrelated.steps()
        XCTAssertEqual(events, [.drain, .restart])
        XCTAssertEqual(request.idempotencyKey, fixture.plan.id)
        XCTAssertEqual(request.owner, .background)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.baseSnapshotID, fixture.base.id)
        XCTAssertEqual(request.targetSnapshotID, fixture.saved.id)
        XCTAssertEqual(request.context, fixture.plan.validation.context)
        XCTAssertEqual(request.changes, fixture.plan.validation.changes)
        XCTAssertEqual(request.effects, [.restartOwnerService])
        XCTAssertEqual(request.transitions, [.none])
        XCTAssertTrue(unrelatedEvents.isEmpty)
    }

    func testM14NextOperationSavesWithoutDispatchOrClaimingActivation() async throws {
        let fixture = try M14SuccessWorkflowFixture(settingID: "SET-034")
        let repository = M14WorkflowConfigurationRepository(
            initial: fixture.base, saved: fixture.saved, plan: fixture.plan
        )
        let background = M14RecordingOwner(observation: try fixture.activeObservation())
        let unrelated = M14RecordingOwner(observation: try fixture.activeObservation())
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [
                .init(owner: .background, port: background),
                .init(owner: .accounts, port: unrelated)
            ],
            clock: M14WorkflowClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)

        XCTAssertEqual(result.savedSnapshot, fixture.saved)
        XCTAssertEqual(result.status, .saved)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.status, .notRequired)
        let backgroundEvents = await background.steps()
        let unrelatedEvents = await unrelated.steps()
        XCTAssertTrue(backgroundEvents.isEmpty)
        XCTAssertTrue(unrelatedEvents.isEmpty)
    }

    func testStaleM14CommitsNeverDispatchAnyAcceptedEffect() async throws {
        for settingID in ["SET-021", "SET-022", "SET-034"] {
            let fixture = try M14SuccessWorkflowFixture(settingID: settingID)
            let repository = M14WorkflowConfigurationRepository(
                initial: fixture.base, saved: fixture.saved, plan: fixture.plan, rejectCommit: true
            )
            let background = M14RecordingOwner(observation: try fixture.activeObservation())
            let service = try ConfigurationService(
                repository: repository,
                schema: fixture.schema,
                ownerPorts: [.init(owner: .background, port: background)],
                clock: M14WorkflowClock(date: fixture.now)
            )

            do {
                _ = try await service.apply(fixture.plan)
                XCTFail("A stale M14 commit must be rejected before dispatch for \(settingID).")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
            let events = await background.steps()
            let stored = try await repository.snapshot(fixture.scope)
            XCTAssertTrue(events.isEmpty)
            XCTAssertEqual(stored, fixture.base)
        }
    }

    func testM14RestartFailureKeepsSavedRevisionDistinctFromUnverifiedActiveRevision() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let scope = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(1)))
        let generations = ContextGenerations()
        let descriptors = try M14Settings.configurationDescriptors()
        let schema = try SettingSchema(descriptors: descriptors)
        let descriptor = try XCTUnwrap(descriptors.first { $0.id.rawValue == "SET-022" })
        let settingID = descriptor.id
        let baseID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: 10)
        )
        let base = try ConfigSnapshot(id: baseID, scope: scope, settings: [
            ConfigurationSetting(
                identity: SettingIdentity(id: settingID, scope: scope),
                value: SettingValue(boolean: true),
                businessOwner: .background
            )
        ])
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(2)),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        let change = SettingChange.set(
            SettingValue(boolean: false),
            for: SettingIdentity(id: settingID, scope: scope)
        )
        let draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [change]
        )
        let validation = try draft.validate(
            against: base,
            definitions: Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0.definition) }),
            expectedRevision: base.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
        XCTAssertEqual(validation.effects, [.restartOwnerService])
        XCTAssertEqual(validation.transitions, [.none])

        let planID = Self.uuid(3)
        let plan = try ChangePlan(id: planID, validation: validation)
        let authorizedPlan = try authorize(plan, generations: generations, now: now)
        let savedID = try XCTUnwrap(validation.proposedSnapshotID)
        let saved = try ConfigSnapshot(
            id: savedID,
            scope: scope,
            settings: [ConfigurationSetting(
                identity: SettingIdentity(id: settingID, scope: scope),
                value: SettingValue(boolean: false),
                businessOwner: .background
            )]
        )
        let repository = M14WorkflowConfigurationRepository(initial: base, saved: saved, plan: authorizedPlan)
        let owner = M14RestartFailureOwner()
        let service = try ConfigurationService(
            repository: repository,
            schema: schema,
            ownerPorts: [.init(owner: .background, port: owner)],
            clock: M14WorkflowClock(date: now)
        )

        let result = try await service.apply(authorizedPlan)

        XCTAssertEqual(result.savedSnapshot, saved)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertNil(result.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.savedSnapshotID, saved.id)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)
        XCTAssertEqual(result.ownerOutcomes.first?.lastCompletedStep, .drain)
        XCTAssertEqual(result.ownerOutcomes.first?.failure?.effectCertainty, .unknown)
        let persisted = try await repository.snapshot(scope)
        let ownerSteps = await owner.steps()
        XCTAssertEqual(persisted, saved)
        XCTAssertEqual(ownerSteps, [.drain, .restart])
    }

    private func authorize(
        _ plan: ChangePlan,
        generations: ContextGenerations,
        now: Date
    ) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let monotonicNow = MonotonicInstant(uptimeNanoseconds: 10_000)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: Self.uuid(4)),
            operationID: plan.validation.context.operationID,
            attemptID: attempt,
            generations: generations,
            deadline: MonotonicDeadline(instant: try monotonicNow.advanced(byNanoseconds: 10_000_000_000)),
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
            at: monotonicNow,
            expiresAt: now.addingTimeInterval(60)
        )
        return try plan.authorizing(authorization, at: now)
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private struct M14SuccessWorkflowFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: SettingScope
    let generations = ContextGenerations()
    let schema: SettingSchema
    let base: ConfigSnapshot
    let saved: ConfigSnapshot
    let plan: ChangePlan

    init(settingID rawID: String) throws {
        scope = try SettingScope(installationID: InstallationID(rawValue: Self.uuid(20)))
        let descriptors = try M14Settings.configurationDescriptors()
        schema = try SettingSchema(descriptors: descriptors)
        let descriptor = try XCTUnwrap(descriptors.first { $0.id.rawValue == rawID })
        let identity = SettingIdentity(id: descriptor.id, scope: scope)
        let baseID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: 10)
        )
        base = try ConfigSnapshot(id: baseID, scope: scope, settings: [
            ConfigurationSetting(identity: identity, value: SettingValue(boolean: true), businessOwner: .background)
        ])
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(21)),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(300)),
            interactionPolicy: .foreground
        )
        let draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [.set(SettingValue(boolean: false), for: identity)]
        )
        let validation = try draft.validate(
            against: base,
            definitions: Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0.definition) }),
            expectedRevision: base.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
        guard validation.isValid, let savedID = validation.proposedSnapshotID else {
            throw M14WorkflowFailure.unavailable
        }
        saved = try ConfigSnapshot(id: savedID, scope: scope, settings: [
            ConfigurationSetting(identity: identity, value: SettingValue(boolean: false), businessOwner: .background)
        ])
        plan = try ChangePlan(id: Self.uuid(22), validation: validation)
    }

    func activeObservation() throws -> ConfigurationObservation {
        try ConfigurationObservation(
            scope: scope,
            snapshotID: saved.id,
            sequence: EventSequence(rawValue: 1),
            phase: .active,
            activeRevision: saved.revision,
            effectCertainty: .confirmed
        )
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private actor M14WorkflowConfigurationRepository: ConfigurationPort {
    private var current: ConfigSnapshot
    private let saved: ConfigSnapshot
    private let plan: ChangePlan
    private let rejectCommit: Bool

    init(initial: ConfigSnapshot, saved: ConfigSnapshot, plan: ChangePlan, rejectCommit: Bool = false) {
        current = initial
        self.saved = saved
        self.plan = plan
        self.rejectCommit = rejectCommit
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard current.scope == scope else { throw M14WorkflowFailure.stale }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard draft.baseSnapshotID.revision.rawValue == expectedRevision else {
            throw M14WorkflowFailure.stale
        }
        return plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        if rejectCommit {
            throw Failure(classification: FailureClassification(
                domain: .configuration,
                code: .staleGeneration,
                phase: .committing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ))
        }
        guard plan.proposedSnapshotID == saved.id else { throw M14WorkflowFailure.stale }
        current = saved
        return saved
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw M14WorkflowFailure.unavailable
    }
}

private actor M14RecordingOwner: ConfigurationOwnerTransitionPort {
    private var recordedSteps: [M14WorkflowStep] = []
    private var recordedRequest: ConfigurationOwnerChangeRequest?
    private let observation: ConfigurationObservation

    init(observation: ConfigurationObservation) {
        self.observation = observation
    }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        record(.drain, request)
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        record(.apply, request)
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        record(.restart, request)
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        record(.reprobe, request)
        return observation
    }

    func steps() -> [M14WorkflowStep] { recordedSteps }
    func lastRequest() -> ConfigurationOwnerChangeRequest? { recordedRequest }

    private func record(_ step: M14WorkflowStep, _ request: ConfigurationOwnerChangeRequest) {
        recordedSteps.append(step)
        recordedRequest = request
    }
}

private actor M14RestartFailureOwner: ConfigurationOwnerTransitionPort {
    private var recorded: [M14WorkflowStep] = []

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        recorded.append(.drain)
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        recorded.append(.apply)
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        recorded.append(.restart)
        throw Failure(classification: FailureClassification(
            domain: .configuration,
            code: .backendFailure,
            phase: .unknown,
            retry: .afterReconciliation,
            effectCertainty: .unknown,
            recoveryAction: .reconcileEffect
        ))
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        recorded.append(.reprobe)
        throw M14WorkflowFailure.unavailable
    }

    func steps() -> [M14WorkflowStep] { recorded }
}

private enum M14WorkflowStep: Equatable {
    case drain
    case apply
    case restart
    case reprobe
}

private enum M14WorkflowFailure: Error {
    case stale
    case unavailable
}

private struct M14WorkflowClock: ConfigurationWorkflowClock {
    let date: Date
    func now() -> Date { date }
}
