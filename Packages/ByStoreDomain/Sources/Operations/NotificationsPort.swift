import Foundation

private enum NotificationsContractFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        scope: Scope? = nil,
        identity: OperationIdentity? = nil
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

    static func invalid(_ scope: Scope? = nil) -> Failure {
        make(.invalidInput, scope: scope)
    }

    static func stale(_ scope: Scope? = nil) -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            scope: scope
        )
    }

    static func expired(_ scope: Scope? = nil) -> Failure {
        make(
            .deadlineExceeded,
            domain: .cancellation,
            retry: .afterReconciliation,
            recovery: .reconcileEffect,
            scope: scope
        )
    }

    static func cancelled(_ scope: Scope? = nil) -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            certainty: .cancelled,
            retry: .newAttempt,
            recovery: .startNewAttempt,
            scope: scope
        )
    }

    static func unavailable(_ scope: Scope? = nil) -> Failure {
        make(
            .unavailable,
            domain: .authorization,
            retry: .userAction,
            recovery: .chooseSupportedCapability,
            scope: scope
        )
    }
}

/// User-visible grouping. A category is not evidence that an OS notification was presented.
public enum NotificationCategory: String, CaseIterable, Hashable, Sendable {
    case expirationWarning
    case catalogUpdate
    case catalogNews
    case backgroundRefreshTip
    case operationOutcome
}

/// Stable kind identifiers distinguish multiple milestones for the same subject and event.
public enum NotificationKind: String, CaseIterable, Hashable, Sendable {
    case expiration24Hours
    case expiration6Hours
    case expirationAtExpiry
    case catalogUpdate
    case catalogNews
    case backgroundRefreshTip
    case operationSucceeded
    case operationFailed

    public var category: NotificationCategory {
        switch self {
        case .expiration24Hours, .expiration6Hours, .expirationAtExpiry:
            .expirationWarning
        case .catalogUpdate:
            .catalogUpdate
        case .catalogNews:
            .catalogNews
        case .backgroundRefreshTip:
            .backgroundRefreshTip
        case .operationSucceeded, .operationFailed:
            .operationOutcome
        }
    }

    public var identifier: NotificationKindID {
        NotificationKindID(rawValue: rawValue)
    }
}

/// Closed, localization-ready copy keys. Notification text never carries names, account data or errors.
public enum NotificationCopy: String, CaseIterable, Hashable, Sendable {
    case expiration24Hours
    case expiration6Hours
    case expirationAtExpiry
    case catalogUpdate
    case catalogNews
    case backgroundRefreshTip
    case operationSucceeded
    case operationFailed

    public var category: NotificationCategory {
        switch self {
        case .expiration24Hours, .expiration6Hours, .expirationAtExpiry:
            .expirationWarning
        case .catalogUpdate:
            .catalogUpdate
        case .catalogNews:
            .catalogNews
        case .backgroundRefreshTip:
            .backgroundRefreshTip
        case .operationSucceeded, .operationFailed:
            .operationOutcome
        }
    }

    public var kind: NotificationKind {
        switch self {
        case .expiration24Hours: .expiration24Hours
        case .expiration6Hours: .expiration6Hours
        case .expirationAtExpiry: .expirationAtExpiry
        case .catalogUpdate: .catalogUpdate
        case .catalogNews: .catalogNews
        case .backgroundRefreshTip: .backgroundRefreshTip
        case .operationSucceeded: .operationSucceeded
        case .operationFailed: .operationFailed
        }
    }
}

/// A navigation destination only. It cannot encode an install, refresh, signing or other operation.
public enum NotificationRoutingIntent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case installedApplication(InstalledAppID)
    case catalogApplication(SourceAppID)
    case operationDetails(OperationID)
    case notificationSettings
    case none

    public var description: String { "NotificationRoutingIntent(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable context captured when an owner commits notification-worthy state.
public struct NotificationContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let generations: ContextGenerations
    public let sourceGeneration: SourceGeneration?
    public let notificationGeneration: NotificationGeneration

    public init(
        scope: Scope,
        generations: ContextGenerations,
        sourceGeneration: SourceGeneration? = nil,
        notificationGeneration: NotificationGeneration
    ) throws {
        guard (scope.accountID == nil || generations.account != nil),
              (scope.teamID == nil || generations.team != nil),
              (scope.deviceID == nil || generations.device != nil),
              (generations.account == nil || scope.accountID != nil),
              (generations.session == nil || scope.accountID != nil),
              (generations.team == nil || (scope.accountID != nil && scope.teamID != nil)),
              (generations.device == nil || scope.deviceID != nil),
              (generations.pairing == nil || scope.deviceID != nil),
              (sourceGeneration == nil || scope.sourceID != nil),
              (scope.sourceID == nil || sourceGeneration != nil),
              notificationGeneration.rawValue > 0 else {
            throw NotificationsContractFailure.invalid(scope)
        }
        self.scope = scope
        self.generations = generations
        self.sourceGeneration = sourceGeneration
        self.notificationGeneration = notificationGeneration
    }

    public var description: String { "NotificationContext(<redacted>)" }
    public var debugDescription: String { description }
}

