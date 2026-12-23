import Foundation

/// One pending operation or recovery proposal protecting a resource. The exact event
/// sequence and attempt identify the observed journal row; discovery grants no journal writes.
public struct RecoveryJournalHold: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Reason: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case pendingOperation
        case proposal(id: UUID, attemptID: AttemptID, basedOn: EventSequence)
        /// A durable resource binding that remains unresolved even if the operation snapshot is terminal.
        case resourceBinding

        public var description: String { "RecoveryJournalHold.Reason(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let resource: RecoveryResource
    public let owner: OperationOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let committedRevision: EventSequence
    public let state: OperationState
    public let reason: Reason

    public init(
        resource: RecoveryResource,
        owner: OperationOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        committedRevision: EventSequence,
        state: OperationState,
        reason: Reason
    ) throws {
        guard scope.installationID == resource.key.partition.scope.installationID,
              StoreRevision.generationsFit(generations, scope: scope) else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        switch reason {
        case .pendingOperation where state.isTerminal:
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        case .proposal(_, _, let revision) where revision.rawValue > committedRevision.rawValue:
            throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
        default:
            break
        }
        self.resource = resource
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.committedRevision = committedRevision
        self.state = state
        self.reason = reason
    }

    public var description: String { "RecoveryJournalHold(<redacted>)" }
    public var debugDescription: String { description }
}

/// An operation row that predates exact resource bindings, or whose relationship is not
/// authoritative. It is a blocker, never evidence that the operation was resource-free.
public struct RecoveryJournalUnknown: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let owner: OperationOwner
    public let scope: Scope
    public let generations: ContextGenerations
    public let committedRevision: EventSequence

    public init(
        operation: OperationIdentity,
        owner: OperationOwner,
        scope: Scope,
        generations: ContextGenerations,
        committedRevision: EventSequence
    ) throws {
        guard StoreRevision.generationsFit(generations, scope: scope) else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.operation = operation
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.committedRevision = committedRevision
    }

    public var description: String { "RecoveryJournalUnknown(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RecoveryJournalEntry: Hashable, Sendable {
    case operationHold(RecoveryJournalHold)
    case incompleteCleanup(ResourceCleanupReceipt)
    case unknownLegacy(RecoveryJournalUnknown)
}

public enum CommittedEventRecoveryMode: Hashable, Sendable {
    case replayRequired
    case snapshotReplaceable
}

/// Persistent projection identifiers shared by event delivery and resource recovery.
public enum CommittedEventConsumerID: String, CaseIterable, Codable, Hashable, Sendable {
    case diagnostics
    case notifications
    case widgetProjection

    public var recoveryMode: CommittedEventRecoveryMode {
        switch self {
        case .diagnostics, .notifications: .replayRequired
        case .widgetProjection: .snapshotReplaceable
        }
    }
}

/// A live resource obligation recorded with a committed event. The owner must resolve this
/// hold explicitly even when the consumer's durable cursor has advanced.
public struct RecoveryOutboxHold: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Delivery: Hashable, Sendable {
        case awaitingAcknowledgement
        case eventAcknowledged
        case snapshotAcknowledged(through: EventSequence)
    }

    public let resource: RecoveryResource
    public let owner: OperationOwner
    public let operation: OperationIdentity
    public let scope: Scope
    public let generations: ContextGenerations
    public let eventRevision: EventSequence
    public let consumer: CommittedEventConsumerID
    public let delivery: Delivery

    public init(
        resource: RecoveryResource,
        owner: OperationOwner,
        operation: OperationIdentity,
        scope: Scope,
        generations: ContextGenerations,
        eventRevision: EventSequence,
        consumer: CommittedEventConsumerID,
        delivery: Delivery
    ) throws {
        guard scope.installationID == resource.key.partition.scope.installationID,
              StoreRevision.generationsFit(generations, scope: scope), eventRevision.rawValue > 0 else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        if case .snapshotAcknowledged(let through) = delivery {
            guard consumer.recoveryMode == .snapshotReplaceable, through.rawValue >= eventRevision.rawValue else {
                throw RecoveryContractFailure.make(.invalidInput, scope: scope)
            }
        }
        self.resource = resource
        self.owner = owner
        self.operation = operation
        self.scope = scope
        self.generations = generations
        self.eventRevision = eventRevision
        self.consumer = consumer
        self.delivery = delivery
    }

    public var description: String { "RecoveryOutboxHold(<redacted>)" }
    public var debugDescription: String { description }
}

