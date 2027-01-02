import Foundation

private enum BackgroundContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .system,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        identity: OperationIdentity? = nil,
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
            operationID: identity?.operationID,
            attemptID: identity?.attemptID,
            scope: scope
        )
    }

    static func invalid(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(.invalidInput, identity: identity, scope: scope)
    }

    static func stale(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            identity: identity,
            scope: scope
        )
    }

    static func expired(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            identity: identity,
            scope: scope
        )
    }

    static func cancelled(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            identity: identity,
            scope: scope
        )
    }

    static func unavailable(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(
            .unavailable,
            domain: .authorization,
            retry: .userAction,
            recovery: .chooseSupportedCapability,
            identity: identity,
            scope: scope
        )
    }

    static func rejected(_ scope: Scope? = nil, identity: OperationIdentity? = nil) -> Failure {
        make(
            .userRejected,
            domain: .authorization,
            certainty: .cancelled,
            retry: .userAction,
            identity: identity,
            scope: scope
        )
    }
}

private func backgroundMinimumEnd(_ duration: UInt64, from now: MonotonicInstant) throws -> MonotonicInstant {
    do {
        return try now.advanced(byNanoseconds: duration)
    } catch {
        throw BackgroundContractFailure.invalid()
    }
}

private func backgroundScope(_ child: Scope, isWithin parent: Scope) -> Bool {
    guard child.installationID == parent.installationID else { return false }
    if let accountID = parent.accountID, child.accountID != accountID { return false }
    if let teamID = parent.teamID, child.teamID != teamID { return false }
    if let deviceID = parent.deviceID, child.deviceID != deviceID { return false }
    if let appID = parent.appID, child.appID != appID { return false }
    if let sourceID = parent.sourceID, child.sourceID != sourceID { return false }
    return true
}

private func backgroundGenerations(_ child: ContextGenerations, match parent: ContextGenerations) -> Bool {
    func matches<T: Equatable>(_ child: T?, _ parent: T?) -> Bool {
        guard let parent else { return true }
        return child == parent
    }
    return matches(child.account, parent.account)
        && matches(child.session, parent.session)
        && matches(child.team, parent.team)
        && matches(child.device, parent.device)
        && matches(child.pairing, parent.pairing)
}

/// The source of a background entry point. A wake identifies an opportunity; it grants no work authority.
public enum BackgroundTriggerSource: String, CaseIterable, Hashable, Sendable {
    case fetch
    case notification
    case intent
    case foreground
}

/// Opaque, in-memory identity for one system completion callback. The owner must consume it once.
public struct BackgroundCompletionToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }

    public var description: String { "BackgroundCompletionToken(<redacted>)" }
    public var debugDescription: String { description }
}

/// A single lifecycle trigger. Its callback token is ephemeral and is never suitable for persistence.
public struct BackgroundTrigger: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: TriggerID
    public let source: BackgroundTriggerSource
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let completionToken: BackgroundCompletionToken?

    public init(
        id: TriggerID,
        source: BackgroundTriggerSource,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        completionToken: BackgroundCompletionToken?
    ) throws {
        guard (source == .foreground) == (completionToken == nil) else {
            throw BackgroundContractFailure.invalid(scope)
        }
        self.id = id
        self.source = source
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
        self.completionToken = completionToken
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw BackgroundContractFailure.cancelled(scope) }
        guard !deadline.isExpired(at: now) else { throw BackgroundContractFailure.expired(scope) }
        guard currentScope == scope, currentGenerations == generations else {
            throw BackgroundContractFailure.stale(scope)
        }
    }

    public var description: String { "BackgroundTrigger(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackgroundEligibilityReason: String, CaseIterable, Hashable, Sendable {
    case eligible
    case notDue
    case expired
    case alreadyRunning
    case requiresForeground
    case policyDisabled
    case unsupportedCapability
}