public enum NotificationAuthorizationStatus: String, CaseIterable, Hashable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral
    case unknown
}

public enum NotificationPermission: String, CaseIterable, Hashable, Sendable {
    case alert
    case badge
    case sound
}

public enum AuthorizationRequestMode: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case observeCurrent
    case requestAfterUserAction(RequestID)

    public var description: String { "AuthorizationRequestMode(<redacted>)" }
    public var debugDescription: String { description }
}

/// An authorization query or foreground, user-initiated request. It is deliberately not persistable.
public struct AuthorizationRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let context: NotificationContext
    public let deadline: MonotonicDeadline
    public let mode: AuthorizationRequestMode
    public let interactionPolicy: InteractionPolicy

    public init(
        requestID: RequestID,
        context: NotificationContext,
        deadline: MonotonicDeadline,
        mode: AuthorizationRequestMode = .observeCurrent,
        interactionPolicy: InteractionPolicy = .foreground
    ) throws {
        if case .requestAfterUserAction = mode, interactionPolicy != .foreground {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.requestID = requestID
        self.context = context
        self.deadline = deadline
        self.mode = mode
        self.interactionPolicy = interactionPolicy
    }

    public func validate(
        currentContext: NotificationContext,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw NotificationsContractFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now) else { throw NotificationsContractFailure.expired(context.scope) }
        guard context == currentContext else { throw NotificationsContractFailure.stale(context.scope) }
    }

    public var description: String { "AuthorizationRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Fresh OS authorization state. A grant is a scheduling prerequisite, never a delivery receipt.
public struct AuthorizationObservation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let context: NotificationContext
    public let status: NotificationAuthorizationStatus
    public let permissions: Set<NotificationPermission>
    public let observedAt: MonotonicInstant
    public let evidence: RedactedEvidence

    public init(
        requestID: RequestID,
        context: NotificationContext,
        status: NotificationAuthorizationStatus,
        permissions: Set<NotificationPermission>,
        observedAt: MonotonicInstant,
        evidence: RedactedEvidence
    ) throws {
        let mayHavePermissions = status == .authorized || status == .provisional || status == .ephemeral
        guard (mayHavePermissions || permissions.isEmpty),
              evidence.level == .independentlyObserved || evidence.level == .cryptographicallyVerified else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.requestID = requestID
        self.context = context
        self.status = status
        self.permissions = permissions
        self.observedAt = observedAt
        self.evidence = evidence
    }

    public var canScheduleAlerts: Bool {
        (status == .authorized || status == .provisional || status == .ephemeral)
            && permissions.contains(.alert)
    }

    public func validate(
        for request: AuthorizationRequest,
        currentContext: NotificationContext,
        at now: MonotonicInstant
    ) throws {
        try request.validate(currentContext: currentContext, at: now)
        guard context == request.context,
              requestID == request.requestID,
              observedAt <= now,
              !request.deadline.isExpired(at: observedAt) else {
            throw NotificationsContractFailure.stale(request.context.scope)
        }
    }

    public var description: String { "AuthorizationObservation(<redacted>)" }
    public var debugDescription: String { description }
}

public enum NotificationScheduleEligibility: String, CaseIterable, Hashable, Sendable {
    case eligible
    case notDue
    case expired
}

/// Wall-clock interval for a pending OS request. Expiry is inclusive.
public struct NotificationScheduleConstraints: Hashable, Sendable {
    public let fireAt: Date
    public let expiresAt: Date

