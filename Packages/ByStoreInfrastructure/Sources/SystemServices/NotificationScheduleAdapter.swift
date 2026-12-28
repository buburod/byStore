import ByStoreDomain
import CryptoKit
import Foundation
import UserNotifications

/// Native P14 reconciliation for the three host-app warnings. M15 supplies the exact current
/// committed projection and retains authority over revisions, identities and generations.
public actor NotificationScheduleAdapter {
    public typealias IsCurrent = @Sendable (NotificationProjection) async throws -> Bool
    public typealias ReadPending = @Sendable () async throws -> Set<String>
    public typealias Enqueue = @Sendable (String, NotificationCopy, Date) async throws -> Bool
    public typealias Remove = @Sendable ([String]) async throws -> Void

    private let hostID: InstalledAppID
    private let scope: Scope
    private let prefix: String
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let isCurrent: IsCurrent
    private let observe: @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation
    private let pending: ReadPending
    private let enqueue: Enqueue
    private let remove: Remove
    private var reconciling = false

    public init(hostID: InstalledAppID, scope: Scope, clock: any MonotonicClock,
                isCurrent: @escaping IsCurrent) throws {
        let system = UserNotificationClient(clock: clock)
        try self.init(hostID: hostID, scope: scope, clock: clock, wallClock: { Date() },
            isCurrent: isCurrent, observe: { try await system.observe($0) },
            pending: {
                Set(await UNUserNotificationCenter.current().pendingNotificationRequests().map(\.identifier))
            }, enqueue: { identifier, copy, fireAt in
                let seconds = fireAt.timeIntervalSinceNow
                guard seconds > 0 else { return false }
                let content = UNMutableNotificationContent()
                content.title = "byStore"
                switch copy {
                case .expiration24Hours:
                    content.body = NSLocalizedString("byStore expires in 24 hours.", comment: "Expiration warning")
                case .expiration6Hours:
                    content.body = NSLocalizedString("byStore expires in 6 hours.", comment: "Expiration warning")
                case .expirationAtExpiry:
                    content.body = NSLocalizedString("byStore has expired.", comment: "Expiration warning")
                default:
                    return false
                }
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
                try await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                return true
            }, remove: {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: $0)
            })
    }

    public init(hostID: InstalledAppID, scope: Scope, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, isCurrent: @escaping IsCurrent,
                observe: @escaping @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation,
                pending: @escaping ReadPending, enqueue: @escaping Enqueue, remove: @escaping Remove) throws {
        guard case .installed = scope.appID else { throw Self.failure(.invalidInput, scope: scope) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let namespace = try encoder.encode(scope) + Data(hostID.rawValue.uuidString.utf8)
        let digest = SHA256.hash(data: namespace).map { String(format: "%02x", $0) }.joined()
        prefix = "byStore.expiration.\(digest)."
        self.hostID = hostID
        self.scope = scope
        self.clock = clock
        self.wallClock = wallClock
        self.isCurrent = isCurrent
        self.observe = observe
        self.pending = pending
        self.enqueue = enqueue
        self.remove = remove
    }

    public func reconcile(_ projection: NotificationProjection) async throws -> NotificationScheduleReceipt {
        guard projection.context.scope == scope, projection.requests.allSatisfy({ request in
            request.kind.category == .expirationWarning && request.id.subjectID == .installedApplication(hostID)
        }) else { throw Self.failure(.invalidInput, scope: scope) }
        guard !reconciling else { throw Self.failure(.unavailable, scope: scope) }
        reconciling = true
        defer { reconciling = false }

        var submitted = false
        do {
            try await requireCurrent(projection)
            let existing = try await pending()
            try await requireCurrent(projection)
            let query = try AuthorizationRequest(requestID: RequestID(UUID()), context: projection.context,
                deadline: projection.deadline, mode: .observeCurrent, interactionPolicy: .backgroundReadOnly)
            let started = clock.now()
            let permission = try await observe(query)
            try await requireCurrent(projection)
            try permission.validate(for: query, currentContext: projection.context, at: clock.now())
            guard permission.observedAt >= started else { throw Self.failure(.staleGeneration, scope: scope) }

            var retained: Set<String> = []
            var items: [NotificationScheduleItem] = []
            for request in projection.requests {
                try await requireCurrent(projection)
                try query.validate(currentContext: request.context, at: clock.now())
                let now = wallClock()
                guard now.timeIntervalSinceReferenceDate.isFinite else { throw Self.failure(.unavailable, scope: scope) }
                let outcome: NotificationScheduleOutcome
                if request.deadline.isExpired(at: clock.now()) || request.schedule.fireAt <= now {
                    outcome = .expired
                } else if !request.isAuthorized(by: permission) {
                    outcome = .notAuthorized
                } else {
                    let identifier = prefix + request.kind.rawValue + "." + String(request.id.eventGeneration.rawValue)
                    submitted = true
                    if try await enqueue(identifier, request.copy, request.schedule.fireAt) {
                        retained.insert(identifier)
                        outcome = .scheduled(.init(level: .serviceAcknowledged))
                    } else {
                        outcome = .expired
                    }
                    try await requireCurrent(projection)
                }
                items.append(try NotificationScheduleItem(notificationID: request.id, idempotencyKey: request.idempotencyKey,
                    outcome: outcome))
            }

            // Preserve the prior schedule if adding a replacement produces an uncertain result.
            let obsolete = Set(existing.filter(isOwnedIdentifier)).subtracting(retained)
            if !obsolete.isEmpty {
                try await requireCurrent(projection)
                submitted = true
                try await remove(obsolete.sorted())
                try await requireCurrent(projection)
                let remaining = try await pending()
                try await requireCurrent(projection)
                guard remaining.isDisjoint(with: obsolete) else {
                    throw Self.failure(.unknownOutcome, scope: scope, submitted: true)
                }
            }

            let receipt = try NotificationScheduleReceipt(context: projection.context, requestID: projection.idempotencyKey,
                expectedNotificationIDs: Set(projection.requests.map(\.id)), items: items)
            try receipt.validate(for: projection)
            return receipt
        } catch {
            let code: FailureCode
            if Task.isCancelled || error is CancellationError {
                code = .cancelled
            } else if let failure = error as? Failure, failure.scope == nil || failure.scope == scope {
                code = failure.code
            } else {
                code = submitted ? .unknownOutcome : .unavailable
            }
            throw Self.failure(code, scope: scope, submitted: submitted)
        }
    }

    private func requireCurrent(_ projection: NotificationProjection) async throws {
        try check(projection)
        let current = try await isCurrent(projection)
        try check(projection)
        guard current else { throw Self.failure(.staleGeneration, scope: scope) }
    }

    private func check(_ projection: NotificationProjection) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, scope: scope) }
        guard !projection.deadline.isExpired(at: clock.now()) else { throw Self.failure(.deadlineExceeded, scope: scope) }
    }

    private func isOwnedIdentifier(_ id: String) -> Bool {
        guard id.hasPrefix(prefix) else { return false }
        let suffix = id.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard suffix.count == 2, let kind = NotificationKind(rawValue: String(suffix[0])),
              kind.category == .expirationWarning, let generation = UInt64(suffix[1]) else { return false }
        return generation > 0 && suffix[1] == String(generation)
    }

    private static func failure(_ code: FailureCode, scope: Scope, submitted: Bool = false) -> Failure {
        Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .system,
            code: code, phase: submitted ? .submitted : .observing,
            retry: submitted ? .afterReconciliation : .safeRead,
            effectCertainty: submitted ? .unknown : (code == .cancelled ? .cancelled : .unavailable),
            recoveryAction: submitted ? .reconcileEffect : .retrySafeRead), scope: scope)
    }
}