/// Eligibility is a selection fact, not a schedule or permission to execute an operation.
public struct BackgroundRefreshCandidate: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let application: InstalledApplicationRevisionBinding
    public let reason: BackgroundEligibilityReason
    public let lastRefreshAgeNanoseconds: UInt64?
    public let expiresAt: Date?

    public init(
        application: InstalledApplicationRevisionBinding,
        reason: BackgroundEligibilityReason,
        lastRefreshAgeNanoseconds: UInt64?,
        expiresAt: Date?
    ) {
        self.application = application
        self.reason = reason
        self.lastRefreshAgeNanoseconds = lastRefreshAgeNanoseconds
        self.expiresAt = expiresAt
    }

    public var description: String { "BackgroundRefreshCandidate(<redacted>)" }
    public var debugDescription: String { description }
}

/// Frozen, bounded refresh selection. Headless work excludes foreground-only choices.
public struct BackgroundRefreshSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumCandidates = 100

    public let scope: Scope
    public let generations: ContextGenerations
    public let interactionPolicy: InteractionPolicy
    public let deadline: MonotonicDeadline
    public let candidates: [BackgroundRefreshCandidate]

    public init(
        scope: Scope,
        generations: ContextGenerations,
        interactionPolicy: InteractionPolicy,
        deadline: MonotonicDeadline,
        candidates: [BackgroundRefreshCandidate]
    ) throws {
        guard let deviceID = scope.deviceID,
              generations.device != nil,
              candidates.count <= Self.maximumCandidates,
              Set(candidates.map(\.application.installedApplicationID)).count == candidates.count,
              candidates.allSatisfy({ $0.application.key.deviceID == deviceID }) else {
            throw BackgroundContractFailure.invalid(scope)
        }
        self.scope = scope
        self.generations = generations
        self.interactionPolicy = interactionPolicy
        self.deadline = deadline
        self.candidates = candidates
    }

    public var headlessEligibleApplications: [InstalledApplicationRevisionBinding] {
        guard interactionPolicy == .backgroundReadOnly else { return [] }
        return candidates.compactMap { candidate in
            candidate.reason == .eligible ? candidate.application : nil
        }
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw BackgroundContractFailure.cancelled(scope) }
        guard !deadline.isExpired(at: now) else { throw BackgroundContractFailure.expired(scope) }
        guard currentScope == scope, currentGenerations == generations else {
            throw BackgroundContractFailure.stale(scope)
        }
        for candidate in candidates {
            guard currentInstalledRevisions[candidate.application.installedApplicationID] == candidate.application.revision else {
                throw BackgroundContractFailure.stale(scope)
            }
        }
    }

    public var description: String { "BackgroundRefreshSelection(<redacted>)" }
    public var debugDescription: String { description }
}

/// One existing M11 operation attempt selected by M14; it is not a second operation model.
public struct BackgroundWorkReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: OperationIdentity
    public let kind: OperationKind
    public let scope: Scope
    public let generations: ContextGenerations

    public init(
        identity: OperationIdentity,
        kind: OperationKind,
        scope: Scope,
        generations: ContextGenerations
    ) throws {
        guard kind == .profileRefresh,
              identity.requestID != nil,
              scope.deviceID != nil,
              generations.device != nil else {
            throw BackgroundContractFailure.invalid(scope, identity: identity)
        }
        self.identity = identity
        self.kind = kind
        self.scope = scope
        self.generations = generations
    }

    public var operationID: OperationID { identity.operationID }
    public var attemptID: AttemptID { identity.attemptID }
    public var requestID: RequestID { identity.requestID! }

    public var description: String { "BackgroundWorkReference(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackgroundWorkPermission: Hashable, Sendable {
    case denied
    case userEnabledBackgroundRefresh(ConfigurationRevision)
    case userInitiatedForeground
}

