import Foundation

private enum M16SettingsFailure {
    static func make(
        _ code: FailureCode,
        domain: FailureDomain = .application,
        retry: RetryDisposition = .never,
        recovery: RecoveryAction = .none
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: domain,
                code: code,
                phase: .validating,
                retry: retry,
                effectCertainty: .unavailable,
                recoveryAction: recovery
            )
        )
    }

    static func invalid() -> Failure {
        make(.invalidInput)
    }

    static func stale() -> Failure {
        make(
            .staleGeneration,
            domain: .authorization,
            retry: .newAttempt,
            recovery: .startNewAttempt
        )
    }

    static func cancelled() -> Failure {
        make(
            .cancelled,
            domain: .cancellation,
            retry: .newAttempt,
            recovery: .startNewAttempt
        )
    }
}

/// The three M16 settings are supplied by WidgetKit or the M16 presentation model. They are not
/// M02 durable preferences: no SettingDescriptor, migration, persistence write, or ChangePlan is
/// defined here.
public struct M16WidgetConfiguration: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// SET-132: source `InstalledAppEntity?`, default nil; the OS writer is WidgetKit and the
    /// accepted byStore value is an opaque `InstalledAppID?`. It is global OS configuration,
    /// nonsecret, has no migration or restart, and affects only projection. A missing or
    /// unavailable selection resolves to the widget's fallback presentation.
    public let selectedInstalledApplicationID: InstalledAppID?

    /// SET-133: source `Int?`, default 1; the OS writer is WidgetKit and the accepted byStore
    /// value is `Int64?` with no additional range. It is global OS configuration, nonsecret, has
    /// no migration or restart, and affects only projection. This number is not a unique byStore
    /// widget identity.
    public let numericWidgetID: Int64?

    public static let defaultNumericWidgetID: Int64 = 1

    public var effectiveNumericWidgetID: Int64 {
        numericWidgetID ?? Self.defaultNumericWidgetID
    }

    public init(
        selectedInstalledApplicationID: InstalledAppID? = nil,
        numericWidgetID: Int64? = nil
    ) {
        self.selectedInstalledApplicationID = selectedInstalledApplicationID
        self.numericWidgetID = numericWidgetID
    }

    /// Binds OS configuration to the exact shared widget projection and its current owner
    /// context. The selected app is only a lookup hint and never grants action authority.
    public func project(
        from source: WidgetProjection,
        currentContext: WidgetProjectionContext,
        at now: Date,
        kind: WidgetKind,
        instance: WidgetInstanceIdentity
    ) throws -> M16WidgetOwnerProjection {
        try source.context.validate(currentContext: currentContext)
        let freshness = source.freshness(at: now)
        guard freshness != .futureDated else { throw M16SettingsFailure.stale() }

        let selection: M16ApplicationSelection
        switch kind {
        case .activeApplications:
            selection = .notApplicable
        case .appDetail, .lockScreenIcon, .lockScreenText:
            if let selectedInstalledApplicationID,
               let application = source.applications.first(where: {
                   $0.installedApplicationID == selectedInstalledApplicationID
               }) {
                selection = .resolved(application)
            } else {
                selection = .fallback
            }
        }

        let route = M16WidgetInstanceRoute(
            numericWidgetID: effectiveNumericWidgetID,
            kind: kind,
            instance: instance,
            context: source.context,
            projectionIdentity: source.identity,
            applicationCount: source.applications.count
        )
        return M16WidgetOwnerProjection(
            context: source.context,
            sourceProjectionIdentity: source.identity,
            sourceCondition: source.condition,
            sourceFreshness: freshness,
            route: route,
            selectedInstalledApplicationID: selectedInstalledApplicationID,
            applicationSelection: selection
        )
    }

    public var description: String { "M16WidgetConfiguration(<redacted>)" }
    public var debugDescription: String { description }
}

/// The distinction between no app selection for an app-list widget and an unresolved selection
/// for a detail widget is preserved for the M16 presentation layer.
public enum M16ApplicationSelection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case notApplicable
    case fallback
    case resolved(WidgetApplicationSnapshot)

    public var description: String { "M16ApplicationSelection(<redacted>)" }
    public var debugDescription: String { description }
}

/// Immutable M16 delivery bound to the source projection revision, scope generations and stable
/// internal widget instance. The OS numeric ID remains a separate routing input.
public struct M16WidgetOwnerProjection: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let context: WidgetProjectionContext
    public let sourceProjectionIdentity: WidgetProjectionIdentity
    /// Availability and freshness are carried through for presentation. Degraded or expired
    /// last-good data can remain visible, but these values never establish operation authority.
    public let sourceCondition: WidgetProjectionCondition
    public let sourceFreshness: WidgetProjectionFreshness
    public let route: M16WidgetInstanceRoute
    public let selectedInstalledApplicationID: InstalledAppID?
    public let applicationSelection: M16ApplicationSelection

    fileprivate init(
        context: WidgetProjectionContext,
        sourceProjectionIdentity: WidgetProjectionIdentity,
        sourceCondition: WidgetProjectionCondition,
        sourceFreshness: WidgetProjectionFreshness,
        route: M16WidgetInstanceRoute,
        selectedInstalledApplicationID: InstalledAppID?,
        applicationSelection: M16ApplicationSelection
    ) {
        self.context = context
        self.sourceProjectionIdentity = sourceProjectionIdentity
        self.sourceCondition = sourceCondition
        self.sourceFreshness = sourceFreshness
        self.route = route
        self.selectedInstalledApplicationID = selectedInstalledApplicationID
        self.applicationSelection = applicationSelection
    }

    public var description: String { "M16WidgetOwnerProjection(<redacted>)" }
    public var debugDescription: String { description }
}

