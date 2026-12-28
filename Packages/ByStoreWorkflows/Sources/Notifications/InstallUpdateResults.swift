@_spi(PrivateStore) import ByStoreDomain

/// Presents the M11 journal and exact installed-state readback to foreground callers.
public struct InstallUpdateResults: Sendable {
    public struct Request: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let plan: OperationPlan
        public let attemptID: AttemptID
        public let target: InstalledApplicationKey
        public let previous: InstalledApplicationRevisionBinding?
        public let minimumRevision: EventSequence
        public let deadline: MonotonicDeadline

        public init(plan: OperationPlan, attemptID: AttemptID, target: InstalledApplicationKey,
                    previous: InstalledApplicationRevisionBinding? = nil,
                    minimumRevision: EventSequence, deadline: MonotonicDeadline) throws {
            let scope = plan.context.scope
            let kindIsSupported: Bool
            switch plan.kind {
            case .install: kindIsSupported = true
            case .update, .selfUpdate, .reinstall: kindIsSupported = previous != nil
            default: kindIsSupported = false
            }
            guard kindIsSupported, target.deviceID == scope.deviceID,
                  previous.map({ $0.key == target }) ?? true else {
                throw InstallUpdateResults.failure(.invalidInput, plan: plan, attempt: attemptID)
            }
            if case .installed(let scopedTarget) = scope.appID, scopedTarget != target {
                throw InstallUpdateResults.failure(.staleGeneration, plan: plan, attempt: attemptID)
            }
            self.plan = plan
            self.attemptID = attemptID
            self.target = target
            self.previous = previous
            self.minimumRevision = minimumRevision
            self.deadline = deadline
        }

        public var description: String { "InstallUpdateResultRequest(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The owner read can supply the original outcome receipt or its exact M17 readback.
    public struct Readback: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let snapshot: OperationSnapshot
        public let outcomeReceipt: JournalReceipt?

        public init(snapshot: OperationSnapshot, outcomeReceipt: JournalReceipt? = nil) {
            self.snapshot = snapshot
            self.outcomeReceipt = outcomeReceipt
        }

        public var description: String { "InstallUpdateReadback(<redacted>)" }
        public var debugDescription: String { description }
    }

    public enum State: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case inProgress(OperationState)
        case committed(InstalledApplicationRevisionBinding)
        case failed(FailureCode)
        case cancelled
        case recoveryRequired(OperationRecoveryReason)

