import ByStoreDomain
import Combine
import Foundation

enum DeveloperToolOutcome: Equatable, Sendable {
    case waiting, serverAcknowledged, attachAcknowledged, verified, invalidated, recoveryRequired, failed, cancelled

    var blocksSubmission: Bool {
        switch self {
        case .verified, .failed, .cancelled: false
        default: true
        }
    }

    var message: String {
        switch self {
        case .waiting: "Waiting for current target and owner evidence."
        case .serverAcknowledged: "Server acknowledged the request. JIT remains unverified for the target process."
        case .attachAcknowledged: "The developer service acknowledged the request. JIT remains unverified for the target process."
        case .verified: "JIT verified for the current target process."
        case .invalidated: "The process, device or service changed, or the observation expired."
        case .recoveryRequired: "The outcome needs verification. Check the original attempt before starting another."
        case .failed: "The owner reported a failure."
        case .cancelled: "The owner confirmed cancellation."
        }
    }
}

struct DeveloperToolAttempt: Equatable, Sendable, CustomStringConvertible {
    let request: JITRequest
    let configurationRevision: ConfigurationRevision

    var description: String { "DeveloperToolAttempt(<redacted>)" }
}

@MainActor
final class DeveloperToolsModel: ObservableObject {
    @Published private(set) var mode: DeveloperToolMode = .direct
    @Published private(set) var review: DeveloperPrerequisites?
    @Published private(set) var image: DeveloperImagePlan?
    @Published private(set) var diagnostic: DeveloperServerDiagnostic?
    @Published private(set) var alertsAllowed: Bool?
    @Published private(set) var outcome: DeveloperToolOutcome?
    @Published private(set) var progress: Double?
    @Published private(set) var recovery: RecoveryPlanAction?
    @Published private(set) var issue: DeveloperToolsIssue?
    @Published private(set) var isBusy = false

    private let access: DeveloperToolsAccess
    private let decide: DeveloperToolsDecision
    private let subject: DeveloperToolSelection?
    private var scene: (@MainActor @Sendable () -> IdentityDecisionScene?)?
    private var lifetime = UUID()
    private var work: Task<Void, Never>?
    private var decisionValidity: IdentityDecisionValidity?
    private var handingOff = false
    private var reviewSelection: DeveloperToolSelection?
    private var imageSelection: DeveloperToolSelection?
    private var alertSelection: DeveloperToolSelection?
    private var observedSession: JITObservation?
    private var snapshot: OperationSnapshot?
    private var handle: OperationHandle?
    private(set) var attempt: DeveloperToolAttempt?

    init(access: DeveloperToolsAccess, decide: @escaping DeveloperToolsDecision, resuming: DeveloperToolAttempt? = nil) {
        self.access = access
        self.decide = decide
        subject = access.currentSelection()
        if let resuming, let subject, subject.scope == resuming.request.context.scope,
           subject.application.installedApplicationID == resuming.request.application.installedApplicationID,
           subject.application.key == resuming.request.application.key {
            attempt = resuming
            outcome = .waiting
            if case .server = resuming.request.executionPath { mode = .server }
        }
    }

    var selection: DeveloperToolSelection? {
        guard let subject, let current = access.currentSelection(), current.isSameSlot(as: subject) else { return nil }
        return current
    }

    var canPrepare: Bool {
        guard scene?() != nil, !isBusy, !blocksNewAttempt, let selection,
              !selection.deadline.isExpired(at: access.clock.now()) else { return false }
        return selection.process != nil && selection.path(mode) != nil
    }

    var canSubmit: Bool {
        guard canPrepare, let review, selection == reviewSelection else { return false }
        return review.isReadyForSubmission(at: access.clock.now())
    }

    var hasImageInspection: Bool { access.imageTarget != nil }
    var hasServerDiagnostics: Bool { access.serverDiagnostic != nil }
    var hasNotifications: Bool { access.notifications != nil && selection?.notificationContext != nil }