/// A committed event whose durable resource or consumer mapping is missing or predates the
/// versioned mapping format. Its presence keeps the queried partition incomplete.
public struct RecoveryOutboxUnknown: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let operation: OperationIdentity
    public let owner: OperationOwner
    public let scope: Scope
    public let generations: ContextGenerations
    public let eventRevision: EventSequence

    public init(
        operation: OperationIdentity,
        owner: OperationOwner,
        scope: Scope,
        generations: ContextGenerations,
        eventRevision: EventSequence
    ) throws {
        guard StoreRevision.generationsFit(generations, scope: scope), eventRevision.rawValue > 0 else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.operation = operation
        self.owner = owner
        self.scope = scope
        self.generations = generations
        self.eventRevision = eventRevision
    }

    public var description: String { "RecoveryOutboxUnknown(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RecoveryOutboxEntry: Hashable, Sendable {
    case hold(RecoveryOutboxHold)
    case unknownLegacy(RecoveryOutboxUnknown)
}

/// The original storage reference supplies creation identity. This is a separate cleanup
/// attempt with its own stable idempotency key.
public struct ResourceCleanupIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let resource: RecoveryResource
    public let operation: OperationIdentity
    public let requestID: RequestID

    public init(resource: RecoveryResource, operation: OperationIdentity) throws {
        guard let requestID = operation.requestID, operation.parentOperationID == nil else {
            throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
        }
        if case .file(let file) = resource.reference, operation.operationID == file.operation.operationID {
            throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
        }
        self.resource = resource
        self.operation = operation
        self.requestID = requestID
    }

    public var description: String { "ResourceCleanupIdentity(<redacted>)" }
    public var debugDescription: String { description }
}

/// Request to record a confirmed orphan after M17 checks all five attestations against the
/// registered producers. Shape validation never establishes that an attestation is genuine.
public struct ResourceCleanupProposal: Hashable, Sendable {
    public let identity: ResourceCleanupIdentity
    public let view: ResourceRecoveryView
    public let candidate: RecoveryStorageEntry
    public let attestations: Set<RecoveryInventoryAttestation>

    public var ownerAttestation: RecoveryInventoryAttestation {
        ownerEvidence
    }

    private let ownerEvidence: RecoveryInventoryAttestation

    public init(
        identity: ResourceCleanupIdentity,
        view: ResourceRecoveryView,
        candidate: RecoveryStorageEntry,
        attestations: Set<RecoveryInventoryAttestation>
    ) throws {
        let partition = identity.resource.key.partition
        guard candidate.resource == identity.resource, candidate.generation == .current,
              candidate.lease == .unleased, partition.scope.installationID == view.revision.scope.installationID else {
            throw RecoveryContractFailure.make(.invalidInput, scope: partition.scope)
        }
        let expectedTargets: Set<RecoveryInventoryTarget> = [
            .partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition)
        ]
        guard attestations.count == expectedTargets.count, attestations.allSatisfy({ $0.query.view == view }),
              Set(attestations.map(\.query.target)) == expectedTargets,
              Set(attestations.map(\.id)).count == attestations.count,
              attestations.contains(where: { $0.query.target == .partitions && $0.scannedCount > 0 }),
              attestations.contains(where: { $0.query.target == .storage(partition) && $0.scannedCount > 0 }),
              let ownerEvidence = attestations.first(where: { $0.query.target == .owner(partition) }) else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: partition.scope)
        }
        self.identity = identity
        self.view = view
        self.candidate = candidate
        self.attestations = attestations
        self.ownerEvidence = ownerEvidence
    }

    public func validate(
        proposed receipt: ResourceCleanupReceipt,
        authorizationDeadline: MonotonicDeadline,
        at now: MonotonicInstant
    ) throws {
        let scope = identity.resource.key.partition.scope
        try RecoveryContractFailure.checkDeadline(authorizationDeadline, at: now, scope: scope)
        guard receipt.identity == identity, receipt.state == .proposed,
              receipt.storeRevision.hasSameInstallationAndSchema(as: view.revision),
              receipt.storeRevision.value > view.revision.value,
              receipt.storeRevision.value - view.revision.value == 1,
              authorizationDeadline.instant <= view.deadline.instant else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
        }
    }
}

