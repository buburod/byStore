import ByStoreDomain
import Combine
import Foundation

enum BackupPresentationOutcome: Equatable, Sendable {
    case awaitingOwner, running, helperForeground, interrupted, incomplete, recoveryRequired, failed, cancelled
    case confirmed(BackupOperationKind)

    var blocksNewOperation: Bool {
        switch self {
        case .confirmed, .cancelled: false
        default: true
        }
    }

    var message: String {
        switch self {
        case .awaitingOwner: "Waiting for the backup owner to confirm the operation."
        case .running: "The backup owner is working."
        case .helperForeground: "Respond to the helper prompt in the foreground. Check the original operation when you return."
        case .interrupted: "The transfer was interrupted. Check the original operation before continuing."
        case .incomplete: "The backup is incomplete. Keep the last verified backup and review recovery."
        case .recoveryRequired: "The outcome needs verification. Review recovery before starting another operation."
        case .failed: "The owner reported a failure. Review the original app and retained backup."
        case .cancelled: "The owner confirmed cancellation."
        case .confirmed(.manual): "Backup and original app confirmed."
        case .confirmed(.deactivate): "Complete backup and deactivation confirmed."
        case .confirmed(.activate): "Restore and activation confirmed."
        case .confirmed(.restore): "Restore and original app confirmed."
        }
    }
}

enum AccountTransferPresentation: Equatable, Sendable {
    case idle, review, awaitingOwner, staged, recoveryRequired
}

@MainActor
final class BackupManagementModel: ObservableObject {
    @Published private(set) var target: BackupManagementTarget?
    @Published private(set) var generations: BackupGenerations?
    @Published private(set) var hasCurrentGenerations = false
    @Published private(set) var review: BackupPlan?
    @Published private(set) var reviewGeneration: BackupGeneration?
    @Published private(set) var outcome: BackupPresentationOutcome?
    @Published private(set) var reportedManifest: BackupManifest?
    @Published private(set) var originalAppRecovery: RecoveryPlanAction?
    @Published private(set) var accountTransfer: AccountTransferPresentation = .idle
    @Published private(set) var issue: InstalledPresentationIssue?
    @Published private(set) var isBusy = false

    private let access: BackupManagementAccess
    private let decide: BackupManagementDecision
    private let originalTarget: BackupManagementTarget?
    private let transferScope: AccountTeamScope?
    private var work: Task<Void, Never>?
    private var handingOff = false
    private var decisionValidity: IdentityDecisionValidity?
    private var scene: (@MainActor @Sendable () -> IdentityDecisionScene?)?
    private var lifetime = UUID()
    private(set) var submittedPlan: BackupPlan?
    private var handle: OperationHandle?
    private var observed: OperationSnapshot?
    private var transferInput: ProtectedTransferInput?
    private(set) var transferRecovery: BackupTransferRecoveryContext?

    init(access: BackupManagementAccess, decide: @escaping BackupManagementDecision,
         resuming: BackupPlan? = nil, resumingTransfer: BackupTransferRecoveryContext? = nil) {
        self.access = access
        self.decide = decide
        let target = access.currentTarget()
        originalTarget = target
        let transferScope = access.currentTransferScope()
        self.transferScope = transferScope?.scope.appID == nil && transferScope?.scope.sourceID == nil
            && transferScope?.scope.deviceID == nil
            && (target == nil || transferScope?.installationID == target?.record.scope.installationID) ? transferScope : nil
        // A composed owner can supply its original admitted plan after a restart. Read it only.
        if let resuming, target?.isSameSlot(as: resuming.target) == true {
            submittedPlan = resuming
            outcome = .awaitingOwner
        }
        if let resumingTransfer, resumingTransfer.scope.scope == self.transferScope?.scope {
            transferRecovery = resumingTransfer
            accountTransfer = .recoveryRequired
        }
    }