    public init(fireAt: Date, expiresAt: Date) throws {
        guard fireAt.timeIntervalSince1970.isFinite,
              expiresAt.timeIntervalSince1970.isFinite,
              expiresAt > fireAt else {
            throw NotificationsContractFailure.invalid()
        }
        self.fireAt = fireAt
        self.expiresAt = expiresAt
    }

    public func eligibility(at now: Date) -> NotificationScheduleEligibility {
        guard now.timeIntervalSince1970.isFinite else { return .expired }
        if now >= expiresAt { return .expired }
        return now < fireAt ? .notDue : .eligible
    }
}

/// Typed subject evidence prevents an opaque shared subject ID from being paired with another owner's scope.
public enum NotificationSubjectReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case installedApplication(InstalledApplicationRevisionBinding)
    case catalogApplication(sourceID: SourceID, applicationID: SourceAppID, revision: CatalogRevision)
    case catalogNews(revision: CatalogRevision, article: SHA256Digest)
    case device(DeviceID)
    case operation(OperationIdentity)

    public var identifier: NotificationSubjectID {
        switch self {
        case .installedApplication(let binding):
            .installedApplication(binding.installedApplicationID)
        case .catalogApplication(_, let applicationID, _):
            .sourceApplication(applicationID)
        case .catalogNews(let revision, let article):
            .catalogNews(sourceID: revision.sourceID, article: article)
        case .device(let deviceID):
            .device(deviceID)
        case .operation(let identity):
            .operation(identity.operationID)
        }
    }

    fileprivate func isValid(in context: NotificationContext) -> Bool {
        switch self {
        case .installedApplication(let binding):
            return context.scope.deviceID == binding.key.deviceID
                && context.scope.appID == .installed(binding.key)
        case .catalogApplication(let sourceID, _, let revision):
            guard context.scope.sourceID == sourceID,
                  context.sourceGeneration == revision.sourceGeneration,
                  revision.sourceID == sourceID else { return false }
            if case .catalog(let key) = context.scope.appID {
                return key.sourceID == sourceID
            }
            return true
        case .catalogNews(let revision, _):
            return context.scope.appID == nil && context.scope.sourceID == revision.sourceID
                && context.sourceGeneration == revision.sourceGeneration
        case .device(let deviceID):
            return context.scope.deviceID == deviceID
        case .operation:
            return true
        }
    }

    public var description: String { "NotificationSubjectReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// A bounded, secret-free description of one stable notification request.
public struct NotificationRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: NotificationID
    public let idempotencyKey: RequestID
    public let context: NotificationContext
    public let subject: NotificationSubjectReference
    public let kind: NotificationKind
    public let copy: NotificationCopy
    public let routingIntent: NotificationRoutingIntent
    public let requiredPermissions: Set<NotificationPermission>
    public let schedule: NotificationScheduleConstraints
    public let deadline: MonotonicDeadline

    public init(
        id: NotificationID,
        idempotencyKey: RequestID,
        context: NotificationContext,
        subject: NotificationSubjectReference,
        kind: NotificationKind,
        copy: NotificationCopy,
        routingIntent: NotificationRoutingIntent,
        requiredPermissions: Set<NotificationPermission> = [.alert],
        schedule: NotificationScheduleConstraints,
        deadline: MonotonicDeadline
    ) throws {
        guard id.installationID == context.scope.installationID,
              id.kind == kind.identifier,
              id.eventGeneration == context.notificationGeneration,
              id.subjectID == subject.identifier,
              subject.isValid(in: context),
              copy.kind == kind,
              !requiredPermissions.isEmpty,
              Self.subjectIsValid(id.subjectID, category: kind.category),
              Self.routeIsValid(routingIntent, subject: id.subjectID, category: kind.category) else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.id = id
        self.idempotencyKey = idempotencyKey
        self.context = context
        self.subject = subject
        self.kind = kind
        self.copy = copy
        self.routingIntent = routingIntent
        self.requiredPermissions = requiredPermissions
        self.schedule = schedule
        self.deadline = deadline
    }

    public func validate(
        currentContext: NotificationContext,
        authorizationRequest: AuthorizationRequest,
        authorization: AuthorizationObservation,
        currentNotificationGeneration: NotificationGeneration,
        at now: MonotonicInstant,
        wallClock: Date
    ) throws -> NotificationScheduleEligibility {
        if Task.isCancelled { throw NotificationsContractFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now) else { throw NotificationsContractFailure.expired(context.scope) }
        guard context == currentContext,
              currentNotificationGeneration == id.eventGeneration,
              authorization.context == context,
              authorizationRequest.context == context else {
            throw NotificationsContractFailure.stale(context.scope)
        }
        try authorization.validate(
            for: authorizationRequest,
            currentContext: currentContext,
            at: now
        )
        let eligibility = schedule.eligibility(at: wallClock)
        if eligibility == .expired { throw NotificationsContractFailure.expired(context.scope) }
        return eligibility
    }

    public func isAuthorized(by observation: AuthorizationObservation) -> Bool {
        observation.context == context
            && (observation.status == .authorized
                || observation.status == .provisional
                || observation.status == .ephemeral)
            && requiredPermissions.isSubset(of: observation.permissions)
    }

    public var description: String { "NotificationRequest(<redacted>)" }
    public var debugDescription: String { description }

    private static func subjectIsValid(
        _ subject: NotificationSubjectID,
        category: NotificationCategory
    ) -> Bool {
        switch (category, subject) {
        case (.expirationWarning, .installedApplication(_)):
            return true
        case (.catalogUpdate, .sourceApplication(_)), (.catalogNews, .sourceApplication(_)),
             (.catalogNews, .catalogNews(_, _)):
            return true
        case (.operationOutcome, .operation(_)):
            return true
        case (.backgroundRefreshTip, .device(_)), (.backgroundRefreshTip, .installedApplication(_)),
             (.backgroundRefreshTip, .source(_)), (.backgroundRefreshTip, .sourceApplication(_)):
            return true
        default:
            return false
        }
    }

    private static func routeIsValid(
        _ route: NotificationRoutingIntent,
        subject: NotificationSubjectID,
        category: NotificationCategory
    ) -> Bool {
        switch (route, subject) {
        case (.installedApplication(let routeID), .installedApplication(let subjectID)):
            return routeID == subjectID
        case (.catalogApplication(let routeID), .sourceApplication(let subjectID)):
            return routeID == subjectID
        case (.operationDetails(let routeID), .operation(let subjectID)):
            return routeID == subjectID && category == .operationOutcome
        case (.notificationSettings, _):
            return category == .backgroundRefreshTip
        case (.none, _):
            return true
        default:
            return false
        }
    }
}

