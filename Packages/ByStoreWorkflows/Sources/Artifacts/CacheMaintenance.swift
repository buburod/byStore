import ByStoreDomain
import Foundation

public enum CacheUsageCategory: CaseIterable, Hashable, Sendable {
    case originals, resigned, cache, backups
}

public struct CacheMaintenanceEntry: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The original owner's retention policy for the observed incarnation.
    public enum Retention: Hashable, Sendable { case preserved, individual, nonessential }

    public let storage: RecoveryStorageEntry
    public let category: CacheUsageCategory
    public let retention: Retention
    public let byteCount: UInt64

    public init(storage: RecoveryStorageEntry, category: CacheUsageCategory, retention: Retention) throws {
        let partition = storage.resource.key.partition
        let expectedFamily: RecoveryResourceFamily = category == .backups ? .backupState : .artifactFiles
        guard partition.family == expectedFamily, case .file(let file) = storage.resource.reference else {
            throw cacheMaintenanceFailure(.invalidInput, scope: partition.scope)
        }
        self.storage = storage
        self.category = category
        self.retention = retention
        byteCount = file.byteCount
    }

    fileprivate var canConsiderRemoval: Bool {
        retention != .preserved && storage.generation == .current && storage.lease == .unleased
    }

    public var description: String { "CacheMaintenanceEntry(<redacted>)" }
    public var debugDescription: String { description }
}

/// Read-only usage from the original owners over exact, completely inventoried scopes.
/// Every selected resource still needs separate M17 readback before deletion.
public struct CacheMaintenanceSnapshot: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maximumEntries = ResourceRecoveryCoordinator.maximumPageReads
        * RecoveryInventoryPage<RecoveryStorageEntry>.capacity

    public let revision: StoreRevision
    public let entries: [CacheMaintenanceEntry]
    public let usage: [CacheUsageCategory: UInt64]
    public let totalBytes: UInt64

    public init(revision: StoreRevision, coveredScopes: Set<Scope>, entries: [CacheMaintenanceEntry]) throws {
        let installation = try Scope(installationID: revision.scope.installationID)
        guard revision.scope == installation, revision.generations == ContextGenerations(),
              (1...Self.maximumEntries).contains(coveredScopes.count),
              coveredScopes.allSatisfy({ $0.installationID == revision.scope.installationID }),
              entries.count <= Self.maximumEntries else {
            throw cacheMaintenanceFailure(.invalidInput, scope: revision.scope)
        }
        var seen = Set<RecoveryResourceKey>()
        var totals = Dictionary(uniqueKeysWithValues: CacheUsageCategory.allCases.map { ($0, UInt64.zero) })
        var total: UInt64 = 0
        for entry in entries {
            let key = entry.storage.resource.key
            guard coveredScopes.contains(key.partition.scope), seen.insert(key).inserted else {
                throw cacheMaintenanceFailure(.integrityFailure, scope: revision.scope)
            }
            let (categoryBytes, categoryOverflow) = totals[entry.category, default: 0]
                .addingReportingOverflow(entry.byteCount)
            let (totalBytes, totalOverflow) = total.addingReportingOverflow(entry.byteCount)
            guard !categoryOverflow, !totalOverflow else {
                throw cacheMaintenanceFailure(.integrityFailure, scope: revision.scope)
            }
            totals[entry.category] = categoryBytes
            total = totalBytes
        }
        self.revision = revision
        self.entries = entries
        usage = totals
        totalBytes = total
    }

    public var description: String { "CacheMaintenanceSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

public enum CacheMaintenanceSelection: Hashable, Sendable {
    case clearNonessential
    case deleteItem(RecoveryResourceKey)
}

public struct CacheMaintenancePlan: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let revision: StoreRevision
    public let targets: [ResourceCleanupIdentity]

    fileprivate init(revision: StoreRevision, targets: [ResourceCleanupIdentity]) {
        self.revision = revision
        self.targets = targets
    }

    public var description: String { "CacheMaintenancePlan(<redacted>)" }
    public var debugDescription: String { description }
}