/// A bounded grant for an exact trigger, scope, generation set, and existing operation attempts.
public struct BackgroundExecutionAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let triggerID: TriggerID
    public let scope: Scope
    public let generations: ContextGenerations
    public let deadline: MonotonicDeadline
    public let permission: BackgroundWorkPermission
    public let authorizedWork: [BackgroundWorkReference]

    public init(
        triggerID: TriggerID,
        scope: Scope,
        generations: ContextGenerations,
        deadline: MonotonicDeadline,
        permission: BackgroundWorkPermission,
        authorizedWork: [BackgroundWorkReference]
    ) throws {
        guard !authorizedWork.isEmpty,
              authorizedWork.count <= BackgroundRefreshSelection.maximumCandidates,
              Set(authorizedWork.map(\.operationID)).count == authorizedWork.count,
              authorizedWork.allSatisfy({
                  backgroundScope($0.scope, isWithin: scope)
                      && backgroundGenerations($0.generations, match: generations)
              }) else {
            throw BackgroundContractFailure.invalid(scope)
        }
        self.triggerID = triggerID
        self.scope = scope
        self.generations = generations
        self.deadline = deadline
        self.permission = permission
        self.authorizedWork = authorizedWork
    }

    public var description: String { "BackgroundExecutionAuthorization(<redacted>)" }
    public var debugDescription: String { description }
}

/// Idempotent request to acquire a finite execution budget for explicitly authorized M11 work.
public struct BudgetRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let trigger: BackgroundTrigger
    public let work: [BackgroundWorkReference]
    public let minimumDurationNanoseconds: UInt64
    public let authorization: BackgroundExecutionAuthorization?

    public init(
        requestID: RequestID,
        trigger: BackgroundTrigger,
        work: [BackgroundWorkReference],
        minimumDurationNanoseconds: UInt64,
        authorization: BackgroundExecutionAuthorization?
    ) throws {
        guard !work.isEmpty,
              work.count <= BackgroundRefreshSelection.maximumCandidates,
              minimumDurationNanoseconds > 0,
              Set(work.map(\.operationID)).count == work.count,
              Set(work.map(\.requestID)).count == work.count,
              work.allSatisfy({
                  backgroundScope($0.scope, isWithin: trigger.scope)
                      && backgroundGenerations($0.generations, match: trigger.generations)
              }) else {
            throw BackgroundContractFailure.invalid(trigger.scope)
        }
        self.requestID = requestID
        self.trigger = trigger
        self.work = work
        self.minimumDurationNanoseconds = minimumDurationNanoseconds
        self.authorization = authorization
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentConfigurationRevision: ConfigurationRevision? = nil,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw BackgroundContractFailure.cancelled(trigger.scope) }
        try trigger.validate(currentScope: currentScope, currentGenerations: currentGenerations, at: now)
        guard let authorization else { throw BackgroundContractFailure.unavailable(trigger.scope) }
        guard authorization.triggerID == trigger.id,
              authorization.scope == trigger.scope,
              authorization.generations == trigger.generations,
              work.allSatisfy({ authorization.authorizedWork.contains($0) }) else {
            throw BackgroundContractFailure.stale(trigger.scope)
        }
        guard !authorization.deadline.isExpired(at: now) else {
            throw BackgroundContractFailure.expired(trigger.scope)
        }
        switch authorization.permission {
        case .denied:
            throw BackgroundContractFailure.rejected(trigger.scope)
        case .userEnabledBackgroundRefresh(let revision):
            guard trigger.source != .foreground, trigger.completionToken != nil else {
                throw BackgroundContractFailure.rejected(trigger.scope)
            }
            guard currentConfigurationRevision == revision else {
                throw BackgroundContractFailure.stale(trigger.scope)
            }
        case .userInitiatedForeground:
            guard trigger.source == .foreground, trigger.completionToken == nil else {
                throw BackgroundContractFailure.rejected(trigger.scope)
            }
        }
        let requiredEnd = try backgroundMinimumEnd(minimumDurationNanoseconds, from: now)
        guard requiredEnd <= trigger.deadline.instant,
              requiredEnd <= authorization.deadline.instant else {
            throw BackgroundContractFailure.expired(trigger.scope)
        }
    }

    public var description: String { "BudgetRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BudgetLeaseInterruption: String, CaseIterable, Hashable, Sendable {
    case expired
    case systemRevoked
    case foregrounded
    case userDisabled
    case loggedOut
    case generationChanged
    case ownerCancelled
}

