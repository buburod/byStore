import Foundation
import Combine
import ByStoreDomain

enum InstalledOperationStatus: Equatable {
    case verifyingSubmission, submitted
    case waiting, running, cancellationRequested, cancelled, failed
    case awaitingReadback, completed, completedAfterCancellation
    case partial, recoveryRequired

    var title: String {
        switch self {
        case .verifyingSubmission: "Verifying submission"
        case .submitted: "Submitted to the owner"
        case .waiting: "Waiting for prerequisites"
        case .running: "Operation in progress"
        case .cancellationRequested: "Cancellation requested"
        case .cancelled: "Cancelled"
        case .failed: "Operation failed"
        case .awaitingReadback: "Owner reported completion. Device readback is pending."
        case .completed: "Verified completion"
        case .completedAfterCancellation: "Owner verified completion after cancellation was requested"
        case .partial: "Partial outcome"
        case .recoveryRequired: "Outcome needs recovery"
        }
    }
}

struct InstalledOperationPresentation: Identifiable, CustomStringConvertible {
    var reference: InstalledOperationReference
    var names: [InstalledApplicationKey: CatalogText] = [:]
    var snapshot: OperationSnapshot?
    var result: AppOperationResult?
    var confirmed = false
    var observationIssue: InstalledPresentationIssue?
    var commandIssue: InstalledPresentationIssue?
    var cancellation: CancelDisposition?
    var cancellationAttempt: AttemptID?
    var recovery: RecoveryPlan?
    var recoveryAttemptedRevision: EventSequence?

    var id: OperationID { reference.id }
    var description: String { "InstalledOperationPresentation(<redacted>)" }

    var status: InstalledOperationStatus {
        guard let snapshot else { return reference.handle == nil ? .verifyingSubmission : .submitted }
        if snapshot.effectCertainty == .partial { return .partial }
        if snapshot.state == .recoveryRequired || snapshot.state == .interrupted
            || (snapshot.state.isTerminal && snapshot.hasUnresolvedEffects) { return .recoveryRequired }
        switch snapshot.state {
        case .succeeded:
            guard confirmed else { return .awaitingReadback }
            return snapshot.cancellationRequested || cancellationAttempt == snapshot.attemptID
                ? .completedAfterCancellation : .completed
        case .cancelled: return .cancelled
        case .failed: return .failed
        case .cancelling: return .cancellationRequested
        case .waitingPrerequisites: return .waiting
        case .created, .queued, .running:
            return cancellationAttempt == snapshot.attemptID ? .cancellationRequested : .running
        case .interrupted, .recoveryRequired: return .recoveryRequired
        }
    }

    var canCancel: Bool {
        guard let snapshot, cancellationAttempt != snapshot.attemptID else { return false }
        switch snapshot.state {
        case .created, .queued, .waitingPrerequisites, .running: return snapshot.executionMode == .normal
        default: return false
        }
    }

    var canReadRecovery: Bool {
        guard let snapshot else { return false }
        return recoveryAttemptedRevision != snapshot.revision
            && [.recoveryRequired, .interrupted, .waitingPrerequisites].contains(snapshot.state)
    }

    var hasClearlyEndedWithoutEffect: Bool {
        guard let snapshot, [.failed, .cancelled].contains(snapshot.state) else { return false }
        return snapshot.effects.allSatisfy { $0.status == .intended }
    }

    func blocks(_ slot: InstalledSlot) -> Bool {
        // Effects target the device slot even if the installed record has since been replaced.
        guard reference.plan.expectedInstalledApplications.contains(where: { $0.key == slot.id }) else { return false }
        if hasClearlyEndedWithoutEffect { return false }
        guard confirmed, let readback = result?.applications.first(where: { $0.key == slot.id }),
              slot.hasCurrentRecord, let current = slot.state.currentRecord,
              let observed = readback.currentRecord ?? readback.lastKnownGoodRecord else { return true }
        if current.installedApplicationID != observed.installedApplicationID {
            return slot.state.observedAt <= readback.observedAt
        }
        guard let new = readback.currentRecord else { return true }
        return current.revision < new.revision || slot.state.observedAt < readback.observedAt
            || (current.revision == new.revision && current != new)
    }

