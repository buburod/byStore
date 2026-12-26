import ByStoreDomain
import Foundation

/// One private, attempt-bound stage. The original and staged resources have separate
/// file identities. Neither this value nor a recovered journal row can reopen a live borrower.
public struct JobArtifactStage: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let lease: StageLease
    public let original: RecoveryResource
    public let staged: RecoveryResource

    fileprivate init(lease: StageLease, original: RecoveryResource, staged: RecoveryResource) {
        self.lease = lease
        self.original = original
        self.staged = staged
    }

    public var description: String { "JobArtifactStage(<redacted>)" }
    public var debugDescription: String { description }
}

public enum JobArtifactStagingResult: Sendable {
    case ready(JobArtifactStage)
    case quarantined(JobArtifactStage, Failure)
}

/// M08 staging uses the operation owner's P18 transaction and M17's protected file commands.
/// Give the workflow a journal discovery lane for the installation it stages in.
public actor PerJobStagingAndCleanup {
    public typealias FileCommand = @Sendable (ProtectedFileCommand, FileScope) async throws -> FileReceipt
    public typealias Journal = @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata?) async throws -> JournalReceipt
    public typealias JournalDiscovery = @Sendable () throws -> any (PersistenceResourceRecoveryPort & RecoveryJournalDiscoveryPort)

    private enum State {
        case staging, ready, borrowed, quarantined, cleaning
    }

    private struct Entry {
        let stage: JobArtifactStage
        var state: State
    }

    private let rootID: UUID
    private let files: FileCommand
    private let journal: Journal
    private let makeDiscovery: JournalDiscovery
    private let clock: any MonotonicClock
    private var stages: [UUID: Entry] = [:]

    public init(rootID: UUID, files: @escaping FileCommand, journal: @escaping Journal,
                makeDiscovery: @escaping JournalDiscovery,
                clock: any MonotonicClock) {
        self.rootID = rootID
        self.files = files
        self.journal = journal
        self.makeDiscovery = makeDiscovery
        self.clock = clock
    }

    /// The operation owner supplies its complete resource set at the given journal revision.
    /// The write-ahead checkpoint keeps those holds plus this exact staged incarnation.
    public func stage(source: ArtifactLease, original: RecoveryResource, manifest: BundleManifest,
                      before: OperationSnapshot, retaining resources: [RecoveryResource]) async throws -> JobArtifactStagingResult {
        let now = clock.now()
        try source.validate(operation: source.operation, scope: before.scope, generations: before.generations, at: now)
        guard before.state == .running, before.executionMode == .normal, !before.cancellationRequested,
              before.phase == .acquired || before.phase == .inspected,
              before.operationID == source.operation.operationID, before.attemptID == source.operation.attemptID,
              before.plan.requestID == source.operation.requestID, before.plan.parentOperationID == source.operation.parentOperationID,
              resources.contains(original), case .file(let input) = original.reference,
              original.key.partition.family == .artifactFiles, input.owner == .artifacts, input.revision == 2,
              input.scope == before.scope, input.generations == before.generations,
              input.id == source.artifact.storageReferenceID, input.digest == source.artifact.id.digest.digest,
              input.byteCount == source.artifact.byteCount, source.artifact.byteCount <= ArchivePolicy.maximumCompressedInputBytes else {
            throw failure(.staleGeneration, operation: source.operation, scope: before.scope)
        }
        let deadline = MonotonicDeadline(instant: min(source.deadline.instant, before.plan.deadline.instant))
        let id = before.attemptID.rawValue
        let lease = try StageLease(id: id, source: source.artifact, manifest: manifest, operation: source.operation,
            context: before.plan.context, deadline: deadline, stageRevision: 1, issuedAt: now)
        let target = try ProtectedFileReference(id: id, rootID: rootID, owner: .artifacts, operation: lease.operation,
            scope: lease.context.scope, generations: lease.context.generations, digest: input.digest, byteCount: input.byteCount, revision: 1)
        let partition = try RecoveryPartition(family: .artifactFiles, scope: target.scope, storage: .files(rootID: rootID))
        let candidate = try RecoveryResource(partition: partition, reference: .file(target))
        let job = JobArtifactStage(lease: lease, original: original, staged: candidate)
        let write = try ProtectedFileStage(id: id, source: .artifact(source.artifact), operation: lease.operation,
            scope: target.scope, generations: target.generations, digest: target.digest, byteCount: target.byteCount, deadline: deadline)
        let authorization = try fileScope(job, action: .write, until: deadline)
        let command = ProtectedFileCommand.stage(write)
        let registration = try JournalRecoveryMetadata(operationResources: .replace(resources + [candidate]),
                                                       eventResources: .resourceFree)
        guard stages[id] == nil, stages.count < CollectionRequest.maximumCandidates else {
            throw failure(.conflictingIdentity, operation: lease.operation, scope: target.scope)
        }
        stages[id] = Entry(stage: job, state: .staging)
        do {
            try await checkCurrent(before, job: job)
            let holds = try await operationHolds(job, until: deadline)
            let existing = holds.filter { $0.resource.key == job.staged.key }
            guard existing.isEmpty else { throw failure(.unknownOutcome, operation: lease.operation, scope: target.scope) }
            try checkRetained(resources, holds: holds, job: job)
        } catch {
            stages.removeValue(forKey: id)
            throw error
        }
        do {
            let recorded = try await checkpoint(before, phase: .inspected, resources: registration)
            try await checkMapping(job, snapshot: recorded, until: deadline)
            try lease.validate(operation: source.operation, context: before.plan.context, at: clock.now())
            let result = try await files(command, authorization)
            try checkReceipt(result, job: job)
            if case .staged(let file) = result.outcome, file == target {
                try await checkCurrent(recorded, job: job)
                try lease.validate(operation: source.operation, context: before.plan.context, at: clock.now())
                stages[id]?.state = .ready
                return .ready(job)
            }
            throw fileFailure(result, job: job)
        } catch {
            // The journal or copy may have committed. Keep that identity for recovery even
            // when the write failed after admission or a cancelled caller observed no receipt.
            stages.removeValue(forKey: id)
            return .quarantined(job, normalize(error, job: job))
        }
    }

    public func withStage<Result: Sendable>(
        _ job: JobArtifactStage, before: OperationSnapshot,
        use: @Sendable (JobArtifactStage) async throws -> Result
    ) async throws -> Result {
        let lease = job.lease
        let id = lease.id
        try lease.validate(operation: lease.operation, context: before.plan.context, at: clock.now())
        guard before.state == .running, before.executionMode == .normal, !before.cancellationRequested,
              before.phase != .cleaning,
              let entry = stages[id], entry.stage == job, entry.state == .ready else {
            throw failure(.userRejected, operation: lease.operation, scope: lease.context.scope)
        }
        stages[id]?.state = .borrowed
        do {
            try await checkCurrent(before, job: job)
            try await checkMapping(job, snapshot: before, until: lease.deadline)
            try lease.validate(operation: lease.operation, context: before.plan.context, at: clock.now())
            let result = try await use(job)
            try await checkCurrent(before, job: job)
            try lease.validate(operation: lease.operation, context: before.plan.context, at: clock.now())
            stages[id]?.state = .ready
            return result
        } catch {
            stages[id]?.state = .quarantined
            throw error
        }
    }

    /// Local release uses a current cleanup checkpoint from the same operation owner.
    /// A recovered or unresolved stage stays in the P18 lane for reconciliation.
    public func retire(_ job: JobArtifactStage, before: OperationSnapshot, retaining resources: [RecoveryResource],
                       deadline: MonotonicDeadline) async throws -> FileReceipt {
        let lease = job.lease
        let id = lease.id
        let scope = lease.context.scope
        guard let entry = stages[id], entry.stage == job, entry.state == .ready || entry.state == .quarantined,
              before.phase == .cleaning, before.executionMode == .normal, before.state == .running || before.state == .cancelling,
              !before.hasUnresolvedEffects, before.effectCertainty != .partial, before.effectCertainty != .unknown,
              resources.contains(job.original), !resources.contains(where: { $0.key == job.staged.key }),
              case .file(let target) = job.staged.reference else {
            throw failure(.userRejected, operation: lease.operation, scope: scope)
        }
        let authorization = try fileScope(job, action: .delete, until: deadline)
        let command = ProtectedFileCommand.cleanupStage(target, expectedRevision: target.revision)
        let remaining = try JournalRecoveryMetadata(operationResources: .replace(resources), eventResources: .resourceFree)
        let continuing = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: .resourceFree)
        stages[id]?.state = .cleaning
        do {
            try await checkCurrent(before, job: job)
            try await checkMapping(job, snapshot: before, until: deadline, retaining: resources)
        } catch {
            stages[id] = entry
            throw normalize(error, job: job)
        }
        var physicallyCleaned = false
        do {
            let recorded = try await checkpoint(before, phase: .cleaning, resources: continuing)
            try await checkMapping(job, snapshot: recorded, until: deadline)
            try command.validate(authorization: authorization, at: clock.now())
            let receipt = try await files(command, authorization)
            try checkReceipt(receipt, job: job)
            guard case .cleaned(let file) = receipt.outcome, file == target else { throw fileFailure(receipt, job: job) }
            physicallyCleaned = true
            _ = try await checkpoint(recorded, phase: .cleaning, resources: remaining)
            stages.removeValue(forKey: id)
            return receipt
        } catch {
            // A cleanup may have reached disk. Keep its durable binding and require a
            // fresh recovery readback before another dispatcher acts.
            stages.removeValue(forKey: id)
            if physicallyCleaned { throw failure(.unknownOutcome, operation: lease.operation, scope: scope) }
            throw normalize(error, job: job)
        }
    }

    private func checkCurrent(_ snapshot: OperationSnapshot, job: JobArtifactStage) async throws {
        let lease = job.lease
        guard snapshot.operationID == lease.operation.operationID,
              snapshot.attemptID == lease.operation.attemptID, snapshot.plan.context == lease.context else {
            throw failure(.staleGeneration, operation: lease.operation, scope: lease.context.scope)
        }
        let owner = OperationOwner.owner(for: snapshot.plan.kind)
        let result = try await journal(.read(snapshot.operationID, scope: snapshot.scope, generations: snapshot.generations,
                                             after: snapshot.revision), owner, nil)
        if case .unknown(let error) = result.outcome { throw error }
        guard result.owner == owner, case .snapshot(let current) = result.outcome, current == snapshot else {
            throw failure(.staleGeneration, operation: lease.operation, scope: lease.context.scope)
        }
    }

    private func checkpoint(_ before: OperationSnapshot, phase: OperationPhase,
                            resources: JournalRecoveryMetadata) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
            expectedRevision: before.revision, payload: .phaseUpdated(phase))
        let after = try OperationReducer().reduce(before, event)
        let committed = try CommittedOperationEvent(before: before, event: event, committedSnapshot: after)
        let result = try await journal(.transition(before: before, event: event, committedSnapshot: after), committed.owner, resources)
        if case .unknown(let error) = result.outcome { throw error }
        guard result.owner == committed.owner, result.operationID == before.operationID,
              case .transitioned(let record) = result.outcome, record == committed else {
            let operation = OperationIdentity(operationID: before.operationID, attemptID: before.attemptID,
                parentOperationID: before.plan.parentOperationID, requestID: before.plan.requestID)
            throw failure(.unknownOutcome, operation: operation, scope: before.scope)
        }
        return after
    }

    private func checkMapping(_ job: JobArtifactStage, snapshot: OperationSnapshot, until deadline: MonotonicDeadline,
                              retaining resources: [RecoveryResource]? = nil) async throws {
        let holds = try await operationHolds(job, until: deadline)
        let staged = holds.filter { $0.resource.key == job.staged.key }
        guard staged.count == 1, let hold = staged.first, hold.resource == job.staged,
              hold.owner == OperationOwner.owner(for: snapshot.plan.kind),
              hold.operation.operationID == snapshot.operationID, hold.operation.attemptID == snapshot.attemptID,
              hold.scope == snapshot.scope, hold.generations == snapshot.generations, hold.state == snapshot.state,
              hold.committedRevision == snapshot.revision, hold.reason == .resourceBinding else {
            throw failure(.staleGeneration, operation: job.lease.operation, scope: job.lease.context.scope)
        }
        if let resources { try checkRetained(resources, holds: holds, job: job) }
    }

    private func checkRetained(_ resources: [RecoveryResource], holds: Set<RecoveryJournalHold>, job: JobArtifactStage) throws {
        let required = Set(holds.lazy.filter {
            $0.reason == .resourceBinding && $0.resource.key != job.staged.key
        }.map(\.resource))
        guard required.isSubset(of: Set(resources)) else {
            throw failure(.staleGeneration, operation: job.lease.operation, scope: job.lease.context.scope)
        }
    }

    private func operationHolds(_ job: JobArtifactStage, until deadline: MonotonicDeadline) async throws -> Set<RecoveryJournalHold> {
        let partition = job.staged.key.partition
        let discovery = try makeDiscovery()
        let view = try await discovery.beginRecovery(ResourceRecoveryRequest(installationID: partition.scope.installationID,
                                                                            deadline: deadline))
        do {
            let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
            var request = try RecoveryInventoryRequest(query: query)
            var matching = Set<RecoveryJournalHold>()
            while true {
                let page = try await discovery.journalInventory(request)
                guard page.request == request else {
                    throw failure(.staleGeneration, operation: job.lease.operation, scope: partition.scope)
                }
                for entry in page.entries {
                    switch entry {
                    case .operationHold(let hold) where hold.resource.key == job.staged.key
                        || (hold.operation.operationID == job.lease.operation.operationID
                            && hold.operation.attemptID == job.lease.operation.attemptID):
                        matching.insert(hold)
                    case .incompleteCleanup(let receipt) where receipt.identity.resource.key == job.staged.key:
                        throw failure(.unknownOutcome, operation: job.lease.operation, scope: partition.scope)
                    case .unknownLegacy(let record) where record.operation.operationID == job.lease.operation.operationID:
                        throw failure(.unavailable, operation: job.lease.operation, scope: partition.scope)
                    default:
                        break
                    }
                }
                switch page.end {
                case .complete(let terminal) where terminal.scannedCount <= UInt64(CollectionRequest.maximumCandidates):
                    await discovery.endRecovery(view)
                    return matching
                case .next(let cursor) where cursor.scannedCount < UInt64(CollectionRequest.maximumCandidates):
                    request = try RecoveryInventoryRequest(query: query, after: cursor)
                default:
                    throw failure(.unavailable, operation: job.lease.operation, scope: partition.scope)
                }
            }
        } catch {
            await discovery.endRecovery(view)
            throw error
        }
    }

    private func fileScope(_ job: JobArtifactStage, action: FileAction, until deadline: MonotonicDeadline) throws -> FileScope {
        try FileScope(rootID: rootID, owner: .artifacts, operation: job.lease.operation, scope: job.lease.context.scope,
                      generations: job.lease.context.generations, allowedActions: [action], deadline: deadline)
    }

    private func checkReceipt(_ receipt: FileReceipt, job: JobArtifactStage) throws {
        guard receipt.operation == job.lease.operation, receipt.scope == job.lease.context.scope,
              receipt.generations == job.lease.context.generations, receipt.owner == .artifacts, receipt.rootID == rootID else {
            throw failure(.unknownOutcome, operation: job.lease.operation, scope: job.lease.context.scope)
        }
    }

    private func fileFailure(_ receipt: FileReceipt, job: JobArtifactStage) -> Failure {
        switch receipt.outcome {
        case .partial(let error), .unknown(let error): error
        default: failure(.unknownOutcome, operation: job.lease.operation, scope: job.lease.context.scope)
        }
    }

    private func normalize(_ error: any Error, job: JobArtifactStage) -> Failure {
        error as? Failure ?? failure(.unknownOutcome, operation: job.lease.operation, scope: job.lease.context.scope)
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        let uncertain = code == .unknownOutcome
        return Failure(classification: .init(domain: .artifact, code: code, phase: .acquiring,
            retry: uncertain ? .afterReconciliation : .never, effectCertainty: uncertain ? .unknown : .unavailable,
            recoveryAction: uncertain ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
