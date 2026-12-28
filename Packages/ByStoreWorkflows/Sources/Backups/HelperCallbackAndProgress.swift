@_spi(PrivateStore) import ByStoreDomain
import Foundation

/// Scoped observation and cancellation of one M12 parent. Callback intake
/// acknowledges evidence, while only the existing M17 journal publishes progress.
@_spi(PrivateStore)
public struct HelperCallbackAndProgress: Sendable {
    public struct RecoveryReadback: Sendable {
        public let helper: HelperReceipt?
        public let manifest: BackupManifest?
        public let installed: AppInstalledStateSnapshot?

        public init(helper: HelperReceipt?, manifest: BackupManifest?, installed: AppInstalledStateSnapshot?) {
            self.helper = helper
            self.manifest = manifest
            self.installed = installed
        }
    }

    public struct RecoveryReport: Sendable {
        public let proposal: RecoveryPlan
        public let readback: RecoveryReadback
    }

    public let callback: BackupResultCallback
    private var plan: BackupPlan { callback.plan }
    private let clock: any MonotonicClock
    private let validateOwner: @Sendable (BackupPlan, MonotonicDeadline) async throws -> Void
    private let journal: @Sendable (JournalCommand, MonotonicDeadline) async throws -> JournalReceipt
    private let replay: @Sendable (BackupPlan, EventSequence, MonotonicDeadline) async throws -> [CommittedOperationEvent]
    private let signalCancellation: @Sendable (OperationIdentity) async -> Void
    private let drain: @Sendable (OperationIdentity, MonotonicDeadline) async throws -> Void
    private let readRecovery: @Sendable (BackupPlan, MonotonicDeadline) async throws -> RecoveryReadback

    public init(
        callback: BackupResultCallback, clock: any MonotonicClock,
        validateOwner: @escaping @Sendable (BackupPlan, MonotonicDeadline) async throws -> Void,
        journal: @escaping @Sendable (JournalCommand, MonotonicDeadline) async throws -> JournalReceipt,
        replay: @escaping @Sendable (BackupPlan, EventSequence, MonotonicDeadline) async throws -> [CommittedOperationEvent],
        signalCancellation: @escaping @Sendable (OperationIdentity) async -> Void,
        drain: @escaping @Sendable (OperationIdentity, MonotonicDeadline) async throws -> Void,
        readRecovery: @escaping @Sendable (BackupPlan, MonotonicDeadline) async throws -> RecoveryReadback
    ) {
        self.callback = callback
        self.clock = clock
        self.validateOwner = validateOwner
        self.journal = journal
        self.replay = replay
        self.signalCancellation = signalCancellation
        self.drain = drain
        self.readRecovery = readRecovery
    }

    /// Foreground or Darwin wakes may ask for this bounded read. A wake has no
    /// bearing on committed state. Observation can outlive the dispatch deadline.
    public func snapshot(until deadline: MonotonicDeadline) async throws -> OperationSnapshot {
        try await checkOwner(deadline)
        let receipt = try await perform(.read(plan.operation.operationID, scope: plan.scope,
                                              generations: plan.generations, after: .init(rawValue: 0)), deadline)
        try await checkOwner(deadline)
        guard case .snapshot(let current) = receipt.outcome else { throw failure(.integrityFailure) }
        guard current.operationID == plan.operation.operationID, current.attemptID == plan.operation.attemptID,
              current.plan.requestID == plan.operation.requestID, current.plan.parentOperationID == plan.operation.parentOperationID,
              current.plan.kind == plan.operationKind, current.plan.version == plan.planVersion,
              current.scope == plan.scope, current.generations == plan.generations,
              current.plan.context.configurationRevision == plan.selection.configurationRevision,
              current.plan.deadline == plan.deadline else {
            throw failure(.staleGeneration)
        }
        return current
    }

    /// The app's validated URL adapter calls the same one-use intake. Cancellation
    /// and timeout at this boundary never fabricate a terminal callback outcome.
    public func accept(_ response: HelperResponse, revalidateIngress: @Sendable () throws -> Void) async throws -> HelperReceipt {
        let before = try await snapshot(until: plan.deadline)
        guard before.state == .running || before.state == .cancelling else { throw failure(.staleGeneration) }
        return try await callback.accept(response, revalidateIngress: revalidateIngress)
    }

