@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M16's app-side projection metadata. P20 publication owns the separate widget wire format
/// and reload effects. This repository never sends private input values to that boundary.
public actor WidgetBridgeRepository: WidgetBridgePort {
    public struct Current: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: WidgetProjectionContext
        public let installedRevisions: [InstalledAppID: InstalledApplicationRevision]
        public let deadline: MonotonicDeadline

        public init(context: WidgetProjectionContext, installedRevisions: [InstalledAppID: InstalledApplicationRevision],
                    deadline: MonotonicDeadline) {
            self.context = context
            self.installedRevisions = installedRevisions
            self.deadline = deadline
        }

        public var description: String { "WidgetCurrent(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct InputFile: Sendable {
        public let file: ProtectedFileReference
        public let authority: FileScope

        public init(file: ProtectedFileReference, authority: FileScope) {
            self.file = file
            self.authority = authority
        }
    }

    public struct InputObligations: Sendable {
        public let request: RecoveryInventoryRequest
        public let holds: [RecoveryOutboxHold]
        public let unknownLegacy: [RecoveryOutboxUnknown]
        public let end: RecoveryInventoryPageEnd
    }

    private let installationID: InstallationID
    private let schema: StoreSchema
    private let store: PrivateStore
    private let files: ProtectedFileStore
    private let discovery: any RecoveryOutboxDiscoveryPort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private let current: @Sendable (WidgetProjectionContext) async throws -> Current
    private let readInput: @Sendable (WidgetIconReference, WidgetProjectionContext) async throws -> InputFile
    private let permitsRemoval: @Sendable (WidgetProjectionIdentity, WidgetProjectionContext) async throws -> Bool

    public init(installationID: InstallationID, schema: StoreSchema, store: PrivateStore, files: ProtectedFileStore,
                discovery: any RecoveryOutboxDiscoveryPort, clock: any MonotonicClock,
                wallClock: @escaping @Sendable () -> Date,
                current: @escaping @Sendable (WidgetProjectionContext) async throws -> Current,
                readInput: @escaping @Sendable (WidgetIconReference, WidgetProjectionContext) async throws -> InputFile,
                permitsRemoval: @escaping @Sendable (WidgetProjectionIdentity, WidgetProjectionContext) async throws -> Bool) {
        self.installationID = installationID
        self.schema = schema
        self.store = store
        self.files = files
        self.discovery = discovery
        self.clock = clock
        self.wallClock = wallClock
        self.current = current
        self.readInput = readInput
        self.permitsRemoval = permitsRemoval
    }

    public func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64) async throws -> ProjectionRevision {
        try await publish(snapshot, expectedRevision: expectedRevision, invalidation: nil)
    }

    public func read(_ request: WidgetQuery) async throws -> WidgetProjection {
        _ = try await requireCurrent(request.context, deadline: request.deadline)
        let head = try await head(for: request.context, deadline: request.deadline)
        let live = try await requireCurrent(request.context, deadline: request.deadline)
        guard let projection = head?.current else { throw failure(.unavailable, request.context.scope) }
        let freshness = try projection.validate(for: request, at: wallClock(), monotonicNow: clock.now())
        if freshness == .current, projection.condition != .unavailable {
            try projection.validateInstalledApplicationRevisions(current: live.installedRevisions)
        }
        return projection
    }

    public func action(_ input: WidgetAction) async throws -> AppActionEnvelope {
        _ = try await requireCurrent(input.context, deadline: input.deadline)
        let head = try await head(for: input.context, deadline: input.deadline)
        let live = try await requireCurrent(input.context, deadline: input.deadline)
        guard let projection = head?.current else {
            throw failure(.unavailable, input.context.scope)
        }
        return try AppActionEnvelope(validating: input, against: projection, currentContext: live.context,
            currentInstalledRevisions: live.installedRevisions, at: wallClock(), monotonicNow: clock.now())
    }

    public func invalidate(_ reason: ProjectionInvalidation) async throws {
        _ = try await requireCurrent(reason.context, deadline: reason.deadline)
        let head = try await head(for: reason.context, deadline: reason.deadline)
        guard let old = head?.current else { throw failure(.staleGeneration, reason.context.scope) }
        let now = wallClock()
        let (next, overflow) = reason.expectedRevision.rawValue.addingReportingOverflow(1)
        guard !overflow else { throw failure(.staleGeneration, reason.context.scope) }
        let reload: WidgetReloadReason
        switch reason.reason {
        case .contentChanged: reload = .projectionChanged
        case .expiryTransition: reload = .expiryTransition
        case .userRequested: reload = .userRequested
        case .scopeChanged, .incompatibleSchema, .recovery: reload = .staleSnapshot
        }
        let identity = WidgetProjectionIdentity(revision: .init(rawValue: next),
            schemaVersion: WidgetProjection.currentSchemaVersion)
        if old.identity == identity, old.condition == .unavailable {
            guard old.reloadIntent?.requestID == reason.requestID, old.reloadIntent?.reason == reload else {
                throw failure(.conflictingIdentity, reason.context.scope)
            }
            _ = try await requireCurrent(reason.context, deadline: reason.deadline)
            return
        }
        try reason.validate(currentContext: old.context, currentIdentity: old.identity, at: clock.now())
        let expiresAt = now.addingTimeInterval(old.expiresAt.timeIntervalSince(old.generatedAt))
        let tombstone = try WidgetProjection(identity: identity, context: reason.context, generatedAt: now,
            expiresAt: expiresAt, condition: .unavailable, applications: [], operations: [],
            refresh: .init(schedulingState: .unavailable), issues: [.snapshotStale], supportedActions: [],
            reloadIntent: .init(requestID: reason.requestID, context: reason.context, projectionIdentity: identity,
                reason: reload, notBefore: now, expiresAt: expiresAt))
        _ = try await publish(tombstone, expectedRevision: reason.expectedRevision.rawValue, invalidation: reason)
    }

    /// Retires only obsolete private metadata, under the original holder's pin policy.
    /// Input bytes and P18 holds remain owned by their original producer.
    public func removeObsolete(_ identity: WidgetProjectionIdentity, context: WidgetProjectionContext,
                               deadline: MonotonicDeadline) async throws {
        _ = try await requireCurrent(context, deadline: deadline)
        let live = try await head(for: context, deadline: deadline)
        guard let live, live.current != nil, live.identity.revision.rawValue > identity.revision.rawValue else {
            throw failure(.staleGeneration, context.scope)
        }
        let revision = try await store.revision(for: context.scope, generations: context.generations)
        let row = try await store.readHistorical(owner: .widgets, key: .widget(identity),
            scope: context.scope, generations: context.generations)
        if let row {
            guard case .widgetProjection(let old) = try row.valueForCurrentWork(), old.context == context else {
                throw failure(.staleGeneration, context.scope)
            }
            let permitted = try await observed(context.scope) { try await permitsRemoval(identity, context) }
            guard permitted else { throw failure(.userRejected, context.scope) }
            _ = try await requireCurrent(context, deadline: deadline)
            try await commit(.remove(.widget(identity), expectedRecordRevision: row.recordRevision),
                expected: revision, deadline: deadline)
        }
    }

    /// Build holds for the original operation owner's P18 event CAS.
    public static func inputHolds(for event: CommittedOperationEvent, scope: Scope, resources: [RecoveryResource]) throws
        -> [RecoveryOutboxHold] {
        guard (1...128).contains(resources.count), Set(resources.map(\.key)).count == resources.count,
              event.terminalSnapshot.map({ $0.scope == scope }) ?? true else {
            throw Failure(classification: .init(domain: .persistence, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
        }
        let operation = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        return try resources.map {
            try RecoveryOutboxHold(resource: $0, owner: event.owner, operation: operation, scope: scope,
                generations: event.generations, eventRevision: event.committedRevision,
                consumer: .widgetProjection, delivery: .awaitingAcknowledgement)
        }
    }

    /// Preserve the source scan's exact coverage. A cursor acknowledgment cannot release a hold.
    public func inputObligations(_ request: RecoveryInventoryRequest) async throws -> InputObligations {
        let view = request.query.view
        guard case .outbox(let partition) = request.query.target,
              partition.scope.installationID == installationID, view.revision.scope.installationID == installationID,
              view.revision.schemaID == schema.id, view.revision.schemaVersion == schema.version else {
            throw failure(.invalidInput, view.revision.scope)
        }
        try view.validate(at: clock.now())
        let page = try await observed(partition.scope) { try await discovery.outboxEntries(request) }
        try view.validate(at: clock.now())
        guard page.request == request else { throw failure(.staleGeneration, partition.scope) }
        return InputObligations(request: request, holds: page.entries.compactMap {
            guard case .hold(let hold) = $0, hold.consumer == .widgetProjection else { return nil }
            return hold
        }, unknownLegacy: page.entries.compactMap {
            guard case .unknownLegacy(let entry) = $0 else { return nil }
            return entry
        }, end: page.end)
    }

    private func publish(_ snapshot: WidgetProjection, expectedRevision: UInt64,
                         invalidation: ProjectionInvalidation?) async throws -> ProjectionRevision {
        let context = snapshot.context
        let initial = try await requireCurrent(context, deadline: invalidation?.deadline)
        let deadline = invalidation?.deadline ?? initial.deadline
        try await open(context)
        let revision = try await store.revision(for: context.scope, generations: context.generations)
        let live = try await head(for: context, deadline: deadline)
        if live?.identity == snapshot.identity {
            guard let stored = live?.current else { throw failure(.conflictingIdentity, context.scope) }
            try snapshot.validateIdempotentDuplicate(of: stored)
            _ = try await requireCurrent(context, deadline: deadline)
            return stored.identity.revision
        }
        guard (live?.identity.revision.rawValue ?? 0) == expectedRevision else {
            throw failure(.staleGeneration, context.scope)
        }
        if let invalidation {
            guard let old = live?.current else { throw failure(.staleGeneration, context.scope) }
            try invalidation.validate(currentContext: old.context, currentIdentity: old.identity, at: clock.now())
        } else {
            try await verifyInputs(snapshot, deadline: deadline)
        }
        let ready = try await requireCurrent(context, deadline: deadline)
        if invalidation == nil {
            try snapshot.validateInstalledApplicationRevisions(current: ready.installedRevisions)
        }
        try snapshot.validateForPublication(expectedRevision: expectedRevision, at: wallClock())
        try await commit(.upsert(.widgetProjection(snapshot)), expected: revision, deadline: deadline)
        do {
            _ = try await requireCurrent(context, deadline: deadline)
        } catch {
            throw Failure(classification: .init(domain: .persistence, code: .unknownOutcome, phase: .committing,
                retry: .afterReconciliation, effectCertainty: .unknown, recoveryAction: .reconcileEffect),
                scope: context.scope)
        }
        return snapshot.identity.revision
    }

    private func verifyInputs(_ snapshot: WidgetProjection, deadline: MonotonicDeadline) async throws {
        var checked = Set<SHA256Digest>()
        for app in snapshot.applications {
            guard let icon = app.icon, checked.insert(icon.digest).inserted else { continue }
            let input = try await observed(snapshot.context.scope) { try await readInput(icon, snapshot.context) }
            let file = input.file
            guard file.digest == icon.digest, file.scope == snapshot.context.scope,
                  file.generations == snapshot.context.generations,
                  file.owner == .artifacts || file.owner == .appManagement else {
                throw failure(.staleGeneration, snapshot.context.scope)
            }
            _ = try await requireCurrent(snapshot.context, deadline: deadline)
            let bound = MonotonicDeadline(instant: min(deadline.instant, input.authority.deadline.instant))
            let receipt = try await files.files(.read(file, leaseDeadline: bound), authorization: input.authority)
            guard case .readLease(let lease) = receipt.outcome else { throw failure(.unavailable, snapshot.context.scope) }
            try await files.withBorrowedFile(lease, authorization: input.authority) { _ in }
        }
    }

    private func head(for context: WidgetProjectionContext, deadline: MonotonicDeadline) async throws
        -> (identity: WidgetProjectionIdentity, current: WidgetProjection?)? {
        try await open(context)
        return try await store.widgetProjectionHead(context: context, deadline: deadline)
    }

    private func open(_ context: WidgetProjectionContext) async throws {
        guard context.scope.installationID == installationID else { throw failure(.staleGeneration, context.scope) }
        switch try await store.open(schema) {
        case .ready: break
        case .locked(let error), .unavailable(let error), .corrupt(let error): throw error
        case .unsupportedSchema, .migrationRequired: throw failure(.unavailable, context.scope)
        }
    }

    private func requireCurrent(_ context: WidgetProjectionContext, deadline: MonotonicDeadline? = nil) async throws -> Current {
        if Task.isCancelled { throw failure(.cancelled, context.scope) }
        if deadline?.isExpired(at: clock.now()) == true { throw failure(.deadlineExceeded, context.scope) }
        let live = try await observed(context.scope) { try await current(context) }
        try context.validate(currentContext: live.context)
        guard !live.deadline.isExpired(at: clock.now()), deadline?.isExpired(at: clock.now()) != true else {
            throw failure(.deadlineExceeded, context.scope)
        }
        return live
    }

    private func commit(_ mutation: OwnerStoreMutation, expected: StoreRevision, deadline: MonotonicDeadline) async throws {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let plan = try OwnerMutationPlan(id: UUID(), owner: .widgets, operation: operation, scope: expected.scope,
            generations: expected.generations, deadline: deadline, mutations: [mutation])
        let receipt = try await store.commit(.ownerChanges(plan), expectedRevision: expected)
        if case .unknown(let failure) = receipt.disposition { throw failure }
    }

    private func observed<Value: Sendable>(_ scope: Scope, _ read: () async throws -> Value) async throws -> Value {
        do {
            return try await read()
        } catch let error as Failure where error.scope == nil || error.scope == scope {
            throw error
        } catch {
            throw failure(Task.isCancelled || error is CancellationError ? .cancelled : .unavailable, scope)
        }
    }

    private func failure(_ code: FailureCode, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .validating,
            retry: .never, effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none), scope: scope)
    }
}
