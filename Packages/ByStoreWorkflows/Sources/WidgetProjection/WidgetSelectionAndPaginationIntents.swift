import ByStoreDomain
import Foundation

/// Delivers OS selection and instance settings against the exact current M16 owner projection.
public struct WidgetSelectionAndPagination: Sendable {
    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(bridge: any WidgetBridgePort, clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
    }

    /// The full P20 query carries the receiving instance. The optional selection is an OS hint
    /// resolved against that one validated projection. Missing identities yield the M16 fallback.
    public func resolve(_ configuration: M16WidgetConfiguration, kind: WidgetKind,
                        through query: WidgetQuery) async throws -> M16WidgetOwnerProjection {
        try query.validate(currentContext: query.context, at: clock.now())
        guard query.kind == .activeApplications, query.page == nil else {
            throw Failure(classification: .init(domain: .application, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: query.context.scope)
        }
        let projection: WidgetProjection
        do { projection = try await bridge.read(query) }
        catch {
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead), scope: query.context.scope)
        }
        let now = wallClock()
        let freshness = try projection.validate(for: query, at: now, monotonicNow: clock.now())
        let visible = freshness == .current && (projection.condition == .current || projection.condition == .partial)
        let settings = visible ? configuration : M16WidgetConfiguration(numericWidgetID: configuration.numericWidgetID)
        return try settings.project(from: projection, currentContext: query.context, at: now, kind: kind, instance: query.instance)
    }
}
