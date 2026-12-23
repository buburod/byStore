import ByStoreDomain
import Foundation

/// Applies an explicit maintenance selection through M17's existing cleanup journal.
/// The selection limits the request. Only the registered original owner and M17 can
/// approve and dispatch an exact deletion.
public actor KeychainMaintenance {
    public enum Selection: Hashable, Sendable {
        case signIn(keepAnisetteData: Bool)
        case signing
        case service

        fileprivate func permits(_ family: RecoveryResourceFamily) -> Bool {
            switch self {
            case .signIn(let keepAnisetteData):
                family == .accountCredentials || (!keepAnisetteData && family == .anisetteState)
            case .signing:
                family == .signingKeys || family == .identityFiles
            case .service:
                true
            }
        }
    }

    public struct Request: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let selection: Selection
        public let targets: [ResourceCleanupIdentity]
        public let expectedRevision: StoreRevision
        public let deadline: MonotonicDeadline

        public init(
            selection: Selection, targets: [ResourceCleanupIdentity],
            expectedRevision: StoreRevision, deadline: MonotonicDeadline
        ) throws {
            let installationScope = try Scope(installationID: expectedRevision.scope.installationID)
            guard expectedRevision.scope == installationScope,
                  expectedRevision.generations == ContextGenerations(), !targets.isEmpty,
                  targets.count <= RecoveryInventoryPage<RecoveryStorageEntry>.capacity else {
                throw KeychainMaintenance.failure(.invalidInput, scope: expectedRevision.scope)
            }
            var resourceIDs = Set<UUID>()
            var operationIDs = Set<OperationID>()
            var attemptIDs = Set<AttemptID>()
            var requestIDs = Set<RequestID>()
            for target in targets {
                let partition = target.resource.key.partition
                guard partition.storage == .vault, selection.permits(partition.family),
                      partition.scope.installationID == expectedRevision.scope.installationID else {
                    throw KeychainMaintenance.failure(.userRejected, target: target)
                }
                let physical = try RecoveryPhysicalResourceIdentity.from(target.resource)
                guard resourceIDs.insert(physical.resourceID).inserted,
                      operationIDs.insert(target.operation.operationID).inserted,
                      attemptIDs.insert(target.operation.attemptID).inserted,
                      requestIDs.insert(target.requestID).inserted else {
                    throw KeychainMaintenance.failure(.invalidInput, target: target)
                }
            }
            self.selection = selection
            self.targets = targets
            self.expectedRevision = expectedRevision
            self.deadline = deadline
        }

        public var description: String { "KeychainMaintenance.Request(count: \(targets.count))" }
        public var debugDescription: String { description }
    }

    public enum Interruption: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        /// No backend invocation by this call. A prior or newly written journal row may exist.
        case beforeDispatch(ResourceCleanupIdentity, Failure)
        /// The authoritative journal returned a non-completion outcome for the exact target.
        case recorded(ResourceCleanupReceipt)
        /// Dispatch was called, but no validated receipt was returned. Reconcile this exact
        /// identity through M17 before any new attempt.
        case reconciliationRequired(ResourceCleanupIdentity, Failure)

        public var description: String {
            switch self {
            case .beforeDispatch(_, let failure): "beforeDispatch(\(failure))"
            case .recorded(let receipt): "recorded(\(receipt))"
            case .reconciliationRequired(_, let failure): "reconciliationRequired(\(failure))"
            }
        }

        public var debugDescription: String { description }
    }

    public struct Result: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let completed: [ResourceCleanupReceipt]
        public let interruption: Interruption?

        public var description: String {
            "KeychainMaintenance.Result(completed: \(completed.count), interruption: \(String(describing: interruption)))"
        }
        public var debugDescription: String { description }
    }

    /// Supplies discovery evidence for the selected target in a fresh M17 view. M17 verifies
    /// all sources and calls the original owner before issuing a dispatch authorization.
    public typealias Prepare = @Sendable (ResourceCleanupIdentity, ResourceRecoveryView) async throws
        -> ResourceCleanupProposal

    private let recovery: ResourceRecoveryStore
    private let clock: any MonotonicClock
    private var running = false

    public init(recovery: ResourceRecoveryStore, clock: any MonotonicClock) {
        self.recovery = recovery
        self.clock = clock
    }

    /// Runs serially, at the exact confirmed installation revision. Each proven removal
    /// advances the expected revision. A stopped batch reports its completed prefix and
    /// the original interrupted target, leaving all subsequent targets untouched.
    public func perform(_ request: Request, prepare: Prepare) async -> Result {
        var completed: [ResourceCleanupReceipt] = []
        var expectedRevision = request.expectedRevision
        if running, let first = request.targets.first {
            return Result(completed: [], interruption: .beforeDispatch(first, Self.failure(.unavailable, target: first)))
        }
        running = true
        defer { running = false }

        for target in request.targets {
            do {
                try check(request.deadline, target: target)
                let view = try await recovery.beginRecovery(
                    ResourceRecoveryRequest(
                        installationID: expectedRevision.scope.installationID, deadline: request.deadline
                    )
                )
                let step = await perform(
                    target, in: view, expectedRevision: expectedRevision, deadline: request.deadline, prepare: prepare
                )
                await recovery.endRecovery(view)
                switch step {
                case .success(let receipt):
                    completed.append(receipt)
                    expectedRevision = receipt.storeRevision
                case .interrupted(let interruption):
                    return Result(completed: completed, interruption: interruption)
                }
            } catch {
                return Result(completed: completed, interruption: .beforeDispatch(target, Self.normalize(error, target)))
            }
        }
        return Result(completed: completed, interruption: nil)
    }

    private enum Step {
        case success(ResourceCleanupReceipt)
        case interrupted(Interruption)
    }

    private func perform(
        _ target: ResourceCleanupIdentity, in view: ResourceRecoveryView,
        expectedRevision: StoreRevision, deadline: MonotonicDeadline, prepare: Prepare
    ) async -> Step {
        let authorization: ResourceCleanupAuthorization
        do {
            try check(deadline, target: target)
            guard view.revision == expectedRevision, view.deadline == deadline else {
                throw Self.failure(.staleGeneration, target: target)
            }
            if let prior = try await recovery.readCleanup(target, in: view) {
                // Reading an existing receipt cannot resume a previously entered attempt.
                // Explicit reconciliation uses the same identity and the existing M17 port.
                return Self.step(for: prior)
            }
            try check(deadline, target: target)
            let proposal = try await prepare(target, view)
            try check(deadline, target: target)
            guard proposal.identity == target, proposal.view == view else {
                throw Self.failure(.staleGeneration, target: target)
            }
            let proposed = try await recovery.proposeCleanup(proposal)
            try check(deadline, target: target)
            authorization = try await recovery.authorizeCleanup(proposal, proposed: proposed, deadline: deadline)
            try check(deadline, target: target)
        } catch {
            return .interrupted(.beforeDispatch(target, Self.normalize(error, target)))
        }

        do {
            let receipt = try await recovery.executeCleanup(authorization)
            // Return the committed truth even if the caller cancelled during dispatch.
            return Self.step(for: receipt)
        } catch {
            // The error may come from settlement, after the backend returned. Even a storage
            // error cannot prove that the effect was never dispatched.
            return .interrupted(.reconciliationRequired(target, Self.normalize(error, target)))
        }
    }

    private static func step(for receipt: ResourceCleanupReceipt) -> Step {
        if case .completed = receipt.state { return .success(receipt) }
        return .interrupted(.recorded(receipt))
    }

    private func check(_ deadline: MonotonicDeadline, target: ResourceCleanupIdentity) throws {
        if Task.isCancelled { throw Self.failure(.cancelled, target: target) }
        if deadline.isExpired(at: clock.now()) { throw Self.failure(.deadlineExceeded, target: target) }
    }

    private static func normalize(_ error: any Error, _ target: ResourceCleanupIdentity) -> Failure {
        if let failure = error as? Failure { return failure }
        return failure(error is CancellationError ? .cancelled : .backendFailure, target: target)
    }

    private static func failure(_ code: FailureCode, target: ResourceCleanupIdentity) -> Failure {
        failure(code, scope: target.resource.key.partition.scope, operation: target.operation)
    }

    private static func failure(
        _ code: FailureCode, scope: Scope, operation: OperationIdentity? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : .persistence,
                code: code, phase: .cleaning, retry: .never,
                effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none
            ),
            operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope
        )
    }
}
