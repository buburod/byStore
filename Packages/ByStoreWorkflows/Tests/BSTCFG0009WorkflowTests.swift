import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTCFG0009WorkflowTests: XCTestCase {
    func testM10OwnerChangeDrainsBeforeApplyAndDoesNotClaimRestartOrActivation() async throws {
        let fixture = try M10WorkflowFixture()
        let repository = M10WorkflowRepository(base: fixture.base, saved: fixture.saved, plan: fixture.plan)
        let owner = M10RecordingOwner()
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .deviceConnectivity, port: owner)],
            clock: M10WorkflowClock(date: fixture.now)
        )

        let result = try await service.apply(fixture.plan)
        XCTAssertEqual(result.savedSnapshot, fixture.saved)
        XCTAssertEqual(result.status, .effectsPending)
        XCTAssertNil(result.activeRevision, "An owner acknowledgement does not prove current device readiness.")
        XCTAssertEqual(result.ownerOutcomes.first?.lastCompletedStep, .apply)
        XCTAssertNil(result.ownerOutcomes.first?.activeRevision)

        let steps = await owner.steps()
        let recordedRequest = await owner.lastRequest()
        let request = try XCTUnwrap(recordedRequest)
        XCTAssertEqual(steps, [.drain, .apply])
        XCTAssertEqual(request.owner, .deviceConnectivity)
        XCTAssertEqual(request.scope, fixture.scope)
        XCTAssertEqual(request.baseSnapshotID, fixture.base.id)
        XCTAssertEqual(request.targetSnapshotID, fixture.saved.id)
        XCTAssertEqual(request.effects, [.ownerManaged])
        XCTAssertEqual(request.transitions, [.drain])
        XCTAssertEqual(request.changes, fixture.plan.validation.changes)
    }

    func testStaleCommitAndDrainFailureNeverDispatchApplyOrInventReprobe() async throws {
        let fixture = try M10WorkflowFixture()
        let staleRepository = M10WorkflowRepository(
            base: fixture.base,
            saved: fixture.saved,
            plan: fixture.plan,
            rejectedCommitCode: .staleGeneration
        )
        let staleOwner = M10RecordingOwner()
        let staleService = try ConfigurationService(
            repository: staleRepository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .deviceConnectivity, port: staleOwner)],
            clock: M10WorkflowClock(date: fixture.now)
        )
        do {
            _ = try await staleService.apply(fixture.plan)
            XCTFail("A stale M10 plan must be rejected before owner effects.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        let staleSteps = await staleOwner.steps()
        XCTAssertTrue(staleSteps.isEmpty)

        let drainRepository = M10WorkflowRepository(base: fixture.base, saved: fixture.saved, plan: fixture.plan)
        let drainOwner = M10RecordingOwner(failingAt: .drain)
        let drainService = try ConfigurationService(
            repository: drainRepository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .deviceConnectivity, port: drainOwner)],
            clock: M10WorkflowClock(date: fixture.now)
        )
        let result = try await drainService.apply(fixture.plan)
        XCTAssertEqual(result.savedSnapshot, fixture.saved)
        XCTAssertNil(result.activeRevision)
        XCTAssertNotEqual(result.status, .active)
        let drainSteps = await drainOwner.steps()
        XCTAssertEqual(drainSteps, [.drain])
    }

    func testSchemaRejectedCommitNeverDispatchesOwnerEffects() async throws {
        let fixture = try M10WorkflowFixture()
        let repository = M10WorkflowRepository(
            base: fixture.base,
            saved: fixture.saved,
            plan: fixture.plan,
            rejectedCommitCode: .invalidInput
        )
        let owner = M10RecordingOwner()
        let service = try ConfigurationService(
            repository: repository,
            schema: fixture.schema,
            ownerPorts: [.init(owner: .deviceConnectivity, port: owner)],
            clock: M10WorkflowClock(date: fixture.now)
        )

        do {
            _ = try await service.apply(fixture.plan)
            XCTFail("An M02 validation rejection must stop before dispatching any owner effect.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
        }

        let steps = await owner.steps()
        XCTAssertTrue(steps.isEmpty)
    }
}

private struct M10WorkflowFixture {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let scope: SettingScope
    let generations: ContextGenerations
    let schema: SettingSchema
    let base: ConfigSnapshot
    let saved: ConfigSnapshot
    let plan: ChangePlan

