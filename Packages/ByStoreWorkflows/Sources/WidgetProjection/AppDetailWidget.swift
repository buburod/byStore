import ByStoreDomain
import Foundation

/// App-side M16 read for one specific OS-selected application. The widget extension
/// renders its separate P20 projection and never receives these private owner fields.
public struct AppDetailWidgetProjection: Sendable {
    public struct Selection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let revision: ProjectionRevision
        public let freshness: WidgetProjectionFreshness
        public let condition: WidgetProjectionCondition
        public let application: WidgetApplicationSnapshot

        public var description: String { "AppDetailWidgetProjection.Selection(<redacted>)" }
        public var debugDescription: String { description }
    }

    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(bridge: any WidgetBridgePort, clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
    }

    public func read(_ request: WidgetQuery) async throws -> Selection {
        try request.validate(currentContext: request.context, at: clock.now())
        guard request.kind == .appDetail, let selected = request.selectedInstalledApplicationID, request.page == nil else {
            throw failure(.invalidInput, scope: request.context.scope)
        }
        let projection: WidgetProjection
        do {
            projection = try await bridge.read(request)
        } catch {
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead), scope: request.context.scope)
        }
        let freshness = try projection.validate(for: request, at: wallClock(), monotonicNow: clock.now())
        guard projection.condition != .unavailable, projection.condition != .unknown,
              let application = projection.applications.first(where: { $0.installedApplicationID == selected }) else {
            throw failure(.unavailable, scope: request.context.scope)
        }
        return Selection(revision: projection.identity.revision, freshness: freshness,
            condition: projection.condition, application: application)
    }

    private func failure(_ code: FailureCode, scope: Scope) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
    }
}