        public var description: String {
            switch self {
            case .inProgress(let state): "inProgress(\(state.rawValue))"
            case .committed: "committed(<redacted>)"
            case .failed(let code): "failed(\(code.rawValue))"
            case .cancelled: "cancelled"
            case .recoveryRequired(let reason): "recoveryRequired(\(reason.rawValue))"
            }
        }
        public var debugDescription: String { description }
    }

    public struct Result: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let kind: OperationKind
        public let revision: EventSequence
        public let state: State

        public var description: String { "InstallUpdateResult(\(kind.rawValue), \(state))" }
        public var debugDescription: String { description }
    }

    public typealias ReadCurrent = @Sendable (Scope) async throws -> (Scope, ContextGenerations)
    public typealias ReadOwner = @Sendable (Request) async throws -> Readback

    private let clock: any MonotonicClock
    private let readCurrent: ReadCurrent
    private let readOwner: ReadOwner

    public init(clock: any MonotonicClock, readCurrent: @escaping ReadCurrent, readOwner: @escaping ReadOwner) {
        self.clock = clock
        self.readCurrent = readCurrent
        self.readOwner = readOwner
    }

    public func result(_ request: Request) async throws -> Result {
        try await requireCurrent(request)
        let readback: Readback
        do {
            readback = try await readOwner(request)
        } catch {
            try check(request)
            throw Self.readFailure(error, request: request)
        }
        try await requireCurrent(request)
        let snapshot = readback.snapshot
        guard snapshot.plan == request.plan, snapshot.attemptID == request.attemptID,
              snapshot.revision.rawValue >= request.minimumRevision.rawValue else {
            throw Self.failure(.staleGeneration, request: request)
        }
        let state = try Self.classify(readback, request: request)
        return Result(operation: OperationIdentity(operationID: snapshot.operationID, attemptID: snapshot.attemptID,
            parentOperationID: request.plan.parentOperationID, requestID: request.plan.requestID),
            kind: snapshot.plan.kind, revision: snapshot.revision, state: state)
    }

    private static func classify(_ readback: Readback, request: Request) throws -> State {
        let snapshot = readback.snapshot
        let installed: AppInstalledStateSnapshot?
        if let receipt = readback.outcomeReceipt {
            guard receipt.owner == .appManagement, receipt.operationID == snapshot.operationID,
                  receipt.revision.scope == snapshot.scope, receipt.revision.generations == snapshot.generations else {
                throw failure(.staleGeneration, request: request)
            }
            switch receipt.outcome {
            case .unknown(let failure):
                guard failure.operationID == nil || failure.operationID == snapshot.operationID,
                      failure.attemptID == nil || failure.attemptID == snapshot.attemptID,
                      failure.scope == nil || failure.scope == snapshot.scope else {
                    throw Self.failure(.staleGeneration, request: request)
                }
                return .recoveryRequired(snapshot.recoveryReason ?? .commitOutcomeUnknown)
            case .outcomeCommitted(let event, let state):
                guard event.terminalSnapshot == snapshot, event.committedRevision == snapshot.revision else {
                    throw failure(.staleGeneration, request: request)
                }
                if let state {
                    guard state.operationID == snapshot.operationID, state.scope == snapshot.scope,
                          state.generations == snapshot.generations, state.key == request.target else {
                        throw failure(.staleGeneration, request: request)
                    }
                }
                installed = state
            default:
                throw failure(.invalidInput, request: request)
            }
        } else {
            installed = nil
        }

        switch snapshot.state {
        case .recoveryRequired:
            return .recoveryRequired(snapshot.recoveryReason ?? .effectOutcomeUnknown)
        case .failed:
            if snapshot.hasUnresolvedEffects || snapshot.effectCertainty == .unknown {
                return .recoveryRequired(.effectOutcomeUnknown)
            }
            if snapshot.effectCertainty == .partial { return .recoveryRequired(.partialEffect) }
            return .failed(snapshot.failure?.code ?? .unavailable)
        case .cancelled:
            return .cancelled
        case .succeeded:
            return try confirmed(snapshot, installed: installed, request: request)
        default:
            return .inProgress(snapshot.state)
        }
    }

    private static func confirmed(_ snapshot: OperationSnapshot, installed: AppInstalledStateSnapshot?,
                                  request: Request) throws -> State {
        guard let installed, let completion = snapshot.completion else { return .recoveryRequired(.commitOutcomeUnknown) }
        guard !snapshot.hasUnresolvedEffects, snapshot.effectCertainty == .confirmed,
              snapshot.effects.contains(where: {
                  $0.intent.kind == .deviceInstall && $0.intent.subjectIDs.contains(.installedApplication(request.target))
                      && $0.status == .observed && $0.certainty == .confirmed
                      && completion.observedEffectIDs.contains($0.intent.effectID)
              }),
              installed.presence == .present,
              installed.evidence.level == .independentlyObserved || installed.evidence.level == .cryptographicallyVerified,
              let record = installed.currentRecord else { return .recoveryRequired(.restoreStateUncertain) }
        if let source = snapshot.scope.sourceID, record.scope.sourceID != source {
            throw failure(.staleGeneration, request: request)
        }
        if case .catalog(let application) = snapshot.scope.appID,
           record.originalMainBundleID != application.originalBundleID {
            throw failure(.staleGeneration, request: request)
        }
        if let previous = request.previous {
            guard record.installedApplicationID == previous.installedApplicationID,
                  record.revision > previous.revision else { throw failure(.staleGeneration, request: request) }
        }
        return .committed(.init(installedApplicationID: record.installedApplicationID, key: record.key, revision: record.revision))
    }

    private func requireCurrent(_ request: Request) async throws {
        try check(request)
        let scope = request.plan.context.scope
        let current: (Scope, ContextGenerations)
        do {
            current = try await readCurrent(scope)
        } catch {
            try check(request)
            throw Self.readFailure(error, request: request)
        }
        try check(request)
        guard current.0 == scope, current.1 == request.plan.context.generations else {
            throw Self.failure(.staleGeneration, request: request)
        }
    }

    private func check(_ request: Request) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, request: request) }
        guard !request.deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, request: request) }
    }

    private static func readFailure(_ error: any Error, request: Request) -> Failure {
        let scope = request.plan.context.scope
        if let failure = error as? Failure {
            guard failure.operationID == nil || failure.operationID == request.plan.operationID,
                  failure.attemptID == nil || failure.attemptID == request.attemptID,
                  failure.scope == nil || failure.scope == scope else {
                return Self.failure(.staleGeneration, request: request)
            }
            return failure
        }
        return .normalized(error, as: .init(domain: .persistence, code: .unavailable, phase: .observing,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .chooseSupportedCapability),
            operationID: request.plan.operationID, attemptID: request.attemptID, scope: scope)
    }

    private static func failure(_ code: FailureCode, request: Request) -> Failure {
        failure(code, plan: request.plan, attempt: request.attemptID)
    }

    private static func failure(_ code: FailureCode, plan: OperationPlan, attempt: AttemptID) -> Failure {
        let cancelling = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelling ? .cancellation : .application, code: code,
            phase: .observing, retry: .safeRead, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .startNewAttempt), operationID: plan.operationID, attemptID: attempt, scope: plan.context.scope)
    }
}
