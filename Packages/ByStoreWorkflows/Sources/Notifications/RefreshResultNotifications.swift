import ByStoreDomain
import Foundation

/// M15 presents the M14 selection and P18 committed facts. It never initiates a refresh.
public struct RefreshResultNotifications: Sendable {
    public enum Suppression: Equatable, Sendable {
        case noConnection
        case noVPN
        case noInstalledApps
    }

    public struct AppFailure: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let application: InstalledApplicationRevisionBinding
        public let operation: OperationIdentity
        public let failure: Failure

        public init(application: InstalledApplicationRevisionBinding, operation: OperationIdentity, failure: Failure) {
            self.application = application
            self.operation = operation
            self.failure = failure
        }

        public var description: String { "RefreshAppFailure(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Report: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let refreshed: [InstalledApplicationRevisionBinding]
        public let failed: [AppFailure]
        public let skippedRunning: [InstalledApplicationRevisionBinding]

        public var description: String { "RefreshNotificationReport(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadCurrent = @Sendable (NotificationContext) async throws -> NotificationContext
    /// Atomically creates the initial P14 desired projection. A replay returns false.
    /// A lost commit acknowledgment throws; only a known new commit admits an OS submission.
    public typealias CommitNewTip = @Sendable (NotificationProjection) async throws -> Bool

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

    public func deliverResult(trigger: BackgroundTrigger, selection: BackgroundRefreshSelection,
                              completion: TriggerCompletion, failures: [AppFailure], suppression: Suppression? = nil,
                              context: NotificationContext, revision: ProjectionRevision,
                              schedule: NotificationScheduleConstraints, deadline: MonotonicDeadline) async throws
        -> (Report, NotificationScheduleReceipt?) {
        guard trigger.source == .fetch || trigger.source == .notification,
              trigger.scope == context.scope, trigger.generations == context.generations,
              selection.scope == trigger.scope, selection.generations == trigger.generations,
              selection.interactionPolicy == .backgroundReadOnly, selection.deadline == trigger.deadline,
              failures.count <= BackgroundRefreshSelection.maximumCandidates, revision.rawValue > 0 else {
            throw Self.failure(.invalidInput, context.scope)
        }
        try completion.validate(for: trigger, currentScope: context.scope, currentGenerations: context.generations)
        let candidates = Dictionary(grouping: selection.headlessEligibleApplications, by: \.key)
        guard candidates.values.allSatisfy({ $0.count == 1 }) else { throw Self.failure(.invalidInput, context.scope) }
        let committed = try completion.outcome.committedWork.map { work in
            guard case .installed(let key) = work.scope.appID, let candidate = candidates[key]?.first else {
                throw Self.failure(.staleGeneration, context.scope)
            }
            return (candidate, work.identity)
        }
        let attempted = committed.map(\.0) + failures.map(\.application)
        let operations = committed.map(\.1) + failures.map(\.operation)
        guard Set(attempted).count == attempted.count,
              Set(operations.map(\.operationID)).count == operations.count,
              failures.allSatisfy({ item in
                  guard let scope = item.failure.scope else { return false }
                  return candidates[item.application.key]?.first == item.application
                      && scope.installationID == context.scope.installationID && scope.deviceID == context.scope.deviceID
                      && scope.accountID == context.scope.accountID && scope.teamID == context.scope.teamID
                      && scope.appID == .installed(item.application.key)
                      && item.failure.operationID == item.operation.operationID
                      && item.failure.attemptID == item.operation.attemptID
              }), suppression != .noInstalledApps || selection.candidates.isEmpty else {
            throw Self.failure(.invalidInput, context.scope)
        }
        switch completion.outcome {
        case .noData where !failures.isEmpty, .newData where !failures.isEmpty:
            throw Self.failure(.invalidInput, context.scope)
        default:
            break
        }

        let failed = failures.sorted { Self.sortKey($0.application) < Self.sortKey($1.application) }
        let refreshed = committed.map(\.0).sorted { Self.sortKey($0) < Self.sortKey($1) }
        let skipped = selection.candidates.filter { $0.reason == .alreadyRunning }.map(\.application)
            .sorted { Self.sortKey($0) < Self.sortKey($1) }
        let report = Report(refreshed: refreshed, failed: failed, skippedRunning: skipped)
        try await requireCurrent(context, deadline: deadline)
        guard completion.completedAt <= clock.now() else { throw Self.failure(.staleGeneration, context.scope) }
        guard suppression == nil, !attempted.isEmpty else { return (report, nil) }

        let subject: NotificationSubjectReference
        let copy: NotificationCopy
        switch completion.outcome {
        case .failed(let batchFailure, _):
            guard batchFailure.effectCertainty != .unknown, batchFailure.effectCertainty != .cancelled,
                  let known = failed.first(where: { entry in
                      entry.failure.effectCertainty == .confirmed || entry.failure.effectCertainty == .unavailable
                  }) else { return (report, nil) }
            subject = .operation(known.operation)
            copy = .operationFailed
        case .newData:
            guard let first = committed.min(by: { Self.sortKey($0.0) < Self.sortKey($1.0) }) else {
                return (report, nil)
            }
            subject = .operation(first.1)
            copy = .operationSucceeded
        case .noData, .deferred:
            return (report, nil)
        }

        guard let projection = try await prepare(subject: subject, copy: copy, route: .none,
                key: .init(trigger.id.rawValue), context: context, revision: revision,
                schedule: schedule, deadline: deadline) else { return (report, nil) }
        return (report, try await reconcile(projection))
    }

    /// The local-device context is independent of the current account and team.
    /// The retained desired projection remains available for reconciliation after an interruption.
    public func scheduleFirstFetchTip(trigger: BackgroundTrigger, configuration: M14BackgroundConfiguration,
                                      reminder: M15LaunchReminderProjection, context: NotificationContext,
                                      deadline: MonotonicDeadline, commit: CommitNewTip) async throws
        -> NotificationScheduleReceipt? {
        let scope = context.scope
        guard let device = scope.deviceID, let deviceGeneration = context.generations.device,
              scope == (try Scope(installationID: trigger.scope.installationID, deviceID: device)),
              context.generations == ContextGenerations(device: deviceGeneration),
              trigger.scope.deviceID == device, trigger.generations.device == deviceGeneration,
              configuration.scope.scope == reminder.scope, reminder.scope.installationID == scope.installationID else {
            throw Self.failure(.staleGeneration, scope)
        }
        guard trigger.source == .fetch || trigger.source == .notification,
              configuration.isBackgroundRefreshEnabled, !reminder.presentedLaunchReminderNotification else { return nil }

        let fireAt = wallClock().addingTimeInterval(3 * 60 * 60)
        let expiresAt = Date(timeIntervalSinceReferenceDate: fireAt.timeIntervalSinceReferenceDate.nextUp)
        let schedule = try NotificationScheduleConstraints(fireAt: fireAt, expiresAt: expiresAt)
        let key = RequestID(scope.installationID.rawValue)
        guard let projection = try await prepare(subject: .device(device), copy: .backgroundRefreshTip,
                route: .notificationSettings, key: key, context: context, revision: .init(rawValue: 1),
                schedule: schedule, deadline: deadline) else { return nil }
        let created: Bool
        do {
            created = try await commit(projection)
        } catch {
            if let failure = error as? Failure, failure.scope == nil || failure.scope == scope { throw failure }
            throw Self.uncertain(error, scope)
        }
        guard created else { return nil }
        return try await reconcile(projection, retained: true)
    }

    private func prepare(subject: NotificationSubjectReference, copy: NotificationCopy, route: NotificationRoutingIntent,
                         key: RequestID, context: NotificationContext, revision: ProjectionRevision,
                         schedule: NotificationScheduleConstraints, deadline: MonotonicDeadline) async throws
        -> NotificationProjection? {
        try await requireCurrent(context, deadline: deadline)
        let queriedAt = clock.now()
        let request = try AuthorizationRequest(requestID: .init(UUID()), context: context, deadline: deadline,
            mode: .observeCurrent, interactionPolicy: .backgroundReadOnly)
        let observation: AuthorizationObservation
        do {
            observation = try await notifications.authorization(request)
        } catch {
            try request.validate(currentContext: context, at: clock.now())
            throw Self.readFailure(error, context.scope)
        }
        try await requireCurrent(context, deadline: deadline)
        try observation.validate(for: request, currentContext: context, at: clock.now())
        guard observation.observedAt >= queriedAt else { throw Self.failure(.staleGeneration, context.scope) }
        guard observation.canScheduleAlerts, schedule.eligibility(at: wallClock()) != .expired else { return nil }

        let notification = try NotificationRequest(id: .init(installationID: context.scope.installationID,
            subjectID: subject.identifier, kind: copy.kind.identifier, eventGeneration: context.notificationGeneration),
            idempotencyKey: key, context: context, subject: subject, kind: copy.kind, copy: copy, routingIntent: route,
            schedule: schedule, deadline: deadline)
        return try NotificationProjection(idempotencyKey: key, context: context, revision: revision,
            authorizationRequest: request, authorization: observation, requests: [notification], deadline: deadline)
    }

    private func reconcile(_ projection: NotificationProjection, retained: Bool = false) async throws
        -> NotificationScheduleReceipt {
        if !retained { try await requireCurrent(projection.context, deadline: projection.deadline) }
        do {
            if retained { try await requireCurrent(projection.context, deadline: projection.deadline) }
            let receipt = try await notifications.reconcile(projection)
            try await requireCurrent(projection.context, deadline: projection.deadline)
            try receipt.validate(for: projection)
            return receipt
        } catch {
            throw Self.uncertain(error, projection.context.scope)
        }
    }

    private func requireCurrent(_ context: NotificationContext, deadline: MonotonicDeadline) async throws {
        if Task.isCancelled { throw Self.failure(.cancelled, context.scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, context.scope) }
        let current: NotificationContext
        do {
            current = try await readCurrent(context)
        } catch {
            throw Self.readFailure(error, context.scope)
        }
        if Task.isCancelled { throw Self.failure(.cancelled, context.scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, context.scope) }
        guard current == context else { throw Self.failure(.staleGeneration, context.scope) }
    }

    private static func uncertain(_ error: any Error, _ scope: Scope) -> Failure {
        let code = Task.isCancelled ? .cancelled : readFailure(error, scope).code
        return Failure(classification: .init(domain: .system, code: code == .unavailable ? .unknownOutcome : code,
            phase: .submitted, retry: .afterReconciliation, effectCertainty: .unknown,
            recoveryAction: .reconcileEffect), scope: scope)
    }

    private static func sortKey(_ application: InstalledApplicationRevisionBinding) -> String {
        application.installedApplicationID.rawValue.uuidString
    }

    private static func readFailure(_ error: any Error, _ scope: Scope) -> Failure {
        if let failure = error as? Failure {
            return failure.scope == nil || failure.scope == scope ? failure : Self.failure(.staleGeneration, scope)
        }
        return Self.failure(error is CancellationError ? .cancelled : .unavailable, scope)
    }

    private static func failure(_ code: FailureCode, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
            code: code, phase: .observing, retry: .safeRead,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .retrySafeRead), scope: scope)
    }
}