    var blocksNewAttempt: Bool {
        guard let outcome else { return false }
        if outcome == .verified { return currentOutcome == .verified }
        guard outcome.blocksSubmission else { return false }
        guard let attempt, let selection, let snapshot, snapshot.state == .succeeded,
              snapshot.effectCertainty == .confirmed, !snapshot.hasUnresolvedEffects else { return true }
        if let observedSession, case .independentlyVerified = observedSession.state,
           access.clock.now() >= observedSession.expiresAt { return false }
        // A terminal commit can permit a new, explicitly reviewed process. An unresolved attempt stays fenced.
        return selection.process == attempt.request.process && selection.services == attempt.request.requiredServices
            && selection.generations == attempt.request.context.generations
    }

    var currentImage: DeveloperImagePlan? {
        guard let image, imageSelection == selection,
              !image.acquisition.deadline.isExpired(at: access.clock.now()) else { return nil }
        return image
    }

    var currentAlertsAllowed: Bool? {
        guard let alertSelection, alertSelection == selection,
              !alertSelection.deadline.isExpired(at: access.clock.now()) else { return nil }
        return alertsAllowed
    }

    var currentDiagnostic: DeveloperServerDiagnostic? {
        guard let diagnostic, diagnostic.query.selection == selection,
              !diagnostic.query.selection.deadline.isExpired(at: access.clock.now()) else { return nil }
        return diagnostic
    }

    var currentOutcome: DeveloperToolOutcome? {
        guard let outcome, let attempt else { return nil }
        if outcome == .recoveryRequired { return outcome }
        guard let selection, selection.scope == attempt.request.context.scope,
              selection.configurationRevision == attempt.configurationRevision,
              selection.generations == attempt.request.context.generations,
              selection.process == attempt.request.process, selection.services == attempt.request.requiredServices,
              matchesPath(attempt.request, selection: selection),
              observedSession.map({ access.clock.now() < $0.expiresAt }) ?? true else { return .invalidated }
        return outcome
    }

    @discardableResult
    func appear(scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?) -> Task<Void, Never>? {
        self.scene = scene
        return attempt == nil ? nil : inspect()
    }

    func disappear() {
        lifetime = UUID()
        scene = nil
        closeReview()
        alertsAllowed = nil
        alertSelection = nil
        // After handoff, this lifetime fence detaches presentation while the owner records the outcome.
        if !handingOff { work?.cancel() }
    }

    func select(_ mode: DeveloperToolMode) {
        guard !isBusy, !blocksNewAttempt, self.mode != mode else { return }
        self.mode = mode
        closeReview()
        issue = nil
    }

    func closeReview() {
        decisionValidity?.invalidate()
        review = nil
        reviewSelection = nil
    }

    @discardableResult
    func prepare() -> Task<Void, Never>? {
        guard canPrepare, let selection, let process = selection.process, let path = selection.path(mode) else { return nil }
        return start { fence in
            self.closeReview()
            let capability = try await self.access.capabilityRequest(selection, path)
            try self.require(selection, fence: fence)
            let context = capability.context
            try context.validate(currentScope: selection.scope, currentGenerations: selection.generations,
                                 at: self.access.clock.now(), expectedDevice: selection.application.key.deviceID)
            guard context.operation.requestID != nil, context.operation.operationID != self.attempt?.request.context.operation.operationID,
                  context.deadline.instant <= selection.deadline.instant,
                  capability.key.protocolKind == selection.protocolKind else { throw DeveloperToolsIssue.stale }
            let consent: JITServerConsent?
            if case .server(let origin) = path, origin.isPlaintextHTTP {
                let (request, answer) = try await self.approve(context, disclosure: .legacyTransport(origin), fence: fence)
                try self.require(selection, fence: fence)
                consent = try JITServerConsent(origin: origin, request: request, answer: answer)
            } else {
                consent = nil
            }
            let request = try JITRequest(context: context, application: selection.application, process: process,
                                         protocolKind: selection.protocolKind, executionPath: path, consent: consent,
                                         interactionPolicy: .foreground, capabilityRequest: capability, requiredServices: selection.services)
            let facts = try await self.readPrerequisites(request, selection: selection, fence: fence)
            self.review = facts
            self.reviewSelection = selection
        }
    }