    var hasAccountTransfer: Bool { transferScope != nil && access.chooseTransferInput != nil }
    var visibleTarget: BackupManagementTarget? { boundTarget() == nil ? nil : target }
    var canInspectTransfer: Bool {
        accountTransfer == .recoveryRequired && transferRecovery != nil && access.readTransferCandidate != nil && !isBusy
    }
    var canInspectOperation: Bool { submittedPlan != nil && !isBusy }
    var canReviewRecovery: Bool {
        guard canInspectOperation, let outcome else { return false }
        return [.interrupted, .incomplete, .recoveryRequired, .failed].contains(outcome)
    }

    @discardableResult
    func appear(scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) -> Task<Void, Never>? {
        self.scene = scene
        if submittedPlan != nil, outcome?.blocksNewOperation == true { return inspectOperation() }
        return refresh()
    }

    func disappear() {
        lifetime = UUID()
        scene = nil
        hasCurrentGenerations = false
        closeReview()
        if accountTransfer == .review { closeTransferReview() }
        decisionValidity?.invalidate()
        // The lifetime fence detaches presentation after handoff while the owner records its outcome.
        if !handingOff { work?.cancel() }
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard let current = boundTarget() else {
            hasCurrentGenerations = false
            return nil
        }
        return start { fence in
            self.closeReview()
            self.hasCurrentGenerations = false
            let generations = try await self.readGenerations(current, fence: fence)
            self.target = current
            self.generations = generations
            self.hasCurrentGenerations = true
        }
    }

    func canPrepare(_ kind: BackupOperationKind, generation: BackupGeneration? = nil) -> Bool {
        guard !isBusy, hasCurrentGenerations, let target, boundTarget() == target, target.record.evidence.isInstalledReadback,
              outcome?.blocksNewOperation != true, accountTransfer != .recoveryRequired,
              !target.selection.deadline.isExpired(at: access.clock.now()) else { return false }
        switch kind {
        case .manual: return generation == nil && target.record.activity == .active
        case .deactivate:
            return generation == nil && target.record.activity == .active && generations?.current?.completeness != .incomplete
        case .restore, .activate:
            guard let generation, generations?[generation]?.completeness == .complete else { return false }
            return kind == .activate ? target.record.activity == .inactive : target.record.activity == .active
        }
    }

    @discardableResult
    func prepare(_ kind: BackupOperationKind, generation: BackupGeneration? = nil) -> Task<Void, Never>? {
        guard canPrepare(kind, generation: generation), let target, let generations else { return nil }
        return start { fence in
            self.closeReview()
            let request = try target.request(kind, from: generation.flatMap { generations[$0] })
            try request.validate(selection: target.selection, at: self.access.clock.now())
            let plan = try await self.access.owner.plan(request, context: target.selection)
            try self.requireTarget(target, fence: fence)
            try self.validate(plan, request: request, target: target, catalog: generations)
            self.review = plan
            self.reviewGeneration = generation
        }
    }

    func closeReview() {
        review = nil
        reviewGeneration = nil
        decisionValidity?.invalidate()
    }

    @discardableResult
    func submit(_ plan: BackupPlan) -> Task<Void, Never>? {
        guard review == plan, let target, let generations, let requestID = plan.operation.requestID,
              canPrepare(plan.request.kind, generation: reviewGeneration) else { return nil }
        let generation = reviewGeneration
        return start { fence in
            try self.requireTarget(target, fence: fence)
            try self.validate(plan, request: plan.request, target: target, catalog: generations)
            try await self.approve(operation: plan.operation, generations: plan.generations, deadline: plan.deadline,
                                   disclosure: .appData(plan.request.kind, generation), fence: fence)
            guard self.review == plan else { throw InstalledPresentationIssue.stale }
            let latest = try await self.readGenerations(target, fence: fence)
            guard self.review == plan, latest == generations else { throw InstalledPresentationIssue.stale }
            try self.validate(plan, request: plan.request, target: target, catalog: latest)
            self.closeReview()
            self.submittedPlan = plan
            self.handle = nil
            self.observed = nil
            self.reportedManifest = nil
            self.originalAppRecovery = nil
            self.outcome = .awaitingOwner
            do {
                self.handingOff = true
                defer { self.handingOff = false }
                let handle = try await self.access.owner.submit(plan, idempotencyKey: requestID)
                self.handingOff = false
                guard handle.operationID == plan.operation.operationID else { throw InstalledPresentationIssue.unknown }
                self.handle = handle
                try self.requireAttempt(plan, fence: fence)
                try await self.readOutcome(plan, fence: fence)
            } catch {
                // This boundary cannot tell whether a failed handoff reached the owner.
                self.outcome = .recoveryRequired
                throw error
            }
        }
    }