/// Ephemeral, bounded execution grant. Its stream signals cancellation; it is not a scheduler guarantee.
public struct BudgetLease: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: BudgetLeaseID
    public let request: BudgetRequest
    public let issuedAt: MonotonicInstant
    public let deadline: MonotonicDeadline
    public let cancellationSignal: AsyncStream<BudgetLeaseInterruption>

    public init(
        id: BudgetLeaseID,
        request: BudgetRequest,
        issuedAt: MonotonicInstant,
        deadline: MonotonicDeadline,
        cancellationSignal: AsyncStream<BudgetLeaseInterruption>
    ) throws {
        guard let authorization = request.authorization,
              deadline.instant > issuedAt,
              deadline.instant <= request.trigger.deadline.instant,
              deadline.instant <= authorization.deadline.instant else {
            throw BackgroundContractFailure.invalid(request.trigger.scope)
        }
        guard try backgroundMinimumEnd(request.minimumDurationNanoseconds, from: issuedAt) <= deadline.instant else {
            throw BackgroundContractFailure.expired(request.trigger.scope)
        }
        self.id = id
        self.request = request
        self.issuedAt = issuedAt
        self.deadline = deadline
        self.cancellationSignal = cancellationSignal
    }

    public func remainingNanoseconds(at now: MonotonicInstant) -> UInt64 {
        guard now < deadline.instant else { return 0 }
        return deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
    }

    public func validate(
        for request: BudgetRequest,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentConfigurationRevision: ConfigurationRevision? = nil,
        at now: MonotonicInstant
    ) throws {
        guard self.request == request else {
            throw BackgroundContractFailure.stale(request.trigger.scope)
        }
        try request.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentConfigurationRevision: currentConfigurationRevision,
            at: now
        )
        guard now >= issuedAt else {
            throw BackgroundContractFailure.stale(request.trigger.scope)
        }
        guard !deadline.isExpired(at: now) else {
            throw BackgroundContractFailure.expired(request.trigger.scope)
        }
    }

    public var description: String { "BudgetLease(<redacted>)" }
    public var debugDescription: String { description }
}

/// Evidence of committed, observed work from the existing M11 operation owner.
public struct BackgroundCommittedWork: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let triggerID: TriggerID
    public let identity: OperationIdentity
    public let kind: OperationKind
    public let scope: Scope
    public let generations: ContextGenerations
    public let receipt: OperationCommitReceipt

    public init(
        triggerID: TriggerID,
        identity: OperationIdentity,
        kind: OperationKind,
        scope: Scope,
        generations: ContextGenerations,
        receipt: OperationCommitReceipt
    ) throws {
        guard identity.requestID != nil,
              kind == .profileRefresh,
              scope.deviceID != nil,
              generations.device != nil,
              identity.operationID == receipt.operationID,
              identity.attemptID == receipt.attemptID,
              !receipt.observedEffectIDs.isEmpty else {
            throw BackgroundContractFailure.invalid(scope, identity: identity)
        }
        self.triggerID = triggerID
        self.identity = identity
        self.kind = kind
        self.scope = scope
        self.generations = generations
        self.receipt = receipt
    }

    public var operationID: OperationID { identity.operationID }

    public var description: String { "BackgroundCommittedWork(<redacted>)" }
    public var debugDescription: String { description }
}

public enum BackgroundDeferralReason: String, CaseIterable, Hashable, Sendable {
    case requiresForeground
    case budgetUnavailable
    case executionNotAuthorized
    case noEligibleWork
    case policyDisabled
    case interrupted
    case staleContext
    case insufficientTime
}

