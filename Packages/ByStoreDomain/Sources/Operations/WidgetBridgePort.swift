import Foundation

private enum WidgetBridgeFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        phase: FailurePhase = .validating,
        certainty: EffectCertainty = .unavailable,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: phase,
                retry: retry,
                effectCertainty: certainty,
                recoveryAction: recovery
            ),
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
            phase: .observing,
            retry: .newAttempt,
            recovery: .startNewAttempt,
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
            domain: .system,
            retry: .userAction,
            recovery: .chooseSupportedCapability,
            scope: scope
        )
    }

    static func conflict(_ scope: Scope? = nil) -> Failure {
        make(
            .integrityFailure,
            domain: .persistence,
            recovery: .reconcileEffect,
            scope: scope
        )
    }
}

private func widgetDateIsValid(_ date: Date) -> Bool {
    date.timeIntervalSince1970.isFinite
}

private func widgetTextIsValid(_ value: String, maximumUTF8Count: Int) -> Bool {
    !value.isEmpty
        && value.utf8.count <= maximumUTF8Count
        && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
}

private func widgetVersionIsValid(_ version: ReleaseVersion) -> Bool {
    widgetTextIsValid(version.rawValue, maximumUTF8Count: 64)
}

private func widgetGenerationsFit(_ generations: ContextGenerations, scope: Scope) -> Bool {
    (generations.account == nil || scope.accountID != nil)
        && (generations.session == nil || scope.accountID != nil)
        && (generations.team == nil || (scope.accountID != nil && scope.teamID != nil))
        && (generations.device == nil || scope.deviceID != nil)
        && (generations.pairing == nil || scope.deviceID != nil)
}

private func widgetScope(_ child: Scope, isWithin parent: Scope) -> Bool {
    guard child.installationID == parent.installationID else { return false }
    if let account = parent.accountID, child.accountID != account { return false }
    if let team = parent.teamID, child.teamID != team { return false }
    if let device = parent.deviceID, child.deviceID != device { return false }
    if let app = parent.appID, child.appID != app { return false }
    if let source = parent.sourceID, child.sourceID != source { return false }
    return true
}

private func widgetGenerations(_ child: ContextGenerations, match parent: ContextGenerations) -> Bool {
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

/// App-owner isolation context. It is deliberately not Codable and must never be copied into
/// the independently versioned widget wire DTO.
public struct WidgetProjectionContext: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: Scope
    public let scopeGeneration: ScopeGeneration
    public let generations: ContextGenerations

    public init(
        scope: Scope,
        scopeGeneration: ScopeGeneration,
        generations: ContextGenerations
    ) throws {
        guard widgetGenerationsFit(generations, scope: scope) else {
            throw WidgetBridgeFailure.invalid(scope)
        }
        self.scope = scope
        self.scopeGeneration = scopeGeneration
        self.generations = generations
    }

    public func validate(currentContext: Self) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(scope) }
        guard self == currentContext else { throw WidgetBridgeFailure.stale(scope) }
    }

    public var description: String { "WidgetProjectionContext(<redacted>)" }
    public var debugDescription: String { description }
}

/// One-line, bounded display text. Diagnostics redact the underlying presentation value.
public struct WidgetPresentationText: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumUTF8Count = 160
    public let value: String

    public init(_ value: String) throws {
        guard widgetTextIsValid(value, maximumUTF8Count: Self.maximumUTF8Count) else {
            throw WidgetBridgeFailure.invalid()
        }
        self.value = value
    }

    public var description: String { "WidgetPresentationText(<redacted>)" }
    public var debugDescription: String { description }
}

/// A digest-addressed icon. No path, URL, image bytes, or container identifier crosses Domain.
public struct WidgetIconReference: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumPixelDimension: UInt16 = 1_024
    public let digest: SHA256Digest
    public let pixelWidth: UInt16
    public let pixelHeight: UInt16

    public init(digest: SHA256Digest, pixelWidth: UInt16, pixelHeight: UInt16) throws {
        guard pixelWidth > 0,
              pixelHeight > 0,
              pixelWidth <= Self.maximumPixelDimension,
              pixelHeight <= Self.maximumPixelDimension else {
            throw WidgetBridgeFailure.invalid()
        }
        self.digest = digest
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var description: String { "WidgetIconReference(<redacted>)" }
    public var debugDescription: String { description }
}

