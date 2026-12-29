@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// M18's allowlisted P19 owner state and original protected export references.
@_spi(PrivateStore)
public actor DiagnosticsRepository: ResourceOwnerRecoveryPort {
    public enum EventMutation: Sendable {
        case create(RequestID, SanitizedEvent)
        case update(RequestID, SanitizedEvent, expectedRecordRevision: UInt64)
        case tombstone(RequestID, expectedRecordRevision: UInt64)
        case remove(RequestID, expectedRecordRevision: UInt64)
    }

    public struct Record: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let value: DiagnosticOwnerRecord
        public let revision: UInt64

        public var description: String { "DiagnosticsRecord(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct EventObligations: Sendable {
        public let request: RecoveryInventoryRequest
        public let holds: [RecoveryOutboxHold]
        public let unknownLegacy: [RecoveryOutboxUnknown]
        public let end: RecoveryInventoryPageEnd
    }

    public nonisolated let owner: ProtectedValueOwner = .diagnostics
    private let installationID: InstallationID
    private let schema: StoreSchema
    private let store: PrivateStore
    private let files: ProtectedFileStore
    private let generations: any ConfigurationGenerationFence
    private let discovery: any RecoveryOutboxDiscoveryPort
    private let clock: any MonotonicClock
    private let wallClock: @Sendable () -> Date
    private var cursors: [UUID: RecoveryInventoryCursor] = [:]
    private var attestations: [RecoveryInventoryQuery: RecoveryInventoryAttestation] = [:]

    public init(installationID: InstallationID, schema: StoreSchema, store: PrivateStore, files: ProtectedFileStore,
                generations: any ConfigurationGenerationFence, discovery: any RecoveryOutboxDiscoveryPort,
                clock: any MonotonicClock, wallClock: @escaping @Sendable () -> Date) {
        self.installationID = installationID
        self.schema = schema
        self.store = store
        self.files = files
        self.generations = generations
        self.discovery = discovery
        self.clock = clock
        self.wallClock = wallClock
    }

    public func revision(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws
        -> StoreRevision {
        try await check(scope, generations, deadline: deadline)
        let revision = try await store.revision(for: scope, generations: generations)
        try await check(scope, generations, deadline: deadline)
        return revision
    }

    public func read(_ key: DiagnosticRecordKey, generations: ContextGenerations, deadline: MonotonicDeadline) async throws
        -> Record? {
        try await check(key.scope, generations, deadline: deadline)
        let stored = try await readRecord(key, generations: generations)
        try await check(key.scope, generations, deadline: deadline)
        return stored
    }

    public func logWindow(scope: Scope, generations: ContextGenerations,
                          deadline: MonotonicDeadline) async throws -> DiagnosticLogWindow {
        guard schema.version >= PrivateStore.diagnosticsLogWriterSchemaVersion else {
            throw failure(.unavailable, scope)
        }
        let value = try await read(.logWindow(scope: scope, generations: generations),
            generations: generations, deadline: deadline)
        return try Self.logWindow(value, scope: scope)
    }

    func writeLog(_ request: DiagnosticLogRequest) async throws -> CommitReceipt? {
        let scope = request.context.scope
        let current = request.context.generations
        guard schema.version >= PrivateStore.diagnosticsLogWriterSchemaVersion else {
            throw failure(.unavailable, scope)
        }
        try await check(scope, current, deadline: request.deadline)
        let base = try await store.revision(for: scope, generations: current)
        let key = DiagnosticRecordKey.logWindow(scope: scope, generations: current)
        let prior = try Self.logWindow(await readRecord(key, generations: current), scope: scope)
        let next = try prior.applying(request.change)
        try await check(scope, current, deadline: request.deadline)
        guard !request.context.isExpired(at: wallClock()) else { throw failure(.deadlineExceeded, scope) }
        guard next != prior else { return nil }
        let record = try DiagnosticOwnerRecord(identity: key, generations: current, content: .logWindow(next))
        let plan = try OwnerMutationPlan(id: request.batchID, owner: .diagnostics, operation: request.operation,
            scope: scope, generations: current, deadline: request.deadline, mutations: [.upsert(.diagnostic(record))])
        return try await store.commitDiagnosticLog(plan, request: request, expected: base, wallNow: wallClock)
    }

    struct HistoryApproval: Sendable {
        let context: FrozenContext
        let wallNow: @Sendable () -> Date
        let request: MaintenanceRequest?
        let authorization: MaintenanceAuthorization?

        func validate(scope: Scope, generations: ContextGenerations, at now: MonotonicInstant) throws {
            let wall = wallNow()
            guard context.scope == scope, context.generations == generations else {
                throw DiagnosticHistoryEntry.failure(.staleGeneration, scope: scope)
            }
            guard !context.isExpired(at: wall) else { throw DiagnosticHistoryEntry.failure(.deadlineExceeded, scope: scope) }
            if let request, let authorization {
                try authorization.validate(request, currentScope: scope, currentGenerations: generations,
                    consumedDecisionIDs: [], wallClockNow: wall, monotonicNow: now)
            }
        }
    }

    func history(scope: Scope, generations: ContextGenerations, deadline: MonotonicDeadline) async throws -> DiagnosticHistorySnapshot {
        guard schema.version >= PrivateStore.diagnosticsHistoryWriterSchemaVersion else {
            throw failure(.unavailable, scope)
        }
        let base = try await revision(scope: scope, generations: generations, deadline: deadline)
        let stored = try await read(.history(scope: scope, generations: generations), generations: generations, deadline: deadline)
        let after = try await revision(scope: scope, generations: generations, deadline: deadline)
        guard base == after else { throw failure(.staleGeneration, scope) }
        guard let stored else { return try .init(revision: base, history: .init()) }
        guard case .history(let history) = stored.value.content else { throw failure(.integrityFailure, scope) }
        return .init(revision: base, history: history)
    }

    func writeHistory(_ change: DiagnosticHistory.Change, from prior: DiagnosticHistorySnapshot, operation: OperationIdentity,
                      deadline: MonotonicDeadline, maintenance: HistoryApproval?) async throws -> CommitReceipt? {
        let expected = prior.revision
        let scope = expected.scope
        try expected.validate(schema: schema, scope: scope, generations: expected.generations)
        let current = try await history(scope: scope, generations: expected.generations, deadline: deadline)
        guard current == prior else { throw failure(.staleGeneration, scope) }
        try maintenance?.validate(scope: scope, generations: expected.generations, at: clock.now())
        let updated = try current.history.applying(change)
        guard updated != current.history else { return nil }
        let record = try DiagnosticOwnerRecord(identity: .history(scope: scope, generations: expected.generations),
            generations: expected.generations, content: .history(updated))
        let plan = try OwnerMutationPlan(id: UUID(), owner: .diagnostics, operation: operation, scope: scope,
            generations: expected.generations, deadline: deadline, mutations: [.upsert(.diagnostic(record))])
        return try await store.commitDiagnosticHistory(plan, change: change, expected: expected, maintenance: maintenance)
    }

    private static func logWindow(_ record: Record?, scope: Scope) throws -> DiagnosticLogWindow {
        guard let record else { return try DiagnosticLogWindow() }
        guard case .logWindow(let window) = record.value.content else {
            throw Failure(classification: .init(domain: .persistence, code: .integrityFailure, phase: .observing,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
        }
        return window
    }

    public func write(_ change: EventMutation, expected: StoreRevision, operation: OperationIdentity, batchID: UUID,
                      deadline: MonotonicDeadline) async throws -> CommitReceipt {
        let scope = expected.scope
        try expected.validate(schema: schema, scope: scope, generations: expected.generations)
        try await check(scope, expected.generations, deadline: deadline)
        let id: RequestID
        let predecessor: UInt64?
        let content: SanitizedEvent?
        switch change {
        case .create(let identity, let event):
            id = identity; predecessor = nil; content = event
        case .update(let identity, let event, let revision):
            id = identity; predecessor = revision; content = event
        case .tombstone(let identity, let revision), .remove(let identity, let revision):
            id = identity; predecessor = revision; content = nil
        }
        let key = DiagnosticRecordKey(scope: scope, kind: .event, id: id.rawValue)
        let mutation: OwnerStoreMutation
        if case .remove(_, let revision) = change {
            mutation = .remove(.diagnostic(key), expectedRecordRevision: revision)
        } else {
            mutation = .upsert(.diagnostic(try .init(identity: key, generations: expected.generations,
                content: .event(content))))
        }
        let plan = try OwnerMutationPlan(id: batchID, owner: .diagnostics, operation: operation, scope: scope,
            generations: expected.generations, deadline: deadline, mutations: [mutation])
        if let receipt = try await store.reconcileDiagnosticEvent(plan, expected: expected) {
            try await check(scope, expected.generations, deadline: deadline)
            return receipt
        }
        let prior = try await readRecord(key, generations: expected.generations)
        guard prior?.revision == predecessor else {
            throw failure(predecessor == nil ? .conflictingIdentity : .staleGeneration, scope)
        }
        try await check(scope, expected.generations, deadline: deadline)
        return try await store.commit(.ownerChanges(plan), expectedRevision: expected)
    }

    /// The sanitized archive producer supplies a staged protected reference and the original
    /// request. Binding it to P19 does not open a share destination or issue an export lease.
    public func retainExport(_ request: DiagnosticExport, file: ProtectedFileReference, expected: StoreRevision,
                             batchID: UUID) async throws -> CommitReceipt {
        let scope = request.context.scope
        let current = request.context.generations
        try expected.validate(schema: schema, scope: scope, generations: current)
        try await check(scope, current, deadline: request.deadline)
        try request.validate(currentScope: scope, currentGenerations: current, wallClockNow: wallClock(),
            monotonicNow: clock.now())
        let record = try DiagnosticOwnerRecord(identity: .init(scope: scope, kind: .export, id: file.id),
            generations: current, content: .retainedExport(file))
        let plan = try OwnerMutationPlan(id: batchID, owner: .diagnostics, operation: request.operation, scope: scope,
            generations: current, deadline: request.deadline, mutations: [.upsert(.diagnostic(record))])
        return try await store.commitDiagnosticExport(plan, request: request, file: file, expected: expected,
            fileStore: files, wallNow: wallClock)
    }

    /// Called by the original event producer before its journal/outbox transaction.
    public static func replayHolds(for event: CommittedOperationEvent, scope: Scope, resources: [RecoveryResource]) throws
        -> [RecoveryOutboxHold] {
        guard (1...128).contains(resources.count), Set(resources.map(\.key)).count == resources.count,
              event.terminalSnapshot.map({ $0.scope == scope }) ?? true else {
            throw Failure(classification: .init(domain: .persistence, code: .invalidInput, phase: .validating,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
        }
        let operation = OperationIdentity(operationID: event.operationID, attemptID: event.attemptID)
        return try resources.map {
            try RecoveryOutboxHold(resource: $0, owner: event.owner, operation: operation, scope: scope,
                generations: event.generations, eventRevision: event.committedRevision, consumer: .diagnostics,
                delivery: .awaitingAcknowledgement)
        }
    }

    public func eventObligations(_ request: RecoveryInventoryRequest) async throws -> EventObligations {
        let view = request.query.view
        guard case .outbox(let partition) = request.query.target, partition.scope.installationID == installationID,
              view.revision.scope.installationID == installationID, view.revision.schemaID == schema.id,
              view.revision.schemaVersion == schema.version else { throw failure(.invalidInput, view.revision.scope) }
        try view.validate(at: clock.now())
        let page = try await discovery.outboxEntries(request)
        try view.validate(at: clock.now())
        guard page.request == request else { throw failure(.staleGeneration, partition.scope) }
        return EventObligations(request: request, holds: page.entries.compactMap {
            guard case .hold(let hold) = $0, hold.consumer == .diagnostics else { return nil }
            return hold
        }, unknownLegacy: page.entries.compactMap {
            guard case .unknownLegacy(let entry) = $0 else { return nil }
            return entry
        }, end: page.end)
    }

    /// Inventory comes from the original M18 row and the binding committed in the same M17 write.
    public func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        guard case .owner(let partition) = request.query.target, supports(partition),
              schema.version >= PrivateStore.diagnosticsWriterSchemaVersion else {
            return try .init(request: request, entries: [], end: .incomplete(.unsupportedFamily))
        }
        let view = request.query.view
        let now = clock.now()
        try view.validate(at: now)
        cursors = cursors.filter { !$0.value.query.view.deadline.isExpired(at: now) }
        attestations = attestations.filter { !$0.key.view.deadline.isExpired(at: now) }
        if let after = request.after, cursors[after.id] != after {
            throw failure(.staleGeneration, partition.scope)
        }
        let evidence = try await store.diagnosticExportRecoverySnapshot(partition: partition, view: view, schema: schema)
        try view.validate(at: clock.now())
        let ordered = try evidence.references.map { (try RecoveryOwnerInventoryOrdering.fingerprint($0), $0) }
            .sorted { $0.0 < $1.0 }.map(\.1)
        let start = request.after?.scannedCount ?? 0
        guard start <= UInt64(ordered.count) else { throw failure(.staleGeneration, partition.scope) }
        let end = min(Int(start) + RecoveryInventoryPage<RecoveryOwnerReference>.capacity, ordered.count)
        let entries = Array(ordered[Int(start)..<end])
        if let issue = evidence.issue {
            return try .init(request: request, entries: entries, end: .incomplete(issue))
        }
        let revision = max(1, view.revision.value)
        if end < ordered.count {
            if let cursor = cursors.values.first(where: { $0.query == request.query && $0.scannedCount == UInt64(end) }) {
                return try .init(request: request, entries: entries, end: .next(cursor))
            }
            guard cursors.count < PrivateStore.maximumConfigurationRows else {
                return try .init(request: request, entries: entries, end: .incomplete(.partial))
            }
            let cursor = try RecoveryInventoryCursor(id: UUID(), query: request.query, scannedCount: UInt64(end),
                inventoryRevision: revision)
            cursors[cursor.id] = cursor
            return try .init(request: request, entries: entries, end: .next(cursor))
        }
        if let attestation = attestations[request.query] {
            return try .init(request: request, entries: entries, end: .complete(attestation))
        }
        guard attestations.count < PrivateStore.maximumConfigurationRows else {
            return try .init(request: request, entries: entries, end: .incomplete(.partial))
        }
        let attestation = RecoveryInventoryAttestation(id: UUID(), query: request.query, inventoryRevision: revision,
            scannedCount: UInt64(end))
        attestations[request.query] = attestation
        return try .init(request: request, entries: entries, end: .complete(attestation))
    }

    public func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        let partition = request.resource.key.partition
        guard request.owner == owner, supports(partition) else { throw failure(.userRejected, partition.scope) }
        let view = try ResourceRecoveryView(id: UUID(), revision: request.expectedStoreRevision,
            deadline: .after(nanoseconds: ProtectedFileStore.maximumLeaseDurationNanoseconds, using: clock))
        let evidence = try await store.diagnosticExportRecoverySnapshot(partition: partition, view: view, schema: schema)
        guard evidence.issue == nil, evidence.references.contains(where: { $0.resource == request.resource }) else {
            throw failure(.unavailable, partition.scope)
        }
        // The row attests to retention. A cursor, elapsed deadline or restart supplies no
        // durable proof that the original protected handoff ended.
        throw failure(.userRejected, partition.scope)
    }

    public func approveCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt,
                               deadline: MonotonicDeadline) async throws -> ResourceCleanupOwnerApprovalResult {
        let partition = proposal.identity.resource.key.partition
        try checkTime(partition.scope, deadline: deadline)
        guard supports(partition) else { throw failure(.userRejected, partition.scope) }
        return .declined
    }

    public func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        throw failure(.unavailable, expected.identity.resource.key.partition.scope)
    }

    private func readRecord(_ key: DiagnosticRecordKey, generations: ContextGenerations) async throws -> Record? {
        guard let stored = try await store.readHistorical(owner: .diagnostics, key: .diagnostic(key),
            scope: key.scope, generations: generations) else { return nil }
        guard case .diagnostic(let value) = try stored.valueForCurrentWork(), value.identity == key,
              value.generations == generations else { throw failure(.integrityFailure, key.scope) }
        return Record(value: value, revision: stored.recordRevision)
    }

    private func supports(_ partition: RecoveryPartition) -> Bool {
        partition.family == .diagnosticsExports && partition.scope.installationID == installationID
    }

    private func check(_ scope: Scope, _ current: ContextGenerations, deadline: MonotonicDeadline) async throws {
        try checkTime(scope, deadline: deadline)
        guard schema.version >= PrivateStore.diagnosticsWriterSchemaVersion else { throw failure(.unavailable, scope) }
        guard scope.installationID == installationID else { throw failure(.staleGeneration, scope) }
        switch try await store.open(schema) {
        case .ready: break
        case .locked(let error), .unavailable(let error), .corrupt(let error): throw error
        case .unsupportedSchema, .migrationRequired: throw failure(.unavailable, scope)
        }
        try checkTime(scope, deadline: deadline)
        let observed: ContextGenerations
        do {
            observed = try await generations.currentGenerations(for: scope)
        } catch {
            try checkTime(scope, deadline: deadline)
            throw failure(error is CancellationError ? .cancelled : .unavailable, scope)
        }
        guard observed == current else { throw failure(.staleGeneration, scope) }
        try checkTime(scope, deadline: deadline)
    }

    private func checkTime(_ scope: Scope, deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled, scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded, scope) }
    }

    private func failure(_ code: FailureCode, _ scope: Scope) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .validating, retry: .never,
            effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none), scope: scope)
    }
}