    /// Read one existing outbox page after a committed cursor. A cancelled
    /// observer leaves the journal, parent lock and device work alone.
    public func progress(after cursor: EventSequence, until deadline: MonotonicDeadline) async throws -> [CommittedOperationEvent] {
        let before = try await snapshot(until: deadline)
        guard cursor.rawValue <= before.revision.rawValue else { throw failure(.staleGeneration) }
        let page: [CommittedOperationEvent]
        do { page = try await replay(plan, cursor, deadline) }
        catch { throw normalized(error) }
        let latest = try await snapshot(until: deadline)
        var previous = cursor
        for record in page {
            guard record.owner == .backups, record.operationID == plan.operation.operationID,
                  record.attemptID == plan.operation.attemptID, record.validatedAttemptID == plan.operation.attemptID,
                  record.generations == plan.generations, record.event.expectedRevision == previous,
                  record.committedRevision == (try? previous.successor()),
                  record.committedRevision.rawValue <= latest.revision.rawValue else {
                throw failure(.integrityFailure)
            }
            previous = record.committedRevision
        }
        return page
    }

    /// Persist the exact cancellation intent before asking the current worker to
    /// stop. A signal to an already cancelling attempt is idempotent.
    public func cancel(until deadline: MonotonicDeadline) async throws -> CancelDisposition {
        let before = try await snapshot(until: deadline)
        switch before.state {
        case .created:
            _ = try await commit(before, to: .cancelled, evidence: .cancelledBeforeStart, until: deadline)
        case .queued, .waitingPrerequisites:
            _ = try await commit(before, to: .cancelled, evidence: .cancellationRequested, until: deadline)
        case .interrupted:
            _ = try await commit(before, to: .cancelled, evidence: .cancelledWithoutExternalEffects, until: deadline)
        case .running:
            _ = try await commit(before, to: .cancelling, evidence: .cancellationRequested, until: deadline)
            await signalCancellation(plan.operation)
            return .awaitingUninterruptibleCall
        case .cancelling:
            await signalCancellation(plan.operation)
            return .awaitingUninterruptibleCall
        case .cancelled, .failed, .succeeded:
            return .alreadyTerminal
        case .recoveryRequired:
            throw failure(.unknownOutcome)
        }
        return .accepted
    }

    /// M17 retains the parent lock while the attempt drains and while any effect
    /// is unresolved. A drained worker does not prove the device effect settled.
    public func finishCancellation(until deadline: MonotonicDeadline) async throws -> OperationSnapshot {
        let before = try await snapshot(until: deadline)
        guard before.cancellationRequested else { throw failure(.staleGeneration) }
        guard before.state == .cancelling else { return before }
        do { try await drain(plan.operation, deadline) }
        catch { throw normalized(error) }
        let current = try await snapshot(until: deadline)
        guard current.state == .cancelling else { return current }
        if current.hasUnresolvedEffects {
            return try await commit(current, to: .recoveryRequired, evidence: .uncertainOutcome(.effectOutcomeUnknown), until: deadline)
        }
        if current.effectCertainty == .partial || current.effectCertainty == .unknown {
            let reason: OperationRecoveryReason = current.effectCertainty == .partial ? .partialEffect : .effectOutcomeUnknown
            return try await commit(current, to: .recoveryRequired, evidence: .uncertainOutcome(reason), until: deadline)
        }
        return try await commit(current, to: .cancelled, evidence: .callsDrained, until: deadline)
    }

    /// Recover original evidence after interruption. The report preserves the
    /// unresolved subjects and does not authorize or replay a transfer.
    public func reconcile(until deadline: MonotonicDeadline) async throws -> RecoveryReport {
        let before = try await snapshot(until: deadline)
        guard [.interrupted, .recoveryRequired, .waitingPrerequisites].contains(before.state) else {
            throw failure(.invalidInput)
        }
        let facts: RecoveryReadback
        do { facts = try await readRecovery(plan, deadline) }
        catch { throw normalized(error) }
        let current = try await snapshot(until: deadline)
        guard current == before else { throw failure(.staleGeneration) }
        try validate(facts)
        let pending = current.effects.filter(\.isUnresolved)
        let action: RecoveryPlanAction = current.state == .recoveryRequired && !pending.isEmpty ? .reconcileEffects : .requireUserAction
        let proposal = try RecoveryPlan(id: UUID(), snapshot: current, currentScope: plan.scope,
            currentGenerations: plan.generations, action: action, effectIDs: Set(pending.map(\.intent.effectID)),
            observations: pending.compactMap(\.observation), receipts: pending.compactMap(\.receipt),
            expiresAt: deadline, issuedAt: clock.now())
        let written = try await perform(.saveRecoveryProposal(proposal), deadline)
        try await checkOwner(deadline)
        guard case .recoveryStored(proposal) = written.outcome else { throw failure(.integrityFailure) }
        return RecoveryReport(proposal: proposal, readback: facts)
    }

