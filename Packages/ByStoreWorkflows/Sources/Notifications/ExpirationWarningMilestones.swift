import ByStoreDomain
import CryptoKit
import Foundation

/// M15 plans warnings for the host app using the installed-app owner's current record.
public struct ExpirationWarningMilestones: Sendable {
    public typealias ReadCurrent = @Sendable (NotificationContext, MonotonicDeadline) async throws
        -> (NotificationContext, InstalledApplicationRecord?)

    private let hostID: InstalledAppID
    private let hostKey: InstalledApplicationKey
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let readCurrent: ReadCurrent
    private let authorize: @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation

    public init(hostID: InstalledAppID, hostKey: InstalledApplicationKey, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, readCurrent: @escaping ReadCurrent,
                authorize: @escaping @Sendable (AuthorizationRequest) async throws -> AuthorizationObservation) {
        self.hostID = hostID
        self.hostKey = hostKey
        self.clock = clock
        self.wallClock = wallClock
        self.readCurrent = readCurrent
        self.authorize = authorize
    }

    /// The caller commits this projection through M15's repository before asking P14 to reconcile it.
    public func prepare(context: NotificationContext, revision: ProjectionRevision, requestID: RequestID,
                        deadline: MonotonicDeadline) async throws -> NotificationProjection {
        guard context.scope.appID == .installed(hostKey), revision.rawValue > 0 else {
            throw Self.failure(.invalidInput, context)
        }
        let query = try AuthorizationRequest(requestID: requestID, context: context, deadline: deadline,
            mode: .observeCurrent, interactionPolicy: .backgroundReadOnly)
        let before = try await current(for: query)
        let queriedAt = clock.now()
        let observation: AuthorizationObservation
        do {
            observation = try await authorize(query)
        } catch {
            try query.validate(currentContext: context, at: clock.now())
            throw Self.readFailure(error, context)
        }
        let after = try await current(for: query)
        try observation.validate(for: query, currentContext: context, at: clock.now())
        guard before == after, observation.observedAt >= queriedAt else {
            throw Self.failure(.staleGeneration, context)
        }
        let requests = try requests(for: after, query: query)
        return try NotificationProjection(idempotencyKey: requestID, context: context, revision: revision,
            authorizationRequest: query, authorization: observation, requests: requests, deadline: deadline)
    }

    private func current(for query: AuthorizationRequest) async throws -> InstalledApplicationRecord? {
        try query.validate(currentContext: query.context, at: clock.now())
        let observed: (NotificationContext, InstalledApplicationRecord?)
        do {
            observed = try await readCurrent(query.context, query.deadline)
        } catch {
            try query.validate(currentContext: query.context, at: clock.now())
            throw Self.readFailure(error, query.context)
        }
        try query.validate(currentContext: observed.0, at: clock.now())
        if let record = observed.1 {
            guard record.scope == query.context.scope, record.key == hostKey, record.installedApplicationID == hostID else {
                throw Self.failure(.staleGeneration, query.context)
            }
        }
        return observed.1
    }

    private func requests(for record: InstalledApplicationRecord?, query: AuthorizationRequest) throws
        -> [NotificationRequest] {
        guard let record, record.activity == .active, let expiry = record.expiresAt else { return [] }
        let now = wallClock()
        guard now.timeIntervalSinceReferenceDate.isFinite else { throw Self.failure(.unavailable, query.context) }
        let subject = NotificationSubjectReference.installedApplication(.init(installedApplicationID: hostID,
            key: hostKey, revision: record.revision))
        let milestones: [(NotificationCopy, TimeInterval)] = [(.expiration24Hours, 86_400),
            (.expiration6Hours, 21_600), (.expirationAtExpiry, 0)]
        return try milestones.compactMap { copy, secondsBefore in
            let fireAt = expiry.addingTimeInterval(-secondsBefore)
            guard fireAt > now else { return nil }
            let id = NotificationID(installationID: query.context.scope.installationID,
                subjectID: subject.identifier, kind: copy.kind.identifier,
                eventGeneration: query.context.notificationGeneration)
            // This is a one-shot warning. At reconciliation time it must still be in the future.
            let expiresAt = Date(timeIntervalSinceReferenceDate: fireAt.timeIntervalSinceReferenceDate.nextUp)
            return try NotificationRequest(id: id, idempotencyKey: Self.requestKey(id, hostID: hostID),
                context: query.context, subject: subject, kind: copy.kind, copy: copy,
                routingIntent: .installedApplication(hostID),
                schedule: .init(fireAt: fireAt, expiresAt: expiresAt), deadline: query.deadline)
        }
    }

    private static func requestKey(_ id: NotificationID, hostID: InstalledAppID) -> RequestID {
        let fields = [id.installationID.rawValue.uuidString, hostID.rawValue.uuidString, id.kind.rawValue,
            String(id.eventGeneration.rawValue)]
        let bytes = Array(SHA256.hash(data: Data(fields.joined(separator: "/").utf8)).prefix(16))
        return RequestID(UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])))
    }

    private static func readFailure(_ error: any Error, _ context: NotificationContext) -> Failure {
        if let failure = error as? Failure {
            guard failure.scope == nil || failure.scope == context.scope else { return Self.failure(.staleGeneration, context) }
            return failure
        }
        return Self.failure(error is CancellationError ? .cancelled : .unavailable, context)
    }

    private static func failure(_ code: FailureCode, _ context: NotificationContext) -> Failure {
        Failure(classification: .init(domain: code == .cancelled ? .cancellation : .application, code: code,
            phase: .observing, retry: .safeRead, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .retrySafeRead), scope: context.scope)
    }
}