/// Platform completion mapping. Uncertain or partial work is represented by Failure, never committed work.
public enum TriggerCompletionOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case newData([BackgroundCommittedWork])
    case noData
    case failed(Failure, committed: [BackgroundCommittedWork])
    case deferred(BackgroundDeferralReason, committed: [BackgroundCommittedWork])

    public var committedWork: [BackgroundCommittedWork] {
        switch self {
        case .newData(let work), .failed(_, let work), .deferred(_, let work): work
        case .noData: []
        }
    }

    public var effectCertainty: EffectCertainty {
        switch self {
        case .newData, .noData: .confirmed
        case .failed(let failure, _): failure.effectCertainty
        case .deferred(_, let committed): committed.isEmpty ? .unavailable : .partial
        }
    }

    fileprivate var isSuccessfulCompletion: Bool {
        switch self {
        case .newData, .noData: true
        case .failed, .deferred: false
        }
    }

    public var description: String { "TriggerCompletionOutcome(<redacted>)" }
    public var debugDescription: String { description }
}

/// Completed response for one trigger. The owner consumes the callback token exactly once.
public struct TriggerCompletion: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let triggerID: TriggerID
    public let completionToken: BackgroundCompletionToken?
    public let scope: Scope
    public let generations: ContextGenerations
    public let completedAt: MonotonicInstant
    public let outcome: TriggerCompletionOutcome

    public init(
        trigger: BackgroundTrigger,
        completedAt: MonotonicInstant,
        outcome: TriggerCompletionOutcome
    ) throws {
        let work = outcome.committedWork
        guard Set(work.map(\.operationID)).count == work.count,
              work.allSatisfy({
                  $0.triggerID == trigger.id
                      && backgroundScope($0.scope, isWithin: trigger.scope)
                      && backgroundGenerations($0.generations, match: trigger.generations)
              }) else {
            throw BackgroundContractFailure.invalid(trigger.scope)
        }
        if case .newData = outcome, work.isEmpty {
            throw BackgroundContractFailure.invalid(trigger.scope)
        }
        if trigger.deadline.isExpired(at: completedAt), outcome.isSuccessfulCompletion {
            throw BackgroundContractFailure.expired(trigger.scope)
        }
        self.triggerID = trigger.id
        self.completionToken = trigger.completionToken
        self.scope = trigger.scope
        self.generations = trigger.generations
        self.completedAt = completedAt
        self.outcome = outcome
    }

    public func validate(
        for trigger: BackgroundTrigger,
        currentScope: Scope,
        currentGenerations: ContextGenerations
    ) throws {
        guard trigger.id == triggerID,
              trigger.completionToken == completionToken,
              trigger.scope == scope,
              trigger.generations == generations,
              currentScope == scope,
              currentGenerations == generations else {
            throw BackgroundContractFailure.stale(scope)
        }
        // Owners may finish late while reconciling a drained operation, but may not
        // report a successful result after the trigger's execution deadline.
        if trigger.deadline.isExpired(at: completedAt), outcome.isSuccessfulCompletion {
            throw BackgroundContractFailure.expired(scope)
        }
    }

    public var description: String { "TriggerCompletion(<redacted>)" }
    public var debugDescription: String { description }
}

public enum KeepaliveService: String, CaseIterable, Hashable, Sendable {
    case audio
    case location
}

public enum KeepaliveLifecycle: String, CaseIterable, Hashable, Sendable {
    case active
    case disabled
    case logout
    case lifecycleLimit
}

public enum CellularConnectivityState: String, CaseIterable, Hashable, Sendable {
    case enabled
    case disabled
}