/// Proof is a reference to durable, independently verified storage evidence for this cleanup.
/// The dispatched journal revision alone or a missing item alone cannot produce this result.
public struct ResourceCleanupCompletion: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Evidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case vaultDeletion(receiptID: UUID)
        case fileDeletion(receiptID: UUID)

        public var description: String { "ResourceCleanupCompletion.Evidence(<redacted>)" }
        public var debugDescription: String { description }
    }

    public let identity: ResourceCleanupIdentity
    public let executingJournalRevision: UInt64
    public let evidence: Evidence

    public init(identity: ResourceCleanupIdentity, executingJournalRevision: UInt64, evidence: Evidence) throws {
        guard executingJournalRevision == 4 else {
            throw RecoveryContractFailure.make(.invalidInput, scope: identity.resource.key.partition.scope)
        }
        switch (identity.resource.reference, evidence) {
        case (.vault, .vaultDeletion), (.file, .fileDeletion):
            break
        default:
            throw RecoveryContractFailure.make(.invalidInput, scope: identity.resource.key.partition.scope)
        }
        self.identity = identity
        self.executingJournalRevision = executingJournalRevision
        self.evidence = evidence
    }

    public var description: String { "ResourceCleanupCompletion(<redacted>)" }
    public var debugDescription: String { description }
}

public enum ResourceCleanupState: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum FailureEvidence: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        case beforeDispatch
        case targetIntact(receiptID: UUID)

        public var description: String { "ResourceCleanupState.FailureEvidence(<redacted>)" }
        public var debugDescription: String { description }
    }

    case proposed
    case authorized
    case pending
    case executing
    case completed(ResourceCleanupCompletion)
    case failed(Failure, evidence: FailureEvidence)
    case outcomeUnknown(Failure)
    case reconciliationRequired(Failure)

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed: true
        default: false
        }
    }

    fileprivate func canAdvance(to next: Self) -> Bool {
        switch (self, next) {
        case (.proposed, .authorized), (.authorized, .pending), (.pending, .executing),
             (.proposed, .failed), (.authorized, .failed), (.pending, .failed),
             (.executing, .completed), (.executing, .failed), (.executing, .outcomeUnknown),
             (.outcomeUnknown, .reconciliationRequired),
             (.reconciliationRequired, .completed), (.reconciliationRequired, .failed):
            true
        default:
            false
        }
    }

    public var description: String {
        switch self {
        case .proposed: "proposed"
        case .authorized: "authorized"
        case .pending: "pending"
        case .executing: "executing"
        case .completed: "completed"
        case .failed: "failed"
        case .outcomeUnknown: "outcomeUnknown"
        case .reconciliationRequired: "reconciliationRequired"
        }
    }

    public var debugDescription: String { description }
}