    @discardableResult
    func inspectOperation() -> Task<Void, Never>? {
        guard let plan = submittedPlan else { return nil }
        return start { fence in try await self.readOutcome(plan, fence: fence) }
    }

    @discardableResult
    func reviewOriginalAppRecovery() -> Task<Void, Never>? {
        guard canReviewRecovery, let plan = submittedPlan else { return nil }
        return start { fence in
            self.originalAppRecovery = nil
            let snapshot = try await self.readSnapshot(plan, fence: fence)
            let recovery = try await self.access.owner.reconcile(plan.operation.operationID)
            let fresh = try await self.readSnapshot(plan, fence: fence)
            guard fresh == snapshot, self.matches(recovery, snapshot: snapshot) else {
                throw InstalledPresentationIssue.stale
            }
            if snapshot.hasUnresolvedEffects || snapshot.effectCertainty == .partial || snapshot.effectCertainty == .unknown {
                guard recovery.action == .reconcileEffects || recovery.action == .requireUserAction else {
                    throw InstalledPresentationIssue.stale
                }
            }
            guard !recovery.expiresAt.isExpired(at: self.access.clock.now()) else {
                throw InstalledPresentationIssue.expired
            }
            self.originalAppRecovery = recovery.action
        }
    }

    @discardableResult
    func chooseAccountTransfer() -> Task<Void, Never>? {
        guard accountTransfer == .idle, outcome?.blocksNewOperation != true,
              let transferScope, let pick = access.chooseTransferInput else { return nil }
        return start { fence in
            try self.requireTransferScope(transferScope, fence: fence)
            let input = try await pick(transferScope)
            try self.requireTransferScope(transferScope, fence: fence)
            guard let input else { return }
            try input.validate(operation: input.operation, scope: transferScope.scope,
                               generations: transferScope.generations, at: self.access.clock.now())
            self.transferInput = input
            self.accountTransfer = .review
        }
    }

    func closeTransferReview() {
        guard accountTransfer == .review else { return }
        decisionValidity?.invalidate()
        transferInput = nil
        accountTransfer = .idle
    }

    @discardableResult
    func stageAccountTransfer() -> Task<Void, Never>? {
        guard accountTransfer == .review, outcome?.blocksNewOperation != true,
              let input = transferInput, let transferScope else { return nil }
        return start { fence in
            try self.requireTransferScope(transferScope, fence: fence)
            try await self.approve(operation: input.operation, generations: transferScope.generations,
                                   deadline: input.deadline, disclosure: .accountTransfer, fence: fence)
            try self.requireTransferScope(transferScope, fence: fence)
            guard self.transferInput == input else { throw InstalledPresentationIssue.stale }
            try input.validate(operation: input.operation, scope: transferScope.scope,
                               generations: transferScope.generations, at: self.access.clock.now())
            self.transferInput = nil
            let recovery = BackupTransferRecoveryContext(operation: input.operation, scope: transferScope)
            self.transferRecovery = recovery
            self.accountTransfer = .awaitingOwner
            do {
                self.handingOff = true
                defer { self.handingOff = false }
                let candidate = try await self.access.owner.importAccount(input)
                try self.validate(candidate, recovery: recovery, fence: fence)
                self.accountTransfer = .staged
            } catch {
                self.accountTransfer = .recoveryRequired
                throw error
            }
        }
    }