/// Owner state that caused a notification. Operation outcomes require the exact committed attempt receipt.
public enum NotificationOperationOutcome: String, CaseIterable, Hashable, Sendable {
    case succeeded
    case failed
}

public enum NotificationCommittedEvent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case installedApplication(InstalledApplicationRevisionBinding)
    case catalog(sourceID: SourceID, applicationID: SourceAppID, revision: CatalogRevision)
    case catalogNews(revision: CatalogRevision, article: SHA256Digest)
    case operation(
        identity: OperationIdentity,
        kind: OperationKind,
        outcome: NotificationOperationOutcome,
        receipt: OperationCommitReceipt
    )

    public var description: String { "NotificationCommittedEvent(<redacted>)" }
    public var debugDescription: String { description }
}

/// A single owner-committed change and its idempotent desired schedules.
public struct NotificationEvent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRequests = 32

    public let idempotencyKey: RequestID
    public let context: NotificationContext
    public let committedEvent: NotificationCommittedEvent
    public let authorizationRequest: AuthorizationRequest
    public let authorization: AuthorizationObservation
    public let requests: [NotificationRequest]

    public init(
        idempotencyKey: RequestID,
        context: NotificationContext,
        committedEvent: NotificationCommittedEvent,
        authorizationRequest: AuthorizationRequest,
        authorization: AuthorizationObservation,
        requests: [NotificationRequest]
    ) throws {
        guard !requests.isEmpty,
              requests.count <= Self.maximumRequests,
              authorizationRequest.context == context,
              authorization.requestID == authorizationRequest.requestID,
              authorization.context == context,
              authorization.observedAt < authorizationRequest.deadline.instant,
              Self.hasUniqueKeys(requests),
              requests.allSatisfy({ $0.context == context }),
              Self.requestsMatch(committedEvent, requests: requests) else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.idempotencyKey = idempotencyKey
        self.context = context
        self.committedEvent = committedEvent
        self.authorizationRequest = authorizationRequest
        self.authorization = authorization
        self.requests = requests
    }

    public func validate(
        currentContext: NotificationContext,
        currentNotificationGeneration: NotificationGeneration,
        at now: MonotonicInstant,
        wallClock: Date
    ) throws {
        if Task.isCancelled { throw NotificationsContractFailure.cancelled(context.scope) }
        guard currentContext == context,
              currentNotificationGeneration == context.notificationGeneration else {
            throw NotificationsContractFailure.stale(context.scope)
        }
        try authorization.validate(
            for: authorizationRequest,
            currentContext: currentContext,
            at: now
        )
        for request in requests {
            _ = try request.validate(
                currentContext: currentContext,
                authorizationRequest: authorizationRequest,
                authorization: authorization,
                currentNotificationGeneration: currentNotificationGeneration,
                at: now,
                wallClock: wallClock
            )
        }
    }

    public var description: String { "NotificationEvent(<redacted>)" }
    public var debugDescription: String { description }

    private static func hasUniqueKeys(_ requests: [NotificationRequest]) -> Bool {
        Set(requests.map(\.id)).count == requests.count
            && Set(requests.map(\.idempotencyKey)).count == requests.count
    }

    private static func requestsMatch(
        _ event: NotificationCommittedEvent,
        requests: [NotificationRequest]
    ) -> Bool {
        switch event {
        case .installedApplication(let binding):
            return requests.allSatisfy {
                $0.kind.category == .expirationWarning
                    && $0.subject == .installedApplication(binding)
            }
        case .catalog(let sourceID, let applicationID, let revision):
            guard revision.sourceID == sourceID else { return false }
            return requests.allSatisfy {
                ($0.kind.category == .catalogUpdate || $0.kind.category == .catalogNews)
                    && $0.subject == .catalogApplication(
                        sourceID: sourceID,
                        applicationID: applicationID,
                        revision: revision
                    )
            }
        case .catalogNews(let revision, let article):
            return requests.allSatisfy {
                $0.kind == .catalogNews && $0.subject == .catalogNews(revision: revision, article: article)
            }
        case .operation(let identity, _, let outcome, let receipt):
            guard receipt.operationID == identity.operationID,
                  receipt.attemptID == identity.attemptID else { return false }
            return requests.allSatisfy {
                $0.kind.category == .operationOutcome
                    && $0.kind == (outcome == .succeeded ? .operationSucceeded : .operationFailed)
                    && $0.subject == .operation(identity)
            }
        }
    }
}