/// The four iOS widget families accepted by CON-M16. tvOS Top Shelf is a separate target.
public enum WidgetKind: String, CaseIterable, Hashable, Sendable {
    case appDetail
    case lockScreenIcon
    case lockScreenText
    case activeApplications

    fileprivate var requiresSelectedApplication: Bool {
        switch self {
        case .appDetail, .lockScreenIcon, .lockScreenText:
            true
        case .activeApplications:
            false
        }
    }

    fileprivate var supportsPagination: Bool {
        self == .activeApplications
    }
}

public enum WidgetProjectionFreshness: String, CaseIterable, Hashable, Sendable {
    case current
    case stale
    case futureDated
}

public enum WidgetFreshnessRequirement: String, CaseIterable, Hashable, Sendable {
    case currentOnly
    case allowStaleDisplay
}

public enum WidgetApplicationActivity: String, CaseIterable, Hashable, Sendable {
    case active
    case inactive
    case expired
    case unknown
}

public enum WidgetUpdateStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case current
    case available(ReleaseVersion)
    case checking
    case unknown
    case unavailable

    public var description: String { "WidgetUpdateStatus(<redacted>)" }
    public var debugDescription: String { description }
}

/// A sanitized installed-app row. The key and revision are app-side validation inputs; the
/// M01 mapper must select only the approved fields for the widget wire schema.
public struct WidgetApplicationSnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installedApplicationID: InstalledAppID
    public let key: InstalledApplicationKey
    public let revision: InstalledApplicationRevision
    public let displayName: WidgetPresentationText
    public let icon: WidgetIconReference?
    public let installedVersion: ReleaseVersion?
    public let expiresAt: Date?
    public let activity: WidgetApplicationActivity
    public let updateStatus: WidgetUpdateStatus

    public init(
        installedApplicationID: InstalledAppID,
        key: InstalledApplicationKey,
        revision: InstalledApplicationRevision,
        displayName: WidgetPresentationText,
        icon: WidgetIconReference? = nil,
        installedVersion: ReleaseVersion? = nil,
        expiresAt: Date? = nil,
        activity: WidgetApplicationActivity,
        updateStatus: WidgetUpdateStatus
    ) throws {
        guard installedVersion.map(widgetVersionIsValid) ?? true,
              expiresAt.map(widgetDateIsValid) ?? true else {
            throw WidgetBridgeFailure.invalid()
        }
        if case .available(let version) = updateStatus, !widgetVersionIsValid(version) {
            throw WidgetBridgeFailure.invalid()
        }

        self.installedApplicationID = installedApplicationID
        self.key = key
        self.revision = revision
        self.displayName = displayName
        self.icon = icon
        self.installedVersion = installedVersion
        self.expiresAt = expiresAt
        self.activity = activity
        self.updateStatus = updateStatus
    }

    fileprivate func validate(in context: WidgetProjectionContext, generatedAt: Date) throws {
        guard context.scope.deviceID == nil || context.scope.deviceID == key.deviceID else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        if case .installed(let scopedKey) = context.scope.appID, scopedKey != key {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        switch activity {
        case .active:
            guard expiresAt.map({ $0 > generatedAt }) ?? true else {
                throw WidgetBridgeFailure.invalid(context.scope)
            }
        case .expired:
            guard let expiresAt, expiresAt <= generatedAt else {
                throw WidgetBridgeFailure.invalid(context.scope)
            }
        case .inactive, .unknown:
            break
        }
    }

    public var description: String { "WidgetApplicationSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public enum WidgetPublicIssue: String, CaseIterable, Hashable, Sendable {
    case applicationExpired
    case updateCheckUnavailable
    case refreshUnavailable
    case operationNeedsAttention
    case operationOutcomeUnknown
    case snapshotStale
    case setupRequired
}

public enum WidgetProjectionCondition: String, CaseIterable, Hashable, Sendable {
    case current
    case partial
    case unknown
    case unavailable
}

/// Terminal success is only displayable with a matching committed receipt and confirmed certainty.
/// Failure text is a closed code; raw errors and backend messages are intentionally excluded.
public struct WidgetOperationSummary: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: OperationIdentity
    public let kind: OperationKind
    public let state: OperationState
    public let certainty: EffectCertainty
    public let scope: Scope
    public let scopeGeneration: ScopeGeneration
    public let generations: ContextGenerations
    /// The complete committed evidence is retained for exact projection persistence.
    /// A receipt remains evidence of the app operation only; it does not authorize widget actions.
    public let commitReceipt: OperationCommitReceipt?
    public let committedAt: Date?
    public let issue: WidgetPublicIssue?

    public init(
        identity: OperationIdentity,
        kind: OperationKind,
        state: OperationState,
        certainty: EffectCertainty,
        scope: Scope,
        scopeGeneration: ScopeGeneration,
        generations: ContextGenerations,
        commitReceipt: OperationCommitReceipt? = nil,
        issue: WidgetPublicIssue? = nil
    ) throws {
        guard widgetGenerationsFit(generations, scope: scope),
              commitReceipt.map({
                  $0.operationID == identity.operationID && $0.attemptID == identity.attemptID
              }) ?? true else {
            throw WidgetBridgeFailure.invalid(scope)
        }
        if state == .succeeded {
            guard certainty == .confirmed, commitReceipt != nil, issue == nil else {
                throw WidgetBridgeFailure.invalid(scope)
            }
        } else {
            guard commitReceipt == nil else { throw WidgetBridgeFailure.invalid(scope) }
        }
        if state == .recoveryRequired {
            guard certainty == .unknown || certainty == .partial else {
                throw WidgetBridgeFailure.invalid(scope)
            }
        }
        guard issue != .operationOutcomeUnknown || certainty == .unknown || certainty == .partial else {
            throw WidgetBridgeFailure.invalid(scope)
        }

        self.identity = identity
        self.kind = kind
        self.state = state
        self.certainty = certainty
        self.scope = scope
        self.scopeGeneration = scopeGeneration
        self.generations = generations
        self.commitReceipt = commitReceipt
        self.committedAt = commitReceipt?.committedAt
        self.issue = issue
    }

    fileprivate func validate(in context: WidgetProjectionContext) throws {
        guard widgetScope(scope, isWithin: context.scope),
              scopeGeneration == context.scopeGeneration,
              widgetGenerations(generations, match: context.generations) else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
    }

    public var description: String { "WidgetOperationSummary(<redacted>)" }
    public var debugDescription: String { description }
}

