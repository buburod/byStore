import Foundation
import Combine
import ByStoreDomain

enum InstalledInventoryStatus: Equatable {
    case inactive, loading, ready, unavailable(InstalledPresentationIssue)
}

struct InstalledActionReview: Hashable, Identifiable {
    let id = UUID()
    let action: InstalledAction
    let slots: [InstalledSlot]
    let plan: AppPlan
}

/// M01 owns presentation lifetimes. M11 still prepares, admits, and settles every operation.
@MainActor
final class InstalledAppsModel: ObservableObject {
    @Published private(set) var context: InstalledAppsContext?
    @Published private(set) var inventory: InstalledInventory?
    @Published private(set) var status: InstalledInventoryStatus = .inactive
    @Published private(set) var detail: InstalledSlotIdentity?
    @Published private(set) var review: InstalledActionReview?
    @Published private(set) var actionIssue: InstalledPresentationIssue?
    @Published private(set) var isPreparing = false

    let operations: InstalledOperationsModel
    private let access: InstalledAppsAccess?
    private let decide: InstalledOperationDecision?
    private let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    private var activeScene: IdentityDecisionScene?
    private var viewToken = UUID()
    private var inventoryToken = UUID()
    private var readTask: Task<Void, Never>?
    private var reviewToken = UUID()
    private var prepTask: Task<Void, Never>?
    private var decisionValidity: IdentityDecisionValidity?
    @Published private var submissionToken: UUID?

    init(access: InstalledAppsAccess?, decide: InstalledOperationDecision?,
         scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) {
        self.access = access
        self.decide = decide
        self.scene = scene
        operations = InstalledOperationsModel(access: access, scene: scene, decide: decide)
    }

    var slots: [InstalledSlot] { inventory?.slots ?? [] }
    var selectedSlot: InstalledSlot? { slots.first { $0.identity == detail } }

    @discardableResult
    func appear(_ context: InstalledAppsContext?) -> Task<Void, Never>? {
        let active = scene()
        if self.context != context || activeScene != active {
            disappear()
            if self.context != context {
                inventory = nil
                detail = nil
                submissionToken = nil
                actionIssue = nil
            }
            self.context = context
            activeScene = active
        }
        operations.appear(context)
        return reload()
    }

    func disappear() {
        activeScene = nil
        viewToken = UUID()
        inventoryToken = UUID()
        readTask?.cancel()
        readTask = nil
        closeReview()
        operations.disappear()
        status = .inactive
    }

    @discardableResult
    func reload() -> Task<Void, Never>? {
        readTask?.cancel()
        closeReview()
        guard let context, let access, let activeScene, activeScene == scene() else {
            status = .unavailable(.unavailable)
            return nil
        }
        let token = UUID()
        inventoryToken = token
        let view = viewToken
        status = .loading
        let task = Task { @MainActor [weak self] in
            guard let self, self.isReading(view: view, inventory: token) else { return }
            do {
                let deadline = try access.deadline()
                try Self.check(deadline, at: access.clock.now())
                let request = InstalledInventoryRequest(context: context, operationID: OperationID(rawValue: UUID()), deadline: deadline)
                let result = try await access.read(request)
                guard self.isReading(view: view, inventory: token) else { return }
                try Self.check(deadline, at: access.clock.now())
                try result.validate(for: request, after: self.inventory)
                self.inventory = result
                self.status = .ready
                if self.detail != nil, self.selectedSlot == nil { self.detail = nil }
                self.operations.attach(result.operations, slots: result.slots)
            } catch {
                guard self.isReading(view: view, inventory: token) else { return }
                self.status = .unavailable(InstalledPresentationIssue(error))
            }
        }
        readTask = task
        return task
    }

    func select(_ slot: InstalledSlot) {
        guard isVisible(viewToken), let identity = slot.identity, slots.contains(slot) else { return }
        closeReview()
        detail = identity
        actionIssue = nil
    }

    /// Shortcuts use the same detail selection as a tap, fenced to the authorized scene and row.
    func showFromShortcut(_ command: ViewAppCommand) throws -> ViewAppNavigationReceipt {
        guard isVisible(viewToken), activeScene == command.scene.registration, status == .ready,
              context == command.scene.context, command.route.host == .action,
              let slot = slots.first(where: { $0.id == command.target.key }),
              slot.hasCurrentRecord, let record = slot.state.currentRecord, record.scope == command.scope,
              record.installedApplicationID == command.target.installedApplicationID,
              record.revision == command.target.revision, record.activity == .active else {
            throw viewAppFailure(.staleGeneration, command: command)
        }
        select(slot)
        guard isVisible(viewToken), selectedSlot == slot else { throw viewAppFailure(.unavailable, command: command) }
        return ViewAppNavigationReceipt(command: command)
    }

    func closeDetail() {
        closeReview()
        detail = nil
        actionIssue = nil
    }

