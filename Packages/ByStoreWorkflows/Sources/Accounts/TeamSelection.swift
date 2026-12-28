import ByStoreDomain

/// M03 owns selection. The Portal port supplies account-scoped team facts.
/// The existing M03 writer revalidates the frozen revision and session, drains
/// incompatible work, and publishes through the M17 selection transaction.
public struct TeamSelection: Sendable {
    public struct State: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let account: AccountSnapshot
        public let scope: AccountTeamScope
        public let selectionRevision: UInt64

        public init(account: AccountSnapshot, scope: AccountTeamScope, selectionRevision: UInt64) {
            self.account = account
            self.scope = scope
            self.selectionRevision = selectionRevision
        }

        public var description: String { "TeamSelection.State(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Change: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let previous: State
        public let session: SessionLease
        public let selected: TeamDescriptor
        public let deadline: MonotonicDeadline

        public var description: String { "TeamSelection.Change(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadState = @Sendable (InstallationID, AccountID, MonotonicDeadline) async throws -> State
    public typealias CommitSelection = @Sendable (Change) async throws -> State
    public typealias ChooseTeam = @Sendable ([TeamDescriptor], OperationIdentity, MonotonicDeadline) async throws -> AccountTeamKey?

    private let portal: any PortalPort
    private let clock: any MonotonicClock
    private let readState: ReadState
    private let commit: CommitSelection

    public init(portal: any PortalPort, clock: any MonotonicClock,
                readState: @escaping ReadState, commit: @escaping CommitSelection) {
        self.portal = portal
        self.clock = clock
        self.readState = readState
        self.commit = commit
    }

    public func select(
        operation: OperationIdentity, expected: State, session: SessionLease, interaction: InteractionPolicy,
        deadline: MonotonicDeadline, choose: ChooseTeam
    ) async throws -> State {
        let scope = expected.scope.scope
        let bound = MonotonicDeadline(instant: min(deadline.instant, session.deadline.instant))
        let selected: TeamDescriptor
        do {
            try checkpoint(operation, scope, bound)
            guard interaction == .foreground else { throw failure(.userRejected, operation, scope) }
            guard valid(expected), expected.scope == session.scope else {
                throw failure(.staleGeneration, operation, scope)
            }
            try await requireCurrent(expected, session: session, operation: operation, deadline: bound)
            let teams = try await portal.teams(session)
            try await requireCurrent(expected, session: session, operation: operation, deadline: bound)
            guard !teams.isEmpty else { throw failure(.unavailable, operation, scope) }
            for team in teams { try team.validate(session: session, at: clock.now()) }
            guard Set(teams.map(\.accountTeam)).count == teams.count else {
                throw failure(.integrityFailure, operation, scope)
            }
            if teams.count == 1, let only = teams.first {
                selected = only
            } else {
                let choice = try await choose(teams, operation, bound)
                try await requireCurrent(expected, session: session, operation: operation, deadline: bound)
                guard let choice else { throw failure(.cancelled, operation, scope) }
                guard let candidate = teams.first(where: { $0.accountTeam == choice }) else {
                    throw failure(.staleGeneration, operation, scope)
                }
                selected = candidate
            }
            // The classic team list verifies membership without reporting
            // operational status. Selection itself confers no Portal capability.
            guard selected.status != .suspended else { throw failure(.unavailable, operation, scope) }
            try checkpoint(operation, scope, bound)
        } catch {
            if error is CancellationError { throw failure(.cancelled, operation, scope) }
            throw correlated(error, operation, scope, fallback: .unavailable)
        }

        let written: State
        do {
            written = try await commit(Change(operation: operation, previous: expected, session: session,
                                              selected: selected, deadline: bound))
        } catch {
            throw correlated(error, operation, scope, fallback: .unknownOutcome)
        }
        do {
            // A successful selection can retire the prior scoped lease. Read the
            // actual new owner state and compare it to the writer's exact result.
            try checkpoint(operation, scope, bound)
            let current = try await readState(expected.scope.installationID, expected.scope.accountID, bound)
            try checkpoint(operation, scope, bound)
            guard current == written, valid(current),
                  current.scope.installationID == expected.scope.installationID,
                  current.scope.accountID == expected.scope.accountID,
                  current.account.verifiedIdentity == expected.account.verifiedIdentity,
                  current.account.reference.generation.rawValue >= expected.account.reference.generation.rawValue,
                  current.account.reference.revision.rawValue >= expected.account.reference.revision.rawValue,
                  current.selectionRevision >= expected.selectionRevision,
                  (current.scope.teamID == expected.scope.teamID || current.selectionRevision > expected.selectionRevision),
                  current.account.selectedMembership?.accountTeam == selected.accountTeam,
                  current.account.memberships.contains(where: {
                      $0.reference == current.account.selectedMembership && $0.program == selected.program && $0.kind == selected.kind
                  }) else {
                throw failure(.unknownOutcome, operation, scope)
            }
            return current
        } catch {
            throw failure(.unknownOutcome, operation, scope)
        }
    }

    private func valid(_ state: State) -> Bool {
        state.selectionRevision > 0 && state.account.reference.revision.rawValue > 0
            && state.account.status == .verified
            && state.account.reference.accountID == state.scope.accountID
            && state.account.reference.generation == state.scope.generations.account
            && state.account.selectedMembership?.accountTeam.appleTeamID == state.scope.teamID
            && state.scope.scope.deviceID == nil && state.scope.scope.appID == nil && state.scope.scope.sourceID == nil
    }

    private func requireCurrent(
        _ expected: State, session: SessionLease, operation: OperationIdentity, deadline: MonotonicDeadline
    ) async throws {
        let scope = expected.scope.scope
        try checkpoint(operation, scope, deadline)
        try session.validate(scope: expected.scope, purpose: .portalRead, at: clock.now())
        let observed = try await readState(expected.scope.installationID, expected.scope.accountID, deadline)
        try checkpoint(operation, scope, deadline)
        guard observed == expected else { throw failure(.staleGeneration, operation, scope) }
    }

    private func checkpoint(_ operation: OperationIdentity, _ scope: Scope, _ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, operation, scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, operation, scope) }
    }

    private func correlated(
        _ error: Error, _ operation: OperationIdentity, _ scope: Scope, fallback: FailureCode
    ) -> Failure {
        guard let typed = error as? Failure,
              typed.operationID.map({ $0 == operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == operation.attemptID }) ?? true,
              typed.scope.map({ $0 == scope }) ?? true else { return failure(fallback, operation, scope) }
        return Failure(classification: typed.classification, operationID: operation.operationID,
                       attemptID: operation.attemptID, scope: scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity, _ scope: Scope) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .authentication
        return Failure(classification: .init(domain: domain, code: code, phase: unknown ? .committing : .validating,
            retry: unknown ? .afterReconciliation : code == .unavailable ? .userAction : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
