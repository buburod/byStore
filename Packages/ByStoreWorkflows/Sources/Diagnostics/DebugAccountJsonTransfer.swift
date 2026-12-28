#if DEBUG
@_spi(BoundedInput) import ByStoreDomain
import Foundation

/// Offline M18 fixture transfer. Neither the fixture nor the wire format has account identifiers,
/// credential fields or a conversion to an authenticated account.
public struct DebugAccountJSONTransfer: Sendable {
    public struct Fixture: Hashable, Sendable {
        public enum Lifecycle: String, Codable, Hashable, Sendable {
            case signedOut
            case challengeRequired
            case signedIn
        }

        public enum TeamAccess: String, Codable, Hashable, Sendable {
            case none
            case free
            case paid
        }

        public let lifecycle: Lifecycle
        public let teamAccess: TeamAccess
        public let signingIdentityPresent: Bool
        public let providerStatePresent: Bool

        public init(
            lifecycle: Lifecycle,
            teamAccess: TeamAccess,
            signingIdentityPresent: Bool,
            providerStatePresent: Bool
        ) {
            self.lifecycle = lifecycle
            self.teamAccess = teamAccess
            self.signingIdentityPresent = signingIdentityPresent
            self.providerStatePresent = providerStatePresent
        }
    }

    public static let maximumByteCount = 1_024
    private let scope: Scope
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date

    public init(
        scope: Scope,
        generations: any ConfigurationGenerationFence,
        clock: any MonotonicClock,
        wallClock: @escaping @Sendable () -> Date
    ) {
        self.scope = scope
        self.generations = generations
        self.clock = clock
        self.wallClock = wallClock
    }

    public func exportFixture(
        _ fixture: Fixture, context: FrozenContext, deadline: MonotonicDeadline
    ) async throws -> Data {
        try await admit(context, deadline: deadline)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Payload(fixture)), data.count <= Self.maximumByteCount else {
            throw failure(.invariantViolation, context)
        }
        try checkTime(context, deadline: deadline)
        return data
    }

    public func importFixture(
        _ data: Data, context: FrozenContext, deadline: MonotonicDeadline
    ) async throws -> Fixture {
        try await admit(context, deadline: deadline)
        guard BoundedJSONMembers.accepts(data, maximumBytes: Self.maximumByteCount,
                  maximumArrayCount: 1, maximumMembers: Payload.keys.count),
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              Set(fields.keys) == Payload.keys,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.format == Payload.fixtureFormat, payload.version == 1 else {
            throw failure(.invalidInput, context)
        }
        try checkTime(context, deadline: deadline)
        return payload.fixture
    }

    private func admit(_ context: FrozenContext, deadline: MonotonicDeadline) async throws {
        try checkTime(context, deadline: deadline)
        guard context.scope == scope else { throw failure(.staleGeneration, context) }
        let current: ContextGenerations
        do {
            current = try await generations.currentGenerations(for: scope)
        } catch {
            try checkTime(context, deadline: deadline)
            let code = (error as? Failure)?.code
            if error is CancellationError || code == .cancelled { throw failure(.cancelled, context) }
            if code == .staleGeneration { throw failure(.staleGeneration, context) }
            throw failure(.unavailable, context)
        }
        try checkTime(context, deadline: deadline)
        guard context.hasCurrentGenerations(current) else { throw failure(.staleGeneration, context) }
    }

    private func checkTime(_ context: FrozenContext, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, context) }
        guard !deadline.isExpired(at: clock.now()), !context.isExpired(at: wallClock()) else {
            throw failure(.deadlineExceeded, context)
        }
    }

    private func failure(_ code: FailureCode, _ context: FrozenContext) -> Failure {
        let domain: FailureDomain
        let retry: RetryDisposition
        switch code {
        case .cancelled, .deadlineExceeded:
            domain = .cancellation
            retry = .newAttempt
        case .staleGeneration:
            domain = .authorization
            retry = .newAttempt
        default:
            domain = .application
            retry = .never
        }
        return Failure(classification: .init(domain: domain, code: code, phase: .validating, retry: retry,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: retry == .newAttempt ? .startNewAttempt : .none),
            operationID: context.operationID, scope: context.scope)
    }

    private struct Payload: Codable {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case format, version, lifecycle, teamAccess, signingIdentityPresent, providerStatePresent
        }

        static let fixtureFormat = "byStore.debug-account-fixture"
        static let keys = Set(CodingKeys.allCases.map(\.rawValue))

        let format: String
        let version: Int
        let lifecycle: Fixture.Lifecycle
        let teamAccess: Fixture.TeamAccess
        let signingIdentityPresent: Bool
        let providerStatePresent: Bool

        init(_ fixture: Fixture) {
            format = Self.fixtureFormat
            version = 1
            lifecycle = fixture.lifecycle
            teamAccess = fixture.teamAccess
            signingIdentityPresent = fixture.signingIdentityPresent
            providerStatePresent = fixture.providerStatePresent
        }

        var fixture: Fixture {
            Fixture(lifecycle: lifecycle, teamAccess: teamAccess, signingIdentityPresent: signingIdentityPresent,
                providerStatePresent: providerStatePresent)
        }
    }
}
#endif
