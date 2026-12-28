@_spi(PrivateStore) import ByStoreDomain
import CryptoKit
import Foundation

/// M15 compares owner-committed source observations and submits exact local notification events.
public struct UpdateAndNewsNotifications: Sendable {
    public struct Snapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: NotificationContext
        public let revision: CatalogRevision
        fileprivate let updates: [ReleaseDescriptor]
        fileprivate let news: [CatalogSourceNews]

        /// The installed-app owner supplies the latest supported offers for installed apps only.
        /// M09 supplies the committed catalog observation and its validated news.
        public init(context: NotificationContext, observation: CatalogObservation,
                    installedUpdates: [ReleaseDescriptor], news: [CatalogSourceNews]) throws {
            guard let revision = observation.lastGoodRevision, observation.freshness == .current,
                  observation.sourceID == context.scope.sourceID, context.scope.appID == nil,
                  revision.revision > 0, revision.sourceGeneration == context.sourceGeneration else {
                throw UpdateAndNewsNotifications.failure(.staleGeneration, context)
            }
            guard installedUpdates.count < OwnerMutationPlan.maximumMutations,
                  news.count <= SourceApplication.maximumNewsItems,
                  Set(installedUpdates.map(\.sourceAppID)).count == installedUpdates.count,
                  Set(installedUpdates.map(\.key.sourceApplication)).count == installedUpdates.count,
                  Set(news.map(\.item.identifier)).count == news.count,
                  installedUpdates.allSatisfy({ $0.catalogRevision == revision }) else {
                throw UpdateAndNewsNotifications.failure(.invalidInput, context)
            }
            self.context = context
            self.revision = revision
            updates = installedUpdates
            self.news = news
        }