/// Cleanup intent restores a captured state; it never authorizes a new connectivity change.
public struct CellularRestorationIntent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let originalState: CellularConnectivityState
    public let deadline: MonotonicDeadline

    public init(
        requestID: RequestID,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        originalState: CellularConnectivityState,
        deadline: MonotonicDeadline
    ) throws {
        guard operation.requestID == requestID,
              scope.deviceID != nil,
              generations.device != nil else {
            throw BackgroundContractFailure.invalid(scope, identity: operation)
        }
        self.requestID = requestID
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.originalState = originalState
        self.deadline = deadline
    }

    public var description: String { "CellularRestorationIntent(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CellularRestorationDisposition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case pending
    case restored
    case failed(Failure)
    case unknown(Failure)

    public var description: String { "CellularRestorationDisposition(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CellularRestorationObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let operation: OperationIdentity
    public let disposition: CellularRestorationDisposition
    public let observedAt: MonotonicInstant?
    public let evidence: RedactedEvidence

    public init(
        intent: CellularRestorationIntent,
        disposition: CellularRestorationDisposition,
        observedAt: MonotonicInstant?,
        evidence: RedactedEvidence
    ) throws {
        switch disposition {
        case .pending where observedAt != nil,
             .restored where observedAt == nil,
             .failed where observedAt == nil,
             .unknown where observedAt == nil:
            throw BackgroundContractFailure.invalid(intent.scope, identity: intent.operation)
        default:
            break
        }
        self.requestID = intent.requestID
        self.operation = intent.operation
        self.disposition = disposition
        self.observedAt = observedAt
        self.evidence = evidence
    }

    public var description: String { "CellularRestorationObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Desired services need both user permission and a qualified execution cell.
public struct KeepalivePolicy: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations
    public let configurationRevision: ConfigurationRevision
    public let serviceGeneration: ServiceGeneration
    public let deadline: MonotonicDeadline
    public let lifecycle: KeepaliveLifecycle
    public let desiredServices: Set<KeepaliveService>
    public let permittedServices: Set<KeepaliveService>
    public let qualifiedServices: Set<KeepaliveService>
    public let cellularRestoration: CellularRestorationIntent?

    public init(
        scope: Scope,
        generations: ContextGenerations,
        configurationRevision: ConfigurationRevision,
        serviceGeneration: ServiceGeneration,
        deadline: MonotonicDeadline,
        lifecycle: KeepaliveLifecycle,
        desiredServices: Set<KeepaliveService>,
        permittedServices: Set<KeepaliveService>,
        qualifiedServices: Set<KeepaliveService>,
        cellularRestoration: CellularRestorationIntent? = nil
    ) throws {
        guard desiredServices.isSubset(of: permittedServices),
              desiredServices.isSubset(of: qualifiedServices),
              (lifecycle == .active || desiredServices.isEmpty),
              cellularRestoration.map({
                  $0.scope == scope && $0.generations == generations
              }) ?? true else {
            if !desiredServices.isSubset(of: permittedServices) {
                throw BackgroundContractFailure.rejected(scope)
            }
            if !desiredServices.isSubset(of: qualifiedServices) {
                throw BackgroundContractFailure.unavailable(scope)
            }
            throw BackgroundContractFailure.invalid(scope)
        }
        self.scope = scope
        self.generations = generations
        self.configurationRevision = configurationRevision
        self.serviceGeneration = serviceGeneration
        self.deadline = deadline
        self.lifecycle = lifecycle
        self.desiredServices = desiredServices
        self.permittedServices = permittedServices
        self.qualifiedServices = qualifiedServices
        self.cellularRestoration = cellularRestoration
    }

    public func validate(
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentConfigurationRevision: ConfigurationRevision,
        currentServiceGeneration: ServiceGeneration,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw BackgroundContractFailure.cancelled(scope) }
        guard !deadline.isExpired(at: now) else { throw BackgroundContractFailure.expired(scope) }
        guard currentScope == scope,
              currentGenerations == generations,
              currentConfigurationRevision == configurationRevision,
              currentServiceGeneration == serviceGeneration else {
            throw BackgroundContractFailure.stale(scope)
        }
    }

    public var description: String { "KeepalivePolicy(<redacted>)" }
    public var debugDescription: String { description }
}

public enum KeepaliveServiceDisposition: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case runningObserved
    case stoppedObserved
    case denied
    case unavailable
    case failed(Failure)
    case unknown(Failure)

    fileprivate var effectCertainty: EffectCertainty {
        switch self {
        case .runningObserved, .stoppedObserved: .unknown
        case .denied, .unavailable: .unavailable
        case .failed(let failure): failure.effectCertainty == .confirmed ? .partial : failure.effectCertainty
        case .unknown: .unknown
        }
    }

    public var description: String { "KeepaliveServiceDisposition(<redacted>)" }
    public var debugDescription: String { description }
}