    @discardableResult
    func submit(_ review: DeveloperPrerequisites) -> Task<Void, Never>? {
        guard canSubmit, self.review == review, let selection = reviewSelection,
              let requestID = review.request.requestID else { return nil }
        let request = review.request
        return start { fence in
            try self.require(selection, fence: fence)
            let disclosure: DeveloperToolsDisclosure
            switch request.executionPath {
            case .direct: disclosure = .direct
            case .server(let origin): disclosure = .server(origin)
            }
            _ = try await self.approve(request.context, disclosure: disclosure, fence: fence)
            guard self.review == review else { throw DeveloperToolsIssue.stale }
            let fresh = try await self.readPrerequisites(request, selection: selection, fence: fence)
            guard self.review == review else { throw DeveloperToolsIssue.stale }
            try fresh.requireReadyForSubmission(at: self.access.clock.now())
            guard let process = selection.process else { throw DeveloperToolsIssue.wrongProcess }
            let decisionContext = self.decisionContext(request.context)
            try request.validateForSubmission(idempotencyKey: requestID, currentScope: selection.scope,
                currentGenerations: selection.generations, currentProcess: process, currentServices: selection.services,
                decisionContext: decisionContext, at: self.access.clock.now())
            self.closeReview()
            let attempt = DeveloperToolAttempt(request: request, configurationRevision: selection.configurationRevision)
            self.attempt = attempt
            self.handle = nil
            self.snapshot = nil
            self.observedSession = nil
            self.progress = nil
            self.recovery = nil
            self.outcome = .waiting
            do {
                self.handingOff = true
                defer { self.handingOff = false }
                let handle = try await self.access.tools.submit(request, idempotencyKey: requestID)
                self.handingOff = false
                guard handle.operationID == request.context.operation.operationID else { throw DeveloperToolsIssue.stale }
                self.handle = handle
                try await self.readOutcome(attempt, fence: fence)
            } catch {
                self.outcome = .recoveryRequired
                throw error
            }
        }
    }

    @discardableResult
    func inspect() -> Task<Void, Never>? {
        guard let attempt else { return nil }
        return start { fence in try await self.readOutcome(attempt, fence: fence) }
    }

    @discardableResult
    func inspectRecovery() -> Task<Void, Never>? {
        guard let attempt, outcome?.blocksSubmission == true else { return nil }
        return start { fence in
            self.recovery = nil
            let current = try await self.readSnapshot(attempt, fence: fence)
            let proposed = try await self.access.tools.reconcile(current.operationID)
            guard try await self.readSnapshot(attempt, fence: fence) == current,
                  self.matches(proposed, snapshot: current) else { throw DeveloperToolsIssue.stale }
            guard !proposed.expiresAt.isExpired(at: self.access.clock.now()) else { throw DeveloperToolsIssue.expired }
            self.recovery = proposed.action
        }
    }

