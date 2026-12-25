import ByStoreDomain

/// The immutable M03 metadata for one login attempt. The attempt does not retain
/// the login's credential input or acquire authentication or transport authority.
public struct FrozenAppleClientHeaders: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let scope: AccountTeamScope
    public var revision: ConfigurationRevision { configuration.revision }
    fileprivate let deadline: MonotonicDeadline
    fileprivate let configuration: M03AppleheadersConfiguration

    fileprivate init(login: LoginInput, configuration: M03AppleheadersConfiguration) {
        operation = login.operation
        scope = login.scope
        deadline = login.deadline
        self.configuration = configuration
    }

    public var description: String { "FrozenAppleClientHeaders(<redacted>)" }
    public var debugDescription: String { description }
}

public struct AppleClientHeaderCustomization: Sendable {
    private let configuration: any ConfigurationPort
    private let generations: any ConfigurationGenerationFence
    private let clock: any MonotonicClock

    public init(
        configuration: any ConfigurationPort, generations: any ConfigurationGenerationFence, clock: any MonotonicClock
    ) {
        self.configuration = configuration
        self.generations = generations
        self.clock = clock
    }

    /// M03 supplies its active revision at admission and retains the returned value
    /// for the whole attempt. M02's latest saved revision can still be awaiting adoption.
    public func freeze(for login: LoginInput, activeRevision: ConfigurationRevision) async throws -> FrozenAppleClientHeaders {
        try await requireCurrent(login)
        let scope = try SettingScope(installationID: login.scope.installationID, accountID: login.scope.accountID)
        let accepted: M03AppleheadersConfiguration
        do {
            accepted = try await AppleheadersSettings.loadConfiguration(
                from: configuration, expectedScope: scope, expectedRevision: activeRevision
            )
        } catch is CancellationError {
            throw Self.failure(.cancelled, login)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Self.failure(.unavailable, login)
        }
        try await requireCurrent(login)
        return FrozenAppleClientHeaders(login: login, configuration: accepted)
    }

    /// A later phase uses the original metadata and rechecks the owner fence. It
    /// never reads the current saved configuration or replaces the attempt's values.
    public func values(
        from frozen: FrozenAppleClientHeaders, for login: LoginInput
    ) async throws -> M03AppleheadersConfiguration {
        try checkInterruption(login)
        guard frozen.operation == login.operation, frozen.scope == login.scope,
              frozen.deadline == login.deadline else {
            throw Self.failure(.staleGeneration, login)
        }
        try await requireCurrent(login)
        return frozen.configuration
    }

    private func requireCurrent(_ login: LoginInput) async throws {
        try checkInterruption(login)
        let current: ContextGenerations
        do {
            current = try await generations.currentGenerations(for: login.scope.scope)
        } catch is CancellationError {
            throw Self.failure(.cancelled, login)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Self.failure(.unavailable, login)
        }
        try checkInterruption(login)
        guard current == login.scope.generations else { throw Self.failure(.staleGeneration, login) }
    }

    private func checkInterruption(_ login: LoginInput) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, login) }
        if login.deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, login) }
    }

    private static func failure(_ code: FailureCode, _ login: LoginInput) -> Failure {
        let interrupted = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: FailureClassification(
            domain: interrupted ? .cancellation : .authentication,
            code: code, phase: .validating, retry: .newAttempt,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .startNewAttempt
        ), operationID: login.operation.operationID, attemptID: login.operation.attemptID, scope: login.scope.scope)
    }
}