public enum WidgetRefreshSchedulingState: String, CaseIterable, Hashable, Sendable {
    case scheduled
    case notScheduled
    case running
    case unknown
    case unavailable
}

public struct WidgetRefreshSummary: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let schedulingState: WidgetRefreshSchedulingState
    public let nextScheduledAt: Date?
    public let lastOperation: WidgetOperationSummary?

    public init(
        schedulingState: WidgetRefreshSchedulingState,
        nextScheduledAt: Date? = nil,
        lastOperation: WidgetOperationSummary? = nil
    ) throws {
        guard nextScheduledAt.map(widgetDateIsValid) ?? true,
              (schedulingState == .scheduled) == (nextScheduledAt != nil) else {
            throw WidgetBridgeFailure.invalid()
        }
        self.schedulingState = schedulingState
        self.nextScheduledAt = nextScheduledAt
        self.lastOperation = lastOperation
    }

    fileprivate func validate(in context: WidgetProjectionContext) throws {
        try lastOperation?.validate(in: context)
    }

    public var description: String { "WidgetRefreshSummary(<redacted>)" }
    public var debugDescription: String { description }
}

public enum WidgetActionKind: String, CaseIterable, Hashable, Sendable {
    case openApplication
    case openActiveApplications
    case openUpdates
    case openRefreshConfirmation

    public var isNavigationOnly: Bool { true }

    fileprivate var requiresApplicationSelection: Bool {
        self == .openApplication
    }
}

public enum WidgetActionSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case none
    case installedApplication(InstalledAppID)

    public var description: String { "WidgetActionSelection(<redacted>)" }
    public var debugDescription: String { description }
}

public enum WidgetReloadReason: String, CaseIterable, Hashable, Sendable {
    case projectionChanged
    case expiryTransition
    case staleSnapshot
    case userRequested
}

