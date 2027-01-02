import ByStoreDomain
import Foundation

/// M14 admits the widget route. M01 supplies current private observations and the
/// foreground decision. M11 remains responsible for creating and running each job.
public actor WidgetRefreshRouting {
    public struct Current: Sendable {
        public let context: WidgetProjectionContext
        public let projection: WidgetProjection
        public let installedRevisions: [InstalledAppID: InstalledApplicationRevision]

        public init(context: WidgetProjectionContext, projection: WidgetProjection,
                    installedRevisions: [InstalledAppID: InstalledApplicationRevision]) {
            self.context = context
            self.projection = projection
            self.installedRevisions = installedRevisions
        }
    }

    public typealias Observe = @Sendable (MonotonicDeadline) async throws -> Current
    public typealias Confirm = @Sendable (AppActionEnvelope, MonotonicDeadline) async throws -> Bool
    public typealias Prepare = @Sendable (AppActionEnvelope, MonotonicDeadline) async throws
        -> (RefreshAllAndPartialResults, RefreshAllAndPartialResults.Request)

    private let observe: Observe
    private let prepare: Prepare
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private var offered: AppActionEnvelope?
    private var routing = false

    public init(observe: @escaping Observe, prepare: @escaping Prepare, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date) {
        self.observe = observe
        self.prepare = prepare
        self.clock = clock
        self.wallClock = wallClock
    }

    /// Issue one route for the current projection. The private envelope never
    /// leaves the app. A new process must obtain a fresh route from private state.
    public func offer(deadline: MonotonicDeadline) async throws -> AppActionEnvelope {
        try check(deadline)
        guard !routing else { throw Self.failure(.conflictingIdentity) }
        let live = try await observed(deadline)
        guard !routing, live.projection.condition == .current else { throw Self.failure(.unavailable) }
        let action = try WidgetAction(nonce: .init(id: UUID()), kind: .openRefreshConfirmation, selection: .none,
            context: live.context, projectionIdentity: live.projection.identity, expiresAt: live.projection.expiresAt,
            deadline: deadline)
        let envelope = try AppActionEnvelope(validating: action, against: live.projection, currentContext: live.context,
            currentInstalledRevisions: live.installedRevisions, at: wallClock(), monotonicNow: clock.now())
        offered = envelope
        return envelope
    }

    public func route(nonce: RouteNonce, expiresAt: Date, deadline: MonotonicDeadline,
                      confirm: Confirm) async throws -> RefreshAllAndPartialResults.Result {
        try check(deadline)
        // Compare the timestamp in the codec's representation. Foundation's
        // seconds-since-1970 round trip can lose a fraction of a Date tick.
        // Private validation below still uses the original exact expiry.
        guard !routing, let envelope = offered, envelope.nonce == nonce,
              envelope.expiresAt.timeIntervalSince1970 == expiresAt.timeIntervalSince1970 else {
            throw Self.failure(.staleGeneration)
        }
        // Consume before any suspension. A refused, interrupted or unknown request
        // still needs a fresh projection action to enter again.
        offered = nil
        routing = true
        defer { routing = false }

        do {
            try await validate(envelope, deadline: deadline)
            let accepted = try await confirm(envelope, deadline)
            try check(deadline)
            guard accepted else { throw Self.failure(.userRejected) }
            try await validate(envelope, deadline: deadline)
            let (owner, request) = try await prepare(envelope, deadline)
            let live = try await validate(envelope, deadline: deadline)
            guard request.selection.scope == live.context.scope,
                  request.selection.generations == live.context.generations,
                  request.selection.deadline.instant <= deadline.instant,
                  request.selection.expectedInstalledRevisions.allSatisfy({ binding in
                    live.projection.applications.contains {
                        $0.installedApplicationID == binding.installedApplicationID &&
                            $0.key == binding.key && $0.revision == binding.revision
                    }
                  }) else { throw Self.failure(.staleGeneration) }
            try check(request.selection.deadline)
            return try await owner.refresh(request)
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw Self.failure(.cancelled)
        } catch {
            throw Self.failure(.backendFailure)
        }
    }

    @discardableResult
    private func validate(_ envelope: AppActionEnvelope, deadline: MonotonicDeadline) async throws -> Current {
        let live = try await observed(deadline)
        guard live.projection.condition == .current else { throw Self.failure(.unavailable) }
        try envelope.validate(currentContext: live.context, currentProjection: live.projection,
            currentInstalledRevisions: live.installedRevisions, at: wallClock())
        return live
    }

    private func observed(_ deadline: MonotonicDeadline) async throws -> Current {
        try check(deadline)
        do {
            let value = try await observe(deadline)
            try check(deadline)
            return value
        } catch let failure as Failure {
            throw failure
        } catch is CancellationError {
            throw Self.failure(.cancelled)
        } catch {
            throw Self.failure(.backendFailure)
        }
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded) }
    }

    private static func failure(_ code: FailureCode) -> Failure {
        let domain: FailureDomain
        switch code {
        case .cancelled, .deadlineExceeded: domain = .cancellation
        case .userRejected: domain = .userInteraction
        case .staleGeneration, .conflictingIdentity: domain = .authorization
        default: domain = .application
        }
        return .init(classification: .init(domain: domain, code: code, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}