public struct CacheMaintenanceResult: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let receipts: [ResourceCleanupReceipt]
    public let unresolved: [ResourceCleanupIdentity]
    public let failure: Failure?
    public var completed: Bool { unresolved.isEmpty && failure == nil }
    public var description: String { "CacheMaintenanceResult(<redacted>)" }
    public var debugDescription: String { description }
}

/// The user action selects a frozen set. M17 independently verifies current owner, journal,
/// outbox, lease and storage evidence and retains the only authority to remove physical bytes.
public actor CacheMaintenance {
    public typealias Proposal = @Sendable (ResourceCleanupIdentity, ResourceRecoveryView) async throws
        -> ResourceCleanupProposal

    private let persistence: any PersistenceResourceRecoveryPort
    private let clock: any MonotonicClock
    private let discover: Proposal
    private var running = false

    public init(persistence: any PersistenceResourceRecoveryPort, clock: any MonotonicClock,
                discover: @escaping Proposal) {
        self.persistence = persistence
        self.clock = clock
        self.discover = discover
    }

    public nonisolated func prepare(_ selection: CacheMaintenanceSelection,
                                    from snapshot: CacheMaintenanceSnapshot) throws -> CacheMaintenancePlan {
        let selected: [CacheMaintenanceEntry]
        switch selection {
        case .clearNonessential:
            selected = snapshot.entries.filter { $0.retention == .nonessential && $0.canConsiderRemoval }
        case .deleteItem(let key):
            guard let entry = snapshot.entries.first(where: { $0.storage.resource.key == key }),
                  entry.canConsiderRemoval else {
                throw cacheMaintenanceFailure(.userRejected, scope: snapshot.revision.scope)
            }
            selected = [entry]
        }
        let targets = try selected.map { entry in
            let operation = OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()),
                                              requestID: RequestID(UUID()))
            return try ResourceCleanupIdentity(resource: entry.storage.resource, operation: operation)
        }
        return CacheMaintenancePlan(revision: snapshot.revision, targets: targets)
    }

    public func execute(_ plan: CacheMaintenancePlan, deadline: MonotonicDeadline) async throws -> CacheMaintenanceResult {
        let scope = plan.revision.scope
        guard !running else { throw cacheMaintenanceFailure(.unavailable, scope: scope) }
        running = true
        defer { running = false }
        var expected = plan.revision
        var receipts: [ResourceCleanupReceipt] = []
        var confirmed = 0
        var failure: Failure?
        for identity in plan.targets {
            do {
                let receipt = try await withView(revision: expected, deadline: deadline) { view in
                    try await self.remove(identity, view: view, expected: expected)
                }
                receipts.append(receipt)
                guard case .completed = receipt.state else { break }
                expected = receipt.storeRevision
                confirmed += 1
            } catch let error as Failure {
                failure = error
                break
            } catch is CancellationError {
                failure = cacheMaintenanceFailure(.cancelled, scope: scope, operation: identity.operation)
                break
            } catch {
                failure = cacheMaintenanceFailure(.unknownOutcome, scope: scope, operation: identity.operation)
                break
            }
        }
        return CacheMaintenanceResult(receipts: receipts, unresolved: Array(plan.targets.dropFirst(confirmed)), failure: failure)
    }

    /// Explicit readback of an existing operation. Reconciliation cannot dispatch a new deletion.
    public func reconcile(_ identity: ResourceCleanupIdentity, in plan: CacheMaintenancePlan,
                          deadline: MonotonicDeadline) async throws -> ResourceCleanupReceipt {
        let scope = plan.revision.scope
        guard !running, plan.targets.contains(identity) else {
            throw cacheMaintenanceFailure(.userRejected, scope: scope)
        }
        running = true
        defer { running = false }
        return try await withView(revision: plan.revision, deadline: deadline) { view in
            let receipt = try await self.persistence.reconcileCleanup(identity, in: view)
            try self.validate(receipt, for: identity, view: view)
            return receipt
        }
    }

    private func remove(_ identity: ResourceCleanupIdentity, view: ResourceRecoveryView,
                        expected: StoreRevision) async throws -> ResourceCleanupReceipt {
        if let prior = try await persistence.readCleanup(identity, in: view) {
            try validate(prior, for: identity, view: view)
            guard prior.storeRevision.value <= view.revision.value else {
                throw cacheMaintenanceFailure(.integrityFailure, scope: view.revision.scope, operation: identity.operation)
            }
            return prior
        }
        try view.validate(at: clock.now())
        guard view.revision == expected else {
            throw cacheMaintenanceFailure(.staleGeneration, scope: view.revision.scope, operation: identity.operation)
        }
        let proposal = try await discover(identity, view)
        try view.validate(at: clock.now())
        guard proposal.identity == identity, proposal.view == view else {
            throw cacheMaintenanceFailure(.integrityFailure, scope: view.revision.scope, operation: identity.operation)
        }
        let proposed = try await persistence.proposeCleanup(proposal)
        try proposal.validate(proposed: proposed, authorizationDeadline: view.deadline, at: clock.now())
        let authorization = try await persistence.authorizeCleanup(proposal, proposed: proposed, deadline: view.deadline)
        try view.validate(at: clock.now())
        guard authorization.viewID == view.id, authorization.deadline == view.deadline else {
            throw cacheMaintenanceFailure(.integrityFailure, scope: view.revision.scope, operation: identity.operation)
        }
        try authorization.receipt.validateSuccessor(of: proposed)
        let receipt = try await persistence.executeCleanup(authorization)
        try validate(receipt, for: identity, view: view)
        guard receipt.journalRevision > authorization.receipt.journalRevision,
              receipt.storeRevision.value > authorization.receipt.storeRevision.value else {
            throw cacheMaintenanceFailure(.integrityFailure, scope: view.revision.scope, operation: identity.operation)
        }
        return receipt
    }

    private func validate(_ receipt: ResourceCleanupReceipt, for identity: ResourceCleanupIdentity,
                          view: ResourceRecoveryView) throws {
        guard receipt.identity == identity, sameStore(receipt.storeRevision, view.revision) else {
            throw cacheMaintenanceFailure(.integrityFailure, scope: view.revision.scope, operation: identity.operation)
        }
    }

    private func withView<Result: Sendable>(revision: StoreRevision, deadline: MonotonicDeadline,
                                           use: (ResourceRecoveryView) async throws -> Result) async throws -> Result {
        let scope = revision.scope
        if Task.isCancelled { throw cacheMaintenanceFailure(.cancelled, scope: scope) }
        guard !deadline.isExpired(at: clock.now()) else { throw cacheMaintenanceFailure(.deadlineExceeded, scope: scope) }
        let view = try await persistence.beginRecovery(.init(installationID: scope.installationID, deadline: deadline))
        do {
            try view.validate(at: clock.now())
            guard sameStore(view.revision, revision), view.deadline == deadline else {
                throw cacheMaintenanceFailure(.staleGeneration, scope: scope)
            }
            let result = try await use(view)
            await persistence.endRecovery(view)
            return result
        } catch {
            await persistence.endRecovery(view)
            throw error
        }
    }
}

private func sameStore(_ lhs: StoreRevision, _ rhs: StoreRevision) -> Bool {
    lhs.scope == rhs.scope && lhs.generations == rhs.generations
        && lhs.schemaID == rhs.schemaID && lhs.schemaVersion == rhs.schemaVersion
}

private func cacheMaintenanceFailure(_ code: FailureCode, scope: Scope,
                                     operation: OperationIdentity? = nil) -> Failure {
    let certainty: EffectCertainty = code == .unknownOutcome ? .unknown : code == .cancelled ? .cancelled : .unavailable
    return Failure(classification: .init(domain: .artifact, code: code, phase: .validating,
        retry: .never, effectCertainty: certainty, recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none),
        operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
}
