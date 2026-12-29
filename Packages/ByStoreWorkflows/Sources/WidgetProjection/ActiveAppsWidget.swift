import ByStoreDomain
import Foundation

/// A display-only page. The OS numeric setting and the stable instance remain distinct.
public struct ActiveAppsWidgetPage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let owner: M16WidgetOwnerProjection
    public let page: WidgetPage
    public let applications: [WidgetApplicationSnapshot]
    public let pageCount: Int
    public let offersRefreshConfirmation: Bool

    public var description: String { "ActiveAppsWidgetPage(<redacted>)" }
    public var debugDescription: String { description }
}

public struct ActiveAppsWidgetProjection: Sendable {
    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(bridge: any WidgetBridgePort, clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
    }

    public func read(_ query: WidgetQuery, configuration: M16WidgetConfiguration) async throws -> ActiveAppsWidgetPage {
        try validate(query, configuration: configuration)
        let page = try query.page ?? WidgetPage(index: 0, size: 3)
        let snapshot = try await observed(query.context.scope) { try await bridge.read(query) }
        let now = wallClock()
        let freshness = try snapshot.validate(for: query, at: now, monotonicNow: clock.now())
        let owner = try configuration.project(from: snapshot, currentContext: query.context, at: now,
            kind: query.kind, instance: query.instance)
        let visible = freshness == .current && (snapshot.condition == .current || snapshot.condition == .partial)
        let applications = visible ? snapshot.applications.filter { $0.activity == .active || $0.activity == .expired }
            .sorted {
                if $0.displayName.value != $1.displayName.value { return $0.displayName.value < $1.displayName.value }
                return $0.installedApplicationID.rawValue.uuidString < $1.installedApplicationID.rawValue.uuidString
            } : []
        return ActiveAppsWidgetPage(owner: owner, page: page,
            applications: Array(applications.dropFirst(page.index * page.size).prefix(page.size)),
            pageCount: (applications.count + page.size - 1) / page.size,
            offersRefreshConfirmation: visible && snapshot.condition == .current &&
                snapshot.supportedActions.contains(.openRefreshConfirmation))
    }

    /// The bridge validates the request against the latest private projection. The returned nonce
    /// stays bound to the same navigation request even when WidgetKit repeats an invocation.
    public func refreshConfirmation(_ input: WidgetAction, for query: WidgetQuery,
                                    configuration: M16WidgetConfiguration) async throws -> AppActionEnvelope {
        try validate(query, configuration: configuration)
        guard input.kind == .openRefreshConfirmation, input.selection == .none else {
            throw failure(.invalidInput, scope: query.context.scope)
        }
        try input.context.validate(currentContext: query.context)
        guard query.minimumRevision.map({ input.projectionIdentity.revision.rawValue >= $0.rawValue }) ?? true else {
            throw failure(.staleGeneration, scope: query.context.scope)
        }
        guard !input.deadline.isExpired(at: clock.now()), wallClock() < input.expiresAt else {
            throw failure(.deadlineExceeded, scope: query.context.scope)
        }
        let envelope = try await observed(query.context.scope) { try await bridge.action(input) }
        try query.validate(currentContext: envelope.context, at: clock.now())
        guard !input.deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope: query.context.scope) }
        try envelope.validate(currentContext: query.context, at: wallClock())
        guard envelope.nonce == input.nonce, envelope.kind == input.kind, envelope.selection == input.selection,
              envelope.projectionIdentity == input.projectionIdentity, envelope.expiresAt == input.expiresAt else {
            throw failure(.staleGeneration, scope: query.context.scope)
        }
        return envelope
    }

    private func validate(_ query: WidgetQuery, configuration: M16WidgetConfiguration) throws {
        try query.validate(currentContext: query.context, at: clock.now())
        guard query.kind == .activeApplications, configuration.selectedInstalledApplicationID == nil else {
            throw failure(.invalidInput, scope: query.context.scope)
        }
    }

    private func observed<Value: Sendable>(_ scope: Scope, _ read: () async throws -> Value) async throws -> Value {
        do { return try await read() }
        catch {
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead), scope: scope)
        }
    }

    private func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }
}
