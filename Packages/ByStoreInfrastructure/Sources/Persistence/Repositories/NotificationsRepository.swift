@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M15's desired notification metadata and read-only view of its original P18 replay holds.
public actor NotificationsRepository {
    public struct RetainedProjection: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let idempotencyKey: RequestID
        public let context: NotificationContext
        public let revision: ProjectionRevision
        public let recordRevision: UInt64
        public let requests: [NotificationRequest]

        fileprivate init(_ value: NotificationProjection, recordRevision: UInt64) {
            idempotencyKey = value.idempotencyKey
            context = value.context
            revision = value.revision
            self.recordRevision = recordRevision
            requests = value.requests
        }

        public var isTombstone: Bool { requests.isEmpty }
        public var description: String { "RetainedProjection(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The cursor and terminal evidence still describe the original M17 scan. Filtering out
    /// another consumer does not shorten or acknowledge that scan.
    public struct EventObligationPage: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let request: RecoveryInventoryRequest
        public let obligations: [RecoveryOutboxHold]
        public let unknownLegacy: [RecoveryOutboxUnknown]
        public let end: RecoveryInventoryPageEnd

        fileprivate init(_ page: RecoveryInventoryPage<RecoveryOutboxEntry>) {
            request = page.request
            obligations = page.entries.compactMap {
                guard case .hold(let hold) = $0, hold.consumer == .notifications else { return nil }
                return hold
            }
            unknownLegacy = page.entries.compactMap {
                guard case .unknownLegacy(let entry) = $0 else { return nil }
                return entry
            }
            end = page.end
        }

        public var description: String { "EventObligationPage(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias CurrentContext = @Sendable (NotificationContext) async throws -> NotificationContext

    private let store: PrivateStore
    private let schema: StoreSchema
    private let installationID: InstallationID
    private let discovery: any RecoveryOutboxDiscoveryPort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let current: CurrentContext

    public init(store: PrivateStore, schema: StoreSchema, installationID: InstallationID,
                discovery: any RecoveryOutboxDiscoveryPort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date, current: @escaping CurrentContext) {
        self.store = store
        self.schema = schema
        self.installationID = installationID
        self.discovery = discovery
        self.clock = clock
        self.wallClock = wallClock
        self.current = current
    }

    /// Historical desired state has no authorization observation or foreground consent.
    public func retained(_ key: RequestID, context: NotificationContext, deadline: MonotonicDeadline)
        async throws -> RetainedProjection? {
        try await open(context.scope, deadline: deadline)
        let stored = try await projection(key, context: context, deadline: deadline)
        return stored.map { RetainedProjection($0.value, recordRevision: $0.recordRevision) }
    }

    /// An empty successor is a tombstone. The versioned owner CAS protects both creation
    /// and replacements; an uncertain receipt is returned to the caller for exact readback.
    public func write(_ desired: NotificationProjection, replacing expectedProjection: ProjectionRevision?,
                      expected: StoreRevision, operation: OperationIdentity, batchID: UUID) async throws -> CommitReceipt {
        let context = desired.context
        try checkExpected(expected, context: context, operation: operation)
        guard desired.revision.rawValue > (expectedProjection?.rawValue ?? 0),
              expectedProjection != nil || !desired.requests.isEmpty,
              case .observeCurrent = desired.authorizationRequest.mode else {
            throw failure(.invalidInput, context.scope)
        }
        try await open(context.scope, deadline: desired.deadline)
        let original = try await projection(desired.idempotencyKey, context: context, deadline: desired.deadline)
        let live = try await store.revision(for: context.scope, generations: context.generations)
        if original?.value == desired {
            // An exact retry is adjudicated by M17's existing commit ledger. It cannot
            // turn an already current value into a new mutation.
            guard expected.value < live.value else { throw failure(.duplicateIdentity, context.scope) }
        } else {
            guard live == expected, original?.value.revision == expectedProjection else {
                throw failure(.staleGeneration, context.scope)
            }
        }
        let currentContext = try await requireCurrent(context, deadline: desired.deadline)
        try desired.validate(currentContext: currentContext, currentRevision: desired.revision,
                             currentNotificationGeneration: currentContext.notificationGeneration,
                             at: clock.now(), wallClock: wallClock())
        return try await commit(.upsert(.notificationProjection(desired)), expected: expected,
                                operation: operation, batchID: batchID, deadline: desired.deadline)
    }

    /// Removes only an exact tombstone. This owner cannot remove held P18 input, change an
    /// outbox consumer's cursor, or cancel an OS request through the store.
    public func remove(_ tombstone: RetainedProjection, expected: StoreRevision,
                       operation: OperationIdentity, batchID: UUID, deadline: MonotonicDeadline) async throws -> CommitReceipt {
        let context = tombstone.context
        try checkExpected(expected, context: context, operation: operation)
        guard tombstone.isTombstone else { throw failure(.userRejected, context.scope) }
        try await open(context.scope, deadline: deadline)
        let original = try await projection(tombstone.idempotencyKey, context: context, deadline: deadline)
        let live = try await store.revision(for: context.scope, generations: context.generations)
        if let original {
            guard live == expected, original.recordRevision == tombstone.recordRevision,
                  original.value.revision == tombstone.revision, original.value.context == context, original.value.requests.isEmpty else {
                throw failure(.staleGeneration, context.scope)
            }
        } else {
            // Only a matching previously committed batch can succeed when the row is absent.
            guard expected.value < live.value else { throw failure(.staleGeneration, context.scope) }
        }
        _ = try await requireCurrent(context, deadline: deadline)
        return try await commit(.remove(.notification(tombstone.idempotencyKey), expectedRecordRevision: tombstone.recordRevision),
                                expected: expected, operation: operation, batchID: batchID, deadline: deadline)
    }

    /// The original event owner includes these mappings in its existing P18 event CAS.
    /// This describes required notification replay and does not commit or acknowledge the event.
    public static func replayHolds(for event: CommittedOperationEvent, scope: Scope, resources: [RecoveryResource]) throws
        -> [RecoveryOutboxHold] {
        // Match the existing per-event hold bound before constructing the typed projection.
        guard (1...128).contains(resources.count), Set(resources).count == resources.count,
              event.terminalSnapshot.map({ $0.scope == scope }) ?? true else {
            throw Failure(classification: .init(domain: .persistence, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
        }
        let operation = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        return try resources.map { resource in
            try RecoveryOutboxHold(resource: resource, owner: event.owner, operation: operation,
                scope: scope, generations: event.generations, eventRevision: event.committedRevision,
                consumer: .notifications, delivery: .awaitingAcknowledgement)
        }
    }

    /// Uses the authoritative P18 outbox view unchanged. M15 is a replay consumer; the
    /// protected resource's original owner retains resolution authority.
    public func eventObligations(_ request: RecoveryInventoryRequest) async throws -> EventObligationPage {
        let view = request.query.view
        guard case .outbox(let partition) = request.query.target,
              partition.scope.installationID == installationID,
              view.revision.scope.installationID == installationID,
              view.revision.schemaID == schema.id, view.revision.schemaVersion == schema.version else {
            throw failure(.invalidInput, view.revision.scope)
        }
        try view.validate(at: clock.now())
        let page = try await discovery.outboxEntries(request)
        try view.validate(at: clock.now())
        guard page.request == request else { throw failure(.staleGeneration, partition.scope) }
        return EventObligationPage(page)
    }

    private func projection(_ key: RequestID, context: NotificationContext, deadline: MonotonicDeadline)
        async throws -> (value: NotificationProjection, recordRevision: UInt64)? {
        let stored = try await store.readHistorical(owner: .notifications, key: .notification(key),
                                                     scope: context.scope, generations: context.generations)
        try checkTime(context.scope, deadline: deadline)
        guard let stored else { return nil }
        guard !stored.quarantined, case .notificationProjection(let value) = stored.historicalRecord,
              value.idempotencyKey == key, value.context.scope == context.scope,
              value.context.generations == context.generations else {
            throw failure(.staleGeneration, context.scope)
        }
        return (value, stored.recordRevision)
    }

    private func commit(_ mutation: OwnerStoreMutation, expected: StoreRevision, operation: OperationIdentity,
                        batchID: UUID, deadline: MonotonicDeadline) async throws -> CommitReceipt {
        try checkTime(expected.scope, deadline: deadline)
        let plan = try OwnerMutationPlan(id: batchID, owner: .notifications, operation: operation, scope: expected.scope,
            generations: expected.generations, deadline: deadline, mutations: [mutation])
        return try await store.commit(.ownerChanges(plan), expectedRevision: expected)
    }

    private func open(_ scope: Scope, deadline: MonotonicDeadline) async throws {
        guard scope.installationID == installationID else { throw failure(.staleGeneration, scope) }
        try checkTime(scope, deadline: deadline)
        let readiness = try await store.open(schema)
        try checkTime(scope, deadline: deadline)
        switch readiness {
        case .ready: break
        case .locked(let error), .unavailable(let error), .corrupt(let error): throw error
        case .unsupportedSchema, .migrationRequired: throw failure(.unavailable, scope)
        }
    }

    private func requireCurrent(_ context: NotificationContext, deadline: MonotonicDeadline) async throws -> NotificationContext {
        let value: NotificationContext
        do { value = try await current(context) }
        catch {
            throw Failure.normalized(error, as: failure(.unavailable, context.scope).classification, scope: context.scope)
        }
        try checkTime(context.scope, deadline: deadline)
        guard value == context else { throw failure(.staleGeneration, context.scope) }
        return value
    }

    private func checkExpected(_ revision: StoreRevision, context: NotificationContext, operation: OperationIdentity) throws {
        guard operation.requestID != nil, revision.scope == context.scope, revision.generations == context.generations,
              revision.schemaID == schema.id, revision.schemaVersion == schema.version else {
            throw failure(.staleGeneration, context.scope)
        }
    }

    private func checkTime(_ scope: Scope, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, scope) }
        if deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, scope) }
    }

    private func failure(_ code: FailureCode, _ scope: Scope) -> Failure {
        let cancelled = code == .cancelled
        let timing = cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: timing ? .cancellation : .persistence, code: code,
            phase: .validating, retry: .never, effectCertainty: cancelled ? .cancelled : .unavailable, recoveryAction: .none),
            scope: scope)
    }
}
