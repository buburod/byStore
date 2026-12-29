import ByStoreDomain
import Foundation

/// The app-side Lock Screen read and navigation boundary. Its private owner values
/// stay in the app. Extension rendering is limited to the P20 public projection.
public struct LockScreenWidgetProjection: Sendable {
    private let bridge: any WidgetBridgePort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(bridge: any WidgetBridgePort, clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.bridge = bridge
        self.clock = clock
        self.wallClock = wallClock
    }

    public func read(_ query: WidgetQuery) async throws -> WidgetProjection {
        _ = try selectedApplication(query)
        let projection = try await observed(query.context.scope) { try await bridge.read(query) }
        _ = try projection.validate(for: query, at: wallClock(), monotonicNow: clock.now())
        guard projection.condition == .current || projection.condition == .partial else {
            throw failure(.unavailable, scope: query.context.scope)
        }
        return projection
    }

    public func navigation(_ input: WidgetAction, for query: WidgetQuery) async throws -> AppActionEnvelope {
        let selection = try selectedApplication(query)
        guard input.kind == .openApplication, input.selection == .installedApplication(selection) else {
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

    private func selectedApplication(_ query: WidgetQuery) throws -> InstalledAppID {
        try query.validate(currentContext: query.context, at: clock.now())
        guard query.kind == .lockScreenIcon || query.kind == .lockScreenText,
              let selected = query.selectedInstalledApplicationID else { throw failure(.invalidInput, scope: query.context.scope) }
        return selected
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