    func validates(_ candidate: AppOperationResult, against observed: OperationSnapshot) throws -> Bool {
        let admitted = reference.plan
        let actual = candidate.plan
        guard candidate.operation == observed, actual.operationPlan == admitted.operationPlan,
              actual.attemptID == observed.attemptID, actual.command == admitted.command,
              actual.selection == admitted.selection, actual.expectedInstalledApplications == admitted.expectedInstalledApplications,
              actual.inputArtifact == admitted.inputArtifact, actual.manifest == admitted.manifest,
              actual.acquisition?.releaseID == admitted.acquisition?.releaseID,
              actual.acquisition?.source == admitted.acquisition?.source,
              actual.acquisition?.expectedDigest == admitted.acquisition?.expectedDigest,
              actual.provisionPlan?.authorization.identity == admitted.provisionPlan?.authorization.identity,
              observed.attemptID != admitted.attemptID || actual == admitted,
              candidate.effectReceipts.allSatisfy({ receipt in observed.effects.contains { $0.receipt == receipt } }) else {
            throw InstalledPresentationIssue.stale
        }

        let expected = admitted.expectedInstalledApplications
        if !expected.isEmpty {
            let keys = Set(expected.map(\.key))
            guard candidate.applications.allSatisfy({ keys.contains($0.key) }) else { throw InstalledPresentationIssue.stale }
            if candidate.isConfirmedSuccess, Set(candidate.applications.map(\.key)) != keys { return false }

            for observation in candidate.applications {
                guard let baseline = expected.first(where: { $0.key == observation.key }) else { return false }
                if let before = observation.lastKnownGoodRecord,
                   !Self.matchesSlot(before, baseline: baseline) { throw InstalledPresentationIssue.stale }
                if let updated = observation.currentRecord {
                    guard Self.matchesSlot(updated, baseline: baseline), updated.revision >= baseline.revision else {
                        throw InstalledPresentationIssue.stale
                    }
                    guard candidate.isConfirmedSuccess else { continue }
                    guard updated.revision > baseline.revision,
                          expected.count > 1 || updated.scope.sourceID == admitted.selection.scope.sourceID else { return false }
                    let frozenSigner: InstalledSignerReference?
                    if case .profileRefresh = admitted.command {
                        guard Set(updated.extensions.map(\.effectiveBundleID)) == Set(baseline.extensionBundleIDs) else { return false }
                        frozenSigner = baseline.signer
                    } else {
                        guard let targets = admitted.provisionPlan?.authorization.targets,
                              let main = targets.first(where: { $0.kind == .application && $0.effectiveBundleID == baseline.key.effectiveBundleID }),
                              Set(updated.extensions.map(\.effectiveBundleID)) == Set(targets.filter { $0.parentPath == main.path }.map(\.effectiveBundleID))
                        else { return false }
                        frozenSigner = admitted.provisionPlan.map { authorization in
                            let identity = authorization.authorization.identity
                            return InstalledSignerReference(identityID: identity.identityID, signingKey: identity.signingKey)
                        }
                    }
                    guard let frozenSigner, updated.signer == frozenSigner else { return false }
                    if let release = admitted.acquisition?.releaseID, updated.releaseID != release { return false }
                } else if candidate.isConfirmedSuccess {
                    // The absent observation must refer to the installed identity the owner removed.
                    guard admitted.command == .remove, let before = observation.lastKnownGoodRecord,
                          before.revision == baseline.revision, before.signer == baseline.signer else { return false }
                }
            }
        } else if candidate.isConfirmedSuccess {
            guard candidate.applications.count == 1, let record = candidate.applications.first?.currentRecord,
                  let target = admitted.provisionPlan?.authorization.targets.first(where: { $0.kind == .application }),
                  record.originalMainBundleID == target.originalBundleID,
                  record.key.effectiveBundleID == target.effectiveBundleID,
                  let identity = admitted.provisionPlan?.authorization.identity,
                  record.signer == InstalledSignerReference(identityID: identity.identityID, signingKey: identity.signingKey),
                  admitted.acquisition?.releaseID.map({ $0 == record.releaseID }) ?? true else { return false }
        }

        guard candidate.isConfirmedSuccess, let completion = observed.completion else { return false }
        let kind: OperationEffectKind
        switch admitted.command {
        case .profileRefresh: kind = .profileMutation
        case .remove: kind = .deviceRemove
        default: kind = .deviceInstall
        }
        let observedSubjects = Set(observed.effects.flatMap { effect -> [EvidenceSubjectID] in
            guard effect.intent.kind == kind, effect.status == .observed, effect.certainty == .confirmed,
                  completion.observedEffectIDs.contains(effect.intent.effectID),
                  let observation = effect.observation, observation.evidence.isInstalledReadback else { return [] }
            return observation.subjectIDs
        })
        return candidate.applications.allSatisfy { observation in
            observation.observedAt >= completion.committedAt
                && observedSubjects.contains(.installedApplication(observation.key))
        }
    }