    private func validate(_ facts: RecoveryReadback) throws {
        if let receipt = facts.helper {
            let response = HelperResponse(callbackID: receipt.callbackID, operation: receipt.operation,
                helperNonce: receipt.helperNonce, backupID: receipt.backupID, scope: receipt.scope,
                generations: receipt.generations, manifestReceipt: receipt.manifestReceipt)
            guard try plan.accept(response, at: receipt.acceptedAt) == receipt else { throw failure(.integrityFailure) }
        }
        if let manifest = facts.manifest, manifest != plan.request.sourceManifest {
            guard let receipt = facts.helper, manifest.id == receipt.backupID, manifest.manifestReceipt == receipt.manifestReceipt,
                  manifest.scope == plan.scope, manifest.generations == plan.generations, manifest.operation == plan.operation,
                  manifest.installedKey == plan.target.key, manifest.installedApplicationID == plan.target.installedApplicationID,
                  manifest.installedRevision == plan.target.revision, manifest.originalBundleID == plan.target.originalMainBundleID,
                  manifest.originalPayload == plan.originalPayload, manifest.helper == plan.helper,
                  manifest.transferRootID == plan.expectedTransferRootID, manifest.helperNonce == plan.helperNonce else {
                throw failure(.integrityFailure)
            }
        }
        if let installed = facts.installed {
            guard installed.operationID == plan.operation.operationID, installed.scope == plan.scope,
                  installed.generations == plan.generations, installed.key == plan.target.key,
                  installed.evidence.level == .independentlyObserved || installed.evidence.level == .cryptographicallyVerified,
                  installed.currentRecord.map({
                      $0.installedApplicationID == plan.target.installedApplicationID
                          && $0.originalMainBundleID == plan.target.originalMainBundleID
                          && $0.revision >= plan.target.revision
                  }) ?? true else { throw failure(.staleGeneration) }
        }
    }

    private func commit(
        _ before: OperationSnapshot, to state: OperationState, evidence: OperationTransitionEvidence,
        until deadline: MonotonicDeadline
    ) async throws -> OperationSnapshot {
        try check(deadline)
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                                   expectedRevision: before.revision, payload: .transition(to: state, evidence: evidence))
        let updated = try OperationReducer().reduce(before, event)
        let expected = try CommittedOperationEvent(before: before, event: event, committedSnapshot: updated)
        let command = updated.state.isTerminal ? JournalCommand.commitOutcome(event: expected, installedState: nil)
            : .transition(before: before, event: event, committedSnapshot: updated)
        let receipt = try await perform(command, deadline)
        switch receipt.outcome {
        case .transitioned(expected) where !updated.state.isTerminal,
             .outcomeCommitted(expected, installedState: nil) where updated.state.isTerminal:
            break
        default:
            throw failure(.unknownOutcome)
        }
        do { try await checkOwner(deadline) }
        catch { throw failure(.unknownOutcome) }
        return updated
    }

    private func perform(_ command: JournalCommand, _ deadline: MonotonicDeadline) async throws -> JournalReceipt {
        try check(deadline)
        let receipt: JournalReceipt
        do { receipt = try await journal(command, deadline) }
        catch {
            if case .read = command { throw normalized(error) }
            throw normalized(error, fallback: .unknownOutcome)
        }
        guard receipt.operationID == plan.operation.operationID, receipt.owner == .backups,
              receipt.revision.scope == plan.scope, receipt.revision.generations == plan.generations else {
            if case .read = command { throw failure(.staleGeneration) }
            throw failure(.unknownOutcome)
        }
        if case .unknown(let error) = receipt.outcome {
            throw normalized(error, fallback: .unknownOutcome)
        }
        return receipt
    }

    private func checkOwner(_ deadline: MonotonicDeadline) async throws {
        try check(deadline)
        do { try await validateOwner(plan, deadline) }
        catch { throw normalized(error) }
        try check(deadline)
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
    }

    private func normalized(_ error: Error, fallback: FailureCode = .unavailable) -> Failure {
        if error is CancellationError, fallback != .unknownOutcome { return failure(.cancelled) }
        guard let typed = error as? Failure,
              typed.operationID.map({ $0 == plan.operation.operationID }) ?? true,
              typed.attemptID.map({ $0 == plan.operation.attemptID }) ?? true,
              typed.scope.map({ $0 == plan.scope }) ?? true else { return failure(fallback) }
        return Failure(classification: typed.classification, operationID: plan.operation.operationID,
                       attemptID: plan.operation.attemptID, scope: plan.scope, backendCode: typed.backendCode)
    }

    private func failure(_ code: FailureCode) -> Failure {
        let unknown = code == .unknownOutcome
        let cancelled = code == .cancelled
        let domain: FailureDomain = cancelled || code == .deadlineExceeded ? .cancellation : .application
        return Failure(classification: .init(domain: domain, code: code, phase: .observing,
            retry: unknown ? .afterReconciliation : .never,
            effectCertainty: unknown ? .unknown : cancelled ? .cancelled : .unavailable,
            recoveryAction: unknown ? .reconcileEffect : .none),
            operationID: plan.operation.operationID, attemptID: plan.operation.attemptID, scope: plan.scope)
    }
}