    @discardableResult
    func inspectImage() -> Task<Void, Never>? {
        guard let selection, let read = access.imageTarget else { return nil }
        return start { fence in
            try self.require(selection, fence: fence)
            let target = try await read(selection)
            try self.require(selection, fence: fence)
            let context = target.capabilityRequest.context
            let scope = context.scope
            guard scope.installationID == selection.scope.installationID, scope.accountID == selection.scope.accountID,
                  scope.teamID == selection.scope.teamID, scope.deviceID == selection.scope.deviceID,
                  scope.sourceID == nil, scope.appID == nil || scope.appID == selection.scope.appID,
                  context.generations == selection.generations, target.identity.peer.protocolKind == selection.protocolKind,
                  context.deadline.instant <= selection.deadline.instant else { throw DeveloperToolsIssue.stale }
            do {
                let plan = try await self.access.tools.prepareImage(target)
                try self.require(selection, fence: fence)
                guard plan.target == target else { throw DeveloperToolsIssue.incompatibleImage }
                try plan.validate(currentScope: scope, currentGenerations: selection.generations, at: self.access.clock.now())
                self.imageSelection = selection
                self.image = plan
            } catch let failure as Failure where failure.code == .integrityFailure || failure.code == .invalidInput {
                throw DeveloperToolsIssue.incompatibleImage
            }
        }
    }

    @discardableResult
    func inspectServer() -> Task<Void, Never>? {
        guard mode == .server, let selection, let origin = selection.server, let read = access.serverDiagnostic else { return nil }
        return start { fence in
            try self.require(selection, fence: fence)
            let now = self.access.clock.now()
            let query = DeveloperServerDiagnosticQuery(id: RequestID(rawValue: UUID()), selection: selection, origin: origin)
            let report = try await read(query)
            try self.require(selection, fence: fence)
            guard report.query == query, report.observedAt >= now,
                  report.observedAt <= self.access.clock.now() else { throw DeveloperToolsIssue.stale }
            self.diagnostic = report
        }
    }

    @discardableResult
    func inspectAlerts() -> Task<Void, Never>? {
        guard let selection, let context = selection.notificationContext, let notifications = access.notifications else { return nil }
        return start { fence in
            try self.require(selection, fence: fence)
            self.alertsAllowed = nil
            let now = self.access.clock.now()
            let request = try AuthorizationRequest(requestID: RequestID(rawValue: UUID()), context: context,
                                                   deadline: selection.deadline)
            let observation = try await notifications.authorization(request)
            try self.require(selection, fence: fence)
            try observation.validate(for: request, currentContext: context, at: self.access.clock.now())
            guard observation.observedAt >= now else { throw DeveloperToolsIssue.stale }
            self.alertSelection = selection
            self.alertsAllowed = observation.canScheduleAlerts
        }
    }

    func isCurrent(_ fact: DeveloperPrerequisiteFact) -> Bool {
        let now = access.clock.now()
        return selection == reviewSelection && fact.observedAt <= now && now < fact.expiresAt
    }