    private static func matchesSlot(_ record: InstalledApplicationRecord, baseline: InstalledApplicationExpectation) -> Bool {
        record.key == baseline.key && record.installedApplicationID == baseline.installedApplicationID
            && record.originalMainBundleID == baseline.originalMainBundleID
    }
}

/// Scene observation attaches to durable owner work. Retiring a view never invokes owner cancellation.
@MainActor
final class InstalledOperationsModel: ObservableObject {
    @Published private(set) var rows: [InstalledOperationPresentation] = []
    @Published private(set) var working: Set<OperationID> = []

    private let access: InstalledAppsAccess?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private let decide: InstalledOperationDecision?
    private var context: InstalledAppsContext?
    private var activeScene: IdentityDecisionScene?
    private var lifetime = UUID()
    private var observers: [OperationID: Task<Void, Never>] = [:]
    private var observationTokens: [OperationID: UUID] = [:]
    private var decisionValidity: [OperationID: IdentityDecisionValidity] = [:]
    private var ownerCommands: [OperationID: UUID] = [:]

    init(access: InstalledAppsAccess?, scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
         decide: InstalledOperationDecision?) {
        self.access = access
        self.scene = scene
        self.decide = decide
    }

    func appear(_ context: InstalledAppsContext?) {
        if self.context != context {
            disappear()
            lifetime = UUID()
            self.context = context
            rows = []
            ownerCommands = [:]
            working = []
        }
        activeScene = scene()
        if activeScene != nil {
            for id in rows.map(\.id) where observers[id] == nil { observe(id) }
        }
    }

    func disappear() {
        lifetime = UUID()
        activeScene = nil
        for observer in observers.values { observer.cancel() }
        observers = [:]
        observationTokens = [:]
        for validity in decisionValidity.values { validity.invalidate() }
        decisionValidity = [:]
    }

    func row(_ id: OperationID) -> InstalledOperationPresentation? { rows.first { $0.id == id } }

