import Foundation

/// A displayable projection of a committed outcome. No backend codes, arbitrary text, or
/// effect receipts are retained. The operation identity is used only for private correlation.
public struct DiagnosticHistoryEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public struct ID: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let eventRevision: EventSequence

        public var description: String { "DiagnosticHistoryEntry.ID(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let id: ID
    public let kind: OperationKind
    public let state: OperationState
    public let effectCertainty: EffectCertainty?
    public let failure: FailureClassification?
    public let observedAt: Date

    public var isError: Bool { state == .failed }
    public var isRefresh: Bool { kind == .profileRefresh || kind == .fullResign }

    @_spi(PrivateStore)
    public init(operation: OperationIdentity, eventRevision: EventSequence, kind: OperationKind, state: OperationState,
                effectCertainty: EffectCertainty?, failure: FailureClassification?, observedAt: Date) throws {
        guard eventRevision.rawValue > 0, operation.requestID == nil, state.isTerminal,
              observedAt.timeIntervalSince1970.isFinite, (state == .failed) == (failure != nil),
              state != .succeeded || effectCertainty == .confirmed else {
            throw Self.failure(.invalidInput)
        }
        id = .init(operation: operation, eventRevision: eventRevision)
        self.kind = kind
        self.state = state
        self.effectCertainty = effectCertainty
        self.failure = failure
        self.observedAt = observedAt
    }

    @_spi(PrivateStore)
    public static func failure(_ code: FailureCode, scope: Scope? = nil) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .persistence,
            code: code, phase: .observing, retry: code == .unavailable ? .safeRead : .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: code == .unavailable ? .retrySafeRead : .none), scope: scope)
    }

    public var description: String { "DiagnosticHistoryEntry(\(kind.rawValue), \(state.rawValue))" }
    public var debugDescription: String { description }
}

/// The separate error and refresh lists can share an outcome without sharing retention.
public struct DiagnosticHistory: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let capacity = 128
    public let errors: [DiagnosticHistoryEntry]
    public let refreshAttempts: [DiagnosticHistoryEntry]

    @_spi(PrivateStore)
    public init(errors: [DiagnosticHistoryEntry] = [], refreshAttempts: [DiagnosticHistoryEntry] = []) throws {
        guard errors.count <= Self.capacity, refreshAttempts.count <= Self.capacity, errors.allSatisfy(\.isError),
              refreshAttempts.allSatisfy(\.isRefresh), Set(errors.map(\.id)).count == errors.count,
              Set(refreshAttempts.map(\.id)).count == refreshAttempts.count else { throw DiagnosticHistoryEntry.failure(.invalidInput) }
        self.errors = errors.sorted(by: Self.newestFirst)
        self.refreshAttempts = refreshAttempts.sorted(by: Self.newestFirst)
        let retained = Dictionary(uniqueKeysWithValues: errors.map { ($0.id, $0) })
        guard refreshAttempts.allSatisfy({ retained[$0.id] == nil || retained[$0.id] == $0 }) else {
            throw DiagnosticHistoryEntry.failure(.invalidInput)
        }
    }

    @_spi(PrivateStore)
    public enum Change: Sendable {
        case append(DiagnosticHistoryEntry)
        case discard(errors: Set<DiagnosticHistoryEntry.ID>, refreshAttempts: Set<DiagnosticHistoryEntry.ID>)
    }

    @_spi(PrivateStore)
    public func applying(_ change: Change) throws -> Self {
        switch change {
        case .append(let entry):
            if let prior = (errors + refreshAttempts).first(where: { $0.id == entry.id }) {
                // A failed acknowledgement may replay the same event at a later observation time.
                guard prior.kind == entry.kind, prior.state == entry.state, prior.failure == entry.failure,
                      prior.effectCertainty == entry.effectCertainty else { throw DiagnosticHistoryEntry.failure(.integrityFailure) }
                return self
            }
            func add(_ list: [DiagnosticHistoryEntry]) -> [DiagnosticHistoryEntry] {
                Array((list + [entry]).sorted(by: Self.newestFirst).prefix(Self.capacity))
            }
            return try Self(errors: entry.isError ? add(errors) : errors, refreshAttempts: entry.isRefresh ? add(refreshAttempts) : refreshAttempts)
        case .discard(let errors, let refreshAttempts):
            return try Self(errors: self.errors.filter { !errors.contains($0.id) },
                            refreshAttempts: self.refreshAttempts.filter { !refreshAttempts.contains($0.id) })
        }
    }

    private static func newestFirst(_ lhs: DiagnosticHistoryEntry, _ rhs: DiagnosticHistoryEntry) -> Bool {
        if lhs.observedAt != rhs.observedAt { return lhs.observedAt > rhs.observedAt }
        let left = lhs.id.operation, right = rhs.id.operation
        if left.operationID != right.operationID { return left.operationID.rawValue.uuidString < right.operationID.rawValue.uuidString }
        if left.attemptID != right.attemptID { return left.attemptID.rawValue.uuidString < right.attemptID.rawValue.uuidString }
        return lhs.id.eventRevision.rawValue > rhs.id.eventRevision.rawValue
    }

    public var description: String { "DiagnosticHistory(errors: \(errors.count), refresh attempts: \(refreshAttempts.count))" }
    public var debugDescription: String { description }
}