private func backgroundEvidenceCertainty(_ evidence: RedactedEvidence) -> EffectCertainty {
    switch evidence.level {
    case .claim, .serviceAcknowledged:
        .unknown
    case .independentlyObserved, .cryptographicallyVerified:
        .confirmed
    }
}

public struct KeepaliveServiceObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let service: KeepaliveService
    public let policyRevision: ConfigurationRevision
    public let serviceGeneration: ServiceGeneration
    public let disposition: KeepaliveServiceDisposition
    public let observedAt: MonotonicInstant
    public let evidence: RedactedEvidence

    public init(
        service: KeepaliveService,
        policyRevision: ConfigurationRevision,
        serviceGeneration: ServiceGeneration,
        disposition: KeepaliveServiceDisposition,
        observedAt: MonotonicInstant,
        evidence: RedactedEvidence
    ) {
        self.service = service
        self.policyRevision = policyRevision
        self.serviceGeneration = serviceGeneration
        self.disposition = disposition
        self.observedAt = observedAt
        self.evidence = evidence
    }

    public var description: String { "KeepaliveServiceObservation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable service snapshot. Unconfirmed updates retain the prior last-good policy revision.
public struct ServiceState: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations
    public let policyRevision: ConfigurationRevision
    public let serviceGeneration: ServiceGeneration
    public let lifecycle: KeepaliveLifecycle
    public let observations: [KeepaliveServiceObservation]
    public let cellularRestoration: CellularRestorationObservation?
    public let effectCertainty: EffectCertainty
    public let lastGoodPolicyRevision: ConfigurationRevision?

    public init(
        policy: KeepalivePolicy,
        observations: [KeepaliveServiceObservation],
        cellularRestoration: CellularRestorationObservation?,
        lastGoodPolicyRevision: ConfigurationRevision?
    ) throws {
        guard Set(observations.map(\.service)) == Set(KeepaliveService.allCases),
              observations.allSatisfy({
                  $0.policyRevision == policy.configurationRevision
                      && $0.serviceGeneration == policy.serviceGeneration
              }),
              (policy.cellularRestoration == nil) == (cellularRestoration == nil),
              cellularRestoration.map({
                  $0.requestID == policy.cellularRestoration?.requestID
                      && $0.operation == policy.cellularRestoration?.operation
              }) ?? true else {
            throw BackgroundContractFailure.invalid(policy.scope)
        }

        let certainty = Self.certainty(for: policy, observations: observations, restoration: cellularRestoration)
        guard certainty == .confirmed
                ? lastGoodPolicyRevision == policy.configurationRevision
                : lastGoodPolicyRevision != policy.configurationRevision else {
            throw BackgroundContractFailure.invalid(policy.scope)
        }
        self.scope = policy.scope
        self.generations = policy.generations
        self.policyRevision = policy.configurationRevision
        self.serviceGeneration = policy.serviceGeneration
        self.lifecycle = policy.lifecycle
        self.observations = observations
        self.cellularRestoration = cellularRestoration
        self.effectCertainty = certainty
        self.lastGoodPolicyRevision = lastGoodPolicyRevision
    }

    public func validate(
        for policy: KeepalivePolicy,
        currentScope: Scope,
        currentGenerations: ContextGenerations,
        currentConfigurationRevision: ConfigurationRevision,
        currentServiceGeneration: ServiceGeneration,
        at now: MonotonicInstant
    ) throws {
        try policy.validate(
            currentScope: currentScope,
            currentGenerations: currentGenerations,
            currentConfigurationRevision: currentConfigurationRevision,
            currentServiceGeneration: currentServiceGeneration,
            at: now
        )
        guard scope == policy.scope,
              generations == policy.generations,
              policyRevision == policy.configurationRevision,
              serviceGeneration == policy.serviceGeneration else {
            throw BackgroundContractFailure.stale(policy.scope)
        }
    }

    private static func certainty(
        for policy: KeepalivePolicy,
        observations: [KeepaliveServiceObservation],
        restoration: CellularRestorationObservation?
    ) -> EffectCertainty {
        var values = observations.map { observation -> EffectCertainty in
            let shouldRun = policy.lifecycle == .active && policy.desiredServices.contains(observation.service)
            let evidenceCertainty = backgroundEvidenceCertainty(observation.evidence)
            switch observation.disposition {
            case .runningObserved:
                guard evidenceCertainty == .confirmed else { return evidenceCertainty }
                return shouldRun ? .confirmed : .partial
            case .stoppedObserved:
                guard evidenceCertainty == .confirmed else { return evidenceCertainty }
                return shouldRun ? .unavailable : .confirmed
            default:
                return observation.disposition.effectCertainty
            }
        }
        if let restoration {
            switch restoration.disposition {
            case .pending: values.append(.partial)
            case .restored: values.append(backgroundEvidenceCertainty(restoration.evidence))
            case .failed(let failure): values.append(failure.effectCertainty == .confirmed ? .partial : failure.effectCertainty)
            case .unknown: values.append(.unknown)
            }
        }
        if values.contains(.unknown) { return .unknown }
        if values.contains(.partial) { return .partial }
        if values.contains(.cancelled) { return .cancelled }
        if values.contains(.unavailable) { return .unavailable }
        return .confirmed
    }

    public var description: String { "ServiceState(<redacted>)" }
    public var debugDescription: String { description }
}