/// Desired notification state for one frozen scope and owner revision. Empty projections revoke pending items.
public struct NotificationProjection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumRequests = 128

    public let idempotencyKey: RequestID
    public let context: NotificationContext
    public let revision: ProjectionRevision
    public let authorizationRequest: AuthorizationRequest
    public let authorization: AuthorizationObservation
    public let requests: [NotificationRequest]
    public let deadline: MonotonicDeadline

    public init(
        idempotencyKey: RequestID,
        context: NotificationContext,
        revision: ProjectionRevision,
        authorizationRequest: AuthorizationRequest,
        authorization: AuthorizationObservation,
        requests: [NotificationRequest],
        deadline: MonotonicDeadline
    ) throws {
        guard requests.count <= Self.maximumRequests,
              authorizationRequest.context == context,
              authorization.requestID == authorizationRequest.requestID,
              authorization.context == context,
              authorization.observedAt < authorizationRequest.deadline.instant,
              Set(requests.map(\.id)).count == requests.count,
              Set(requests.map(\.idempotencyKey)).count == requests.count,
              requests.allSatisfy({ $0.context == context }) else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.idempotencyKey = idempotencyKey
        self.context = context
        self.revision = revision
        self.authorizationRequest = authorizationRequest
        self.authorization = authorization
        self.requests = requests
        self.deadline = deadline
    }

    public func validate(
        currentContext: NotificationContext,
        currentRevision: ProjectionRevision,
        currentNotificationGeneration: NotificationGeneration,
        at now: MonotonicInstant,
        wallClock: Date
    ) throws {
        if Task.isCancelled { throw NotificationsContractFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now) else { throw NotificationsContractFailure.expired(context.scope) }
        guard currentContext == context,
              currentRevision == revision,
              currentNotificationGeneration == context.notificationGeneration else {
            throw NotificationsContractFailure.stale(context.scope)
        }
        try authorization.validate(
            for: authorizationRequest,
            currentContext: currentContext,
            at: now
        )
        for request in requests {
            _ = try request.validate(
                currentContext: currentContext,
                authorizationRequest: authorizationRequest,
                authorization: authorization,
                currentNotificationGeneration: currentNotificationGeneration,
                at: now,
                wallClock: wallClock
            )
        }
    }

    public var description: String { "NotificationProjection(<redacted>)" }
    public var debugDescription: String { description }
}

