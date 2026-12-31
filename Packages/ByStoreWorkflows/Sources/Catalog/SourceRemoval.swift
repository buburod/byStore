@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Confirms a source-only removal and coordinates retirement of the catalog's own cache references.
@_spi(PrivateStore)
public struct SourceRemoval: Sendable {
    public struct Baseline: Sendable {
        public let source: CatalogSourceRecord
        public let revision: StoreRevision
        public let inventoryRevision: StoreRevision?
        public let installedAssociations: [InstalledApplicationRecord]
        public let cacheReferences: [CatalogCacheReference]
        /// Availability comes from the source owner. Recommended sources are not inherently protected.
        public let permitsRemoval: Bool

        public init(source: CatalogSourceRecord, revision: StoreRevision,
                    installedAssociations: [InstalledApplicationRecord], cacheReferences: [CatalogCacheReference],
                    permitsRemoval: Bool, inventoryRevision: StoreRevision? = nil) {
            self.source = source
            self.revision = revision
            self.inventoryRevision = inventoryRevision
            self.installedAssociations = installedAssociations
            self.cacheReferences = cacheReferences
            self.permitsRemoval = permitsRemoval
        }
    }

    public struct Plan: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let context: CatalogRequestContext
        public let sourceID: SourceID
        public let expectedSourceRevision: UInt64
        public let expectedStoreRevision: StoreRevision
        public let inventoryRevision: StoreRevision?
        public let batchID: UUID
        public let decision: DecisionRequest
        public let retainedInstalledAssociations: UInt64
        fileprivate let source: CatalogSourceRecord
        fileprivate let installed: Set<InstalledApplicationRecord>
        fileprivate let caches: [CatalogCacheReference]
        fileprivate let attempt: RemovalAttempt

        fileprivate init(context: CatalogRequestContext, baseline: Baseline, decision: DecisionRequest) {
            self.context = context
            sourceID = baseline.source.id
            expectedSourceRevision = baseline.source.revision
            expectedStoreRevision = baseline.revision
            inventoryRevision = baseline.inventoryRevision
            batchID = UUID()
            self.decision = decision
            retainedInstalledAssociations = UInt64(baseline.installedAssociations.count)
            source = baseline.source
            installed = Set(baseline.installedAssociations)
            caches = baseline.cacheReferences
            attempt = RemovalAttempt()
        }

