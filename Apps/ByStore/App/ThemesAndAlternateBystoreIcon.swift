import ByStoreDomain
import ByStoreWorkflows
import Combine
import Foundation

struct AppearanceTheme: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let snapshotID: ConfigSnapshotID
    let tint: M01ThemeHex?

    var description: String { "AppearanceTheme(<redacted>)" }
    var debugDescription: String { description }
}

/// M01's in-memory projection. The M02 reader and apply/reprobe are its only input paths.
@MainActor
final class AppearanceThemeProjection: ObservableObject {
    @Published private(set) var current: AppearanceTheme?

    @discardableResult
    func observe(_ snapshot: ConfigSnapshot, in scope: SettingScope) throws -> AppearanceTheme {
        guard !Task.isCancelled else { throw appearanceFailure(.cancelled) }
        guard scope.kind == .global, snapshot.scope == scope, snapshot.id.scope == scope.identity,
              snapshot.schemaVersion == M01Settings.configurationSchemaVersion else {
            throw appearanceFailure(.staleGeneration)
        }
        let tint: M01ThemeHex?
        if let entry = snapshot.setting(try SettingID("SET-100")) {
            guard entry.identity.scope == scope, entry.businessOwner == .application,
                  let hex = entry.value.stringValue else {
                throw appearanceFailure(.integrityFailure)
            }
            tint = try M01ThemeHex(hex)
            guard tint?.value == hex else { throw appearanceFailure(.integrityFailure) }
        } else {
            tint = nil
        }
        let value = AppearanceTheme(snapshotID: snapshot.id, tint: tint)
        if let current {
            guard current.snapshotID.scope == snapshot.id.scope else { throw appearanceFailure(.staleGeneration) }
            if current.snapshotID.revision.rawValue > snapshot.revision.rawValue { return current }
            if current.snapshotID.revision == snapshot.revision {
                guard current == value else { throw appearanceFailure(.integrityFailure) }
                return current
            }
        }
        current = value
        return value
    }
}

/// The application owner handles only the live SET-100 effect and exact projection readback.
struct AppearanceThemeOwner: ConfigurationOwnerTransitionPort {
    let scope: SettingScope
    let repository: any ConfigurationPort
    let projection: AppearanceThemeProjection

    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {
        try validate(request)
        let saved = try await repository.snapshot(scope)
        guard saved.id == request.targetSnapshotID else { throw appearanceFailure(.staleGeneration) }
        try Task.checkCancellation()
        try await projection.observe(saved, in: scope)
    }

    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
        try validate(request)
        guard let current = await projection.current, current.snapshotID == request.targetSnapshotID else {
            throw appearanceFailure(.staleGeneration)
        }
        return try ConfigurationObservation(scope: scope, snapshotID: current.snapshotID,
            sequence: EventSequence(rawValue: current.snapshotID.revision.rawValue), phase: .active,
            activeRevision: current.snapshotID.revision, effectCertainty: .confirmed)
    }

    func drain(_ request: ConfigurationOwnerChangeRequest) async throws { throw appearanceFailure(.unavailable) }
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws { throw appearanceFailure(.unavailable) }

    private func validate(_ request: ConfigurationOwnerChangeRequest) throws {
        try Task.checkCancellation()
        guard request.scope == scope, scope.kind == .global, request.owner == .application,
              request.context.generations == ContextGenerations(),
              request.changes.map(\.identity.id.rawValue) == ["SET-100"],
              request.effects == [.applyLive], request.transitions == [.reprobe] else {
            throw appearanceFailure(.invalidInput)
        }
    }
}

typealias AppearanceThemeDecision = @MainActor @Sendable (DecisionRequest) async throws -> DecisionAnswer

/// Prepares only SET-100 candidates and sends the exact authorized plan to the existing M02 service.
struct AppearanceThemeConfiguration: Sendable {
    let scope: SettingScope
    let projection: AppearanceThemeProjection
    private let configuration: ConfigurationService
    private let clock: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock

    init(scope: SettingScope, repository: any ConfigurationPort, schema: SettingSchema,
         projection: AppearanceThemeProjection, clock: any MonotonicClock,
         wallClock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()) throws {
        guard scope.kind == .global else { throw appearanceFailure(.invalidInput) }
        self.scope = scope
        self.projection = projection
        self.clock = clock
        self.wallClock = wallClock
        let owner = AppearanceThemeOwner(scope: scope, repository: repository, projection: projection)
        configuration = try ConfigurationService(repository: repository, schema: schema,
            ownerPorts: [ConfigurationOwnerPortRegistration(owner: .application, port: owner)], clock: wallClock)
    }