public enum NotificationDeliveryState: String, CaseIterable, Hashable, Sendable {
    case notObserved
    case unknown
    case presented
    case opened
    case dismissed
}

/// Delivery observations are kept distinct from the OS acknowledgement that a request was scheduled.
public struct NotificationDeliveryObservation: Hashable, Sendable {
    public let state: NotificationDeliveryState
    public let evidence: RedactedEvidence

    public init(state: NotificationDeliveryState, evidence: RedactedEvidence) throws {
        let requiresIndependentEvidence = state == .presented || state == .opened || state == .dismissed
        guard !requiresIndependentEvidence
                || evidence.level == .independentlyObserved
                || evidence.level == .cryptographicallyVerified else {
            throw NotificationsContractFailure.invalid()
        }
        self.state = state
        self.evidence = evidence
    }

    private init(state: NotificationDeliveryState, evidence: RedactedEvidence, unobserved: Void) {
        self.state = state
        self.evidence = evidence
        _ = unobserved
    }

    public static let unobserved = Self(
        state: .notObserved,
        evidence: RedactedEvidence(level: .claim),
        unobserved: ()
    )

    public static func unknown(evidence: RedactedEvidence = RedactedEvidence(level: .claim)) -> Self {
        Self(state: .unknown, evidence: evidence, unobserved: ())
    }
}

public enum NotificationScheduleOutcome: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case scheduled(RedactedEvidence)
    case notAuthorized
    case expired
    case rejected(Failure)
    case unknown(Failure)
    case cancelledBeforeScheduling

    public var description: String { "NotificationScheduleOutcome(<redacted>)" }
    public var debugDescription: String { description }
}

public struct NotificationScheduleItem: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let notificationID: NotificationID
    public let idempotencyKey: RequestID
    public let outcome: NotificationScheduleOutcome
    public let delivery: NotificationDeliveryObservation

    public init(
        notificationID: NotificationID,
        idempotencyKey: RequestID,
        outcome: NotificationScheduleOutcome,
        delivery: NotificationDeliveryObservation = .unobserved
    ) throws {
        switch outcome {
        case .scheduled(let evidence):
            guard evidence.level == .serviceAcknowledged
                    || evidence.level == .independentlyObserved
                    || evidence.level == .cryptographicallyVerified else {
                throw NotificationsContractFailure.invalid()
            }
        case .unknown(let failure):
            guard failure.effectCertainty == .unknown || failure.effectCertainty == .partial else {
                throw NotificationsContractFailure.invalid(failure.scope)
            }
        case .rejected(let failure):
            guard failure.effectCertainty != .unknown && failure.effectCertainty != .partial,
                  delivery.state == .notObserved || delivery.state == .unknown else {
                throw NotificationsContractFailure.invalid(failure.scope)
            }
        case .notAuthorized, .expired, .cancelledBeforeScheduling:
            guard delivery.state == .notObserved || delivery.state == .unknown else {
                throw NotificationsContractFailure.invalid()
            }
        }
        self.notificationID = notificationID
        self.idempotencyKey = idempotencyKey
        self.outcome = outcome
        self.delivery = delivery
    }

    public var description: String { "NotificationScheduleItem(<redacted>)" }
    public var debugDescription: String { description }
}