        public var description: String { "CatalogNotificationSnapshot(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Change: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let id: NotificationID
        public let key: RequestID
        public let kind: NotificationKind
        public let context: NotificationContext
        public let revision: CatalogRevision
        fileprivate let subject: NotificationSubjectReference
        fileprivate let committedEvent: NotificationCommittedEvent
        fileprivate let copy: NotificationCopy
        fileprivate let route: NotificationRoutingIntent

        fileprivate init(_ snapshot: Snapshot, applicationID: SourceAppID) {
            let revision = snapshot.revision
            self.init(snapshot, subject: .catalogApplication(sourceID: revision.sourceID,
                applicationID: applicationID, revision: revision),
                event: .catalog(sourceID: revision.sourceID, applicationID: applicationID, revision: revision),
                copy: .catalogUpdate, route: .catalogApplication(applicationID),
                stableSubject: applicationID.rawValue.uuidString)
        }

        fileprivate init(_ snapshot: Snapshot, article: ByStoreDomain.SHA256Digest) {
            self.init(snapshot, subject: .catalogNews(revision: snapshot.revision, article: article),
                event: .catalogNews(revision: snapshot.revision, article: article),
                copy: .catalogNews, route: .none, stableSubject: article.hex)
        }

        private init(_ snapshot: Snapshot, subject: NotificationSubjectReference, event: NotificationCommittedEvent,
                     copy: NotificationCopy, route: NotificationRoutingIntent, stableSubject: String) {
            self.subject = subject
            committedEvent = event
            self.copy = copy
            self.route = route
            kind = copy.kind
            context = snapshot.context
            revision = snapshot.revision
            id = NotificationID(installationID: context.scope.installationID, subjectID: subject.identifier,
                kind: kind.identifier, eventGeneration: context.notificationGeneration)

            let fields = [id.installationID.rawValue.uuidString, revision.sourceID.rawValue.uuidString,
                          kind.rawValue, String(id.eventGeneration.rawValue), stableSubject]
            let bytes = Array(SHA256.hash(data: Data(fields.joined(separator: "/").utf8)).prefix(16))
            key = RequestID(UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                       bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])))
        }

        public var description: String { "CatalogNotificationChange(\(kind.rawValue), <redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Delta: Sendable {
        public let availableUpdates: Int
        public let changes: [Change]
    }

    public enum Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case receipt(NotificationScheduleReceipt)
        case reconciliationRequired(Change, NotificationScheduleReceipt?, Failure)

        public var description: String { "CatalogNotificationResult(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias ReadCurrent = @Sendable (Scope, MonotonicDeadline) async throws
        -> (NotificationContext, CatalogObservation)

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

    public static func compare(previous: Snapshot?, current: Snapshot) throws -> Delta {
        if Task.isCancelled { throw failure(.cancelled, current.context) }
        if let previous {
            guard previous.context.scope == current.context.scope,
                  previous.context.generations == current.context.generations,
                  previous.revision.sourceGeneration == current.revision.sourceGeneration,
                  previous.revision.revision < current.revision.revision || previous.revision == current.revision else {
                throw failure(.staleGeneration, current.context)
            }
            if previous.revision == current.revision {
                return Delta(availableUpdates: current.updates.count, changes: [])
            }
        }

        let oldUpdates = Dictionary(uniqueKeysWithValues: (previous?.updates ?? []).map {
            ($0.key.sourceApplication, $0.key)
        })
        let oldNews = Set((previous?.news ?? []).map(\.item.identifier))
        var changes = current.updates.sorted { $0.sourceAppID.rawValue.uuidString < $1.sourceAppID.rawValue.uuidString }
            .compactMap { update -> Change? in
                if let old = oldUpdates[update.key.sourceApplication],
                   old.version == update.key.version, old.build == update.key.build { return nil }
                return Change(current, applicationID: update.sourceAppID)
            }
        for item in current.news.sorted(by: { $0.item.identifier.value < $1.item.identifier.value })
            where item.requestsNotification && !oldNews.contains(item.item.identifier) {
            let normalized = item.item.identifier.value.precomposedStringWithCanonicalMapping
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: Data(normalized.utf8))))
            changes.append(Change(current, article: digest))
        }
        if !changes.isEmpty, let previous,
           current.context.notificationGeneration.rawValue <= previous.context.notificationGeneration.rawValue {
            throw failure(.staleGeneration, current.context)
        }
        return Delta(availableUpdates: current.updates.count, changes: changes)
    }

    /// The stable event and request keys are reused on replay. The injected M15 port owns OS deduplication.
    public func apply(_ change: Change, schedule: NotificationScheduleConstraints,
                      deadline: MonotonicDeadline) async throws -> Result {
        try await requireCurrent(change, deadline: deadline)
        let request = try NotificationRequest(id: change.id, idempotencyKey: change.key, context: change.context,
            subject: change.subject, kind: change.kind, copy: change.copy, routingIntent: change.route,
            schedule: schedule, deadline: deadline)
        if schedule.eligibility(at: wallClock()) == .expired {
            return .receipt(try Self.receipt(for: request, outcome: .expired))
        }

        let queriedAt = clock.now()
        let authorization = try AuthorizationRequest(requestID: change.key, context: change.context,
            deadline: deadline, mode: .observeCurrent, interactionPolicy: .backgroundReadOnly)
        let observation: AuthorizationObservation
        do {
            observation = try await notifications.authorization(authorization)
        } catch {
            try check(change, deadline: deadline)
            throw Self.readFailure(error, change.context)
        }
        try await requireCurrent(change, deadline: deadline)
        try observation.validate(for: authorization, currentContext: change.context, at: clock.now())
        guard observation.observedAt >= queriedAt else { throw Self.failure(.staleGeneration, change.context) }
        if schedule.eligibility(at: wallClock()) == .expired {
            return .receipt(try Self.receipt(for: request, outcome: .expired))
        }
        guard request.isAuthorized(by: observation) else {
            return .receipt(try Self.receipt(for: request, outcome: .notAuthorized))
        }

        let event = try NotificationEvent(idempotencyKey: change.key, context: change.context,
            committedEvent: change.committedEvent, authorizationRequest: authorization, authorization: observation,
            requests: [request])
        try event.validate(currentContext: change.context, currentNotificationGeneration: change.id.eventGeneration,
                           at: clock.now(), wallClock: wallClock())
        let receipt: NotificationScheduleReceipt
        do {
            receipt = try await notifications.apply(event)
            try receipt.validate(for: event)
        } catch {
            return .reconciliationRequired(change, nil, Self.uncertain(change.context))
        }
        do {
            try await requireCurrent(change, deadline: deadline)
        } catch {
            return .reconciliationRequired(change, receipt, Self.uncertain(change.context))
        }
        if receipt.hasUnknownOutcome {
            return .reconciliationRequired(change, receipt, Self.uncertain(change.context))
        }
        return .receipt(receipt)
    }

    private func requireCurrent(_ change: Change, deadline: MonotonicDeadline) async throws {
        try check(change, deadline: deadline)
        let (context, catalog): (NotificationContext, CatalogObservation)
        do {
            (context, catalog) = try await readCurrent(change.context.scope, deadline)
        } catch {
            try check(change, deadline: deadline)
            throw Self.readFailure(error, change.context)
        }
        try check(change, deadline: deadline)
        guard context == change.context, catalog.freshness == .current,
              catalog.sourceID == change.revision.sourceID, catalog.lastGoodRevision == change.revision else {
            throw Self.failure(.staleGeneration, change.context)
        }
    }

    private func check(_ change: Change, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, change.context) }
        guard !deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, change.context) }
    }

    private static func receipt(for request: NotificationRequest,
                                outcome: NotificationScheduleOutcome) throws -> NotificationScheduleReceipt {
        let item = try NotificationScheduleItem(notificationID: request.id, idempotencyKey: request.idempotencyKey,
            outcome: outcome)
        return try NotificationScheduleReceipt(context: request.context, requestID: request.idempotencyKey,
            expectedNotificationIDs: [request.id], items: [item])
    }

    private static func readFailure(_ error: any Error, _ context: NotificationContext) -> Failure {
        if let failure = error as? Failure {
            guard failure.scope == nil || failure.scope == context.scope else { return Self.failure(.staleGeneration, context) }
            return failure
        }
        return .normalized(error, as: .init(domain: .system, code: .backendFailure, phase: .observing,
            retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .startNewAttempt), scope: context.scope)
    }

    private static func failure(_ code: FailureCode, _ context: NotificationContext) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelled ? .cancellation : .application, code: code,
            phase: .validating, retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .startNewAttempt),
            scope: context.scope)
    }

    private static func uncertain(_ context: NotificationContext) -> Failure {
        Failure(classification: .init(domain: .system, code: .unknownOutcome, phase: .submitted,
            retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
            scope: context.scope)
    }
}
