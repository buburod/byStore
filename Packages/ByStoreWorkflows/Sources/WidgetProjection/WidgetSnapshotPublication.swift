import ByStoreDomain
import Foundation

/// M16 publishes an existing M17-backed projection. The M01 adapter maps that value to the
/// independent widget wire schema and stages it through M17's protected P20 writer.
public actor WidgetSnapshotPublication {
    public typealias Revalidate = @Sendable () async throws -> Void
    public typealias Publish = @Sendable (
        WidgetProjection, ProjectionRevision, UInt64, MonotonicDeadline, Revalidate
    ) async throws -> ProjectionRevision

    public struct Receipt: Sendable {
        public let projection: WidgetProjectionIdentity
        public let sharedRevision: ProjectionRevision
        public let reloadIntent: WidgetReloadIntent?
    }

    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let publish: Publish
    private var publishing = false

    public init(bridge: any WidgetBridgePort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, publish: @escaping Publish) {
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
        self.publish = publish
    }

    public func publish(_ query: WidgetQuery, expectedSharedRevision: UInt64) async throws -> Receipt {
        try query.validate(currentContext: query.context, at: clock.now())
        guard query.kind == .activeApplications, query.freshnessRequirement == .currentOnly,
              query.selectedInstalledApplicationID == nil, query.page == nil else {
            throw Self.failure(.invalidInput, scope: query.context.scope)
        }
        guard !publishing else { throw Self.failure(.unavailable, scope: query.context.scope) }
        let (revision, overflow) = expectedSharedRevision.addingReportingOverflow(1)
        guard !overflow else { throw Self.failure(.staleGeneration, scope: query.context.scope) }

        publishing = true
        defer { publishing = false }
        let bridge = self.bridge, clock = self.clock, wallClock = self.wallClock
        do {
            let snapshot = try await bridge.read(query)
            _ = try snapshot.validate(for: query, at: wallClock(), monotonicNow: clock.now())
            let next = ProjectionRevision(rawValue: revision)
            let confirmed = try await publish(snapshot, next, expectedSharedRevision, query.deadline) {
                try query.validate(currentContext: snapshot.context, at: clock.now())
                let current = try await bridge.read(query)
                _ = try current.validate(for: query, at: wallClock(), monotonicNow: clock.now())
                try snapshot.validateIdempotentDuplicate(of: current)
            }
            guard confirmed == next else {
                throw Self.failure(.unknownOutcome, scope: query.context.scope, certainty: .unknown)
            }
            var reload: WidgetReloadIntent?
            if let intent = snapshot.reloadIntent, (try? intent.validate(for: snapshot, at: wallClock())) != nil {
                reload = intent
            }
            // The intent retains its existing idempotency key and expiry. OS scheduling and
            // retry acknowledgement belong to the consumer of the published result.
            return Receipt(projection: snapshot.identity, sharedRevision: confirmed, reloadIntent: reload)
        } catch {
            throw Failure.normalized(error, as: .init(domain: .persistence, code: .persistenceFailure,
                phase: .committing, retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
                scope: query.context.scope)
        }
    }

    private static func failure(_ code: FailureCode, scope: Scope, certainty: EffectCertainty = .unavailable) -> Failure {
        let unconfirmed = certainty == .unknown
        return Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: unconfirmed ? .afterReconciliation : .newAttempt, effectCertainty: certainty,
            recoveryAction: unconfirmed ? .reconcileEffect : .startNewAttempt), scope: scope)
    }
}