/// Routing combines the source-compatible numeric WidgetKit ID with the stable internal UUID.
/// Numeric IDs alone are not treated as unique or as authority.
public struct M16WidgetInstanceRoute: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let numericWidgetID: Int64
    public let kind: WidgetKind
    public let instance: WidgetInstanceIdentity
    public let context: WidgetProjectionContext
    public let projectionIdentity: WidgetProjectionIdentity
    fileprivate let applicationCount: Int

    fileprivate init(
        numericWidgetID: Int64,
        kind: WidgetKind,
        instance: WidgetInstanceIdentity,
        context: WidgetProjectionContext,
        projectionIdentity: WidgetProjectionIdentity,
        applicationCount: Int
    ) {
        self.numericWidgetID = numericWidgetID
        self.kind = kind
        self.instance = instance
        self.context = context
        self.projectionIdentity = projectionIdentity
        self.applicationCount = applicationCount
    }

    public var description: String { "M16WidgetInstanceRoute(<redacted>)" }
    public var debugDescription: String { description }
}

/// SET-134 is written by the M16 presentation model, retained only in session memory as private
/// metadata, has no migration or restart, and has a session effect only. This exact recognized
/// direction accepts only `up` and `down`; it examines at most five UTF-8 bytes and performs no
/// case or whitespace normalization.
public enum M16PaginationDirection: String, CaseIterable, Hashable, Sendable {
    case up
    case down

    public static func parse(_ value: String) -> Self? {
        let bytes = Array(value.utf8.prefix(5))
        guard bytes.count < 5 else { return nil }
        switch bytes {
        case Array("up".utf8):
            return .up
        case Array("down".utf8):
            return .down
        default:
            return nil
        }
    }
}

/// Ephemeral pagination state for one stable widget instance. It is an immutable value and has no
/// persistence or dispatch behavior.
public struct M16WidgetPaginationState: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let route: M16WidgetInstanceRoute
    public let page: WidgetPage

    public init(route: M16WidgetInstanceRoute, page: WidgetPage) {
        self.route = route
        self.page = page
    }

    public var description: String { "M16WidgetPaginationState(<redacted>)" }
    public var debugDescription: String { description }
}

/// Pure SET-134 reducer. Invalid direction strings and non-paginated widget kinds are no-ops;
/// mismatched instance routing or stale page state fail closed. It does not mutate a holder or
/// dispatch a WidgetKit action.
public enum M16Settings {
    public static func applyingPagination(
        direction: String,
        route: M16WidgetInstanceRoute,
        currentContext: WidgetProjectionContext,
        projection: WidgetProjection,
        currentProjectionIdentity: WidgetProjectionIdentity,
        at now: Date,
        to state: M16WidgetPaginationState
    ) throws -> M16WidgetPaginationState {
        if Task.isCancelled { throw M16SettingsFailure.cancelled() }
        try route.context.validate(currentContext: currentContext)
        try projection.context.validate(currentContext: currentContext)
        guard route.context == projection.context,
              route.projectionIdentity == projection.identity,
              route.projectionIdentity == currentProjectionIdentity,
              route.applicationCount == projection.applications.count else {
            throw M16SettingsFailure.stale()
        }
        guard state.route == route else { throw M16SettingsFailure.stale() }
        guard projection.freshness(at: now) != .futureDated else {
            throw M16SettingsFailure.stale()
        }
        guard route.kind == .activeApplications else { return state }

        let availableApplicationCount = projection.applications.count
        let lastPageIndex: Int
        if availableApplicationCount == 0 {
            lastPageIndex = 0
        } else {
            lastPageIndex = (availableApplicationCount - 1) / state.page.size
        }
        guard state.page.index <= lastPageIndex else { throw M16SettingsFailure.stale() }
        guard let parsedDirection = M16PaginationDirection.parse(direction) else { return state }

        let nextIndex: Int
        switch parsedDirection {
        case .up:
            nextIndex = state.page.index == 0 ? 0 : state.page.index - 1
        case .down:
            nextIndex = state.page.index >= lastPageIndex ? lastPageIndex : state.page.index + 1
        }
        guard nextIndex != state.page.index else { return state }

        return M16WidgetPaginationState(
            route: state.route,
            page: try WidgetPage(index: nextIndex, size: state.page.size)
        )
    }
}