/// Applies to the cleanup row in the existing private journal. Journal revision is local
/// to this row. The store revision is installation-wide and changes on every durable update.
public struct ResourceCleanupReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let identity: ResourceCleanupIdentity
    public let journalRevision: UInt64
    public let storeRevision: StoreRevision
    public let state: ResourceCleanupState

    public init(
        identity: ResourceCleanupIdentity,
        journalRevision: UInt64,
        storeRevision: StoreRevision,
        state: ResourceCleanupState
    ) throws {
        let scope = identity.resource.key.partition.scope
        guard storeRevision.isInstallationRevision, storeRevision.scope.installationID == scope.installationID,
              journalRevision > 0, storeRevision.value >= journalRevision else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        let valid: Bool
        switch state {
        case .proposed: valid = journalRevision == 1
        case .authorized: valid = journalRevision == 2
        case .pending: valid = journalRevision == 3
        case .executing: valid = journalRevision == 4
        case .completed(let completion):
            valid = completion.identity == identity && (journalRevision == 5 || journalRevision == 7)
        case .failed(let failure, .beforeDispatch):
            valid = (2...5).contains(journalRevision) && [.unavailable, .cancelled].contains(failure.effectCertainty)
                && Self.failure(failure, matches: identity)
        case .failed(let failure, .targetIntact):
            valid = (journalRevision == 5 || journalRevision == 7) && failure.effectCertainty == .unavailable
                && Self.failure(failure, matches: identity)
        case .outcomeUnknown(let failure):
            valid = journalRevision == 5 && failure.effectCertainty == .unknown
                && Self.failure(failure, matches: identity)
        case .reconciliationRequired(let failure):
            valid = journalRevision == 6 && [.unknown, .partial].contains(failure.effectCertainty)
                && Self.failure(failure, matches: identity)
        }
        guard valid else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.identity = identity
        self.journalRevision = journalRevision
        self.storeRevision = storeRevision
        self.state = state
    }

    /// Enforces the cleanup lifecycle and exact CAS lineage. Record-proof and dispatch
    /// validation also compare the live committed revision before the adapter call.
    public func validateSuccessor(of previous: Self) throws {
        guard identity == previous.identity, storeRevision.hasSameInstallationAndSchema(as: previous.storeRevision),
              journalRevision > previous.journalRevision, journalRevision - previous.journalRevision == 1,
              storeRevision.value > previous.storeRevision.value, previous.state.canAdvance(to: state) else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: identity.resource.key.partition.scope)
        }
        switch state {
        case .authorized, .pending, .executing:
            guard storeRevision.value - previous.storeRevision.value == 1 else {
                throw RecoveryContractFailure.make(.staleGeneration, scope: identity.resource.key.partition.scope)
            }
        default:
            break
        }
    }

    private static func failure(_ failure: Failure, matches identity: ResourceCleanupIdentity) -> Bool {
        failure.operationID == identity.operation.operationID && failure.attemptID == identity.operation.attemptID
            && failure.scope == identity.resource.key.partition.scope
    }

    public var description: String { "ResourceCleanupReceipt(\(state))" }
    public var debugDescription: String { description }
}

/// A process-local, single-use proof issued by M17 only after the owning business module
/// approves the exact proposal. Public clients can pass it to the executor without reading it.
public struct ResourceCleanupAuthorization: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let proof: Data

    public let viewID: UUID
    public let ownerAttestation: RecoveryInventoryAttestation
    public let receipt: ResourceCleanupReceipt
    /// Digest of the exact registered-owner decision that M17 accepted before issuing this
    /// process-local dispatch proof. The owner decision itself is never persisted as raw data.
    public let ownerApprovalDigest: String
    public let deadline: MonotonicDeadline

    @_spi(PrivateStore)
    public init(
        proof: Data,
        proposal: ResourceCleanupProposal,
        receipt: ResourceCleanupReceipt,
        ownerApprovalDigest: String,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        let scope = proposal.identity.resource.key.partition.scope
        try RecoveryContractFailure.checkDeadline(deadline, at: now, scope: scope)
        guard proof.count == 32, Self.validDigest(ownerApprovalDigest),
              receipt.identity == proposal.identity, receipt.state == .authorized,
              receipt.storeRevision.hasSameInstallationAndSchema(as: proposal.view.revision),
              receipt.storeRevision.value > proposal.view.revision.value,
              receipt.storeRevision.value - proposal.view.revision.value == 2,
              deadline.instant <= proposal.view.deadline.instant else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.proof = proof
        viewID = proposal.view.id
        ownerAttestation = proposal.ownerAttestation
        self.receipt = receipt
        self.ownerApprovalDigest = ownerApprovalDigest
        self.deadline = deadline
    }

    @_spi(PrivateStore)
    public var proofBytes: Data { proof }

    /// The executor also validates the proof digest, process incarnation and live reservations.
    public func validate(current: ResourceCleanupReceipt, at now: MonotonicInstant) throws {
        let scope = receipt.identity.resource.key.partition.scope
        try RecoveryContractFailure.checkDeadline(deadline, at: now, scope: scope)
        guard current == receipt else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: scope)
        }
    }

    public var description: String { "ResourceCleanupAuthorization(<redacted>)" }
    public var debugDescription: String { description }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

