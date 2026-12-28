import Foundation

private enum OperationObservationFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .authorization,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        operationID: OperationID? = nil,
        attemptID: AttemptID? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: code == .deadlineExceeded ? .observing : .validating,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
            operationID: operationID,
            attemptID: attemptID,
            scope: scope
        )
    }

    static func invalid(_ operation: OperationSnapshot? = nil) -> Failure {
        make(
            .invalidInput,
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: operation?.scope
        )
    }

    static func stale(_ operation: OperationSnapshot) -> Failure {
        make(
            .staleGeneration,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: operation.scope
        )
    }

    static func expired(_ operation: OperationSnapshot) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            operationID: operation.operationID,
            attemptID: operation.attemptID,
            scope: operation.scope
        )
    }

    static func cancelled(_ operation: OperationSnapshot? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            operationID: operation?.operationID,
            attemptID: operation?.attemptID,
            scope: operation?.scope
        )
    }
}

/// The one accepted owner for each reducer operation kind.
public enum OperationOwner: String, CaseIterable, Hashable, Sendable {
    case artifacts
    case appManagement
    case backups
    case developerTools

    public static func owner(for kind: OperationKind) -> Self {
        switch kind {
        case .signExport:
            .artifacts
        case .install, .reinstall, .update, .selfUpdate, .profileRefresh, .fullResign, .remove, .forgetRecord:
            .appManagement
        case .backup, .deactivate, .activate, .restore:
            .backups
        case .jit:
            .developerTools
        }
    }

    public func validate(owns kind: OperationKind, operation: OperationSnapshot) throws {
        guard self == Self.owner(for: kind) else {
            throw OperationObservationFailure.make(
                .userRejected,
                domain: .authorization,
                operationID: operation.operationID,
                attemptID: operation.attemptID,
                scope: operation.scope
            )
        }
    }
}

/// A durable operation identity and the last committed event cursor returned to its submitter.
public struct OperationHandle: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operationID: OperationID
    public let cursor: EventSequence

    public init(operationID: OperationID, cursor: EventSequence) {
        self.operationID = operationID
        self.cursor = cursor
    }

    public var description: String { "OperationHandle(<redacted>)" }
    public var debugDescription: String { description }
}

/// A reducer-accepted event together with facts from the same committed post-CAS snapshot.
/// `event.attemptID` is the attempt that the reducer validated; `attemptID` is the resulting
/// committed attempt and can differ when recovery starts a fresh attempt.
public struct CommittedOperationEvent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let owner: OperationOwner
    public let event: OperationEvent
    public let committedRevision: EventSequence
    public let attemptID: AttemptID
    public let generations: ContextGenerations
    public let effectCertainty: EffectCertainty?
    public let terminalSnapshot: OperationSnapshot?

    public var operationID: OperationID { event.operationID }
    public var validatedAttemptID: AttemptID { event.attemptID }
    public var isTerminal: Bool { terminalSnapshot != nil }

    /// Constructs a publication envelope only when the existing reducer proves that the supplied
    /// post-commit snapshot is exactly the accepted result of this event.
    public init(
        before: OperationSnapshot,
        event: OperationEvent,
        committedSnapshot: OperationSnapshot
    ) throws {
        if Task.isCancelled {
            throw OperationObservationFailure.cancelled(before)
        }
        guard event.operationID == before.operationID,
              event.attemptID == before.attemptID,
              event.expectedRevision == before.revision,
              committedSnapshot.operationID == before.operationID,
              committedSnapshot.plan == before.plan else {
            throw OperationObservationFailure.stale(before)
        }

        let reduced: OperationSnapshot
        do {
            reduced = try OperationReducer().reduce(before, event)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw OperationObservationFailure.invalid(before)
        }
        guard reduced == committedSnapshot,
              committedSnapshot.revision == (try? before.revision.successor()) else {
            throw OperationObservationFailure.make(
                .invariantViolation,
                domain: .persistence,
                operationID: before.operationID,
                attemptID: before.attemptID,
                scope: before.scope
            )
        }

        owner = OperationOwner.owner(for: before.plan.kind)
        try owner.validate(owns: committedSnapshot.plan.kind, operation: committedSnapshot)
        self.event = event
        committedRevision = committedSnapshot.revision
        attemptID = committedSnapshot.attemptID
        generations = committedSnapshot.generations
        effectCertainty = committedSnapshot.effectCertainty
        terminalSnapshot = committedSnapshot.state.isTerminal ? committedSnapshot : nil
    }

    public var description: String { "CommittedOperationEvent(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CancelDisposition: String, CaseIterable, Hashable, Sendable {
    case accepted
    case alreadyTerminal
    case awaitingUninterruptibleCall
}