/// Validated one-to-one response for an apply/reconcile request; scheduled never means presented.
public struct NotificationScheduleReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let context: NotificationContext
    public let requestID: RequestID
    public let items: [NotificationScheduleItem]

    public init(
        context: NotificationContext,
        requestID: RequestID,
        expectedNotificationIDs: Set<NotificationID>,
        items: [NotificationScheduleItem]
    ) throws {
        let resultIDs = Set(items.map(\.notificationID))
        guard resultIDs.count == items.count,
              Set(items.map(\.idempotencyKey)).count == items.count,
              resultIDs == expectedNotificationIDs,
              items.allSatisfy({ $0.notificationID.installationID == context.scope.installationID
                  && $0.notificationID.eventGeneration == context.notificationGeneration }) else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.context = context
        self.requestID = requestID
        self.items = items
    }

    public func validate(for event: NotificationEvent) throws {
        guard context == event.context,
              requestID == event.idempotencyKey,
              itemsMatch(event.requests) else {
            throw NotificationsContractFailure.stale(event.context.scope)
        }
    }

    public func validate(for projection: NotificationProjection) throws {
        guard context == projection.context,
              requestID == projection.idempotencyKey,
              itemsMatch(projection.requests) else {
            throw NotificationsContractFailure.stale(projection.context.scope)
        }
    }

    public var hasUnknownOutcome: Bool {
        hasUnknownScheduleOutcome || hasUnknownDeliveryOutcome
    }

    public var hasUnknownScheduleOutcome: Bool {
        items.contains { if case .unknown = $0.outcome { return true }; return false }
    }

    public var hasUnknownDeliveryOutcome: Bool {
        items.contains { $0.delivery.state == .unknown }
    }

    private func itemsMatch(_ requests: [NotificationRequest]) -> Bool {
        let requestKeys = Dictionary(uniqueKeysWithValues: requests.map { ($0.id, $0.idempotencyKey) })
        return items.count == requestKeys.count
            && items.allSatisfy { requestKeys[$0.notificationID] == $0.idempotencyKey }
    }

    public var description: String { "NotificationScheduleReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

public enum NotificationInteractionAction: String, CaseIterable, Hashable, Sendable {
    case open
    case dismiss
}

/// Stable callback deduplication key. Replaying the same notification action has equal identity.
public struct NotificationInteractionIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let notificationID: NotificationID
    public let action: NotificationInteractionAction

    public init(notificationID: NotificationID, action: NotificationInteractionAction) {
        self.notificationID = notificationID
        self.action = action
    }

    public var description: String { "NotificationInteractionIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

/// A callback can request navigation after revalidation; it carries no authority to start work.
public struct NotificationInteraction: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: NotificationInteractionIdentity
    public let context: NotificationContext
    public let occurredAt: MonotonicInstant
    public let deadline: MonotonicDeadline

    public init(
        identity: NotificationInteractionIdentity,
        context: NotificationContext,
        occurredAt: MonotonicInstant,
        deadline: MonotonicDeadline
    ) throws {
        guard identity.notificationID.installationID == context.scope.installationID,
              identity.notificationID.eventGeneration == context.notificationGeneration else {
            throw NotificationsContractFailure.invalid(context.scope)
        }
        self.identity = identity
        self.context = context
        self.occurredAt = occurredAt
        self.deadline = deadline
    }

    public func routingIntent(
        for request: NotificationRequest,
        currentContext: NotificationContext,
        currentNotificationGeneration: NotificationGeneration,
        activeNotificationIDs: Set<NotificationID>,
        consumedInteractions: Set<NotificationInteractionIdentity> = [],
        at now: MonotonicInstant,
        wallClock: Date
    ) throws -> NotificationRoutingIntent {
        if Task.isCancelled { throw NotificationsContractFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now),
              !request.deadline.isExpired(at: now) else {
            throw NotificationsContractFailure.expired(context.scope)
        }
        guard context == currentContext,
              request.context == context,
              identity.notificationID == request.id,
              currentNotificationGeneration == request.id.eventGeneration,
              activeNotificationIDs.contains(request.id),
              !consumedInteractions.contains(identity),
              occurredAt <= now,
              request.schedule.eligibility(at: wallClock) == .eligible else {
            throw NotificationsContractFailure.stale(context.scope)
        }
        return identity.action == .open ? request.routingIntent : .none
    }

    public var description: String { "NotificationInteraction(<redacted>)" }
    public var debugDescription: String { description }
}

/// Domain port for permission observation and desired OS notification scheduling.
public protocol NotificationsPort: Sendable {
    func authorization(_ request: AuthorizationRequest) async throws -> AuthorizationObservation
    func apply(_ event: NotificationEvent) async throws -> NotificationScheduleReceipt
    func reconcile(_ desired: NotificationProjection) async throws -> NotificationScheduleReceipt
    /// Idempotently removes pending OS requests. It cannot undo a notification already presented to a user.
    func cancel(_ ids: Set<NotificationID>) async throws
}