/// Domain-only owner port. Platform callbacks, scheduling, persistence and effects are implemented elsewhere.
public protocol BackgroundPort: Sendable {
    func handle(_ trigger: BackgroundTrigger) async -> TriggerCompletion
    func acquireBudget(_ request: BudgetRequest) async throws -> BudgetLease
    func updateServices(_ policy: KeepalivePolicy) async throws -> ServiceState
    func expire(_ lease: BudgetLeaseID) async
    func foreground() async throws -> [OperationID]
}

/// The durable part of a cellular cleanup intent. A new execution opportunity must
/// supply its own deadline. M02 settings are frozen before the first handoff.
public struct CellularRestorationPlan: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let work: BackgroundWorkReference
    public let originalState: CellularConnectivityState
    public let operationRevision: EventSequence
    public let routeGeneration: ScopeGeneration
    public let configurationRevision: ConfigurationRevision
    public let off: M14ShortcutName
    public let on: M14ShortcutName
    public let offDelay: Double?
    public let onDelay: Double?

    public init(work: BackgroundWorkReference, originalState: CellularConnectivityState,
                operationRevision: EventSequence, routeGeneration: ScopeGeneration,
                configuration: M14BackgroundConfiguration) throws {
        guard configuration.scope.identity.installationID == work.scope.installationID,
              configuration.isCellularRefreshEnabled,
              configuration.turnOffDataShortcutName != configuration.turnOnDataShortcutName else {
            throw BackgroundContractFailure.invalid(work.scope, identity: work.identity)
        }
        self.work = work
        self.originalState = originalState
        self.operationRevision = operationRevision
        self.routeGeneration = routeGeneration
        configurationRevision = configuration.revision
        off = configuration.turnOffDataShortcutName
        on = configuration.turnOnDataShortcutName
        offDelay = configuration.turnOffDataBaseDelayOverride
        onDelay = configuration.turnOnDataBaseDelayOverride
    }

    public func intent(deadline: MonotonicDeadline) throws -> CellularRestorationIntent {
        try .init(requestID: work.requestID, operation: work.identity, scope: work.scope,
                  generations: work.generations, originalState: originalState, deadline: deadline)
    }

    public var description: String { "CellularRestorationPlan(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CellularShortcutLaunch: Sendable, Equatable {
    /// The OS was never called.
    case notSubmitted
    /// The OS returned its open result. Neither result proves the network state.
    case acknowledged, declined
    case unknown
}

public protocol CellularShortcutClient: Sendable {
    @MainActor func launch(_ name: M14ShortcutName, deadline: MonotonicDeadline,
                           authorized: @escaping @MainActor @Sendable () -> Bool) async -> CellularShortcutLaunch
}