/// Data-only reload/timeline intent. Repeated request IDs must be exact idempotent duplicates.
public struct WidgetReloadIntent: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumDeferral: TimeInterval = 7 * 24 * 60 * 60
    public let requestID: RequestID
    public let context: WidgetProjectionContext
    public let projectionIdentity: WidgetProjectionIdentity
    public let reason: WidgetReloadReason
    public let notBefore: Date
    public let expiresAt: Date

    public init(
        requestID: RequestID,
        context: WidgetProjectionContext,
        projectionIdentity: WidgetProjectionIdentity,
        reason: WidgetReloadReason,
        notBefore: Date,
        expiresAt: Date
    ) throws {
        guard widgetDateIsValid(notBefore),
              widgetDateIsValid(expiresAt),
              expiresAt > notBefore,
              expiresAt.timeIntervalSince(notBefore) <= Self.maximumDeferral else {
            throw WidgetBridgeFailure.invalid(context.scope)
        }
        self.requestID = requestID
        self.context = context
        self.projectionIdentity = projectionIdentity
        self.reason = reason
        self.notBefore = notBefore
        self.expiresAt = expiresAt
    }

    public func validate(for projection: WidgetProjection, at now: Date) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        guard projection.context == context, projection.identity == projectionIdentity else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        guard widgetDateIsValid(now), now < expiresAt else {
            throw WidgetBridgeFailure.expired(context.scope)
        }
    }

    public func validateIdempotentDuplicate(of existing: Self) throws {
        guard requestID == existing.requestID else { throw WidgetBridgeFailure.invalid(context.scope) }
        guard self == existing else { throw WidgetBridgeFailure.conflict(context.scope) }
    }

    public var description: String { "WidgetReloadIntent(<redacted>)" }
    public var debugDescription: String { description }
}