public enum ResourceCleanupAuthorizationResult: Hashable, Sendable {
    case issued(ResourceCleanupAuthorization)
    case alreadyRecorded(ResourceCleanupReceipt)
}

/// A decision returned only by the registered original owner after it rechecks the exact
/// proposed orphan and its current retention policy. Infrastructure consumes this evidence in
/// the same installation transaction that records M17 authorization; it is not itself a
/// dispatch capability.
public struct ResourceCleanupOwnerApproval: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let approvalID: UUID
    public let identity: ResourceCleanupIdentity
    public let proposedReceipt: ResourceCleanupReceipt
    public let ownerAttestation: RecoveryInventoryAttestation
    public let ownerAuthorityRevision: UInt64
    public let evidenceDigest: String
    public let deadline: MonotonicDeadline

    @_spi(PrivateStore)
    public init(
        approvalID: UUID,
        proposal: ResourceCleanupProposal,
        proposedReceipt: ResourceCleanupReceipt,
        ownerAuthorityRevision: UInt64,
        evidenceDigest: String,
        deadline: MonotonicDeadline,
        issuedAt now: MonotonicInstant
    ) throws {
        let scope = proposal.identity.resource.key.partition.scope
        try RecoveryContractFailure.checkDeadline(deadline, at: now, scope: scope)
        guard approvalID != Self.zeroUUID,
              proposedReceipt.identity == proposal.identity,
              proposedReceipt.state == .proposed,
              proposedReceipt.storeRevision.hasSameInstallationAndSchema(as: proposal.view.revision),
              proposedReceipt.storeRevision.value == proposal.view.revision.value + 1,
              deadline.instant <= proposal.view.deadline.instant,
              ownerAuthorityRevision > 0,
              Self.validDigest(evidenceDigest) else {
            throw RecoveryContractFailure.make(.invalidInput, scope: scope)
        }
        self.approvalID = approvalID
        identity = proposal.identity
        self.proposedReceipt = proposedReceipt
        ownerAttestation = proposal.ownerAttestation
        self.ownerAuthorityRevision = ownerAuthorityRevision
        self.evidenceDigest = evidenceDigest
        self.deadline = deadline
    }

    public var description: String { "ResourceCleanupOwnerApproval(<redacted>)" }
    public var debugDescription: String { description }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static var zeroUUID: UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }
}

public enum ResourceCleanupOwnerApprovalResult: Hashable, Sendable {
    case approved(ResourceCleanupOwnerApproval)
    case declined
}

public struct ResourceRecoveryRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installationID: InstallationID
    public let deadline: MonotonicDeadline

    public init(installationID: InstallationID, deadline: MonotonicDeadline) {
        self.installationID = installationID
        self.deadline = deadline
    }

    public var description: String { "ResourceRecoveryRequest(<redacted>)" }
    public var debugDescription: String { description }
}

public enum RecoveryResourceDisposition: String, Hashable, Sendable {
    case live
    case staged
    case pendingRecovery
    case missing
    case staleGeneration
    case unreferencedCandidate
    case unknownOwnership
    case confirmedOrphan
}

public enum ResourceRecoveryFinding: Hashable, Sendable {
    case resource(RecoveryResourceKey, RecoveryResourceDisposition)
    case inventory(RecoveryInventoryTarget, RecoveryInventoryIssue)
    case cleanup(ResourceCleanupReceipt)
}

