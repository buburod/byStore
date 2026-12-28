import ByStoreDomain
import Foundation

/// Turns authoritative M13 observations into M15 presentation. It performs no JIT operation.
public struct JitSuccessErrorReporting: Sendable {
    public struct Current: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: NotificationContext
        public let process: JITProcessIdentity
        public let services: [ServiceGenerationReference]
        public let sessionID: JITSessionID
        public let sessionGeneration: JITSessionGeneration
        public let operation: OperationSnapshot
        public let foreground: Bool

        public init(context: NotificationContext, process: JITProcessIdentity, services: [ServiceGenerationReference],
                    sessionID: JITSessionID, sessionGeneration: JITSessionGeneration,
                    operation: OperationSnapshot, foreground: Bool) {
            self.context = context
            self.process = process
            self.services = services
            self.sessionID = sessionID
            self.sessionGeneration = sessionGeneration
            self.operation = operation
            self.foreground = foreground
        }

        public var description: String { "JitReportingCurrent(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// Server and attachment acknowledgements can explain progress. Only M13's exact
    /// independent target observation supports the verified state.
    public enum State: Hashable, Sendable {
        case notObserved
        case serverAcknowledged
        case attachmentAcknowledged
        case targetVerified
        case failed(FailureCode)
        case recoveryRequired
        case invalidated(JITInvalidationReason)
    }

    public enum Presentation: Hashable, Sendable {
        case retained
        case foregroundToast
        case notification(NotificationScheduleReceipt)
        case notificationOutcomeUnknown(NotificationEvent, NotificationScheduleReceipt?)
    }

    public struct Report: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let revision: EventSequence
        public let state: State
        public let presentation: Presentation
        public let recovery: RecoveryPlan?

        public var description: String { "JitSuccessErrorReport(state: \(state), <redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadCurrent = @Sendable (JITRequest) async throws -> Current

    private let notifications: any NotificationsPort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let readCurrent: ReadCurrent

    public init(notifications: any NotificationsPort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, readCurrent: @escaping ReadCurrent) {
        self.notifications = notifications
        self.clock = clock
        self.wallClock = wallClock
        self.readCurrent = readCurrent
    }

    public func present(_ observation: JITObservation, for request: JITRequest,
                        schedule: NotificationScheduleConstraints) async throws -> Report {
        let baseline = try await requireCurrent(observation, request: request)
        let state = Self.classify(observation, operation: baseline.operation)
        let identity = request.context.operation
        let permittedToast: (Current) -> Presentation = { current in
            current.foreground && request.interactionPolicy == .foreground ? .foregroundToast : .retained
        }
        let recovery: RecoveryPlan?
        if case .unknown(let plan) = observation.state { recovery = plan } else { recovery = nil }

        func report(_ presentation: Presentation) -> Report {
            Report(operation: identity, revision: baseline.operation.revision, state: state,
                   presentation: presentation, recovery: recovery)
        }

        if state == .notObserved { return report(.retained) }
        guard state == .targetVerified, baseline.operation.state == .succeeded,
              let committed = baseline.operation.completion, let key = identity.requestID,
              schedule.eligibility(at: wallClock()) != .expired else { return report(permittedToast(baseline)) }

        let deadline = MonotonicDeadline(instant: observation.expiresAt)
        let authorization = try AuthorizationRequest(requestID: key, context: baseline.context,
            deadline: deadline, mode: .observeCurrent, interactionPolicy: .backgroundReadOnly)
        let queriedAt = clock.now()
        let permission: AuthorizationObservation
        do {
            permission = try await notifications.authorization(authorization)
        } catch {
            try check(request, deadline: deadline)
            throw Self.readFailure(error, request: request)
        }
        let current = try await requireCurrent(observation, request: request)
        guard current.context == baseline.context, current.operation == baseline.operation,
              permission.observedAt >= queriedAt else { throw Self.failure(.staleGeneration, request: request) }
        try permission.validate(for: authorization, currentContext: current.context, at: clock.now())
        if schedule.eligibility(at: wallClock()) == .expired { return report(permittedToast(current)) }
        let kind = NotificationKind.operationSucceeded
        let subject = NotificationSubjectReference.operation(identity)
        let id = NotificationID(installationID: current.context.scope.installationID,
            subjectID: subject.identifier, kind: kind.identifier, eventGeneration: current.context.notificationGeneration)
        let item = try NotificationRequest(id: id, idempotencyKey: key, context: current.context, subject: subject,
            kind: kind, copy: .operationSucceeded, routingIntent: .operationDetails(identity.operationID),
            schedule: schedule, deadline: deadline)
        guard item.isAuthorized(by: permission) else { return report(permittedToast(current)) }
        let event = try NotificationEvent(idempotencyKey: key, context: current.context,
            committedEvent: .operation(identity: identity, kind: .jit, outcome: .succeeded, receipt: committed),
            authorizationRequest: authorization, authorization: permission, requests: [item])
        try event.validate(currentContext: current.context, currentNotificationGeneration: current.context.notificationGeneration,
                           at: clock.now(), wallClock: wallClock())

        let receipt: NotificationScheduleReceipt
        do {
            receipt = try await notifications.apply(event)
            try receipt.validate(for: event)
        } catch {
            return report(.notificationOutcomeUnknown(event, nil))
        }
        let after: Current
        do {
            after = try await requireCurrent(observation, request: request)
        } catch {
            return report(.notificationOutcomeUnknown(event, receipt))
        }
        guard after.context == current.context, after.operation == current.operation, !receipt.hasUnknownOutcome else {
            return report(.notificationOutcomeUnknown(event, receipt))
        }
        if case .scheduled? = receipt.items.first?.outcome { return report(.notification(receipt)) }
        return report(permittedToast(after))
    }

    private func requireCurrent(_ observation: JITObservation, request: JITRequest) async throws -> Current {
        let deadline = MonotonicDeadline(instant: observation.expiresAt)
        try check(request, deadline: deadline)
        guard observation.request == request else { throw Self.failure(.staleGeneration, request: request) }
        let current: Current
        do {
            current = try await readCurrent(request)
        } catch {
            try check(request, deadline: deadline)
            throw Self.readFailure(error, request: request)
        }
        try check(request, deadline: deadline)
        let now = clock.now()
        let identity = request.context.operation
        guard observation.observedAt <= now, current.sessionID == observation.sessionID,
              current.operation.operationID == identity.operationID, current.operation.attemptID == identity.attemptID,
              current.operation.plan.kind == .jit, current.operation.plan.requestID == identity.requestID,
              current.operation.scope == current.context.scope,
              current.operation.generations == current.context.generations else {
            throw Self.failure(.staleGeneration, request: request)
        }
        try observation.validate(for: request, currentScope: current.context.scope,
            currentGenerations: current.context.generations, currentProcess: current.process,
            currentServices: current.services, currentSessionGeneration: current.sessionGeneration, at: now)
        return current
    }

    private static func classify(_ observation: JITObservation, operation: OperationSnapshot) -> State {
        if operation.state == .recoveryRequired { return .recoveryRequired }
        switch observation.state {
        case .notObserved: return .notObserved
        case .serverAcknowledged: return .serverAcknowledged
        case .attachmentAcknowledged: return .attachmentAcknowledged
        case .independentlyVerified: return .targetVerified
        case .invalidated(let reason): return .invalidated(reason)
        case .unknown: return .recoveryRequired
        case .failed(let failure):
            if failure.effectCertainty == .unknown || failure.effectCertainty == .partial { return .recoveryRequired }
            return .failed(failure.code)
        }
    }

    private func check(_ request: JITRequest, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, request: request) }
        let now = clock.now()
        guard !deadline.isExpired(at: now), !request.context.deadline.isExpired(at: now) else {
            throw Self.failure(.deadlineExceeded, request: request)
        }
    }

    private static func readFailure(_ error: any Error, request: JITRequest) -> Failure {
        let identity = request.context.operation
        if let failure = error as? Failure {
            guard failure.operationID == nil || failure.operationID == identity.operationID,
                  failure.attemptID == nil || failure.attemptID == identity.attemptID,
                  failure.scope == nil || failure.scope == request.context.scope else {
                return Self.failure(.staleGeneration, request: request)
            }
            return failure
        }
        return .normalized(error, as: .init(domain: .system, code: .backendFailure, phase: .observing,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .startNewAttempt),
            operationID: identity.operationID, attemptID: identity.attemptID, scope: request.context.scope)
    }

    private static func failure(_ code: FailureCode, request: JITRequest) -> Failure {
        let cancelling = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelling ? .cancellation : .application, code: code,
            phase: .observing, retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .startNewAttempt), operationID: request.context.operation.operationID,
            attemptID: request.context.operation.attemptID, scope: request.context.scope)
    }
}