    @discardableResult
    func inspectAccountTransfer() -> Task<Void, Never>? {
        guard canInspectTransfer, let recovery = transferRecovery, let read = access.readTransferCandidate else { return nil }
        return start { fence in
            try self.requireTransferScope(recovery.scope, fence: fence)
            let result = try await read(recovery)
            try self.requireTransferScope(recovery.scope, fence: fence)
            guard let candidate = result else { throw InstalledPresentationIssue.unknown }
            try self.validate(candidate, recovery: recovery, fence: fence)
            self.accountTransfer = .staged
        }
    }

    private struct Fence {
        let lifetime: UUID
        let scene: IdentityDecisionScene
    }

    private func start(_ action: @escaping @MainActor (Fence) async throws -> Void) -> Task<Void, Never>? {
        guard work == nil, let scene = scene?() else { return nil }
        let fence = Fence(lifetime: lifetime, scene: scene)
        issue = nil
        isBusy = true
        let task = Task { @MainActor in
            defer {
                decisionValidity?.invalidate()
                decisionValidity = nil
                isBusy = false
                work = nil
            }
            do {
                try requireVisible(fence)
                try await action(fence)
            } catch {
                if lifetime == fence.lifetime, self.scene?() == fence.scene {
                    issue = InstalledPresentationIssue(error)
                }
            }
        }
        work = task
        return task
    }

    private func requireVisible(_ fence: Fence) throws {
        try Task.checkCancellation()
        guard lifetime == fence.lifetime, scene?() == fence.scene else { throw InstalledPresentationIssue.stale }
    }

    private func boundTarget() -> BackupManagementTarget? {
        guard let initial = originalTarget, let current = access.currentTarget(),
              current.isSameSlot(as: initial.record) else { return nil }
        return current
    }

    private func requireTarget(_ target: BackupManagementTarget, fence: Fence) throws {
        try requireVisible(fence)
        guard boundTarget() == target else { throw InstalledPresentationIssue.stale }
    }

    private func requireAttempt(_ plan: BackupPlan, fence: Fence) throws {
        try requireVisible(fence)
        guard submittedPlan == plan, boundTarget()?.matches(plan) == true else { throw InstalledPresentationIssue.stale }
    }

    private func requireTransferScope(_ scope: AccountTeamScope, fence: Fence) throws {
        try requireVisible(fence)
        guard access.currentTransferScope() == scope else { throw InstalledPresentationIssue.stale }
    }

    private func validate(_ candidate: AccountTransferCandidate, recovery: BackupTransferRecoveryContext,
                          fence: Fence) throws {
        try requireTransferScope(recovery.scope, fence: fence)
        try candidate.validate(at: access.clock.now())
        guard candidate.operation == recovery.operation, candidate.scope == recovery.scope else {
            throw InstalledPresentationIssue.stale
        }
    }

    private func readGenerations(_ target: BackupManagementTarget, fence: Fence) async throws -> BackupGenerations {
        try requireTarget(target, fence: fence)
        let ids = try await access.generationIDs(target.record)
        try requireTarget(target, fence: fence)
        let current = try await inspectManifest(ids.current, target: target, fence: fence)
        let previous = try await inspectManifest(ids.previous, target: target, fence: fence)
        return try BackupGenerations(ids: ids, current: current, previous: previous)
    }

    private func inspectManifest(_ id: BackupID?, target: BackupManagementTarget, fence: Fence) async throws -> BackupManifest? {
        try requireTarget(target, fence: fence)
        guard let id else { return nil }
        let manifest = try await access.owner.inspect(id)
        try requireTarget(target, fence: fence)
        guard manifest.id == id, target.contains(manifest) else { throw InstalledPresentationIssue.stale }
        return manifest
    }