    func canPrepare(_ action: InstalledAction, slot: InstalledSlot) -> Bool {
        canPrepare([slot], action: action)
    }

    var batchSlots: [InstalledSlot] {
        let byKey = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0) })
        return inventory?.refreshOrder.compactMap { byKey[$0] } ?? []
    }

    var canPrepareBatch: Bool { canPrepare(batchSlots, action: .profileRefresh) }

    @discardableResult
    func prepare(_ action: InstalledAction, for slot: InstalledSlot) -> Task<Void, Never>? {
        guard detail == slot.identity else { return nil }
        return prepare(action, slots: [slot])
    }

    @discardableResult
    func prepareBatch() -> Task<Void, Never>? {
        prepare(.profileRefresh, slots: batchSlots)
    }

    func canSubmit(_ proposed: InstalledActionReview) -> Bool {
        guard let access, review == proposed, !proposed.plan.selection.deadline.isExpired(at: access.clock.now()) else {
            return false
        }
        return canPrepare(proposed.slots, action: proposed.action)
    }

    private func canPrepare(_ slots: [InstalledSlot], action: InstalledAction) -> Bool {
        access != nil && decide != nil && isVisible(viewToken) && status == .ready
            && submissionToken == nil && !isPreparing && !slots.isEmpty
            && slots.allSatisfy { self.slots.contains($0) && $0.offersAction(action) }
            && !operations.blocks(slots)
    }

    private func prepare(_ action: InstalledAction, slots: [InstalledSlot]) -> Task<Void, Never>? {
        guard canPrepare(slots, action: action), let access, let context else { return nil }
        closeReview()
        let view = viewToken
        let token = reviewToken
        let inventory = inventoryToken
        actionIssue = nil
        isPreparing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.reviewToken == token { self.isPreparing = false; self.prepTask = nil }
            }
            do {
                try self.requireReview(view: view, token: token, inventory: inventory, slots: slots, action: action)
                let deadline = try access.deadline()
                try Self.check(deadline, at: access.clock.now())
                let targets = slots.compactMap(\.state.currentRecord)
                guard targets.count == slots.count, let first = targets.first else { throw InstalledPresentationIssue.stale }
                let scope = targets.count == 1 ? first.scope : context.scope
                let selected: [ApplicationSelection] = targets.map {
                    .installed(id: $0.installedApplicationID, key: $0.key, revision: $0.revision)
                }
                let input = try SelectionContext(scope: scope, selectedApplications: selected,
                    configurationRevision: context.configurationRevision, generations: context.generations,
                    interactionPolicy: .foreground, deadline: deadline)
                let command = Self.command(for: action, update: slots.first?.update)
                let plan = try await access.owner.prepare(command, context: input)
                try self.requireReview(view: view, token: token, inventory: inventory, slots: slots, action: action)
                try Self.validate(plan, command: command, input: input, slots: slots, at: access.clock.now())
                self.review = InstalledActionReview(action: action, slots: slots, plan: plan)
            } catch {
                if self.isVisible(view), self.reviewToken == token { self.actionIssue = InstalledPresentationIssue(error) }
            }
        }
        prepTask = task
        return task
    }

    @discardableResult
    func submit(_ proposed: InstalledActionReview) -> Task<Void, Never>? {
        guard canSubmit(proposed), let access, let decide, let origin = activeScene else { return nil }
        let view = viewToken
        let token = reviewToken
        let inventory = inventoryToken
        let submission = UUID()
        let validity = IdentityDecisionValidity()
        let plan = proposed.plan
        let action = proposed.action
        submissionToken = submission
        decisionValidity = validity
        actionIssue = nil
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.submissionToken == submission {
                    self.submissionToken = nil
                    self.decisionValidity = nil
                }
            }
            var ownerCalled = false
            do {
                try self.requireReview(view: view, token: token, inventory: inventory, slots: proposed.slots, action: action)
                try Self.check(plan.selection.deadline, at: access.clock.now())
                let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: plan.operationID,
                    attemptID: plan.attemptID, generations: plan.selection.generations,
                    deadline: plan.selection.deadline, choices: [.approve, .reject])
                let response = try await decide(request, InstalledOperationDisclosure(purpose: .submit(action, count: proposed.slots.count)),
                    origin, validity)
                try self.requireReview(view: view, token: token, inventory: inventory, slots: proposed.slots, action: action)
                guard validity.isCurrent, self.activeScene == origin, self.review == proposed else { throw InstalledPresentationIssue.stale }
                try Self.check(plan.selection.deadline, at: access.clock.now())
                guard try request.validate(response, in: DecisionValidationContext(operationID: plan.operationID,
                    attemptID: plan.attemptID, generations: plan.selection.generations), at: access.clock.now()) == .approve else {
                    throw InstalledPresentationIssue.declined
                }
                try Self.validate(plan, command: plan.command, input: plan.selection, slots: proposed.slots, at: access.clock.now())
                let names = Dictionary(uniqueKeysWithValues: proposed.slots.map { ($0.id, $0.name) })
                guard self.operations.reserve(plan, names: names) else { throw InstalledPresentationIssue.unavailable }
                self.review = nil
                self.decisionValidity = nil
                ownerCalled = true
                let handle = try await access.owner.submit(plan, idempotencyKey: plan.operationPlan.requestID)
                guard handle.operationID == plan.operationID else { throw InstalledPresentationIssue.unknown }
                self.operations.settleSubmission(plan.operationID, plan: plan, handle: handle, issue: nil)
            } catch {
                if ownerCalled {
                    self.operations.settleSubmission(plan.operationID, plan: plan, handle: nil, issue: .unknown)
                } else if self.isVisible(view), self.reviewToken == token {
                    self.actionIssue = error is DecisionValidationError ? .stale : InstalledPresentationIssue(error)
                    self.review = nil
                }
            }
        }
    }

    func closeReview() {
        reviewToken = UUID()
        prepTask?.cancel()
        prepTask = nil
        decisionValidity?.invalidate()
        decisionValidity = nil
        review = nil
        isPreparing = false
    }

    private static func command(for action: InstalledAction, update: InstalledUpdateOffer?) -> AppCommand {
        switch action {
        case .update: update?.isSelfUpdate == true ? .selfUpdate : .update
        case .profileRefresh: .profileRefresh(trigger: TriggerID(rawValue: UUID()))
        case .fullResign: .fullResign
        case .reinstall: .reinstall
        case .reinstallOriginal: .reinstallOriginal
        case .remove: .remove
        }
    }

    private static func validate(_ plan: AppPlan, command: AppCommand, input: SelectionContext,
                                 slots: [InstalledSlot], at now: MonotonicInstant) throws {
        try check(input.deadline, at: now)
        guard plan.command == command, plan.selection == input, plan.operationPlan.parentOperationID == nil,
              plan.expectedInstalledApplications.count == slots.count else { throw InstalledPresentationIssue.stale }
        let records = slots.compactMap(\.state.currentRecord)
        guard records.count == slots.count else { throw InstalledPresentationIssue.stale }
        for record in records {
            guard let expected = plan.expectedInstalledApplications.first(where: { $0.key == record.key }),
                  expected.installedApplicationID == record.installedApplicationID,
                  expected.revision == record.revision, expected.originalMainBundleID == record.originalMainBundleID,
                  expected.signer == record.signer,
                  Set(expected.extensionBundleIDs) == Set(record.extensions.map(\.effectiveBundleID)) else {
                throw InstalledPresentationIssue.stale
            }
        }
        switch command {
        case .update, .selfUpdate:
            guard let slot = slots.first, let update = slot.update, let acquisition = plan.acquisition,
                  acquisition.releaseID == update.release.id, acquisition.source == .remote(update.release.artifactURL),
                  acquisition.expectedDigest == update.release.contentDigest,
                  acquisition.expectedByteCount == update.release.expectedByteCount,
                  plan.manifest?.originalMainBundleID == update.release.key.sourceApplication.originalBundleID,
                  plan.manifest?.platform == update.release.key.platform else { throw InstalledPresentationIssue.stale }
        case .reinstall, .fullResign:
            guard let retained = slots.first?.retainedArtifact, retained == plan.inputArtifact else {
                throw InstalledPresentationIssue.stale
            }
        case .profileRefresh:
            guard let identity = plan.provisionPlan?.authorization.identity,
                  records.allSatisfy({ $0.signer == InstalledSignerReference(identityID: identity.identityID,
                      signingKey: identity.signingKey) }) else { throw InstalledPresentationIssue.stale }
        default: break
        }
        try plan.validate(currentScope: input.scope, currentSelections: input.selectedApplications,
            currentConfigurationRevision: input.configurationRevision, currentGenerations: input.generations,
            currentInstalledRevisions: Dictionary(uniqueKeysWithValues: records.map { ($0.installedApplicationID, $0.revision) }),
            consumedDecisionIDs: [], at: now)
    }

    private func requireReview(view: UUID, token: UUID, inventory: UUID, slots: [InstalledSlot], action: InstalledAction) throws {
        try Task.checkCancellation()
        guard isReading(view: view, inventory: inventory), reviewToken == token, status == .ready,
              slots.allSatisfy({ self.slots.contains($0) && $0.offersAction(action) }), !operations.blocks(slots) else {
            throw InstalledPresentationIssue.stale
        }
    }

    private func isReading(view: UUID, inventory: UUID) -> Bool {
        isVisible(view) && inventoryToken == inventory
    }

    private func isVisible(_ view: UUID) -> Bool {
        viewToken == view && activeScene != nil && activeScene == scene() && !Task.isCancelled
    }

    private static func check(_ deadline: MonotonicDeadline, at now: MonotonicInstant) throws {
        try Task.checkCancellation()
        guard !deadline.isExpired(at: now) else { throw InstalledPresentationIssue.expired }
    }
}