        public var description: String { "SourceRemoval.Plan(<redacted>)" }
        public var debugDescription: String { description }
    }

    /// The cache owner reports a retained lease or a confirmed withdrawal of one M09 hold.
    /// The cache owner cannot use this operation to delete an original or installed-app input.
    public enum CacheDisposition: Sendable {
        case retainedLease
        case released
    }

    public enum Outcome: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case removed(SourceRemovalReceipt, CommitReceipt)
        case reconciliationRequired(Failure, CommitReceipt?)
        /// The tombstone committed. Defer the exact unresolved cache work to owner reconciliation.
        case cacheRetirementPending(commit: CommitReceipt, retired: UInt64, retainedLeases: UInt64,
                                    remaining: [CatalogCacheReference], failure: Failure)

        public var description: String { "SourceRemoval.Outcome(<redacted>)" }
        public var debugDescription: String { description }
    }

    public typealias Observe = @Sendable (CatalogRequestContext) async throws -> Baseline
    public typealias Detach = @Sendable (Plan) async throws -> CommitReceipt
    public typealias Reconcile = @Sendable (Plan, CatalogRequestContext) async throws -> CommitReceipt?
    public typealias CancelRefresh = @Sendable (SourceID, SourceGeneration) async -> Void
    public typealias RetireCache = @Sendable (CatalogCacheReference, CatalogRequestContext) async throws -> CacheDisposition

    private let installation: InstallationID
    private let clock: any MonotonicClock
    private let observe: Observe
    private let detach: Detach
    private let readCommit: Reconcile
    private let cancelRefresh: CancelRefresh
    private let retireCache: RetireCache

    public init(installation: InstallationID, clock: any MonotonicClock, observe: @escaping Observe,
                detach: @escaping Detach, reconcile: @escaping Reconcile, cancelRefresh: @escaping CancelRefresh,
                retireCache: @escaping RetireCache) {
        self.installation = installation
        self.clock = clock
        self.observe = observe
        self.detach = detach
        readCommit = reconcile
        self.cancelRefresh = cancelRefresh
        self.retireCache = retireCache
    }

    public func prepare(_ context: CatalogRequestContext, expectedSourceRevision: UInt64) async throws -> Plan {
        try check(context)
        let baseline = try await observed(context, expectedSourceRevision: expectedSourceRevision)
        let decision = try DecisionRequest(id: .init(UUID()), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations, deadline: context.deadline,
            choices: [.approve, .reject])
        return Plan(context: context, baseline: baseline, decision: decision)
    }

    public func remove(_ plan: Plan, answer: DecisionAnswer) async throws -> Outcome {
        let context = plan.context
        try check(context)
        guard try choice(answer, for: plan) == .approve else {
            guard await plan.attempt.reject() else { throw failure(.unavailable, context) }
            throw failure(.userRejected, context)
        }
        let current = try await observed(context, expectedSourceRevision: plan.expectedSourceRevision)
        guard current.source == plan.source, current.revision == plan.expectedStoreRevision,
              current.inventoryRevision == plan.inventoryRevision,
              Set(current.installedAssociations) == plan.installed,
              Set(current.cacheReferences) == Set(plan.caches) else {
            throw failure(.staleGeneration, context)
        }

        guard await plan.attempt.consumeDecision() else { throw failure(.unavailable, context) }
        do {
            try check(context)
            _ = try choice(answer, for: plan)
        } catch {
            await plan.attempt.finish()
            throw error
        }
        let receipt: CommitReceipt
        do {
            receipt = try await detach(plan)
        } catch let error as Failure {
            if error.effectCertainty == .unknown || error.effectCertainty == .partial || error.effectCertainty == .confirmed {
                return .reconciliationRequired(failure(.unknownOutcome, context, certainty: .unknown), nil)
            }
            await plan.attempt.finish()
            throw bound(error, context)
        } catch {
            return .reconciliationRequired(failure(.unknownOutcome, context, certainty: .unknown), nil)
        }
        let outcome = try await finish(plan, receipt: receipt, context: context)
        if case .reconciliationRequired = outcome { return outcome }
        await plan.attempt.finish()
        return outcome
    }

    /// Reconcile the original dispatch through a read-only owner ledger. A fresh deadline does not
    /// authorize another removal or any cache retirement that may already have been attempted.
    public func reconcile(_ plan: Plan, current: CatalogRequestContext) async throws -> Outcome {
        try check(current)
        try current.validate(currentScope: plan.context.scope, currentGenerations: plan.context.generations,
            currentSourceGeneration: plan.context.sourceGeneration, at: clock.now())
        guard current.operation == plan.context.operation, await plan.attempt.mayReconcile() else {
            throw failure(.staleGeneration, current)
        }
        let readBack: CommitReceipt?
        do {
            readBack = try await readCommit(plan, current)
        } catch {
            return .reconciliationRequired(failure(.unknownOutcome, current, certainty: .unknown), nil)
        }
        guard let readBack else {
            return .reconciliationRequired(failure(.unknownOutcome, current, certainty: .unknown), nil)
        }
        let outcome = try await finish(plan, receipt: readBack, context: current)
        if case .reconciliationRequired = outcome { return outcome }
        await plan.attempt.finish()
        return outcome
    }

    private func finish(_ plan: Plan, receipt: CommitReceipt, context: CatalogRequestContext) async throws -> Outcome {
        guard receipt.batchID == plan.batchID, receipt.expectedRevision == plan.expectedStoreRevision else {
            return .reconciliationRequired(failure(.unknownOutcome, context, certainty: .unknown), nil)
        }
        if case .unknown = receipt.disposition {
            return .reconciliationRequired(failure(.unknownOutcome, context, certainty: .unknown), receipt)
        }
        guard await plan.attempt.beginCacheRetirement() else {
            throw failure(.unavailable, context, certainty: .confirmed)
        }
        await cancelRefresh(plan.sourceID, context.sourceGeneration)

        let nextGeneration = SourceGeneration(rawValue: context.sourceGeneration.rawValue + 1)
        let afterRemoval = CatalogRequestContext(operation: context.operation, scope: context.scope, generations: context.generations,
            sourceGeneration: nextGeneration, deadline: context.deadline)
        var retired: UInt64 = 0
        var retained: UInt64 = 0
        for index in plan.caches.indices {
            do {
                try check(afterRemoval)
                switch try await retireCache(plan.caches[index], afterRemoval) {
                case .released: retired += 1
                case .retainedLease: retained += 1
                }
            } catch {
                let code = (error as? Failure)?.code ?? .persistenceFailure
                return .cacheRetirementPending(commit: receipt, retired: retired, retainedLeases: retained,
                    remaining: Array(plan.caches[index...]), failure: failure(code, context, certainty: .partial))
            }
        }
        let result = try SourceRemovalReceipt(sourceID: plan.sourceID, previousRevision: plan.expectedSourceRevision,
            removalRevision: plan.expectedSourceRevision + 1, retainedInstalledAssociations: plan.retainedInstalledAssociations,
            retainedLeases: retained, releasedUnleasedCacheEntries: retired, sourceTombstonePreserved: true)
        return .removed(result, receipt)
    }

    private func observed(_ context: CatalogRequestContext, expectedSourceRevision: UInt64) async throws -> Baseline {
        let snapshot: Baseline
        do {
            snapshot = try await observe(context)
        } catch let error as Failure {
            throw bound(error, context)
        } catch {
            try check(context)
            throw failure(.persistenceFailure, context)
        }
        try check(context)
        let installationScope = try Scope(installationID: installation)
        guard snapshot.revision.scope == installationScope, snapshot.revision.generations == .init(),
              snapshot.source.id == context.scope.sourceID, snapshot.source.installationID == installation,
              snapshot.source.revision == expectedSourceRevision, expectedSourceRevision < UInt64.max,
              snapshot.source.generation == context.sourceGeneration,
              context.sourceGeneration.rawValue < UInt64.max else {
            throw failure(.staleGeneration, context)
        }
        guard !snapshot.source.tombstoned else { throw failure(.unavailable, context) }
        guard snapshot.permitsRemoval else { throw failure(.userRejected, context) }
        let cacheKeys = snapshot.cacheReferences.map { CatalogOwnerRecord.cache($0).key }
        guard snapshot.installedAssociations.allSatisfy({
            $0.scope.installationID == installation && $0.scope.sourceID == snapshot.source.id
        }), Set(snapshot.installedAssociations.map(\.installedApplicationID)).count == snapshot.installedAssociations.count,
            snapshot.cacheReferences.allSatisfy({
                $0.sourceID == snapshot.source.id && $0.file.scope.installationID == installation
            }), Set(cacheKeys).count == cacheKeys.count else {
            throw failure(.integrityFailure, context)
        }
        return snapshot
    }

    private func choice(_ answer: DecisionAnswer, for plan: Plan) throws -> DecisionChoice {
        let context = plan.context
        let live = DecisionValidationContext(operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations)
        do {
            return try plan.decision.validate(answer, in: live, at: clock.now())
        } catch DecisionValidationError.expired {
            throw failure(.deadlineExceeded, context)
        } catch {
            throw failure(.staleGeneration, context)
        }
    }

    private func check(_ context: CatalogRequestContext) throws {
        guard context.scope.installationID == installation, context.scope.sourceID != nil, context.scope.appID == nil else {
            throw failure(.staleGeneration, context)
        }
        try context.validate(currentScope: context.scope, currentGenerations: context.generations,
            currentSourceGeneration: context.sourceGeneration, at: clock.now())
    }

    private func bound(_ failure: Failure, _ context: CatalogRequestContext) -> Failure {
        Failure(classification: failure.classification, operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, scope: context.scope, backendCode: failure.backendCode)
    }

    private func failure(_ code: FailureCode, _ context: CatalogRequestContext,
                         certainty: EffectCertainty = .unavailable) -> Failure {
        let pending = certainty == .unknown || certainty == .partial || certainty == .confirmed
        return Failure(classification: .init(domain: code == .userRejected || code == .staleGeneration ? .authorization : .persistence,
            code: code, phase: pending ? .committing : .validating, retry: pending ? .afterReconciliation : .never,
            effectCertainty: certainty, recoveryAction: pending ? .reconcileEffect : .none),
            operationID: context.operation.operationID, attemptID: context.operation.attemptID, scope: context.scope)
    }
}

private actor RemovalAttempt {
    private enum State { case awaitingDecision, submitted, retiringCaches, finished }
    private var state: State = .awaitingDecision

    func consumeDecision() -> Bool {
        guard state == .awaitingDecision else { return false }
        state = .submitted
        return true
    }

    func reject() -> Bool {
        guard state == .awaitingDecision else { return false }
        state = .finished
        return true
    }

    func mayReconcile() -> Bool { state == .submitted }

    func beginCacheRetirement() -> Bool {
        guard state == .submitted else { return false }
        state = .retiringCaches
        return true
    }

    func finish() { state = .finished }
}
