import Foundation
import ByStoreDomain

/// Records exact M08 file holds through the M13 journal writer. These holds
/// protect retained inputs across restart and carry no live process authority.
public struct DeveloperResourceLifecycle: Sendable {
    public struct Binding: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        public let operation: OperationIdentity
        public let resources: [RecoveryResource]
        fileprivate let plan: OperationPlan
        fileprivate let target: DeveloperTarget

        fileprivate init(initial: OperationSnapshot, target: DeveloperTarget, resources: [RecoveryResource]) {
            operation = target.capabilityRequest.context.operation
            self.resources = resources
            plan = initial.plan
            self.target = target
        }

        public var description: String { "DeveloperResourceLifecycle.Binding(<redacted>)" }
        public var debugDescription: String { description }
    }

    public struct Admission: Sendable {
        public let receipt: JournalReceipt
        /// Only a new, exact admission can supply a binding for this borrower.
        public let binding: Binding?
    }

    private let originals: any OriginalPayloadOwnerPort
    private let journal: @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata) async throws -> JournalReceipt
    private let revalidateTarget: @Sendable (DeveloperTarget) async throws -> Void
    private let clock: any MonotonicClock

    public init(
        originals: any OriginalPayloadOwnerPort,
        journal: @escaping @Sendable (JournalCommand, OperationOwner, JournalRecoveryMetadata) async throws -> JournalReceipt,
        revalidateTarget: @escaping @Sendable (DeveloperTarget) async throws -> Void,
        clock: any MonotonicClock
    ) {
        self.originals = originals
        self.journal = journal
        self.revalidateTarget = revalidateTarget
        self.clock = clock
    }

    public func admit(
        _ image: DeveloperImagePlan, files: [ProtectedFileReference], initial: OperationSnapshot
    ) async throws -> Admission {
        let target = image.target
        let context = target.capabilityRequest.context
        let operation = context.operation
        guard initial.plan.kind == .jit, initial.operationID == operation.operationID,
              initial.attemptID == operation.attemptID, initial.plan.requestID == operation.requestID,
              initial.scope == context.scope, initial.generations == context.generations,
              initial.plan.deadline.instant <= context.deadline.instant else {
            throw failure(.staleGeneration, operation: operation, scope: context.scope)
        }
        let command = JournalCommand.admit(plan: initial.plan, initialSnapshot: initial)
        let assets = [image.image, image.trustcache, image.manifest].compactMap { $0?.reference }
        guard assets.count == files.count, Set(assets.map(\.id)).count == assets.count,
              Set(files.map(\.id)).count == files.count else {
            throw failure(.invalidInput, operation: operation, scope: context.scope)
        }

        try command.validate(owner: .developerTools, at: clock.now())
        try validate(image, initial: initial)
        try await revalidateTarget(target)
        var borrowed: [(request: OriginalPayloadRequest, original: OriginalPayloadLease)] = []
        let deadline = MonotonicDeadline(instant: min(initial.plan.deadline.instant, image.acquisition.deadline.instant))
        do {
            for asset in assets {
                try validate(image, initial: initial)
                guard let file = files.first(where: { $0.id == asset.storageReferenceID }),
                      file.owner == .artifacts, file.digest == asset.id.digest.digest,
                      file.byteCount == asset.byteCount, canHold(file, in: context) else {
                    throw failure(.staleGeneration, operation: operation, scope: context.scope)
                }
                let request = try OriginalPayloadRequest(
                    artifactID: asset.id, byteCount: asset.byteCount, operation: operation,
                    scope: file.scope, generations: file.generations, deadline: deadline
                )
                guard let original = try await originals.retainOriginal(request) else {
                    throw failure(.unavailable, operation: operation, scope: context.scope)
                }
                borrowed.append((request, original))
                try original.validate(for: request, at: clock.now())
                guard original.lease.artifact == asset, original.resource.reference == .file(file) else {
                    throw failure(.staleGeneration, operation: operation, scope: context.scope)
                }
            }

            try await revalidateTarget(target)
            try validate(image, initial: initial)
            for value in borrowed { try value.original.validate(for: value.request, at: clock.now()) }
            let resources = borrowed.map { $0.original.resource }
            let metadata = try JournalRecoveryMetadata(operationResources: .replace(resources))
            let receipt = try await journal(command, .developerTools, metadata)
            try requireReceipt(receipt, operation: operation, scope: context.scope, generations: context.generations)
            await release(borrowed.map(\.original))
            guard case .admitted(let snapshot) = receipt.outcome, snapshot == initial else {
                return Admission(receipt: receipt, binding: nil)
            }
            do {
                try validate(image, initial: initial)
                try await revalidateTarget(target)
                try validate(image, initial: initial)
            } catch {
                // The write is durable even if the submitting borrower lost its
                // current authority while M17 was committing it.
                return Admission(receipt: receipt, binding: nil)
            }
            return Admission(receipt: receipt, binding: Binding(initial: initial, target: target, resources: resources))
        } catch {
            await release(borrowed.map(\.original))
            throw error
        }
    }

    /// The commit keeps the original operation mapping and optionally pins its
    /// inputs for one exact outbox consumer in the same journal CAS.
    public func transition(
        _ binding: Binding, before: OperationSnapshot, event: OperationEvent, committed: OperationSnapshot,
        retainingFor consumer: CommittedEventConsumerID? = nil
    ) async throws -> JournalReceipt {
        let context = binding.target.capabilityRequest.context
        guard before.plan == binding.plan, before.attemptID == binding.operation.attemptID else {
            throw failure(.staleGeneration, operation: binding.operation, scope: context.scope)
        }
        let command: JournalCommand
        if committed.state.isTerminal {
            let envelope = try CommittedOperationEvent(before: before, event: event, committedSnapshot: committed)
            command = .commitOutcome(event: envelope, installedState: nil)
        } else {
            command = .transition(before: before, event: event, committedSnapshot: committed)
        }
        try command.validate(owner: .developerTools, at: clock.now())
        let eventResources: JournalEventResourceUpdate
        if let consumer {
            eventResources = .holds(try binding.resources.map {
                try RecoveryOutboxHold(
                    resource: $0, owner: .developerTools,
                    operation: OperationIdentity(operationID: before.operationID, attemptID: before.attemptID),
                    scope: context.scope, generations: context.generations, eventRevision: committed.revision,
                    consumer: consumer, delivery: .awaitingAcknowledgement
                )
            })
        } else {
            eventResources = .resourceFree
        }
        let metadata = try JournalRecoveryMetadata(operationResources: .unchanged, eventResources: eventResources)
        // Recording a late durable outcome must remain possible after the live
        // device or lease changes. M17 validates the original attempt and CAS.
        let receipt = try await journal(command, .developerTools, metadata)
        try requireReceipt(receipt, operation: binding.operation, scope: context.scope, generations: context.generations)
        return receipt
    }

    public func resolve(
        _ hold: RecoveryJournalHold, in view: ResourceRecoveryView, attemptID: UUID,
        originalOwner: any ResourceOwnerRecoveryPort, recovery: any PersistenceResourceRecoveryPort
    ) async throws -> RecoveryHoldResolutionReceipt {
        let scope = hold.scope
        try check(view, operation: hold.operation, scope: scope)
        guard hold.owner == .developerTools, hold.reason == .resourceBinding, hold.state.isTerminal,
              hold.resource.key.partition.family == .artifactFiles,
              originalOwner.owner == .artifacts else {
            throw failure(.userRejected, operation: hold.operation, scope: scope)
        }
        let metadata = try JournalRecoveryMetadata(operationResources: .unchanged)
        let receipt = try await journal(
            .read(hold.operation.operationID, scope: scope, generations: hold.generations, after: .init(rawValue: 0)),
            .developerTools, metadata
        )
        try check(view, operation: hold.operation, scope: scope)
        try requireReceipt(receipt, operation: hold.operation, scope: scope, generations: hold.generations)
        guard case .snapshot(let snapshot) = receipt.outcome,
              snapshot.attemptID == hold.operation.attemptID, snapshot.revision == hold.committedRevision,
              snapshot.state == hold.state, !snapshot.hasUnresolvedEffects,
              snapshot.effectCertainty != .unknown, snapshot.effectCertainty != .partial else {
            throw failure(.staleGeneration, operation: hold.operation, scope: scope)
        }
        let request = try RecoveryHoldResolutionRequest(
            owner: .artifacts, resource: hold.resource, subject: .operation(hold.operation),
            expectedStoreRevision: view.revision, resolutionAttemptID: attemptID
        )
        let approval = try await originalOwner.authorizeHoldResolution(request)
        try check(view, operation: hold.operation, scope: scope)
        guard approval.request == request else {
            throw failure(.staleGeneration, operation: hold.operation, scope: scope)
        }
        return try await recovery.resolveHold(approval)
    }

    private func validate(_ image: DeveloperImagePlan, initial: OperationSnapshot) throws {
        if initial.plan.deadline.isExpired(at: clock.now()) {
            throw failure(.deadlineExceeded, operation: image.acquisition.operation, scope: initial.scope)
        }
        try image.validate(currentScope: initial.scope, currentGenerations: initial.generations, at: clock.now())
    }

    private func canHold(_ file: ProtectedFileReference, in context: DeviceRequestContext) -> Bool {
        let storage = file.scope
        let job = context.scope
        let stored = file.generations
        let live = context.generations
        return storage.installationID == job.installationID
            && (storage.accountID == nil || (storage.accountID == job.accountID
                && stored.account == live.account && stored.session == live.session))
            && (storage.teamID == nil || (storage.teamID == job.teamID && stored.team == live.team))
            && (storage.deviceID == nil || (storage.deviceID == job.deviceID
                && stored.device == live.device && stored.pairing == live.pairing))
            && (storage.appID == nil || storage.appID == job.appID)
            && (storage.sourceID == nil || storage.sourceID == job.sourceID)
    }

    private func release(_ borrowed: [OriginalPayloadLease]) async {
        for original in borrowed.reversed() { await originals.releaseOriginal(original) }
    }

    private func check(_ view: ResourceRecoveryView, operation: OperationIdentity, scope: Scope) throws {
        if Task.isCancelled { throw failure(.cancelled, operation: operation, scope: scope) }
        if view.deadline.isExpired(at: clock.now()) { throw failure(.deadlineExceeded, operation: operation, scope: scope) }
    }

    private func requireReceipt(
        _ receipt: JournalReceipt, operation: OperationIdentity, scope: Scope, generations: ContextGenerations
    ) throws {
        guard receipt.owner == .developerTools, receipt.operationID == operation.operationID,
              receipt.revision.scope == scope, receipt.revision.generations == generations else {
            throw failure(.integrityFailure, operation: operation, scope: scope)
        }
    }

    private func failure(_ code: FailureCode, operation: OperationIdentity, scope: Scope) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence, code: code, phase: .committing, retry: .never,
                effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none
            ),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope
        )
    }
}