    init() throws {
        scope = try SettingScope(
            installationID: InstallationID(rawValue: Self.uuid(1)),
            deviceID: DeviceID(rawValue: Self.uuid(2))
        )
        generations = ContextGenerations(device: DeviceGeneration(rawValue: 3))
        schema = try M10Settings.configurationSchema()
        let descriptor = try XCTUnwrap(schema.registry.descriptor(for: try SettingID("SET-024")))
        let identity = SettingIdentity(id: descriptor.id, scope: scope)
        let baseID = ConfigSnapshotID(
            scope: scope.identity,
            schemaVersion: SettingSchema.v1Version,
            revision: ConfigurationRevision(rawValue: 8)
        )
        base = try ConfigSnapshot(id: baseID, scope: scope, settings: [
            ConfigurationSetting(identity: identity, value: SettingValue(boolean: false), businessOwner: .deviceConnectivity)
        ])
        let context = try FrozenContext(
            operationID: OperationID(rawValue: Self.uuid(3)),
            scope: scope.identity,
            configurationRevision: base.revision,
            generations: generations,
            deadline: OperationDeadline(instant: now.addingTimeInterval(180)),
            interactionPolicy: .foreground
        )
        let draft = try ConfigDraft(
            scope: scope,
            baseSnapshotID: base.id,
            context: context,
            changes: [.set(SettingValue(boolean: true), for: identity)]
        )
        let validation = try draft.validate(
            against: base,
            definitions: Dictionary(uniqueKeysWithValues: schema.registry.descriptors.map { ($0.id, $0.definition) }),
            expectedRevision: base.revision.rawValue,
            currentGenerations: generations,
            at: now
        )
        guard validation.isValid, let savedID = validation.proposedSnapshotID else {
            throw M10WorkflowFixtureFailure.invalid
        }
        XCTAssertEqual(validation.effects, [.ownerManaged])
        XCTAssertEqual(validation.transitions, [.drain])
        saved = try ConfigSnapshot(id: savedID, scope: scope, settings: [
            ConfigurationSetting(identity: identity, value: SettingValue(boolean: true), businessOwner: .deviceConnectivity)
        ])
        let unsigned = try ChangePlan(id: Self.uuid(4), validation: validation)
        plan = try Self.authorize(unsigned, generations: generations, now: now)
    }

    private static func authorize(
        _ plan: ChangePlan,
        generations: ContextGenerations,
        now: Date
    ) throws -> ChangePlan {
        let attempt = AttemptID(rawValue: plan.id)
        let monotonicNow = MonotonicInstant(uptimeNanoseconds: 10_000)
        let request = try DecisionRequest(
            id: DecisionID(rawValue: uuid(5)),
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

private actor M10WorkflowRepository: ConfigurationPort {
    private var current: ConfigSnapshot
    private let saved: ConfigSnapshot
    private let plan: ChangePlan
    private let rejectedCommitCode: FailureCode?

    init(
        base: ConfigSnapshot,
        saved: ConfigSnapshot,
        plan: ChangePlan,
        rejectedCommitCode: FailureCode? = nil
    ) {
        current = base
        self.saved = saved
        self.plan = plan
        self.rejectedCommitCode = rejectedCommitCode
    }

    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        guard current.scope == scope else { throw M10WorkflowFixtureFailure.invalid }
        return current
    }

    func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard draft.baseSnapshotID.revision.rawValue == expectedRevision else {
            throw M10WorkflowFixtureFailure.invalid
        }
        return plan
    }

    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        if let rejectedCommitCode {
            throw Failure(classification: FailureClassification(
                domain: .configuration,
                code: rejectedCommitCode,
                phase: .committing,
                retry: .newAttempt,
                effectCertainty: .unavailable,
                recoveryAction: .repairConfiguration
            ))
        }
        guard plan.proposedSnapshotID == saved.id else { throw M10WorkflowFixtureFailure.invalid }
        current = saved
        return saved
    }

    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        throw M10WorkflowFixtureFailure.invalid
    }
}

private actor M10RecordingOwner: ConfigurationOwnerTransitionPort {
    enum Step: Equatable { case drain, apply, restart, reprobe }

    private var recorded: [Step] = []
    private var request: ConfigurationOwnerChangeRequest?
    private let failingAt: Step?

    init(failingAt: Step? = nil) { self.failingAt = failingAt }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {
        try record(.drain, request)
    }

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        try record(.apply, request)
    }

    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {
        try record(.restart, request)
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        try record(.reprobe, request)
        throw M10WorkflowFixtureFailure.unexpectedObservation
    }

    func steps() -> [Step] { recorded }
    func lastRequest() -> ConfigurationOwnerChangeRequest? { request }

    private func record(_ step: Step, _ request: ConfigurationOwnerChangeRequest) throws {
        recorded.append(step)
        self.request = request
        if failingAt == step { throw M10WorkflowFixtureFailure.ownerFailure }
    }
}

private struct M10WorkflowClock: ConfigurationWorkflowClock {
    let date: Date
    func now() -> Date { date }
}

private enum M10WorkflowFixtureFailure: Error {
    case invalid
    case ownerFailure
    case unexpectedObservation
}