public enum RecoveryPlanAction: String, CaseIterable, Hashable, Sendable {
    case resumeLocalCheckpoint
    case startNewAttempt
    case reconcileEffects
    case requireUserAction
}

/// Redacted, immutable owner proposal. It describes recovery and never runs or authorizes it.
public struct RecoveryPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEvidenceItems = 512

    public let id: UUID
    public let owner: OperationOwner
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let scope: Scope
    public let planVersion: OperationPlanVersion
    public let committedRevision: EventSequence
    public let generations: ContextGenerations
    public let expiresAt: MonotonicDeadline
    public let action: RecoveryPlanAction
    public let checkpointDigest: SHA256Digest?
    public let effectIDs: Set<EffectID>
    public let effectCertainty: EffectCertainty?
    public let observations: [Observation]
    public let receipts: [EffectReceipt]

    public init(
        id: UUID,
        snapshot: OperationSnapshot,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        action: RecoveryPlanAction,
        checkpointDigest: SHA256Digest? = nil,
        effectIDs: Set<EffectID> = [],
        observations: [Observation] = [],
        receipts: [EffectReceipt] = [],
        expiresAt: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw OperationObservationFailure.cancelled(snapshot)
        }
        guard !expiresAt.isExpired(at: now) else {
            throw OperationObservationFailure.expired(snapshot)
        }
        guard currentScope == snapshot.scope, currentGenerations == snapshot.generations else {
            throw OperationObservationFailure.stale(snapshot)
        }
        guard effectIDs.count <= Self.maximumEvidenceItems,
              observations.count <= Self.maximumEvidenceItems,
              receipts.count <= Self.maximumEvidenceItems,
              Set(observations.map(\.id)).count == observations.count,
              Set(receipts.map(\.effectID)).count == receipts.count,
              observations.allSatisfy({
                  $0.operationID == snapshot.operationID
                      && $0.scope == snapshot.scope
                      && $0.generations == snapshot.generations
                      && ($0.effectID == nil || effectIDs.contains($0.effectID!))
              }),
              receipts.allSatisfy({
                  $0.operationID == snapshot.operationID
                      && $0.scope == snapshot.scope
                      && $0.generations == snapshot.generations
                      && effectIDs.contains($0.effectID)
              }) else {
            throw OperationObservationFailure.invalid(snapshot)
        }

        let unresolvedEffectIDs = Set(snapshot.effects.filter(\.isUnresolved).map { $0.intent.effectID })
        switch action {
        case .resumeLocalCheckpoint:
            guard snapshot.state == .interrupted,
                  checkpointDigest != nil,
                  effectIDs.isEmpty,
                  !snapshot.hasUnresolvedEffects,
                  snapshot.effectCertainty != .partial,
                  snapshot.effectCertainty != .unknown else {
                throw OperationObservationFailure.invalid(snapshot)
            }
        case .startNewAttempt:
            guard snapshot.state == .recoveryRequired,
                  checkpointDigest == nil,
                  effectIDs.isEmpty,
                  !snapshot.hasUnresolvedEffects,
                  snapshot.effectCertainty != .partial,
                  snapshot.effectCertainty != .unknown else {
                throw OperationObservationFailure.invalid(snapshot)
            }
        case .reconcileEffects:
            guard snapshot.state == .recoveryRequired,
                  checkpointDigest == nil,
                  !unresolvedEffectIDs.isEmpty,
                  effectIDs == unresolvedEffectIDs else {
                throw OperationObservationFailure.invalid(snapshot)
            }
        case .requireUserAction:
            guard snapshot.state == .waitingPrerequisites
                    || snapshot.state == .interrupted
                    || snapshot.state == .recoveryRequired,
                  checkpointDigest == nil,
                  effectIDs == unresolvedEffectIDs else {
                throw OperationObservationFailure.invalid(snapshot)
            }
        }

        let knownEffectIDs = Set(snapshot.effects.map { $0.intent.effectID })
        guard effectIDs.isSubset(of: knownEffectIDs),
              receipts.allSatisfy({ effectIDs.contains($0.effectID) }) else {
            throw OperationObservationFailure.invalid(snapshot)
        }

        self.id = id
        owner = OperationOwner.owner(for: snapshot.plan.kind)
        operationID = snapshot.operationID
        attemptID = snapshot.attemptID
        scope = snapshot.scope
        planVersion = snapshot.plan.version
        committedRevision = snapshot.revision
        generations = currentGenerations
        self.expiresAt = expiresAt
        self.action = action
        self.checkpointDigest = checkpointDigest
        self.effectIDs = effectIDs
        effectCertainty = snapshot.effectCertainty
        self.observations = observations
        self.receipts = receipts
    }

    public var description: String { "RecoveryPlan(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner-issued approval bound to one exact recovery proposal. One-use consumption is enforced
/// atomically by the operation owner in its journal/reducer CAS, not by this copyable DTO.
public struct RecoveryAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let planID: UUID
    public let owner: OperationOwner
    public let operationID: OperationID
    public let attemptID: AttemptID
    public let scope: Scope
    public let planVersion: OperationPlanVersion
    public let committedRevision: EventSequence
    public let action: RecoveryPlanAction
    public let generations: ContextGenerations
    public let expiresAt: MonotonicDeadline

    public init(
        id: UUID,
        plan: RecoveryPlan,
        expiresAt: MonotonicDeadline,
        authorizedAt now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw OperationObservationFailure.cancelled()
        }
        guard !plan.expiresAt.isExpired(at: now),
              !expiresAt.isExpired(at: now),
              expiresAt.instant.uptimeNanoseconds <= plan.expiresAt.instant.uptimeNanoseconds else {
            throw OperationObservationFailure.make(
                .deadlineExceeded,
                domain: .cancellation,
                retry: .afterReconciliation,
                recovery: .reconcileEffect,
                operationID: plan.operationID,
                attemptID: plan.attemptID,
                scope: plan.scope
            )
        }
        self.id = id
        planID = plan.id
        owner = plan.owner
        operationID = plan.operationID
        attemptID = plan.attemptID
        scope = plan.scope
        planVersion = plan.planVersion
        committedRevision = plan.committedRevision
        action = plan.action
        generations = plan.generations
        self.expiresAt = expiresAt
    }

    /// Validates exact proposal, attempt, committed revision and live context before owner CAS.
    /// This check does not consume the authorization.
    public func validate(
        plan: RecoveryPlan,
        snapshot: OperationSnapshot,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled {
            throw OperationObservationFailure.cancelled(snapshot)
        }
        guard !expiresAt.isExpired(at: now), !plan.expiresAt.isExpired(at: now) else {
            throw OperationObservationFailure.expired(snapshot)
        }
        guard planID == plan.id,
              owner == plan.owner,
              operationID == plan.operationID,
              attemptID == plan.attemptID,
              scope == plan.scope,
              planVersion == plan.planVersion,
              committedRevision == plan.committedRevision,
              action == plan.action,
              generations == plan.generations,
              currentScope == scope,
              currentGenerations == generations,
              snapshot.operationID == operationID,
              snapshot.attemptID == attemptID,
              snapshot.scope == scope,
              snapshot.generations == generations,
              snapshot.plan.version == planVersion,
              snapshot.revision == committedRevision,
              OperationOwner.owner(for: snapshot.plan.kind) == owner else {
            throw OperationObservationFailure.stale(snapshot)
        }
    }

    public var description: String { "RecoveryAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read-only observation and owner-command boundary shared by M08, M11, M12 and M13.
public protocol OperationObservationPort: Sendable {
    func snapshot(_ id: OperationID) async throws -> OperationSnapshot
    func events(_ id: OperationID, after: EventSequence) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error>
    func cancel(_ id: OperationID) async throws -> CancelDisposition
    func reconcile(_ id: OperationID) async throws -> RecoveryPlan
}

/// M11 observation and cancellation use the same M17 journal and committed event stream.
@_spi(PrivateStore)
public protocol AppOperationProgressJournalPort: Sendable {
    func recoverySnapshot(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot
    func progressEvents(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, after: EventSequence,
        deadline: MonotonicDeadline
    ) async throws -> AsyncThrowingStream<CommittedOperationEvent, Error>
    func commitCancellation(_ command: JournalCommand, deadline: MonotonicDeadline) async throws -> JournalReceipt
}

/// The M11 owner uses this seam to bind an approved foreground decision to the existing
/// M17 journal. Approval and consumption must compare the exact committed operation.
@_spi(PrivateStore)
public protocol AppRecoveryJournalPort: Sendable {
    func recoverySnapshot(
        _ id: OperationID, scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot
    func saveRecoveryProposal(_ plan: RecoveryPlan) async throws
    func issueRecoveryAuthorization(
        _ plan: RecoveryPlan, request: DecisionRequest, answer: DecisionAnswer
    ) async throws -> RecoveryAuthorization
    func commitRecovery(
        _ plan: RecoveryPlan, authorization: RecoveryAuthorization, before: OperationSnapshot
    ) async throws -> OperationHandle
}

@_spi(PrivateStore)
public extension OperationEventPayload {
    var requiresAppRecoveryAuthorization: Bool {
        guard case .transition(_, let evidence) = self else { return false }
        switch evidence {
        case .localCheckpointResumable, .recoveryResolvedForNewAttempt, .beginObserveOnlyReconciliation:
            return true
        default:
            return false
        }
    }
}

@_spi(PrivateStore)
public extension OperationSnapshot {
    /// An acknowledgment is insufficient to resume local work or retry an effect.
    var hasIndependentlySettledEffects: Bool {
        effects.allSatisfy {
            $0.status == .intended || (($0.status == .observed || $0.status == .compensated) && $0.certainty == .confirmed)
        }
    }

    /// A retry must not repeat an effect already observed at its desired state.
    var permitsAppRecoveryRetry: Bool {
        hasIndependentlySettledEffects && effects.allSatisfy { $0.status == .intended || $0.status == .compensated }
    }
}

@_spi(PrivateStore)
public extension RecoveryAuthorization {
    /// Produces the exact event for the approved action. M17 still compares the stored
    /// proposal and approval in the transaction before it invokes the reducer.
    func appRecoveryEvent(
        for plan: RecoveryPlan, snapshot: OperationSnapshot, newAttemptID: AttemptID, at now: MonotonicInstant
    ) throws -> OperationEvent {
        try validate(plan: plan, snapshot: snapshot, currentScope: snapshot.scope,
                     currentGenerations: snapshot.generations, at: now)
        try OperationOwner.appManagement.validate(owns: snapshot.plan.kind, operation: snapshot)

        let payload: OperationEventPayload
        switch plan.action {
        case .resumeLocalCheckpoint:
            guard !snapshot.cancellationRequested, snapshot.hasIndependentlySettledEffects, let digest = plan.checkpointDigest else {
                throw OperationObservationFailure.invalid(snapshot)
            }
            guard !snapshot.plan.deadline.isExpired(at: now) else { throw OperationObservationFailure.expired(snapshot) }
            let evidence = OperationResumeEvidence(attemptID: snapshot.attemptID, planVersion: snapshot.plan.version,
                currentGenerations: snapshot.generations, at: now, checkpointDigest: digest,
                reconciledEffectIDs: Set(snapshot.effects.filter { $0.status != .intended }.map(\.intent.effectID)))
            payload = .transition(to: .queued, evidence: .localCheckpointResumable(evidence))
        case .startNewAttempt:
            guard snapshot.permitsAppRecoveryRetry else { throw OperationObservationFailure.invalid(snapshot) }
            guard !snapshot.plan.deadline.isExpired(at: now) else { throw OperationObservationFailure.expired(snapshot) }
            let evidence = OperationRecoveryResumeEvidence(attemptID: snapshot.attemptID, newAttemptID: newAttemptID,
                planVersion: snapshot.plan.version, currentGenerations: snapshot.generations, at: now,
                authorization: .startNewAttempt)
            payload = .transition(to: .queued, evidence: .recoveryResolvedForNewAttempt(evidence))
        case .reconcileEffects:
            guard plan.effectIDs == Set(snapshot.effects.filter(\.isUnresolved).map(\.intent.effectID)),
                  !plan.effectIDs.isEmpty else { throw OperationObservationFailure.invalid(snapshot) }
            payload = .transition(to: .running, evidence: .beginObserveOnlyReconciliation)
        case .requireUserAction:
            throw OperationObservationFailure.make(.userRejected, domain: .authorization,
                operationID: operationID, attemptID: attemptID, scope: scope)
        }
        return OperationEvent(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
                              expectedRevision: snapshot.revision, payload: payload)
    }
}
