import ByStoreDomain

/// Coordinates one M10 recovery choice. The native owner drains and creates sessions. The
/// operation owner retains its journal and is solely responsible for reconciling effects.
public actor ReadinessRecoveryAndReconnect {
    public enum Choice: Sendable {
        case retry(ReadinessRequest)
        case skip
        case cancel
    }

    public struct Interruption: Sendable, CustomDebugStringConvertible {
        public let context: DeviceRequestContext
        public let journal: OperationSnapshot?
        public let reason: OperationRecoveryReason
        public let failure: Failure?
        public let cleanupFailure: Failure?

        public var debugDescription: String { "ReadinessRecoveryAndReconnect.Interruption(<redacted>)" }
    }

    public enum Outcome: Sendable, CustomDebugStringConvertible {
        case ready(DeviceReadinessReport)
        case notReady(DeviceReadinessReport)
        case skipped
        case cancelled
        case pairingRequired
        case repairRequired(Failure)
        case reconciliationRequired(Interruption)
        case cleanupUnverified(primary: Failure, cleanup: Failure)

        public var debugDescription: String { "ReadinessRecoveryAndReconnect.Outcome(<redacted>)" }
    }

    /// The original owner's journal read returns nil for a genuinely read-only attempt.
    public typealias ReadJournal = @Sendable (OperationIdentity) async throws -> OperationSnapshot?
    /// Drain the exact selected generation, including its active borrowers.
    public typealias Drain = @Sendable (DeviceReadinessSelection) async throws -> Void
    /// Open only the selected backend/protocol for the exact retry. The native owner cleans
    /// any unconfirmed candidate before throwing. A returned selection stays owner-retained.
    public typealias Reconnect = @Sendable (DeviceReadinessSelection, ReadinessRequest) async throws -> DeviceReadinessSelection

    private let original: DeviceReadinessReport
    private let cause: Failure?
    private let readiness: DeviceReadiness
    private let clock: any MonotonicClock
    private let journal: ReadJournal
    private let drain: Drain
    private let reconnect: Reconnect
    private var choiceConsumed = false

    public init(original: DeviceReadinessReport, failure: Failure? = nil, readiness: DeviceReadiness,
                clock: any MonotonicClock, journal: @escaping ReadJournal,
                drain: @escaping Drain, reconnect: @escaping Reconnect) throws {
        if let failure, !Self.matches(failure, original.request.context) {
            throw Self.failure(.staleGeneration, original.request.context)
        }
        self.original = original
        cause = failure
        self.readiness = readiness
        self.clock = clock
        self.journal = journal
        self.drain = drain
        self.reconnect = reconnect
    }

    public func recover(_ choice: Choice) async throws -> Outcome {
        let context = original.request.context
        guard !choiceConsumed else { throw Self.failure(.staleGeneration, context) }
        choiceConsumed = true

        if let uncertain = try await interruption() { return .reconciliationRequired(uncertain) }
        switch choice {
        case .skip:
            return .skipped
        case .cancel:
            return .cancelled
        case .retry(let request):
            if let cause, !Self.canReconnect(cause) { return .repairRequired(cause) }
            guard let pairing = original.selection.pairingRecord, pairing.status != .invalid else { return .pairingRequired }
            try checkRetry(request)
            if let cleanup = await retire(original.selection) {
                if let cause { return .cleanupUnverified(primary: cause, cleanup: cleanup) }
                throw cleanup
            }
            try checkRetry(request)
            if let uncertain = try await interruption() { return .reconciliationRequired(uncertain) }
            try checkRetry(request)

            let selected: DeviceReadinessSelection
            do {
                selected = try await reconnect(original.selection, request)
            } catch {
                throw Self.bound(error, request.context)
            }
            // A foreign response supplies no authority to drain its worker.
            guard selected.context == request.context else {
                throw Self.failure(.staleGeneration, request.context)
            }
            return try await observe(selected, request: request, pairing: pairing)
        }
    }

    private func observe(_ selected: DeviceReadinessSelection, request: ReadinessRequest,
                         pairing: PairingRecordRef) async throws -> Outcome {
        let previous = original.selection
        do {
            try checkRetry(request)
            guard selected.generation.rawValue > previous.generation.rawValue,
                  selected.configuration == previous.configuration, selected.route == previous.route,
                  selected.backend == previous.backend, selected.artifact == previous.artifact,
                  selected.protocolKind == previous.protocolKind, selected.service?.key == previous.service?.key,
                  selected.service?.capability == previous.service?.capability,
                  selected.pairingRecord?.identity == pairing.identity, selected.pairingRecord?.peer == pairing.peer else {
                throw Self.failure(.staleGeneration, request.context)
            }

            let result = try await readiness.inspect(request)
            guard result.selection == selected else { throw Self.failure(.staleGeneration, request.context) }
            if let uncertain = try await interruption() {
                let cleanup = await retire(selected)
                return .reconciliationRequired(Interruption(context: uncertain.context, journal: uncertain.journal,
                    reason: uncertain.reason, failure: uncertain.failure, cleanupFailure: cleanup))
            }
            try await readiness.validate(result)
            if result.satisfiesRequest(at: clock.now()) { return .ready(result) }
            return .notReady(result)
        } catch {
            let primary = Self.bound(error, request.context)
            if let cleanup = await retire(selected) { return .cleanupUnverified(primary: primary, cleanup: cleanup) }
            throw primary
        }
    }

    private func retire(_ selection: DeviceReadinessSelection) async -> Failure? {
        do {
            try await drain(selection)
            return nil
        } catch {
            return Self.bound(error, selection.context)
        }
    }

    private func checkRetry(_ request: ReadinessRequest) throws {
        let context = original.request.context
        let next = request.context
        let generations = context.generations
        let nextGenerations = next.generations
        try next.validate(currentScope: context.scope, currentGenerations: nextGenerations, at: clock.now(),
                          expectedDevice: original.request.expectedDevice)
        guard next.operation.operationID == context.operation.operationID,
              next.operation.attemptID != context.operation.attemptID,
              next.operation.parentOperationID == context.operation.parentOperationID,
              next.operation.requestID == context.operation.requestID,
              next.deadline.instant <= context.deadline.instant,
              request.expectedDevice == original.request.expectedDevice,
              request.requiredFacts == original.request.requiredFacts,
              nextGenerations.account == generations.account, nextGenerations.session == generations.session,
              nextGenerations.team == generations.team, nextGenerations.pairing == generations.pairing,
              let priorDevice = generations.device, let nextDevice = nextGenerations.device,
              nextDevice.rawValue > priorDevice.rawValue else {
            throw Self.failure(.staleGeneration, next)
        }
    }

    private func interruption() async throws -> Interruption? {
        let context = original.request.context
        let reported = cause.flatMap(Self.uncertainReason)
        let saved: OperationSnapshot?
        do {
            saved = try await journal(context.operation)
        } catch {
            // A failed read cannot erase already-known uncertainty.
            if let reported {
                return Interruption(context: context, journal: nil, reason: reported, failure: cause, cleanupFailure: nil)
            }
            throw Self.bound(error, context, fallback: .persistenceFailure)
        }
        if let saved {
            guard saved.operationID == context.operation.operationID, saved.attemptID == context.operation.attemptID,
                  saved.scope == context.scope, saved.generations == context.generations,
                  saved.plan.parentOperationID == context.operation.parentOperationID,
                  context.operation.requestID.map({ $0 == saved.plan.requestID }) ?? true else {
                if let reported {
                    return Interruption(context: context, journal: nil, reason: reported, failure: cause, cleanupFailure: nil)
                }
                throw Self.failure(.staleGeneration, context)
            }
        }
        let journalReason = saved?.recoveryReason ?? (saved?.effectCertainty == .partial ? .partialEffect : nil)
        let unresolved = saved?.hasUnresolvedEffects == true || saved?.effectCertainty == .unknown
        if let reason = journalReason ?? reported ?? (unresolved ? .effectOutcomeUnknown : nil) {
            return Interruption(context: context, journal: saved, reason: reason, failure: saved?.failure ?? cause, cleanupFailure: nil)
        }
        return nil
    }

    private static func uncertainReason(_ failure: Failure) -> OperationRecoveryReason? {
        if failure.effectCertainty == .partial || failure.code == .partialEffect { return .partialEffect }
        if failure.phase == .committing { return .commitOutcomeUnknown }
        if failure.effectCertainty == .unknown || failure.code == .unknownOutcome ||
            failure.phase == .submitted || failure.phase == .transferring { return .effectOutcomeUnknown }
        return nil
    }

    private static func canReconnect(_ failure: Failure) -> Bool {
        guard failure.domain == .device || failure.domain == .transport,
              failure.retry == .safeRead, failure.effectCertainty == .unavailable,
              failure.phase == .observing || failure.phase == .acquiring else { return false }
        switch failure.code {
        case .transportFailure, .backendFailure, .unavailable, .staleGeneration:
            return true
        default:
            return false
        }
    }

    private static func matches(_ failure: Failure, _ context: DeviceRequestContext) -> Bool {
        (failure.scope.map { $0 == context.scope } ?? true)
            && (failure.operationID.map { $0 == context.operation.operationID } ?? true)
            && (failure.attemptID.map { $0 == context.operation.attemptID } ?? true)
    }

    private static func bound(_ error: any Error, _ context: DeviceRequestContext, fallback: FailureCode = .unavailable) -> Failure {
        guard let original = error as? Failure else { return failure(error is CancellationError ? .cancelled : fallback, context) }
        guard matches(original, context) else {
            return uncertainReason(original) != nil ? original : failure(.staleGeneration, context)
        }
        return Failure(classification: original.classification, operationID: context.operation.operationID,
                       attemptID: context.operation.attemptID, scope: context.scope, backendCode: original.backendCode)
    }

    private static func failure(_ code: FailureCode, _ context: DeviceRequestContext) -> Failure {
        let domain: FailureDomain = code == .cancelled || code == .deadlineExceeded ? .cancellation : .device
        return Failure(classification: .init(domain: domain, code: code, phase: .observing,
                    retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
                    operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}
