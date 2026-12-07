import Foundation
import ByStoreDomain

/// The owner-facing phases are ordered by M02. An owner adapter must keep its service/backend
/// alive until `drain` has completed and must use `idempotencyKey` to reconcile retries.
public enum ConfigurationOwnerTransitionStep: String, CaseIterable, Hashable, Sendable {
    case drain
    case apply
    case restart
    case reprobe
}

/// Associates an adapter with the module whose configuration it owns. Registration is immutable
/// for a service instance and duplicate owners are rejected at construction.
public struct ConfigurationOwnerPortRegistration: Sendable {
    public let owner: ConfigurationModule
    public let port: any ConfigurationOwnerTransitionPort

    public init(owner: ConfigurationModule, port: any ConfigurationOwnerTransitionPort) {
        self.owner = owner
        self.port = port
    }
}

/// Clock for enforcing the deadline already frozen into the configuration plan.
public protocol ConfigurationWorkflowClock: Sendable {
    func now() -> Date
}

public struct SystemConfigurationWorkflowClock: ConfigurationWorkflowClock {
    public init() {}
    public func now() -> Date { Date() }
}

public enum ConfigurationOwnerApplyStatus: String, CaseIterable, Hashable, Sendable {
    case notRequired
    case effectsPending
    case active
    case partiallyApplied
    case unknown
}

public struct ConfigurationOwnerApplyOutcome: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let owner: ConfigurationModule
    public let status: ConfigurationOwnerApplyStatus
    public let savedSnapshotID: ConfigSnapshotID
    public let activeRevision: ConfigurationRevision?
    public let lastCompletedStep: ConfigurationOwnerTransitionStep?
    public let observation: ConfigurationObservation?
    public let failure: Failure?

    fileprivate init(
        owner: ConfigurationModule,
        status: ConfigurationOwnerApplyStatus,
        savedSnapshotID: ConfigSnapshotID,
        activeRevision: ConfigurationRevision? = nil,
        lastCompletedStep: ConfigurationOwnerTransitionStep? = nil,
        observation: ConfigurationObservation? = nil,
        failure: Failure? = nil
    ) {
        self.owner = owner
        self.status = status
        self.savedSnapshotID = savedSnapshotID
        self.activeRevision = activeRevision
        self.lastCompletedStep = lastCompletedStep
        self.observation = observation
        self.failure = failure
    }

    public var description: String { "ConfigurationOwnerApplyOutcome(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ConfigurationPlanApplyStatus: String, CaseIterable, Hashable, Sendable {
    /// The durable revision was saved; no immediate owner transition was required.
    case saved
    /// The durable revision was saved, but one or more transitions remain unverified or pending.
    case effectsPending
    /// Every owner requiring an immediate transition independently reported the target revision active.
    case active
    case partiallyApplied
    case unknown
}

/// Separates a durable saved revision from independently observed owner activation.
public struct ConfigurationPlanApplyResult: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let savedSnapshot: ConfigSnapshot
    public let status: ConfigurationPlanApplyStatus
    public let ownerOutcomes: [ConfigurationOwnerApplyOutcome]
    public let failure: Failure?

    public var activeRevision: ConfigurationRevision? {
        guard status == .active, !ownerOutcomes.isEmpty,
              ownerOutcomes.allSatisfy({ $0.status == .notRequired || $0.status == .active }) else {
            return nil
        }
        return savedSnapshot.revision
    }

    fileprivate init(
        savedSnapshot: ConfigSnapshot,
        status: ConfigurationPlanApplyStatus,
        ownerOutcomes: [ConfigurationOwnerApplyOutcome],
        failure: Failure? = nil
    ) {
        self.savedSnapshot = savedSnapshot
        self.status = status
        self.ownerOutcomes = ownerOutcomes.sorted { $0.owner.rawValue < $1.owner.rawValue }
        self.failure = failure
    }

    public var description: String { "ConfigurationPlanApplyResult(<redacted>)" }
    public var debugDescription: String { description }
}