    func watch() async throws {
        let snapshots = try await configuration.observeSnapshots(scope)
        for try await snapshot in snapshots {
            try Task.checkCancellation()
            try await projection.observe(snapshot, in: scope)
        }
    }

    func reload() async throws -> AppearanceTheme {
        let snapshot = try await configuration.snapshot(scope)
        try Task.checkCancellation()
        return try await projection.observe(snapshot, in: scope)
    }

    @MainActor
    func save(
        _ tint: M01ThemeHex?, expected: ConfigSnapshotID,
        isCurrent: @MainActor () -> Bool, decide: AppearanceThemeDecision
    ) async throws -> ConfigurationPlanApplyResult {
        try check(isCurrent: isCurrent)
        guard expected.scope == scope.identity, expected.schemaVersion == M01Settings.configurationSchemaVersion else {
            throw appearanceFailure(.staleGeneration)
        }
        let limit = try MonotonicDeadline.after(nanoseconds: 45_000_000_000, using: clock)
        let expiresAt = wallClock.now().addingTimeInterval(45)
        let context = try FrozenContext(operationID: OperationID(UUID()), scope: scope.identity,
            configurationRevision: expected.revision, generations: ContextGenerations(),
            deadline: OperationDeadline(instant: expiresAt), interactionPolicy: .foreground)
        let identity = SettingIdentity(id: try SettingID("SET-100"), scope: scope)
        let change = try tint.map { try SettingChange.set(SettingValue(string: $0.value), for: identity) } ?? .reset(identity)
        let draft = try ConfigDraft(scope: scope, baseSnapshotID: expected, context: context, changes: [change])
        let plan = try await configuration.preview(draft, expectedRevision: expected.revision.rawValue)
        try check(isCurrent: isCurrent, deadline: limit, context: context)
        guard plan.scope == scope, plan.baseSnapshotID == expected, plan.validation.context == context,
              plan.validation.changes == [change], plan.requiresExplicitAuthorization else {
            throw appearanceFailure(.integrityFailure, operation: context.operationID)
        }
        let request = try DecisionRequest(id: DecisionID(UUID()), operationID: context.operationID,
            attemptID: AttemptID(plan.id), generations: context.generations, deadline: limit,
            choices: [.approve, .reject])
        let answer = try await decide(request)
        try check(isCurrent: isCurrent, deadline: limit, context: context)
        if answer.choice == .reject {
            let binding = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                                   generations: request.generations)
            guard (try? request.validate(answer, in: binding, at: clock.now())) == .reject else {
                throw appearanceFailure(.staleGeneration, operation: request.operationID)
            }
            throw appearanceFailure(.userRejected, operation: request.operationID)
        }
        let binding = DecisionValidationContext(operationID: request.operationID, attemptID: request.attemptID,
                                               generations: request.generations)
        let authorization = try ConfigurationChangeAuthorization(plan: plan, request: request, answer: answer,
            validationContext: binding, at: clock.now(), expiresAt: expiresAt)
        let authorized = try plan.authorizing(authorization, at: wallClock.now())
        let result = try await configuration.apply(authorized)
        guard result.savedSnapshot.scope == scope, result.savedSnapshot.id == authorized.proposedSnapshotID else {
            throw appearanceFailure(.unknownOutcome, operation: context.operationID, phase: .committing, certainty: .unknown)
        }
        // Even a no-op transaction can advance the saved revision. Re-read M02 without
        // retrying the original write.
        if !Task.isCancelled, result.status == .active || result.status == .saved {
            _ = try? await reload()
        }
        return result
    }

    @MainActor
    private func check(isCurrent: @MainActor () -> Bool, deadline: MonotonicDeadline? = nil,
                       context: FrozenContext? = nil) throws {
        let operation = context?.operationID
        guard !Task.isCancelled else { throw appearanceFailure(.cancelled, operation: operation) }
        guard isCurrent() else { throw appearanceFailure(.staleGeneration, operation: operation) }
        if deadline?.isExpired(at: clock.now()) == true || context?.isExpired(at: wallClock.now()) == true {
            throw appearanceFailure(.deadlineExceeded, operation: operation)
        }
    }
}

private func appearanceFailure(
    _ code: FailureCode, operation: OperationID? = nil, phase: FailurePhase = .validating,
    certainty: EffectCertainty = .unavailable
) -> Failure {
    let reconcile = certainty == .unknown || certainty == .partial
    return Failure(classification: FailureClassification(domain: code == .cancelled ? .cancellation : .configuration,
        code: code, phase: phase, retry: reconcile ? .afterReconciliation : .userAction,
        effectCertainty: certainty, recoveryAction: reconcile ? .reconcileEffect : .none), operationID: operation)
}
