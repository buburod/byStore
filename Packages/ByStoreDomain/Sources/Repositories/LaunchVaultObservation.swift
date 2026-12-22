/// An installation-global observation tied to one M01 bootstrap and its validated P01 snapshot.
public struct LaunchVaultRequest: Hashable, Sendable, CustomStringConvertible {
    public let operationID: OperationID
    public let configurationSnapshotID: ConfigSnapshotID
    public let requestedAt: MonotonicInstant
    public let deadline: MonotonicDeadline

    public var scope: Scope { configurationSnapshotID.scope }

    public init(
        operationID: OperationID,
        configurationSnapshotID: ConfigSnapshotID,
        requestedAt: MonotonicInstant,
        deadline: MonotonicDeadline
    ) throws {
        let scope = configurationSnapshotID.scope
        guard configurationSnapshotID.schemaVersion > 0,
              scope == (try Scope(installationID: scope.installationID)) else {
            throw Self.failure(.invalidInput, operationID: operationID, scope: scope)
        }
        self.operationID = operationID
        self.configurationSnapshotID = configurationSnapshotID
        self.requestedAt = requestedAt
        self.deadline = deadline
        try validate(at: requestedAt)
    }

    public func validate(at now: MonotonicInstant) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard requestedAt <= now else { throw failure(.staleGeneration) }
        guard !deadline.isExpired(at: now) else { throw failure(.deadlineExceeded) }
    }

    public func failure(_ code: FailureCode) -> Failure {
        Self.failure(code, operationID: operationID, scope: scope)
    }

    private static func failure(_ code: FailureCode, operationID: OperationID, scope: Scope) -> Failure {
        Failure(classification: FailureClassification(
            domain: code == .cancelled ? .cancellation : .security,
            code: code,
            phase: .observing,
            retry: code == .invalidInput || code == .cancelled ? .never : .safeRead,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .invalidInput || code == .cancelled ? .none : .retrySafeRead
        ), operationID: operationID, scope: scope)
    }

    public var description: String { "LaunchVaultRequest(<redacted>)" }
}

public struct LaunchVaultObservation: Hashable, Sendable, CustomStringConvertible {
    public enum Presence: Hashable, Sendable {
        case empty
        case itemsPresent
    }

    public let request: LaunchVaultRequest
    public let presence: Presence
    public let observedAt: MonotonicInstant

    public init(request: LaunchVaultRequest, presence: Presence, observedAt: MonotonicInstant) throws {
        try request.validate(at: observedAt)
        self.request = request
        self.presence = presence
        self.observedAt = observedAt
    }

    public func validate(for expected: LaunchVaultRequest, at now: MonotonicInstant) throws {
        try expected.validate(at: now)
        guard request == expected, observedAt <= now else { throw expected.failure(.staleGeneration) }
    }

    public var description: String { "LaunchVaultObservation(<redacted>)" }
}

/// M17 reports whether the existing app-private vault service has items. The observation
/// carries no references, credentials, owner inventory, or authority to adopt or delete items.
public protocol LaunchVaultObservationPort: Sendable {
    func observeLaunchVault(_ request: LaunchVaultRequest) async throws -> LaunchVaultObservation
}