/// A committed, immutable app-side view. It is deliberately non-Codable: M01 maps only the
/// allowlisted presentation fields to the independent P20 wire DTO. The widget never receives
/// this Domain value, its owner Scope, operation IDs, or failures.
public struct WidgetProjection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let currentSchemaVersion: UInt32 = 1
    public static let maximumFreshnessInterval: TimeInterval = 7 * 24 * 60 * 60
    public static let maximumApplications = 256
    public static let maximumOperations = 32
    public static let maximumIssues = 16

    public let identity: WidgetProjectionIdentity
    public let context: WidgetProjectionContext
    public let generatedAt: Date
    public let expiresAt: Date
    public let condition: WidgetProjectionCondition
    public let applications: [WidgetApplicationSnapshot]
    public let operations: [WidgetOperationSummary]
    public let refresh: WidgetRefreshSummary
    public let issues: [WidgetPublicIssue]
    public let supportedActions: Set<WidgetActionKind>
    public let reloadIntent: WidgetReloadIntent?

    public init(
        identity: WidgetProjectionIdentity,
        context: WidgetProjectionContext,
        generatedAt: Date,
        expiresAt: Date,
        condition: WidgetProjectionCondition,
        applications: [WidgetApplicationSnapshot],
        operations: [WidgetOperationSummary],
        refresh: WidgetRefreshSummary,
        issues: [WidgetPublicIssue] = [],
        supportedActions: Set<WidgetActionKind>,
        reloadIntent: WidgetReloadIntent? = nil
    ) throws {
        guard identity.schemaVersion == Self.currentSchemaVersion,
              identity.revision.rawValue > 0,
              widgetDateIsValid(generatedAt),
              widgetDateIsValid(expiresAt),
              expiresAt > generatedAt,
              expiresAt.timeIntervalSince(generatedAt) <= Self.maximumFreshnessInterval,
              applications.count <= Self.maximumApplications,
              operations.count <= Self.maximumOperations,
              issues.count <= Self.maximumIssues,
              Set(applications.map(\.installedApplicationID)).count == applications.count,
              Set(applications.map(\.key)).count == applications.count,
              Set(operations.map(\.identity)).count == operations.count,
              Set(issues).count == issues.count else {
            throw WidgetBridgeFailure.invalid(context.scope)
        }
        for application in applications {
            try application.validate(in: context, generatedAt: generatedAt)
        }
        for operation in operations {
            try operation.validate(in: context)
        }
        try refresh.validate(in: context)
        if let reloadIntent {
            guard reloadIntent.context == context,
                  reloadIntent.projectionIdentity == identity,
                  reloadIntent.expiresAt <= expiresAt else {
                throw WidgetBridgeFailure.invalid(context.scope)
            }
        }

        self.identity = identity
        self.context = context
        self.generatedAt = generatedAt
        self.expiresAt = expiresAt
        self.condition = condition
        self.applications = applications
        self.operations = operations
        self.refresh = refresh
        self.issues = issues
        self.supportedActions = supportedActions
        self.reloadIntent = reloadIntent
    }

    public func freshness(at now: Date) -> WidgetProjectionFreshness {
        guard widgetDateIsValid(now) else { return .futureDated }
        if now < generatedAt { return .futureDated }
        return now < expiresAt ? .current : .stale
    }

    /// Publication is a compare-and-swap of one complete generation using the caller's
    /// authoritative validation time. A future-dated generation is stale; an expired one
    /// exceeds its deadline. Duplicate revisions require exact equality at the owner.
    public func validateForPublication(expectedRevision: UInt64, at now: Date) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        guard widgetDateIsValid(now) else {
            throw WidgetBridgeFailure.expired(context.scope)
        }
        switch freshness(at: now) {
        case .futureDated:
            throw WidgetBridgeFailure.stale(context.scope)
        case .stale:
            throw WidgetBridgeFailure.expired(context.scope)
        case .current:
            break
        }
        let (nextRevision, overflowed) = expectedRevision.addingReportingOverflow(1)
        guard !overflowed, identity.revision.rawValue == nextRevision else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
    }

    public func validateIdempotentDuplicate(of existing: Self) throws {
        guard identity == existing.identity else { throw WidgetBridgeFailure.stale(context.scope) }
        guard self == existing else { throw WidgetBridgeFailure.conflict(context.scope) }
    }

    /// Rechecks the complete installed-app set before an action or a current-state read.
    public func validateInstalledApplicationRevisions(
        current: [InstalledAppID: InstalledApplicationRevision]
    ) throws {
        guard current.count == applications.count else { throw WidgetBridgeFailure.stale(context.scope) }
        for application in applications {
            guard current[application.installedApplicationID] == application.revision else {
                throw WidgetBridgeFailure.stale(context.scope)
            }
        }
    }

    public func validate(
        for query: WidgetQuery,
        at now: Date,
        monotonicNow: MonotonicInstant
    ) throws -> WidgetProjectionFreshness {
        try query.validate(currentContext: context, at: monotonicNow)
        guard query.context == context else { throw WidgetBridgeFailure.stale(context.scope) }
        if let minimumRevision = query.minimumRevision,
           identity.revision.rawValue < minimumRevision.rawValue {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        if let selectedID = query.selectedInstalledApplicationID,
           !applications.contains(where: { $0.installedApplicationID == selectedID }) {
            throw WidgetBridgeFailure.stale(context.scope)
        }

        let result = freshness(at: now)
        switch result {
        case .current:
            break
        case .stale where query.freshnessRequirement == .allowStaleDisplay:
            break
        case .stale:
            throw WidgetBridgeFailure.expired(context.scope)
        case .futureDated:
            // A stale display may preserve last-good data, but a generation from the future is
            // never an accepted historical snapshot.
            throw WidgetBridgeFailure.stale(context.scope)
        }
        return result
    }

    public var description: String { "WidgetProjection(<redacted>)" }
    public var debugDescription: String { description }
}

public struct WidgetInstanceIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public var description: String { "WidgetInstanceIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

public struct WidgetPage: Hashable, Sendable {
    public static let maximumPageIndex = 1_024
    public static let maximumPageSize = 64
    public let index: Int
    public let size: Int

    public init(index: Int, size: Int) throws {
        guard (0...Self.maximumPageIndex).contains(index),
              (1...Self.maximumPageSize).contains(size) else {
            throw WidgetBridgeFailure.invalid()
        }
        self.index = index
        self.size = size
    }
}

/// A read request is scoped, bounded and idempotent by request ID. It grants no mutation authority.
public struct WidgetQuery: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let context: WidgetProjectionContext
    public let kind: WidgetKind
    public let instance: WidgetInstanceIdentity
    public let selectedInstalledApplicationID: InstalledAppID?
    public let page: WidgetPage?
    public let minimumRevision: ProjectionRevision?
    public let freshnessRequirement: WidgetFreshnessRequirement
    public let deadline: MonotonicDeadline

