import ByStoreDomain
import Foundation

/// Consumes the reload request emitted by the publication owner. A successful handoff means that
/// WidgetKit was asked to schedule a timeline under its budget. It does not confirm delivery.
public actor WidgetTimelinesAndReload {
    public enum Admission: Sendable { case requested, throttled, unavailable }

    public enum Result: Equatable, Sendable {
        case requested
        case duplicate
        case deferred(until: Date)
        case throttled
    }

    private let context: WidgetProjectionContext
    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let requestIfAdmitted: @Sendable (WidgetReloadIntent) -> Admission
    private var lastRequest: WidgetReloadIntent?

    /// The caller supplies the platform budget admission and synchronous handoff as one operation.
    /// Throttled and unavailable admissions leave the request unsubmitted.
    public init(context: WidgetProjectionContext, bridge: any WidgetBridgePort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date,
                requestIfAdmitted: @escaping @Sendable (WidgetReloadIntent) -> Admission) {
        self.context = context
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
        self.requestIfAdmitted = requestIfAdmitted
    }

    public func request(_ intent: WidgetReloadIntent, through query: WidgetQuery) async throws -> Result {
        try query.validate(currentContext: context, at: clock.now())
        try intent.context.validate(currentContext: context)
        guard query.kind == .activeApplications, query.page == nil else { throw failure(.invalidInput) }
        guard wallClock() < intent.expiresAt else { throw failure(.deadlineExceeded) }

        let snapshot: WidgetProjection
        do { snapshot = try await bridge.read(query) }
        catch {
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .unavailable, phase: .observing,
                retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead), scope: context.scope)
        }
        let now = wallClock()
        _ = try snapshot.validate(for: query, at: now, monotonicNow: clock.now())
        try intent.validate(for: snapshot, at: now)
        if let lastRequest {
            if lastRequest.requestID == intent.requestID {
                try intent.validateIdempotentDuplicate(of: lastRequest)
                guard snapshot.reloadIntent == intent else { throw failure(.staleGeneration) }
                return .duplicate
            }
            guard lastRequest.projectionIdentity.revision.rawValue < snapshot.identity.revision.rawValue else {
                throw failure(.staleGeneration)
            }
        }
        guard snapshot.reloadIntent == intent else { throw failure(.staleGeneration) }
        guard now >= intent.notBefore else { return .deferred(until: intent.notBefore) }

        switch requestIfAdmitted(intent) {
        case .throttled: return .throttled
        case .unavailable: throw failure(.unavailable)
        case .requested:
            lastRequest = intent
            return .requested
        }
    }

    private func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .observing, retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
            scope: context.scope)
    }
}