    private func validate(_ plan: BackupPlan, request: BackupRequest, target: BackupManagementTarget,
                          catalog: BackupGenerations) throws {
        let lastGood = [catalog.current, catalog.previous].compactMap { $0 }.first { $0.id == catalog.lastGood }
        guard plan.request == request, plan.selection == target.selection, plan.lastGoodBackup == lastGood,
              plan.operation.requestID != nil,
              plan.selection.interactionPolicy == .foreground else { throw InstalledPresentationIssue.stale }
        try plan.validate(currentScope: target.record.scope, currentSelections: target.selection.selectedApplications,
                          currentConfigurationRevision: target.selection.configurationRevision,
                          currentGenerations: target.selection.generations,
                          currentInstalledRevisions: [target.record.installedApplicationID: target.record.revision],
                          at: access.clock.now())
    }

    private func approve(operation: OperationIdentity, generations: ContextGenerations, deadline: MonotonicDeadline,
                         disclosure: BackupDecisionDisclosure, fence: Fence) async throws {
        try requireVisible(fence)
        guard !deadline.isExpired(at: access.clock.now()) else { throw InstalledPresentationIssue.expired }
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: operation.operationID,
                                          attemptID: operation.attemptID, generations: generations,
                                          deadline: deadline, choices: [.approve, .reject])
        let validity = IdentityDecisionValidity()
        decisionValidity = validity
        let answer = try await decide(request, disclosure, fence.scene, validity)
        try requireVisible(fence)
        guard validity.isCurrent else { throw InstalledPresentationIssue.stale }
        guard !deadline.isExpired(at: access.clock.now()) else { throw InstalledPresentationIssue.expired }
        let context = DecisionValidationContext(operationID: operation.operationID, attemptID: operation.attemptID,
                                                generations: generations)
        guard let choice = try? request.validate(answer, in: context, at: access.clock.now()) else {
            throw InstalledPresentationIssue.stale
        }
        guard choice == .approve else { throw InstalledPresentationIssue.declined }
    }

    private func readSnapshot(_ plan: BackupPlan, fence: Fence) async throws -> OperationSnapshot {
        try requireAttempt(plan, fence: fence)
        let snapshot = try await access.owner.snapshot(plan.operation.operationID)
        try requireAttempt(plan, fence: fence)
        guard snapshot.operationID == plan.operation.operationID, snapshot.attemptID == plan.operation.attemptID,
              snapshot.scope == plan.scope, snapshot.generations == plan.generations, snapshot.plan.kind == plan.operationKind,
              snapshot.plan.version == plan.planVersion, snapshot.plan.requestID == plan.operation.requestID,
              snapshot.plan.parentOperationID == plan.operation.parentOperationID, snapshot.plan.deadline == plan.deadline,
              snapshot.plan.context.configurationRevision == plan.selection.configurationRevision,
              snapshot.revision.rawValue >= (handle?.cursor.rawValue ?? 0),
              observed.map({ snapshot == $0 || (!$0.state.isTerminal && snapshot.revision.rawValue > $0.revision.rawValue) })
                  ?? true else {
            throw InstalledPresentationIssue.stale
        }
        if observed != snapshot { originalAppRecovery = nil }
        observed = snapshot
        return snapshot
    }

    private func readOutcome(_ plan: BackupPlan, fence: Fence) async throws {
        let snapshot = try await readSnapshot(plan, fence: fence)
        if snapshot.state == .succeeded {
            if outcome != .confirmed(plan.request.kind) { outcome = .recoveryRequired }
            // A correlated helper callback, a handle, or progress alone cannot satisfy this readback.
            guard snapshot.effectCertainty == .confirmed, !snapshot.hasUnresolvedEffects,
                  let receipt = snapshot.completion, receipt.operationID == snapshot.operationID,
                  receipt.attemptID == snapshot.attemptID, receipt.planVersion == plan.planVersion else {
                throw InstalledPresentationIssue.unknown
            }
            let result = try await access.readResult(plan.operation)
            try requireAttempt(plan, fence: fence)
            try validate(result, for: plan, snapshot: snapshot)
            guard result.disposition == .confirmed, let manifest = result.manifest else {
                throw InstalledPresentationIssue.unknown
            }
            let verified = try await access.owner.inspect(manifest.id)
            try requireAttempt(plan, fence: fence)
            guard verified == manifest, try await readSnapshot(plan, fence: fence) == snapshot,
                  let current = boundTarget(), current.record.evidence.isInstalledReadback else {
                throw InstalledPresentationIssue.stale
            }
            let expectedActivity: InstalledApplicationActivity = plan.request.kind == .deactivate ? .inactive : .active
            let changedActivity = expectedActivity != plan.target.activity
            guard current.record.activity == expectedActivity,
                  current.record.revision.rawValue >= plan.target.revision.rawValue,
                  !changedActivity || current.record.revision != plan.target.revision else {
                throw InstalledPresentationIssue.unknown
            }
            target = current
            reportedManifest = manifest
            outcome = .confirmed(plan.request.kind)
            hasCurrentGenerations = false
            return
        }
        switch snapshot.state {
        case .recoveryRequired:
            outcome = .recoveryRequired
            guard snapshot.effectCertainty == .partial || snapshot.effectCertainty == .unknown else { return }
            let result = try await access.readResult(plan.operation)
            try requireAttempt(plan, fence: fence)
            try validate(result, for: plan, snapshot: snapshot)
            guard try await readSnapshot(plan, fence: fence) == snapshot else { throw InstalledPresentationIssue.stale }
            reportedManifest = result.manifest
            if result.disposition == .incomplete { outcome = .incomplete }
        case .waitingPrerequisites:
            if case .foregroundInteraction(let request) = snapshot.waitingPrerequisite,
               request.operationID == snapshot.operationID, request.attemptID == snapshot.attemptID,
               request.generations == snapshot.generations, request.deadline.instant <= plan.deadline.instant,
               request.choices.contains(.continueOperation), !request.deadline.isExpired(at: access.clock.now()) {
                outcome = .helperForeground
            } else {
                outcome = .awaitingOwner
            }
        case .interrupted: outcome = .interrupted
        case .failed: outcome = .failed
        case .cancelled:
            outcome = snapshot.hasUnresolvedEffects || snapshot.effectCertainty == .partial
                || snapshot.effectCertainty == .unknown ? .recoveryRequired : .cancelled
        default: outcome = .running
        }
    }

    private func validate(_ result: BackupOperationResult, for plan: BackupPlan, snapshot: OperationSnapshot) throws {
        guard result.operation == plan.operation, result.kind == plan.request.kind, result.state == snapshot.state,
              result.effectCertainty == snapshot.effectCertainty, result.lastGoodBackup == plan.lastGoodBackup,
              result.preservedOriginalPayload == plan.originalPayload,
              result.recoveryPlan.map({ matches($0, snapshot: snapshot) }) ?? true else {
            throw InstalledPresentationIssue.stale
        }
        if let manifest = result.manifest {
            guard manifest.scope == plan.scope, manifest.generations == plan.generations,
                  manifest.installedApplicationID == plan.target.installedApplicationID,
                  manifest.installedKey == plan.target.key, manifest.installedRevision == plan.target.revision,
                  manifest.originalBundleID == plan.target.originalMainBundleID,
                  manifest.id.recordID == plan.reservedBackupRecordID, manifest.helper == plan.helper,
                  manifest.helperNonce == plan.helperNonce, manifest.transferRootID == plan.expectedTransferRootID,
                  manifest.expectedRoots == plan.request.roots else {
                throw InstalledPresentationIssue.stale
            }
        }
    }

    private func matches(_ recovery: RecoveryPlan, snapshot: OperationSnapshot) -> Bool {
        recovery.owner == .backups && recovery.operationID == snapshot.operationID
            && recovery.attemptID == snapshot.attemptID && recovery.scope == snapshot.scope
            && recovery.generations == snapshot.generations && recovery.planVersion == snapshot.plan.version
            && recovery.committedRevision == snapshot.revision && recovery.effectCertainty == snapshot.effectCertainty
            && recovery.effectIDs == Set(snapshot.effects.filter(\.isUnresolved).map(\.intent.effectID))
    }
}