    public init(
        requestID: RequestID,
        context: WidgetProjectionContext,
        kind: WidgetKind,
        instance: WidgetInstanceIdentity,
        selectedInstalledApplicationID: InstalledAppID? = nil,
        page: WidgetPage? = nil,
        minimumRevision: ProjectionRevision? = nil,
        freshnessRequirement: WidgetFreshnessRequirement = .allowStaleDisplay,
        deadline: MonotonicDeadline
    ) throws {
        guard kind.requiresSelectedApplication == (selectedInstalledApplicationID != nil),
              kind.supportsPagination || page == nil else {
            throw WidgetBridgeFailure.invalid(context.scope)
        }
        self.requestID = requestID
        self.context = context
        self.kind = kind
        self.instance = instance
        self.selectedInstalledApplicationID = selectedInstalledApplicationID
        self.page = page
        self.minimumRevision = minimumRevision
        self.freshnessRequirement = freshnessRequirement
        self.deadline = deadline
    }

    public func validate(currentContext: WidgetProjectionContext, at now: MonotonicInstant) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now) else { throw WidgetBridgeFailure.expired(context.scope) }
        try context.validate(currentContext: currentContext)
    }

    public func validateIdempotentDuplicate(of existing: Self) throws {
        guard requestID == existing.requestID else { throw WidgetBridgeFailure.invalid(context.scope) }
        guard self == existing else { throw WidgetBridgeFailure.conflict(context.scope) }
    }

    public var description: String { "WidgetQuery(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ProjectionInvalidationReason: String, CaseIterable, Hashable, Sendable {
    case contentChanged
    case expiryTransition
    case scopeChanged
    case incompatibleSchema
    case userRequested
    case recovery
}

/// Deduplicated invalidation/reload request. It does not execute an app operation.
public struct ProjectionInvalidation: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let requestID: RequestID
    public let context: WidgetProjectionContext
    public let expectedRevision: ProjectionRevision
    public let reason: ProjectionInvalidationReason
    public let deadline: MonotonicDeadline

    public init(
        requestID: RequestID,
        context: WidgetProjectionContext,
        expectedRevision: ProjectionRevision,
        reason: ProjectionInvalidationReason,
        deadline: MonotonicDeadline
    ) throws {
        guard expectedRevision.rawValue > 0 else { throw WidgetBridgeFailure.invalid(context.scope) }
        self.requestID = requestID
        self.context = context
        self.expectedRevision = expectedRevision
        self.reason = reason
        self.deadline = deadline
    }

    public func validate(
        currentContext: WidgetProjectionContext,
        currentIdentity: WidgetProjectionIdentity,
        at now: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: now) else { throw WidgetBridgeFailure.expired(context.scope) }
        try context.validate(currentContext: currentContext)
        guard currentIdentity.revision == expectedRevision else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
    }

    public func validateIdempotentDuplicate(of existing: Self) throws {
        guard requestID == existing.requestID else { throw WidgetBridgeFailure.invalid(context.scope) }
        guard self == existing else { throw WidgetBridgeFailure.conflict(context.scope) }
    }

    public var description: String { "ProjectionInvalidation(<redacted>)" }
    public var debugDescription: String { description }
}

/// Only in-app navigation is expressible. No case performs installation, refresh, signing,
/// account, device, or other business operations.
public struct WidgetAction: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let nonce: RouteNonce
    public let kind: WidgetActionKind
    public let selection: WidgetActionSelection
    public let context: WidgetProjectionContext
    public let projectionIdentity: WidgetProjectionIdentity
    public let expiresAt: Date
    public let deadline: MonotonicDeadline

    public init(
        nonce: RouteNonce,
        kind: WidgetActionKind,
        selection: WidgetActionSelection,
        context: WidgetProjectionContext,
        projectionIdentity: WidgetProjectionIdentity,
        expiresAt: Date,
        deadline: MonotonicDeadline
    ) throws {
        guard widgetDateIsValid(expiresAt),
              kind.requiresApplicationSelection == Self.isApplicationSelection(selection) else {
            throw WidgetBridgeFailure.invalid(context.scope)
        }
        self.nonce = nonce
        self.kind = kind
        self.selection = selection
        self.context = context
        self.projectionIdentity = projectionIdentity
        self.expiresAt = expiresAt
        self.deadline = deadline
    }

    public func validate(
        against projection: WidgetProjection,
        currentContext: WidgetProjectionContext,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        guard !deadline.isExpired(at: monotonicNow) else { throw WidgetBridgeFailure.expired(context.scope) }
        try context.validate(currentContext: currentContext)
        guard context == projection.context,
              projectionIdentity == projection.identity else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        try projection.validateInstalledApplicationRevisions(current: currentInstalledRevisions)
        guard widgetDateIsValid(now), now < expiresAt, expiresAt <= projection.expiresAt else {
            throw WidgetBridgeFailure.expired(context.scope)
        }
        guard projection.freshness(at: now) == .current else {
            throw WidgetBridgeFailure.expired(context.scope)
        }
        guard projection.supportedActions.contains(kind), kind.isNavigationOnly else {
            throw WidgetBridgeFailure.unavailable(context.scope)
        }
        if case .installedApplication(let id) = selection,
           !projection.applications.contains(where: { $0.installedApplicationID == id }) {
            throw WidgetBridgeFailure.stale(context.scope)
        }
    }

    private static func isApplicationSelection(_ selection: WidgetActionSelection) -> Bool {
        if case .installedApplication = selection { return true }
        return false
    }

    public var description: String { "WidgetAction(<redacted>)" }
    public var debugDescription: String { description }
}