/// Bounded report for M01. Outstanding findings keep readiness pending even if only a prefix
/// fits in this result. Authorization is reported by its journal phase, never with its proof.
public struct ResourceRecoveryReport: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Coverage: Hashable, Sendable {
        case allRegisteredPartitions
        case incomplete(RecoveryInventoryIssue)
    }

    public static let maximumFindings = 128

    public let installationID: InstallationID
    public let coverage: Coverage
    public let findings: [ResourceRecoveryFinding]
    public let omittedFindingCount: UInt64

    public var isPendingRecovery: Bool {
        coverage != .allRegisteredPartitions || hasUnresolvedWork || findings.contains {
            if case .inventory = $0 { return true }
            return false
        }
    }

    /// Separates findings that may need owner review from an unavailable inventory alone.
    public var hasUnresolvedWork: Bool {
        omittedFindingCount > 0 || findings.contains { finding in
            switch finding {
            case .inventory, .resource(_, .live): false
            case .cleanup(let receipt): receipt.state.needsFollowUp
            default: true
            }
        }
    }

    public init(
        installationID: InstallationID,
        coverage: Coverage,
        findings: [ResourceRecoveryFinding],
        omittedFindingCount: UInt64
    ) throws {
        guard findings.count <= Self.maximumFindings,
              findings.allSatisfy({ $0.installationID.map { $0 == installationID } ?? true }) else {
            throw RecoveryContractFailure.make(.invalidInput)
        }
        self.installationID = installationID
        self.coverage = coverage
        self.findings = findings
        self.omittedFindingCount = omittedFindingCount
    }

    public var description: String { "ResourceRecoveryReport(<redacted>)" }
    public var debugDescription: String { description }
}

private extension ResourceRecoveryFinding {
    var installationID: InstallationID? {
        switch self {
        case .resource(let key, _): key.partition.scope.installationID
        case .inventory(let target, _): target.partition?.scope.installationID
        case .cleanup(let receipt): receipt.identity.resource.key.partition.scope.installationID
        }
    }
}

private extension ResourceCleanupState {
    var needsFollowUp: Bool {
        if case .completed = self { return false }
        return true
    }
}

/// Exact owner-scoped journal or event hold offered for owner policy review.
public enum RecoveryHoldSubject: Hashable, Sendable {
    case operation(OperationIdentity)
    case event(operation: OperationIdentity, revision: EventSequence, consumer: CommittedEventConsumerID)
}

public struct RecoveryHoldResolutionRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let owner: ProtectedValueOwner
    public let resource: RecoveryResource
    public let subject: RecoveryHoldSubject
    public let expectedStoreRevision: StoreRevision
    public let resolutionAttemptID: UUID

    public init(
        owner: ProtectedValueOwner,
        resource: RecoveryResource,
        subject: RecoveryHoldSubject,
        expectedStoreRevision: StoreRevision,
        resolutionAttemptID: UUID
    ) throws {
        let installationScope = try Scope(installationID: resource.key.partition.scope.installationID)
        guard owner == resource.key.partition.owner,
              expectedStoreRevision.scope == installationScope,
              expectedStoreRevision.generations == ContextGenerations(),
              expectedStoreRevision.value > 0 else {
            throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
        }
        switch subject {
        case .operation:
            break
        case .event(_, let revision, _):
            guard revision.rawValue > 0 else {
                throw RecoveryContractFailure.make(.invalidInput, scope: resource.key.partition.scope)
            }
        }
        self.owner = owner
        self.resource = resource
        self.subject = subject
        self.expectedStoreRevision = expectedStoreRevision
        self.resolutionAttemptID = resolutionAttemptID
    }

    public var description: String { "RecoveryHoldResolutionRequest(<redacted>)" }
    public var debugDescription: String { description }
}