    func attach(_ references: [InstalledOperationReference], slots: [InstalledSlot]) {
        let names = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.name) })
        for reference in references {
            if let current = row(reference.id) {
                guard current.reference.plan == reference.plan || current.snapshot.map({
                    $0.plan == reference.plan.operationPlan && $0.attemptID == reference.plan.attemptID
                }) == true else { continue }
                if let handle = reference.handle,
                   current.reference.handle.map({ $0.cursor.rawValue < handle.cursor.rawValue }) ?? true {
                    change(reference.id) { $0.reference = InstalledOperationReference(plan: $0.reference.plan, handle: handle) }
                    if observers[reference.id] == nil { observe(reference.id) }
                }
            } else if rows.count < InstalledInventory.maximumOperations {
                rows.append(InstalledOperationPresentation(reference: reference, names: names))
                observe(reference.id)
            }
        }
    }

    func reserve(_ plan: AppPlan, names: [InstalledApplicationKey: CatalogText]) -> Bool {
        guard rows.count < InstalledInventory.maximumOperations, row(plan.operationID) == nil else { return false }
        rows.append(InstalledOperationPresentation(
            reference: InstalledOperationReference(plan: plan, handle: nil), names: names))
        return true
    }

    func settleSubmission(_ id: OperationID, plan: AppPlan, handle: OperationHandle?, issue: InstalledPresentationIssue?) {
        guard row(id)?.reference.plan == plan else { return }
        change(id) {
            if let handle, handle.operationID == id { $0.reference = InstalledOperationReference(plan: plan, handle: handle) }
            $0.commandIssue = issue
        }
        if isVisible(lifetime) { observe(id) }
    }

    func blocks(_ slots: [InstalledSlot]) -> Bool {
        slots.contains { slot in rows.contains { $0.blocks(slot) } }
    }

    @discardableResult
    func observe(_ id: OperationID) -> Task<Void, Never>? {
        guard let access, let current = row(id), isVisible(lifetime) else { return nil }
        observers[id]?.cancel()
        let token = UUID()
        let lifetime = lifetime
        observationTokens[id] = token
        let operation = Task { @MainActor [weak self] in
            guard let self, self.isObserving(id, token: token, lifetime: lifetime) else { return }
            defer {
                if self.observationTokens[id] == token { self.observers[id] = nil }
            }
            do {
                var snapshot = try await self.readInitial(current, access: access, token: token, lifetime: lifetime)
                if self.needsReadback(snapshot) {
                    await self.readResult(snapshot, access: access, token: token, lifetime: lifetime)
                }
                guard self.isObserving(id, token: token, lifetime: lifetime), !snapshot.state.isTerminal else { return }
                let events = try await access.owner.events(id, after: snapshot.revision)
                for try await committed in events {
                    guard self.isObserving(id, token: token, lifetime: lifetime) else { return }
                    guard committed.owner == .appManagement, committed.operationID == id,
                          committed.generations == snapshot.generations else { throw InstalledPresentationIssue.stale }
                    if committed.committedRevision.rawValue <= snapshot.revision.rawValue { continue }
                    guard committed.event.expectedRevision == snapshot.revision else { throw InstalledPresentationIssue.stale }
                    let next = try OperationReducer().reduce(snapshot, committed.event)
                    guard next.revision == committed.committedRevision, next.attemptID == committed.attemptID,
                          next.effectCertainty == committed.effectCertainty,
                          committed.terminalSnapshot == (next.state.isTerminal ? next : nil) else {
                        throw InstalledPresentationIssue.stale
                    }
                    snapshot = next
                    self.accept(next)
                    if self.needsReadback(next) {
                        await self.readResult(next, access: access, token: token, lifetime: lifetime)
                    }
                    if next.state.isTerminal { return }
                }
            } catch {
                guard self.isObserving(id, token: token, lifetime: lifetime) else { return }
                self.change(id) { $0.observationIssue = InstalledPresentationIssue(error) }
            }
        }
        observers[id] = operation
        return operation
    }

    private func readInitial(_ current: InstalledOperationPresentation, access: InstalledAppsAccess,
                             token: UUID, lifetime: UUID) async throws -> OperationSnapshot {
        let id = current.id
        if let prior = current.snapshot, !prior.state.isTerminal {
            // Resume at the last committed cursor so a changed attempt must arrive through the reducer.
            return prior
        }
        let snapshot = try await access.owner.snapshot(id)
        guard isObserving(id, token: token, lifetime: lifetime), context?.contains(snapshot.scope) == true,
              snapshot.plan == current.reference.plan.operationPlan,
              snapshot.attemptID == (current.snapshot?.attemptID ?? current.reference.plan.attemptID),
              current.reference.handle.map({ snapshot.revision.rawValue >= $0.cursor.rawValue }) ?? true,
              current.snapshot.map({ snapshot == $0 }) ?? true else { throw InstalledPresentationIssue.stale }
        accept(snapshot)
        return snapshot
    }

    private func accept(_ snapshot: OperationSnapshot) {
        change(snapshot.operationID) {
            if $0.snapshot?.attemptID != snapshot.attemptID {
                $0.cancellation = nil
                $0.cancellationAttempt = nil
            }
            if $0.snapshot != snapshot {
                $0.result = nil
                $0.confirmed = false
                $0.recovery = nil
            }
            $0.snapshot = snapshot
            $0.observationIssue = nil
        }
    }

    private func needsReadback(_ snapshot: OperationSnapshot) -> Bool {
        snapshot.state.isTerminal || snapshot.state == .recoveryRequired || snapshot.effectCertainty == .partial
    }

    private func readResult(_ snapshot: OperationSnapshot, access: InstalledAppsAccess,
                            token: UUID, lifetime: UUID) async {
        let id = snapshot.operationID
        guard row(id)?.confirmed != true else { return }
        do {
            let result = try await access.readResult(snapshot)
            guard isObserving(id, token: token, lifetime: lifetime), let current = row(id),
                  current.snapshot == snapshot else { return }
            let valid = try current.validates(result, against: snapshot)
            change(id) {
                $0.result = result
                $0.confirmed = valid
                $0.observationIssue = snapshot.state == .succeeded && !valid ? .unknown : nil
            }
        } catch {
            guard isObserving(id, token: token, lifetime: lifetime) else { return }
            change(id) { $0.observationIssue = InstalledPresentationIssue(error) }
        }
    }

    @discardableResult
    func cancel(_ id: OperationID) -> Task<Void, Never>? {
        guard let access, let current = row(id), current.canCancel, let snapshot = current.snapshot,
              let command = beginCommand(id) else { return nil }
        let lifetime = lifetime
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endCommand(id, command: command) }
            do {
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                let fresh = try await access.owner.snapshot(id)
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                guard fresh == snapshot else { throw InstalledPresentationIssue.stale }
                self.change(id) { $0.cancellationAttempt = snapshot.attemptID }
                let result = try await access.owner.cancel(id)
                guard self.ownerCommands[id] == command, self.row(id)?.snapshot?.attemptID == snapshot.attemptID else { return }
                self.change(id) { $0.cancellation = result }
            } catch {
                guard self.ownerCommands[id] == command else { return }
                self.change(id) { $0.commandIssue = InstalledPresentationIssue(error) }
            }
        }
    }

    @discardableResult
    func proposeRecovery(_ id: OperationID) -> Task<Void, Never>? {
        guard let access, let current = row(id), current.canReadRecovery, let snapshot = current.snapshot,
              let command = beginCommand(id) else { return nil }
        let lifetime = lifetime
        change(id) { $0.recovery = nil }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endCommand(id, command: command) }
            do {
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                let proposal = try await access.owner.reconcile(id)
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                try Self.validate(proposal, snapshot: snapshot, at: access.clock.now())
                self.change(id) { $0.recovery = proposal }
            } catch {
                guard self.ownerCommands[id] == command else { return }
                self.change(id) { $0.commandIssue = InstalledPresentationIssue(error) }
            }
        }
    }

    func canRecover(_ id: OperationID) -> Bool {
        guard let access, access.authorizeRecovery != nil, decide != nil, let plan = row(id)?.recovery else { return false }
        return !working.contains(id) && plan.action != .requireUserAction && !plan.expiresAt.isExpired(at: access.clock.now())
    }

    @discardableResult
    func recover(_ id: OperationID, proposal: RecoveryPlan) -> Task<Void, Never>? {
        guard let access, let authorize = access.authorizeRecovery, let decide, let origin = activeScene,
              canRecover(id), let current = row(id), current.recovery == proposal, let snapshot = current.snapshot,
              let command = beginCommand(id) else { return nil }
        let lifetime = lifetime
        let validity = IdentityDecisionValidity()
        decisionValidity[id] = validity
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endCommand(id, command: command) }
            var ownerCalled = false
            do {
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                try Self.validate(proposal, snapshot: snapshot, at: access.clock.now())
                let request = try DecisionRequest(id: DecisionID(rawValue: proposal.id), operationID: id,
                    attemptID: snapshot.attemptID, generations: snapshot.generations,
                    deadline: proposal.expiresAt, choices: [.approve, .reject])
                let answer = try await decide(request, InstalledOperationDisclosure(purpose: .recovery(proposal.action)), origin, validity)
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                guard validity.isCurrent, self.activeScene == origin else { throw InstalledPresentationIssue.stale }
                try Self.validate(proposal, snapshot: snapshot, at: access.clock.now())
                guard try request.validate(answer, in: DecisionValidationContext(operationID: id, attemptID: snapshot.attemptID,
                    generations: snapshot.generations), at: access.clock.now()) == .approve else { throw InstalledPresentationIssue.declined }
                let freshAuthorization = try await authorize(proposal, request, answer)
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                let freshSnapshot = try await access.owner.snapshot(id)
                try self.requireCurrent(snapshot, command: command, lifetime: lifetime)
                guard validity.isCurrent, self.activeScene == origin, freshSnapshot == snapshot else {
                    throw InstalledPresentationIssue.stale
                }
                try freshAuthorization.validate(plan: proposal, snapshot: freshSnapshot, currentScope: freshSnapshot.scope,
                    currentGenerations: freshSnapshot.generations, at: access.clock.now())
                self.change(id) {
                    $0.recovery = nil
                    $0.recoveryAttemptedRevision = snapshot.revision
                }
                ownerCalled = true
                let handle = try await access.owner.recover(proposal, authorization: freshAuthorization)
                guard self.ownerCommands[id] == command else { return }
                guard handle.operationID == id, handle.cursor.rawValue >= snapshot.revision.rawValue else { throw InstalledPresentationIssue.unknown }
                self.change(id) { $0.reference = InstalledOperationReference(plan: $0.reference.plan, handle: handle) }
                if self.isVisible(lifetime) { self.observe(id) }
            } catch {
                guard self.ownerCommands[id] == command else { return }
                self.change(id) {
                    $0.commandIssue = ownerCalled ? .unknown : InstalledPresentationIssue(error)
                    if ownerCalled { $0.recovery = nil }
                }
            }
        }
    }

    private static func validate(_ plan: RecoveryPlan, snapshot: OperationSnapshot, at now: MonotonicInstant) throws {
        guard !plan.expiresAt.isExpired(at: now) else { throw InstalledPresentationIssue.expired }
        guard plan.owner == .appManagement, plan.operationID == snapshot.operationID,
              plan.attemptID == snapshot.attemptID, plan.scope == snapshot.scope,
              plan.generations == snapshot.generations, plan.committedRevision == snapshot.revision,
              plan.planVersion == snapshot.plan.version else { throw InstalledPresentationIssue.stale }
        if snapshot.hasUnresolvedEffects || snapshot.effectCertainty == .unknown || snapshot.effectCertainty == .partial {
            guard plan.action == .reconcileEffects || plan.action == .requireUserAction else { throw InstalledPresentationIssue.stale }
        }
    }

    private func beginCommand(_ id: OperationID) -> UUID? {
        guard isVisible(lifetime), ownerCommands[id] == nil else { return nil }
        let command = UUID()
        ownerCommands[id] = command
        working.insert(id)
        change(id) { $0.commandIssue = nil }
        return command
    }

    private func endCommand(_ id: OperationID, command: UUID) {
        guard ownerCommands[id] == command else { return }
        ownerCommands[id] = nil
        decisionValidity[id] = nil
        working.remove(id)
    }

    private func requireCurrent(_ snapshot: OperationSnapshot, command: UUID, lifetime: UUID) throws {
        try Task.checkCancellation()
        guard isVisible(lifetime), ownerCommands[snapshot.operationID] == command,
              row(snapshot.operationID)?.snapshot == snapshot, context?.contains(snapshot.scope) == true else {
            throw InstalledPresentationIssue.stale
        }
    }

    private func isVisible(_ expected: UUID) -> Bool {
        lifetime == expected && !Task.isCancelled && activeScene != nil && activeScene == scene()
    }

    private func isObserving(_ id: OperationID, token: UUID, lifetime: UUID) -> Bool {
        isVisible(lifetime) && observationTokens[id] == token
    }

    private func change(_ id: OperationID, _ update: (inout InstalledOperationPresentation) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        var copy = rows[index]
        update(&copy)
        rows[index] = copy
    }
}