/// A validated, one-use app routing envelope. It contains no executable operation or raw URL.
public struct AppActionEnvelope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let nonce: RouteNonce
    public let kind: WidgetActionKind
    public let selection: WidgetActionSelection
    public let context: WidgetProjectionContext
    public let projectionIdentity: WidgetProjectionIdentity
    public let expiresAt: Date

    public init(
        validating action: WidgetAction,
        against projection: WidgetProjection,
        currentContext: WidgetProjectionContext,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: Date,
        monotonicNow: MonotonicInstant
    ) throws {
        try action.validate(
            against: projection,
            currentContext: currentContext,
            currentInstalledRevisions: currentInstalledRevisions,
            at: now,
            monotonicNow: monotonicNow
        )
        self.nonce = action.nonce
        self.kind = action.kind
        self.selection = action.selection
        self.context = action.context
        self.projectionIdentity = action.projectionIdentity
        self.expiresAt = action.expiresAt
    }

    /// The receiving app must still revalidate private ownership and consume the nonce once.
    public func validate(currentContext: WidgetProjectionContext, at now: Date) throws {
        if Task.isCancelled { throw WidgetBridgeFailure.cancelled(context.scope) }
        try context.validate(currentContext: currentContext)
        guard widgetDateIsValid(now), now < expiresAt else {
            throw WidgetBridgeFailure.expired(context.scope)
        }
    }

    /// App-boundary revalidation against current private state; an envelope is a route request,
    /// never authority to create or resume an operation.
    public func validate(
        currentContext: WidgetProjectionContext,
        currentProjection: WidgetProjection,
        currentInstalledRevisions: [InstalledAppID: InstalledApplicationRevision],
        at now: Date
    ) throws {
        try validate(currentContext: currentContext, at: now)
        guard currentProjection.context == context,
              currentProjection.identity == projectionIdentity,
              currentProjection.freshness(at: now) == .current else {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        try currentProjection.validateInstalledApplicationRevisions(current: currentInstalledRevisions)
        if case .installedApplication(let selectedID) = selection,
           !currentProjection.applications.contains(where: { $0.installedApplicationID == selectedID }) {
            throw WidgetBridgeFailure.stale(context.scope)
        }
        guard currentProjection.supportedActions.contains(kind), kind.isNavigationOnly else {
            throw WidgetBridgeFailure.unavailable(context.scope)
        }
    }

    public var description: String { "AppActionEnvelope(<redacted>)" }
    public var debugDescription: String { description }
}

/// Domain-facing app/widget bridge. Implementations must validate each candidate with
/// `snapshot.validateForPublication(expectedRevision:at:)` using their injected authoritative
/// time before commit. They atomically publish complete generations, preserve last-good data on
/// failed/cancelled publication, and acknowledge duplicate identities only after exact equality
/// checks. The widget-side codec remains a separate package.
public protocol WidgetBridgePort: Sendable {
    func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision
    func read(_ request: WidgetQuery) async throws -> WidgetProjection
    func action(_ input: WidgetAction) async throws -> AppActionEnvelope
    func invalidate(_ reason: ProjectionInvalidation) async throws
}