    func isCurrent(_ capability: CapabilitySnapshot) -> Bool {
        let now = access.clock.now()
        return selection == reviewSelection && capability.observedAt <= now && now < capability.expiresAt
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
                    issue = DeveloperToolsIssue(error)
                }
            }
        }
        work = task
        return task
    }

    private func requireVisible(_ fence: Fence) throws {
        try Task.checkCancellation()
        guard lifetime == fence.lifetime, scene?() == fence.scene else { throw DeveloperToolsIssue.stale }
    }

    private func require(_ selected: DeveloperToolSelection, fence: Fence) throws {
        try requireVisible(fence)
        guard let selection else { throw DeveloperToolsIssue.stale }
        guard selection.process == selected.process else { throw DeveloperToolsIssue.wrongProcess }
        guard selection == selected else { throw DeveloperToolsIssue.stale }
        guard !selected.deadline.isExpired(at: access.clock.now()) else { throw DeveloperToolsIssue.expired }
    }

    private func require(_ attempt: DeveloperToolAttempt, fence: Fence) throws -> DeveloperToolSelection {
        try requireVisible(fence)
        guard self.attempt == attempt, let selection, selection.scope == attempt.request.context.scope,
              selection.configurationRevision == attempt.configurationRevision,
              selection.generations == attempt.request.context.generations else { throw DeveloperToolsIssue.stale }
        return selection
    }

    private func readPrerequisites(_ request: JITRequest, selection: DeveloperToolSelection,
                                   fence: Fence) async throws -> DeveloperPrerequisites {
        try require(selection, fence: fence)
        let facts = try await access.tools.prerequisites(request)
        try require(selection, fence: fence)
        let now = access.clock.now()
        guard let process = selection.process else { throw DeveloperToolsIssue.wrongProcess }
        try facts.validate(for: request, currentScope: selection.scope, currentGenerations: selection.generations,
                           currentProcess: process, currentServices: selection.services, at: now)
        guard facts.capability.observedAt <= now, facts.facts.allSatisfy({ $0.observedAt <= now }) else {
            throw DeveloperToolsIssue.stale
        }
        return facts
    }

    private func decisionContext(_ context: DeviceRequestContext) -> DecisionValidationContext {
        DecisionValidationContext(operationID: context.operation.operationID, attemptID: context.operation.attemptID,
                                  generations: context.generations)
    }

    private func approve(_ context: DeviceRequestContext, disclosure: DeveloperToolsDisclosure,
                         fence: Fence) async throws -> (DecisionRequest, DecisionAnswer) {
        try requireVisible(fence)
        guard !context.deadline.isExpired(at: access.clock.now()) else { throw DeveloperToolsIssue.expired }
        let request = try DecisionRequest(id: DecisionID(rawValue: UUID()), operationID: context.operation.operationID,
            attemptID: context.operation.attemptID, generations: context.generations,
            deadline: context.deadline, choices: [.approve, .reject])
        let validity = IdentityDecisionValidity()
        decisionValidity = validity
        let answer = try await decide(request, disclosure, fence.scene, validity)
        try requireVisible(fence)
        guard validity.isCurrent else { throw DeveloperToolsIssue.stale }
        guard !request.deadline.isExpired(at: access.clock.now()) else { throw DeveloperToolsIssue.expired }
        guard let choice = try? request.validate(answer, in: decisionContext(context), at: access.clock.now()) else {
            throw DeveloperToolsIssue.stale
        }
        guard choice == .approve else { throw DeveloperToolsIssue.declined }
        return (request, answer)
    }

    private func readSnapshot(_ attempt: DeveloperToolAttempt, fence: Fence) async throws -> OperationSnapshot {
        _ = try require(attempt, fence: fence)
        let context = attempt.request.context
        let current = try await access.tools.snapshot(context.operation.operationID)
        _ = try require(attempt, fence: fence)
        guard current.operationID == context.operation.operationID, current.attemptID == context.operation.attemptID,
              current.scope == context.scope, current.generations == context.generations, current.plan.kind == .jit,
              current.plan.requestID == context.operation.requestID,
              current.plan.parentOperationID == context.operation.parentOperationID,
              current.plan.deadline == context.deadline, current.plan.context.configurationRevision == attempt.configurationRevision,
              current.revision.rawValue >= (handle?.cursor.rawValue ?? 0),
              snapshot.map({ current == $0 || (!$0.state.isTerminal && current.plan == $0.plan
                  && current.revision.rawValue > $0.revision.rawValue) }) ?? true else {
            throw DeveloperToolsIssue.stale
        }
        if current != snapshot { recovery = nil }
        snapshot = current
        progress = current.progress.fractionCompleted
        return current
    }

    private func readOutcome(_ attempt: DeveloperToolAttempt, fence: Fence) async throws {
        if outcome == .verified || outcome == .serverAcknowledged || outcome == .attachAcknowledged { outcome = .waiting }
        let current = try await readSnapshot(attempt, fence: fence)
        if current.state == .recoveryRequired || current.state == .interrupted {
            outcome = .recoveryRequired
        } else if current.state == .failed {
            outcome = current.hasUnresolvedEffects || current.effectCertainty == .unknown
                || current.effectCertainty == .partial || current.effectCertainty == .confirmed
                ? .recoveryRequired : .failed
            if let error = current.failure { issue = DeveloperToolsIssue(error) }
            return
        } else if current.state == .cancelled {
            outcome = current.hasUnresolvedEffects || current.effectCertainty == .unknown || current.effectCertainty == .partial
                ? .recoveryRequired : .cancelled
            return
        }
        let request = attempt.request
        let binding = try await access.sessionBinding(request.context.operation)
        let selection = try require(attempt, fence: fence)
        guard let binding else { return }
        guard binding.operation == request.context.operation, binding.scope == current.scope,
              binding.generations == current.generations, binding.generation.rawValue > 0 else { throw DeveloperToolsIssue.stale }
        guard let process = selection.process, process == request.process else { throw DeveloperToolsIssue.wrongProcess }
        guard matchesPath(request, selection: selection) else {
            throw DeveloperToolsIssue.stale
        }
        let observation = try await access.tools.session(binding.id)
        try require(selection, fence: fence)
        guard observation.sessionID == binding.id else { throw DeveloperToolsIssue.stale }
        let latestBinding = try await access.sessionBinding(request.context.operation)
        try require(selection, fence: fence)
        guard latestBinding == binding, try await readSnapshot(attempt, fence: fence) == current else {
            throw DeveloperToolsIssue.stale
        }
        try require(selection, fence: fence)
        let now = access.clock.now()
        try observation.validate(for: request, currentScope: selection.scope, currentGenerations: selection.generations,
            currentProcess: process, currentServices: selection.services, currentSessionGeneration: binding.generation, at: now)
        guard observation.observedAt <= now, advances(observation) else { throw DeveloperToolsIssue.stale }
        switch observation.state {
        case .serverAcknowledged:
            if outcome != .recoveryRequired { outcome = .serverAcknowledged }
        case .attachmentAcknowledged:
            if outcome != .recoveryRequired { outcome = .attachAcknowledged }
        case .independentlyVerified:
            guard current.state == .succeeded, current.effectCertainty == .confirmed,
                  let receipt = current.completion, receipt.operationID == current.operationID,
                  receipt.attemptID == current.attemptID, receipt.planVersion == current.plan.version else {
                throw DeveloperToolsIssue.unavailable
            }
            outcome = .verified
        case .unknown(let proposed):
            guard matches(proposed, snapshot: current) else { throw DeveloperToolsIssue.stale }
            outcome = .recoveryRequired
        case .invalidated: outcome = .invalidated
        case .failed(let failure):
            issue = DeveloperToolsIssue(failure)
            outcome = current.state.isTerminal && failure.effectCertainty == .unavailable ? .failed : .recoveryRequired
        case .notObserved: break
        }
        observedSession = observation
    }

    private func advances(_ observation: JITObservation) -> Bool {
        guard let previous = observedSession else { return true }
        if observation == previous { return true }
        guard previous.sessionID == observation.sessionID else { return false }
        if previous.sessionGeneration != observation.sessionGeneration {
            return previous.sessionGeneration.rawValue < observation.sessionGeneration.rawValue
        }
        return previous.observedAt < observation.observedAt
    }

    private func matchesPath(_ request: JITRequest, selection: DeveloperToolSelection) -> Bool {
        guard request.protocolKind == selection.protocolKind else { return false }
        if case .server(let origin) = request.executionPath { return origin == selection.server }
        return true
    }

    private func matches(_ plan: RecoveryPlan, snapshot: OperationSnapshot) -> Bool {
        plan.owner == .developerTools && plan.operationID == snapshot.operationID && plan.attemptID == snapshot.attemptID
            && plan.scope == snapshot.scope && plan.generations == snapshot.generations && plan.planVersion == snapshot.plan.version
            && plan.committedRevision == snapshot.revision && plan.effectCertainty == snapshot.effectCertainty
            && plan.effectIDs == Set(snapshot.effects.filter(\.isUnresolved).map(\.intent.effectID))
    }
}