public struct DiagnosticHistorySnapshot: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let revision: StoreRevision
    public let history: DiagnosticHistory

    @_spi(PrivateStore)
    public init(revision: StoreRevision, history: DiagnosticHistory) {
        self.revision = revision
        self.history = history
    }

    public var description: String { history.description }
    public var debugDescription: String { description }
}

public enum DiagnosticHistorySelection: Sendable, Equatable {
    case errors
    case refreshAttempts
    case all
}

/// The proposal freezes the exact deletion set before displaying a fresh decision. Callers
/// can submit the answer but cannot substitute lists, scope, revision or expiry.
@_spi(PrivateStore)
public struct DiagnosticHistoryClearReview: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let selection: DiagnosticHistorySelection
    public let revision: StoreRevision
    public let errors: Set<DiagnosticHistoryEntry.ID>
    public let refreshAttempts: Set<DiagnosticHistoryEntry.ID>
    public let request: MaintenanceRequest
    public let decision: DecisionRequest

    public init?(selection: DiagnosticHistorySelection, snapshot: DiagnosticHistorySnapshot, context: FrozenContext,
                 operation: OperationIdentity, deadline: MonotonicDeadline) throws {
        guard snapshot.revision.scope == context.scope, snapshot.revision.generations == context.generations else {
            throw DiagnosticHistoryEntry.failure(.staleGeneration, scope: context.scope)
        }
        let errors = selection == .refreshAttempts ? [] : Set(snapshot.history.errors.map(\.id))
        let refreshes = selection == .errors ? [] : Set(snapshot.history.refreshAttempts.map(\.id))
        if errors.isEmpty, refreshes.isEmpty { return nil }
        guard context.interactionPolicy == .foreground else { throw DiagnosticHistoryEntry.failure(.userRejected, scope: context.scope) }
        self.selection = selection
        revision = snapshot.revision
        self.errors = errors
        refreshAttempts = refreshes
        let expected = DiagnosticRevision(rawValue: revision.value)
        request = try MaintenanceRequest(operation: operation, context: context, expectedRevision: expected,
            actions: [.clearDiagnosticHistory(id: .init(rawValue: UUID()), throughRevision: expected)])
        decision = try DecisionRequest(id: .init(rawValue: UUID()), operationID: operation.operationID,
            attemptID: operation.attemptID, generations: context.generations, deadline: deadline, choices: [.approve, .reject])
    }

    public func authorization(for answer: DecisionAnswer) throws -> MaintenanceAuthorization {
        guard answer.choice == .approve else { throw DiagnosticHistoryEntry.failure(.userRejected, scope: revision.scope) }
        return try MaintenanceAuthorization(operation: request.operation, context: request.context, authority: .diagnostics,
            authorizedActionIDs: Set(request.actions.map(\.id)), decisionRequest: decision, answer: answer)
    }

    public var description: String { "DiagnosticHistoryClearReview(<redacted>)" }
    public var debugDescription: String { description }
}

@_spi(PrivateStore)
public enum DiagnosticHistoryMaintenance: Sendable {
    case pruneMonthOldErrors
    case clear(DiagnosticHistoryClearReview, DecisionAnswer)
}

@_spi(PrivateStore)
public protocol DiagnosticHistoryPort: Sendable {
    func history(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> DiagnosticHistorySnapshot
    func maintainHistory(_ maintenance: DiagnosticHistoryMaintenance, from snapshot: DiagnosticHistorySnapshot,
                         context: FrozenContext, operation: OperationIdentity,
                        deadline: MonotonicDeadline) async throws -> CommitReceipt?
}