/// Owner policy result. Only a matching owner implementation should construct this value;
/// M17 still validates its exact resource link and revision in the authoritative transaction.
public struct RecoveryHoldResolutionApproval: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let request: RecoveryHoldResolutionRequest
    public let approvingOwner: ProtectedValueOwner

    public init(request: RecoveryHoldResolutionRequest, approvingOwner: ProtectedValueOwner) throws {
        guard approvingOwner == request.owner else {
            throw RecoveryContractFailure.make(.userRejected, scope: request.resource.key.partition.scope)
        }
        self.request = request
        self.approvingOwner = approvingOwner
    }

    public var description: String { "RecoveryHoldResolutionApproval(<redacted>)" }
    public var debugDescription: String { description }
}

public struct RecoveryHoldResolutionReceipt: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let approval: RecoveryHoldResolutionApproval
    public let committedRevision: StoreRevision
    public let alreadyResolved: Bool

    public init(
        approval: RecoveryHoldResolutionApproval,
        committedRevision: StoreRevision,
        alreadyResolved: Bool
    ) throws {
        guard committedRevision.scope.installationID == approval.request.expectedStoreRevision.scope.installationID,
              committedRevision.value >= approval.request.expectedStoreRevision.value else {
            throw RecoveryContractFailure.make(.staleGeneration, scope: approval.request.resource.key.partition.scope)
        }
        self.approval = approval
        self.committedRevision = committedRevision
        self.alreadyResolved = alreadyResolved
    }

    public var description: String { "RecoveryHoldResolutionReceipt(<redacted>)" }
    public var debugDescription: String { description }
}

/// Business policy and inventory attestation are provided by the composed owner, using its
/// own transaction authority. Incomplete or unrecognized ownership always preserves resources.
public protocol ResourceOwnerRecoveryPort: Sendable {
    var owner: ProtectedValueOwner { get }
    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference>
    func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult
    /// Decline a proposal or revoke the exact recorded approval before dispatch. If dispatch
    /// already won the race, report the current durable phase for reconciliation.
    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt
    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval
}

public extension ResourceOwnerRecoveryPort {
    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        throw RecoveryContractFailure.make(.unavailable, scope: request.resource.key.partition.scope)
    }
}

public protocol RecoveryJournalDiscoveryPort: Sendable {
    func journalInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryJournalEntry>
}

public protocol RecoveryOutboxDiscoveryPort: Sendable {
    func outboxInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxHold>
    /// Includes explicit unknown legacy rows as typed blockers. Existing implementations can
    /// retain the older hold-only contract; their incomplete page remains incomplete here.
    func outboxEntries(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxEntry>
}

public extension RecoveryOutboxDiscoveryPort {
    func outboxEntries(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxEntry> {
        let page = try await outboxInventory(request)
        return try RecoveryInventoryPage(
            request: page.request,
            entries: page.entries.map(RecoveryOutboxEntry.hold),
            end: page.end
        )
    }
}

/// M17 recovery mechanics over the same store, journal, vault and protected roots.
/// Implementations validate deadline, scope, producer registration and durable state at use.
public protocol PersistenceResourceRecoveryPort: Sendable {
    func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView
    func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition>
    func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry>
    func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt
    /// M17 calls the registered original owner, persists its exact approval and mints the
    /// single-use process-local authorization only after the durable authorized CAS succeeds.
    func authorizeCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupAuthorization
    func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt
    func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt?
    func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt
    func resolveHold(_ approval: RecoveryHoldResolutionApproval) async throws -> RecoveryHoldResolutionReceipt
    func endRecovery(_ view: ResourceRecoveryView) async
}

public extension PersistenceResourceRecoveryPort {
    func resolveHold(_ approval: RecoveryHoldResolutionApproval) async throws -> RecoveryHoldResolutionReceipt {
        throw RecoveryContractFailure.make(.unavailable, scope: approval.request.resource.key.partition.scope)
    }
}

/// Implement in Workflows and compose in M01 after store and configuration migration.
public protocol ResourceRecoveryCoordinatorPort: Sendable {
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport
}