private struct PreparedConfigurationOwner {
    let request: ConfigurationOwnerChangeRequest
    let port: any ConfigurationOwnerTransitionPort
    let needsDrain: Bool
    let needsApply: Bool
    let needsRestart: Bool
    let needsReprobe: Bool

    var needsTransition: Bool { needsDrain || needsApply || needsRestart || needsReprobe }
}

private struct MutableOwnerOutcome {
    var status: ConfigurationOwnerApplyStatus
    var activeRevision: ConfigurationRevision?
    var lastCompletedStep: ConfigurationOwnerTransitionStep?
    var observation: ConfigurationObservation?
    var failure: Failure?
    var mutationWasDispatched = false

    func freeze(owner: ConfigurationModule, savedSnapshotID: ConfigSnapshotID) -> ConfigurationOwnerApplyOutcome {
        ConfigurationOwnerApplyOutcome(
            owner: owner,
            status: status,
            savedSnapshotID: savedSnapshotID,
            activeRevision: activeRevision,
            lastCompletedStep: lastCompletedStep,
            observation: observation,
            failure: failure
        )
    }
}

/// M02 orchestration around the save-only ConfigurationPort. `commit` retains the port's
/// documented persistence-only semantics. `apply` is the distinct save-then-owner-transition path.
public actor ConfigurationService: ConfigurationPort {
    private let repository: any ConfigurationPort
    private let schema: SettingSchema
    private let ownerPorts: [ConfigurationModule: any ConfigurationOwnerTransitionPort]
    private let clock: any ConfigurationWorkflowClock
    private var applyingScopes: Set<SettingScope> = []
    // M02 is one composed coordinator; a registered owner is exclusive across all scopes.
    private var applyingOwners: Set<ConfigurationModule> = []

    public init(
        repository: any ConfigurationPort,
        schema: SettingSchema,
        ownerPorts registrations: [ConfigurationOwnerPortRegistration],
        clock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()
    ) throws {
        var ports: [ConfigurationModule: any ConfigurationOwnerTransitionPort] = [:]
        for registration in registrations {
            guard ports[registration.owner] == nil else {
                throw Self.failure(
                    .invalidInput,
                    phase: .validating,
                    certainty: .unavailable,
                    context: nil
                )
            }
            ports[registration.owner] = registration.port
        }
        self.repository = repository
        self.schema = schema
        ownerPorts = ports
        self.clock = clock
    }

    public func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot {
        try await repository.snapshot(scope)
    }

    public func observeSnapshots(_ scope: SettingScope) async throws -> AsyncThrowingStream<ConfigSnapshot, Error> {
        try await repository.observeSnapshots(scope)
    }

    public func preview(_ draft: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan {
        guard !Task.isCancelled else {
            throw Self.failure(.cancelled, phase: .validating, certainty: .unavailable, context: draft.context)
        }
        guard !draft.context.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, phase: .validating, certainty: .unavailable, context: draft.context)
        }
        let plan: ChangePlan
        do {
            plan = try await repository.preview(draft, expectedRevision: expectedRevision)
        } catch {
            throw Self.normalized(error, phase: .validating, certainty: .unavailable, context: draft.context)
        }
        guard !Task.isCancelled else {
            throw Self.failure(.cancelled, phase: .validating, certainty: .unavailable, context: draft.context)
        }
        guard !draft.context.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, phase: .validating, certainty: .unavailable, context: draft.context)
        }
        return plan
    }

    /// This remains persistence-only by CON-M02. Call `apply(_:)` when owner effects are required.
    public func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot {
        guard !applyingScopes.contains(plan.scope) else {
            throw Self.failure(.staleGeneration, phase: .committing, certainty: .unavailable, context: plan.validation.context)
        }
        return try await repository.commit(plan)
    }

    public func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan {
        try await repository.importCandidate(file, scope: scope)
    }

    /// Persists first using the repository's CAS, then coordinates owner transitions in stable
    /// module order. A post-commit failure is returned with the saved snapshot so callers never
    /// confuse an inactive service with a rolled-back configuration revision.
    public func apply(_ plan: ChangePlan) async throws -> ConfigurationPlanApplyResult {
        guard !applyingScopes.contains(plan.scope) else {
            throw Self.failure(.staleGeneration, phase: .validating, certainty: .unavailable, context: plan.validation.context)
        }
        let prepared = try prepare(plan)
        let transitionOwners = Set(prepared.filter(\.needsTransition).map(\.request.owner))
        guard transitionOwners.isDisjoint(with: applyingOwners) else {
            throw Self.failure(.staleGeneration, phase: .validating, certainty: .unavailable, context: plan.validation.context)
        }
        applyingScopes.insert(plan.scope)
        applyingOwners.formUnion(transitionOwners)
        defer {
            applyingScopes.remove(plan.scope)
            applyingOwners.subtract(transitionOwners)
        }

        try checkBeforeCommit(plan.validation.context)
        let saved: ConfigSnapshot
        do {
            saved = try await repository.commit(plan)
        } catch {
            throw Self.normalized(
                error,
                phase: .committing,
                certainty: .unavailable,
                context: plan.validation.context
            )
        }

        var outcomes = Dictionary(uniqueKeysWithValues: prepared.map {
            ($0.request.owner, MutableOwnerOutcome(
                status: $0.needsTransition ? .effectsPending : .notRequired,
                activeRevision: nil,
                lastCompletedStep: nil,
                observation: nil,
                failure: nil
            ))
        })

        guard saved.scope == plan.scope, saved.id == plan.proposedSnapshotID else {
            let failure = Self.failure(
                .invariantViolation,
                phase: .committing,
                certainty: .unknown,
                context: plan.validation.context
            )
            for owner in prepared where owner.needsTransition {
                outcomes[owner.request.owner]?.status = .unknown
                outcomes[owner.request.owner]?.failure = failure
            }
            return Self.result(saved: saved, prepared: prepared, outcomes: outcomes, failure: failure)
        }

        if let interruption = Self.interruption(context: plan.validation.context, clock: clock, certainty: .unavailable) {
            return Self.result(saved: saved, prepared: prepared, outcomes: outcomes, failure: interruption)
        }

        // Drain every affected owner before applying or restarting any owner. Each port retains
        // its native service and leases until its drain has completed.
        for owner in prepared where owner.needsDrain {
            if let interruption = Self.interruption(context: plan.validation.context, clock: clock, certainty: .unavailable) {
                return Self.result(saved: saved, prepared: prepared, outcomes: outcomes, failure: interruption)
            }
            do {
                try await owner.port.drain(owner.request)
                outcomes[owner.request.owner]?.lastCompletedStep = .drain
            } catch {
                let failure = Self.normalized(error, phase: .unknown, certainty: .unavailable, context: plan.validation.context)
                outcomes[owner.request.owner]?.failure = failure
                return Self.result(saved: saved, prepared: prepared, outcomes: outcomes, failure: failure)
            }
            if let interruption = Self.interruption(context: plan.validation.context, clock: clock, certainty: .unavailable) {
                return Self.result(saved: saved, prepared: prepared, outcomes: outcomes, failure: interruption)
            }
        }

        for owner in prepared where owner.needsApply {
            if let interruption = Self.interruption(
                context: plan.validation.context,
                clock: clock,
                certainty: Self.certaintyAfterDispatch(outcomes)
            ) {
                return Self.markUnknownAfterDispatch(
                    interruption, saved: saved, prepared: prepared, outcomes: outcomes
                )
            }
            // The call may perform an external mutation before returning or throwing.
            outcomes[owner.request.owner]?.mutationWasDispatched = true
            do {
                try await owner.port.apply(owner.request)
                outcomes[owner.request.owner]?.lastCompletedStep = .apply
            } catch {
                let failure = Self.normalized(error, phase: .unknown, certainty: .unknown, context: plan.validation.context)
                outcomes[owner.request.owner]?.status = failure.effectCertainty == .partial ? .partiallyApplied : .unknown
                outcomes[owner.request.owner]?.failure = failure
                return Self.markUnknownAfterDispatch(failure, saved: saved, prepared: prepared, outcomes: outcomes)
            }
            if let interruption = Self.interruption(
                context: plan.validation.context,
                clock: clock,
                certainty: Self.certaintyAfterDispatch(outcomes)
            ) {
                return Self.markUnknownAfterDispatch(
                    interruption, saved: saved, prepared: prepared, outcomes: outcomes
                )
            }
        }

        for owner in prepared where owner.needsRestart {
            if let interruption = Self.interruption(
                context: plan.validation.context,
                clock: clock,
                certainty: Self.certaintyAfterDispatch(outcomes)
            ) {
                return Self.markUnknownAfterDispatch(
                    interruption, saved: saved, prepared: prepared, outcomes: outcomes
                )
            }
            // Restart may change owner state before returning or throwing.
            outcomes[owner.request.owner]?.mutationWasDispatched = true
            do {
                try await owner.port.restart(owner.request)
                outcomes[owner.request.owner]?.lastCompletedStep = .restart
            } catch {
                let failure = Self.normalized(error, phase: .unknown, certainty: .unknown, context: plan.validation.context)
                outcomes[owner.request.owner]?.status = failure.effectCertainty == .partial ? .partiallyApplied : .unknown
                outcomes[owner.request.owner]?.failure = failure
                return Self.markUnknownAfterDispatch(failure, saved: saved, prepared: prepared, outcomes: outcomes)
            }
            if let interruption = Self.interruption(
                context: plan.validation.context,
                clock: clock,
                certainty: Self.certaintyAfterDispatch(outcomes)
            ) {
                return Self.markUnknownAfterDispatch(
                    interruption, saved: saved, prepared: prepared, outcomes: outcomes
                )
            }
        }

        for owner in prepared where owner.needsReprobe {
            if let interruption = Self.interruption(context: plan.validation.context, clock: clock, certainty: .unknown) {
                return Self.markUnknownAfterDispatch(
                    interruption, saved: saved, prepared: prepared, outcomes: outcomes
                )
            }
            do {
                let observation = try await owner.port.reprobe(owner.request)
                guard observation.scope == owner.request.scope,
                      observation.snapshotID == owner.request.targetSnapshotID else {
                    let failure = Self.failure(
                        .staleGeneration,
                        phase: .observing,
                        certainty: .unknown,
                        context: plan.validation.context
                    )
                    outcomes[owner.request.owner]?.status = .unknown
                    outcomes[owner.request.owner]?.failure = failure
                    return Self.markUnknownAfterDispatch(failure, saved: saved, prepared: prepared, outcomes: outcomes)
                }
                outcomes[owner.request.owner]?.observation = observation
                outcomes[owner.request.owner]?.activeRevision = observation.activeRevision
                outcomes[owner.request.owner]?.lastCompletedStep = .reprobe
                outcomes[owner.request.owner]?.status = Self.ownerStatus(for: observation)
                if outcomes[owner.request.owner]?.status == .active,
                   observation.activeRevision != saved.revision {
                    let failure = Self.failure(
                        .staleGeneration,
                        phase: .observing,
                        certainty: .unknown,
                        context: plan.validation.context
                    )
                    outcomes[owner.request.owner]?.status = .unknown
                    outcomes[owner.request.owner]?.failure = failure
                    return Self.markUnknownAfterDispatch(failure, saved: saved, prepared: prepared, outcomes: outcomes)
                }
            } catch {
                let failure = Self.normalized(error, phase: .observing, certainty: .unknown, context: plan.validation.context)
                outcomes[owner.request.owner]?.status = failure.effectCertainty == .partial ? .partiallyApplied : .unknown
                outcomes[owner.request.owner]?.failure = failure
                return Self.markUnknownAfterDispatch(failure, saved: saved, prepared: prepared, outcomes: outcomes)
            }
        }

        return Self.result(saved: saved, prepared: prepared, outcomes: outcomes)
    }

    private func prepare(_ plan: ChangePlan) throws -> [PreparedConfigurationOwner] {
        let validation = plan.validation
        guard validation.isValid,
              validation.scope == plan.scope,
              validation.baseSnapshotID == plan.baseSnapshotID,
              validation.proposedSnapshotID == plan.proposedSnapshotID,
              plan.proposedSnapshotID.schemaVersion == schema.version,
              validation.context.scope == plan.scope.identity,
              validation.context.configurationRevision == plan.baseSnapshotID.revision else {
            throw Self.failure(.invalidInput, phase: .validating, certainty: .unavailable, context: validation.context)
        }

        var changesByOwner: [ConfigurationModule: [SettingChange]] = [:]
        var effectsByOwner: [ConfigurationModule: Set<ConfigurationEffect>] = [:]
        var transitionsByOwner: [ConfigurationModule: Set<ConfigurationTransitionRequirement>] = [:]
        var owners: Set<ConfigurationModule> = []
        var effects: Set<ConfigurationEffect> = []
        var transitions: Set<ConfigurationTransitionRequirement> = []

        guard validation.changes.count <= ConfigDraft.maximumChanges else {
            throw Self.failure(.invalidInput, phase: .validating, certainty: .unavailable, context: validation.context)
        }
        let submittedIDs = Set(validation.changes.map(\.identity.id))
        guard validation.effectiveChangeIDs.isSubset(of: submittedIDs) else {
            throw Self.failure(.invariantViolation, phase: .validating, certainty: .unavailable, context: validation.context)
        }
        for change in validation.changes {
            guard let descriptor = schema.registry.descriptor(for: change.identity.id),
                  descriptor.accepts(change.identity, action: change.action) == nil else {
                throw Self.failure(.invalidInput, phase: .validating, certainty: .unavailable, context: validation.context)
            }
            guard validation.effectiveChangeIDs.contains(change.identity.id) else { continue }
            let owner = descriptor.businessOwner
            owners.insert(owner)
            effects.insert(descriptor.definition.effect)
            transitions.insert(descriptor.definition.transition)
            changesByOwner[owner, default: []].append(change)
            effectsByOwner[owner, default: []].insert(descriptor.definition.effect)
            transitionsByOwner[owner, default: []].insert(descriptor.definition.transition)
        }
        if validation.providerRegistryCandidate != nil {
            guard plan.scope.kind == .global,
                  let diff = validation.providerRegistryDiff else {
                throw Self.failure(.invalidInput, phase: .validating, certainty: .unavailable, context: validation.context)
            }
            if !diff.entries.isEmpty {
                owners.insert(.anisette)
                effects.insert(.applyLive)
                transitions.insert(.none)
                effectsByOwner[.anisette, default: []].insert(.applyLive)
                transitionsByOwner[.anisette, default: []].insert(.none)
            }
        } else if validation.providerRegistryDiff != nil {
            throw Self.failure(.invariantViolation, phase: .validating, certainty: .unavailable, context: validation.context)
        }
        guard owners == validation.affectedOwners,
              effects == validation.effects,
              transitions == validation.transitions else {
            throw Self.failure(.invariantViolation, phase: .validating, certainty: .unavailable, context: validation.context)
        }

        return try owners.sorted { $0.rawValue < $1.rawValue }.map { owner in
            let ownerEffects = effectsByOwner[owner, default: []]
            let ownerTransitions = transitionsByOwner[owner, default: []]
            let transitionNeedsDrain = ownerTransitions.contains(.drain)
                || ownerTransitions.contains(.restart)
                || ownerTransitions.contains(.drainRestartReprobe)
            let transitionNeedsRestart = ownerTransitions.contains(.restart)
                || ownerTransitions.contains(.drainRestartReprobe)
            let transitionNeedsReprobe = ownerTransitions.contains(.reprobe)
                || ownerTransitions.contains(.drainRestartReprobe)
            let needsDrain = transitionNeedsDrain
                || ownerEffects.contains(.drainOwnerWork)
                || ownerEffects.contains(.restartOwnerService)
            let needsApply = ownerEffects.contains(.applyLive)
                || ownerEffects.contains(.invalidateGeneration)
                || ownerEffects.contains(.ownerManaged)
            let needsRestart = transitionNeedsRestart || ownerEffects.contains(.restartOwnerService)
            let needsReprobe = transitionNeedsReprobe || ownerEffects.contains(.reprobeReadiness)
            let needsTransition = needsDrain || needsApply || needsRestart || needsReprobe
            guard let port = ownerPorts[owner] else {
                guard !needsTransition else {
                    throw Self.failure(.unavailable, phase: .validating, certainty: .unavailable, context: validation.context)
                }
                // No adapter is needed for `.none` and `.nextOperation`; no owner call is emitted.
                let inertPort = NoOpConfigurationOwnerPort()
                let request = try ConfigurationOwnerChangeRequest(
                    idempotencyKey: plan.id,
                    owner: owner,
                    scope: plan.scope,
                    baseSnapshotID: plan.baseSnapshotID,
                    targetSnapshotID: plan.proposedSnapshotID,
                    context: plan.validation.context,
                    changes: changesByOwner[owner, default: []],
                    providerRegistryCandidate: owner == .anisette && validation.providerRegistryDiff?.entries.isEmpty == false
                        ? validation.providerRegistryCandidate : nil,
                    providerRegistryDiff: owner == .anisette && validation.providerRegistryDiff?.entries.isEmpty == false
                        ? validation.providerRegistryDiff : nil,
                    effects: ownerEffects,
                    transitions: ownerTransitions
                )
                return PreparedConfigurationOwner(
                    request: request,
                    port: inertPort,
                    needsDrain: false,
                    needsApply: false,
                    needsRestart: false,
                    needsReprobe: false
                )
            }
            let request = try ConfigurationOwnerChangeRequest(
                idempotencyKey: plan.id,
                owner: owner,
                scope: plan.scope,
                baseSnapshotID: plan.baseSnapshotID,
                targetSnapshotID: plan.proposedSnapshotID,
                context: plan.validation.context,
                changes: changesByOwner[owner, default: []],
                providerRegistryCandidate: owner == .anisette && validation.providerRegistryDiff?.entries.isEmpty == false
                    ? validation.providerRegistryCandidate : nil,
                providerRegistryDiff: owner == .anisette && validation.providerRegistryDiff?.entries.isEmpty == false
                    ? validation.providerRegistryDiff : nil,
                effects: ownerEffects,
                transitions: ownerTransitions
            )
            return PreparedConfigurationOwner(
                request: request,
                port: port,
                needsDrain: needsDrain,
                needsApply: needsApply,
                needsRestart: needsRestart,
                needsReprobe: needsReprobe
            )
        }
    }

    private func checkBeforeCommit(_ context: FrozenContext) throws {
        if Task.isCancelled {
            throw Self.failure(.cancelled, phase: .validating, certainty: .unavailable, context: context)
        }
        guard !context.isExpired(at: clock.now()) else {
            throw Self.failure(.deadlineExceeded, phase: .validating, certainty: .unavailable, context: context)
        }
    }

    private static func interruption(
        context: FrozenContext,
        clock: any ConfigurationWorkflowClock,
        certainty: EffectCertainty
    ) -> Failure? {
        if Task.isCancelled {
            return failure(.cancelled, phase: .unknown, certainty: certainty, context: context)
        }
        if context.isExpired(at: clock.now()) {
            return failure(.deadlineExceeded, phase: .unknown, certainty: certainty, context: context)
        }
        return nil
    }

    private static func ownerStatus(for observation: ConfigurationObservation) -> ConfigurationOwnerApplyStatus {
        switch observation.phase {
        case .active: .active
        case .saved, .effectsPending: .effectsPending
        case .partiallyApplied: .partiallyApplied
        case .unknown: .unknown
        }
    }

    private static func certaintyAfterDispatch(
        _ outcomes: [ConfigurationModule: MutableOwnerOutcome]
    ) -> EffectCertainty {
        outcomes.values.contains(where: \.mutationWasDispatched) ? .unknown : .unavailable
    }

    private static func markUnknownAfterDispatch(
        _ failure: Failure,
        saved: ConfigSnapshot,
        prepared: [PreparedConfigurationOwner],
        outcomes: [ConfigurationModule: MutableOwnerOutcome]
    ) -> ConfigurationPlanApplyResult {
        var updated = outcomes
        for owner in prepared {
            guard var outcome = updated[owner.request.owner], outcome.mutationWasDispatched,
                  outcome.status != .active, outcome.status != .partiallyApplied else { continue }
            outcome.status = .unknown
            if outcome.failure == nil { outcome.failure = failure }
            updated[owner.request.owner] = outcome
        }
        return result(saved: saved, prepared: prepared, outcomes: updated, failure: failure)
    }

    private static func result(
        saved: ConfigSnapshot,
        prepared: [PreparedConfigurationOwner],
        outcomes: [ConfigurationModule: MutableOwnerOutcome],
        failure: Failure? = nil
    ) -> ConfigurationPlanApplyResult {
        let frozen = prepared.map { owner in
            (outcomes[owner.request.owner] ?? MutableOwnerOutcome(
                status: owner.needsTransition ? .effectsPending : .notRequired,
                activeRevision: nil,
                lastCompletedStep: nil,
                observation: nil,
                failure: nil
            )).freeze(owner: owner.request.owner, savedSnapshotID: saved.id)
        }
        let required = frozen.filter { $0.status != .notRequired }
        let status: ConfigurationPlanApplyStatus
        if failure?.effectCertainty == .unknown {
            status = .unknown
        } else if failure?.effectCertainty == .partial {
            status = .partiallyApplied
        } else if required.isEmpty {
            status = .saved
        } else if required.contains(where: { $0.status == .unknown }) {
            status = .unknown
        } else if required.contains(where: { $0.status == .partiallyApplied }) {
            status = .partiallyApplied
        } else if required.allSatisfy({ $0.status == .active }) {
            status = .active
        } else {
            status = .effectsPending
        }
        return ConfigurationPlanApplyResult(savedSnapshot: saved, status: status, ownerOutcomes: frozen, failure: failure)
    }

    private static func failure(
        _ code: FailureCode,
        phase: FailurePhase,
        certainty: EffectCertainty,
        context: FrozenContext?
    ) -> Failure {
        let classification = FailureClassification(
            domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .configuration,
            code: code,
            phase: phase,
            retry: certainty == .unknown || certainty == .partial ? .afterReconciliation : .newAttempt,
            effectCertainty: certainty,
            recoveryAction: certainty == .unknown || certainty == .partial
                ? .reconcileEffect
                : (code == .staleGeneration ? .repairConfiguration : .startNewAttempt)
        )
        return Failure(classification: classification, operationID: context?.operationID, scope: context?.scope)
    }

    private static func normalized(
        _ error: any Error,
        phase: FailurePhase,
        certainty: EffectCertainty,
        context: FrozenContext
    ) -> Failure {
        let original = error as? Failure
        let code = original?.code ?? (error is CancellationError ? .cancelled : .backendFailure)
        let resultingCertainty: EffectCertainty
        if original?.effectCertainty == .partial {
            resultingCertainty = .partial
        } else if original?.effectCertainty == .unknown || certainty == .unknown {
            resultingCertainty = .unknown
        } else {
            resultingCertainty = certainty
        }
        let domain: FailureDomain = code == .cancelled || code == .deadlineExceeded
            ? .cancellation
            : (original?.domain ?? .configuration)
        let classification = FailureClassification(
            domain: domain,
            code: code,
            phase: phase,
            retry: resultingCertainty == .unknown || resultingCertainty == .partial
                ? .afterReconciliation
                : (original?.retry ?? .newAttempt),
            effectCertainty: resultingCertainty,
            recoveryAction: resultingCertainty == .unknown || resultingCertainty == .partial
                ? .reconcileEffect
                : (original?.recoveryAction ?? .startNewAttempt)
        )
        return Failure(
            classification: classification,
            operationID: context.operationID,
            attemptID: original?.attemptID,
            scope: context.scope,
            backendCode: original?.backendCode
        )
    }
}

private struct NoOpConfigurationOwnerPort: ConfigurationOwnerTransitionPort {
    func drain(_ request: ConfigurationOwnerChangeRequest) async throws {}
    func apply(_ request: ConfigurationOwnerChangeRequest) async throws {}
    func restart(_ request: ConfigurationOwnerChangeRequest) async throws {}
    func reprobe(_ request: ConfigurationOwnerChangeRequest) async throws -> ConfigurationObservation {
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
