import ByStoreDomain
import Foundation

/// M11 prepares an exact profile-only renewal after validating the installed executable's
/// signer. The optional full-resign planner is read-only. Choosing its offer returns a
/// separate AppPlan for the usual owner admission, approvals and execution.
public actor ManualAppRefresh {
    public struct Request: Sendable, CustomDebugStringConvertible {
        public let plan: AppPlan
        public let installed: InstalledApplicationRecord
        fileprivate let certificate: CertificateValidationBeforeRefresh.Request

        public init(plan: AppPlan, installed: InstalledApplicationRecord, identity: IdentityReference) throws {
            let selected = ApplicationSelection.installed(id: installed.installedApplicationID, key: installed.key,
                revision: installed.revision)
            guard case .profileRefresh = plan.command, plan.selection.interactionPolicy == .foreground,
                  plan.acquisition == nil, let authorization = plan.provisionPlan?.authorization else {
                throw manualRefreshFailure(.invalidInput, plan)
            }
            guard plan.selection.scope == installed.scope, plan.selection.selectedApplications == [selected],
                  plan.expectedInstalledApplications.count == 1, let expected = plan.expectedInstalledApplications.first,
                  expected.installedApplicationID == installed.installedApplicationID,
                  expected.key == installed.key, expected.revision == installed.revision,
                  expected.originalMainBundleID == installed.originalMainBundleID,
                  expected.signer == installed.signer,
                  Set(expected.extensionBundleIDs) == Set(installed.extensions.map(\.effectiveBundleID)),
                  authorization.identity.identityID == identity.identityID,
                  authorization.identityReport.revision == identity.identityRevision,
                  Self.matchesInstalledTargets(authorization.targets, installed) else {
                throw manualRefreshFailure(.staleGeneration, plan)
            }
            self.plan = plan
            self.installed = installed
            certificate = .init(command: plan.command, operation: plan.identity, selection: plan.selection,
                installed: expected, identity: identity, policy: authorization.identity.policy)
        }

        private static func matchesInstalledTargets(_ targets: [BundleTarget], _ installed: InstalledApplicationRecord) -> Bool {
            guard targets.count == installed.extensions.count + 1,
                  targets.contains(where: {
                      $0.kind == .application && $0.path == installed.mainBundlePath
                          && $0.originalBundleID == installed.originalMainBundleID
                          && $0.effectiveBundleID == installed.key.effectiveBundleID
                  }) else { return false }
            return installed.extensions.allSatisfy { ext in
                targets.contains {
                    $0.kind == .appExtension && $0.path == ext.path && $0.parentPath == ext.parentPath
                        && $0.originalBundleID == ext.originalBundleID && $0.effectiveBundleID == ext.effectiveBundleID
                }
            }
        }

        public var debugDescription: String { "ManualAppRefresh.Request(<redacted>)" }
    }

    /// The decision selects a proposed plan only. The new operation still needs its own
    /// approvals and M17 admission, as it would from the installed app's Full Resign action.
    public struct RepairOffer: Hashable, Sendable, CustomDebugStringConvertible {
        public let decision: DecisionRequest
        public let target: InstalledApplicationExpectation
        public var command: AppCommand { .fullResign }
        fileprivate init(decision: DecisionRequest, target: InstalledApplicationExpectation) {
            self.decision = decision
            self.target = target
        }
        public var debugDescription: String { "ManualAppRefresh.RepairOffer(<redacted>)" }
    }

    public enum RepairAvailability: Sendable, CustomDebugStringConvertible {
        case unavailable
        case offered(RepairOffer)
        case failed(Failure)
        public var debugDescription: String { "ManualAppRefresh.RepairAvailability(<redacted>)" }
    }

    public typealias SignerBlocker = CertificateValidationBeforeRefresh.Blocker

    public enum Result: Sendable, CustomDebugStringConvertible {
        case blocked(SignerBlocker, repair: RepairAvailability)
        case renewed(CommittedOperationEvent, AppInstalledStateSnapshot, [ProfileOnlyRenewal.Confirmation])
        case recoveryRequired(ProfileOnlyRenewal.Recovery, signerBlocker: SignerBlocker?)
        public var debugDescription: String { "ManualAppRefresh.Result(<redacted>)" }
    }

    /// Admit and start the exact frozen plan through the existing M11/M17 journal.
    public typealias Start = @Sendable (AppPlan) async throws -> OperationSnapshot
    /// The existing owner's read-only full-resign planner. Nil means the exact capability
    /// or retained input is unavailable. This call carries no authority to submit a plan.
    public typealias PrepareRepair = @Sendable (SelectionContext) async throws -> AppPlan?

    private struct PendingRepair {
        let request: Request
        let offer: RepairOffer
        let plan: AppPlan
    }

    private let currentSelection: CertificateValidationBeforeRefresh.Current
    private let readInstalled: CertificateValidationBeforeRefresh.ReadInstalled
    private let certificate: CertificateValidationBeforeRefresh
    private let start: Start
    private let currentRenewal: ProfileOnlyRenewal.Current
    private let prepare: ProfileOnlyRenewal.Prepare
    private let perform: ProfileOnlyRenewal.Perform
    private let drain: @Sendable (ProfileOnlyRenewal.Delivery) async throws -> Void
    private let persist: ProfileOnlyRenewal.Persist
    private let publish: ProfileOnlyRenewal.Publish
    private let prepareRepair: PrepareRepair?
    private let clock: any MonotonicClock
    private let date: @Sendable () -> Date
    private var started = false
    private var pendingRepair: PendingRepair?
    private var signerBlocker: SignerBlocker?

    public init(currentSelection: @escaping CertificateValidationBeforeRefresh.Current,
                readInstalled: @escaping CertificateValidationBeforeRefresh.ReadInstalled,
                identities: any IdentitiesPort, evaluator: any CertificateStatusEvaluationPort,
                start: @escaping Start, currentRenewal: @escaping ProfileOnlyRenewal.Current,
                prepare: @escaping ProfileOnlyRenewal.Prepare, perform: @escaping ProfileOnlyRenewal.Perform,
                drain: @escaping @Sendable (ProfileOnlyRenewal.Delivery) async throws -> Void,
                persist: @escaping ProfileOnlyRenewal.Persist, publish: @escaping ProfileOnlyRenewal.Publish,
                prepareRepair: PrepareRepair? = nil, clock: any MonotonicClock, date: @escaping @Sendable () -> Date) {
        self.currentSelection = currentSelection
        self.readInstalled = readInstalled
        self.certificate = CertificateValidationBeforeRefresh(current: currentSelection, readInstalled: readInstalled,
            identities: identities, evaluator: evaluator, clock: clock, now: date)
        self.start = start
        self.currentRenewal = currentRenewal
        self.prepare = prepare
        self.perform = perform
        self.drain = drain
        self.persist = persist
        self.publish = publish
        self.prepareRepair = prepareRepair
        self.clock = clock
        self.date = date
    }

    public func execute(_ request: Request) async throws -> Result {
        try check(request.plan)
        guard !started else { throw manualRefreshFailure(.unavailable, request.plan) }
        started = true

        let evaluated: CertificateValidationBeforeRefresh.Result
        do {
            evaluated = try await certificate.evaluate(request.certificate)
            try check(request.plan)
        } catch { throw normalized(error, plan: request.plan) }
        switch evaluated {
        case .blocked(let blocker):
            return .blocked(blocker, repair: await offerRepair(request, blocker: blocker))
        case .ready(let admission):
            let chosen = request.plan.provisionPlan?.authorization.identity
            guard let signer = request.installed.signer, signer.identityID == chosen?.identityID,
                  signer.signingKey == chosen?.signingKey else {
                return .blocked(.signerChanged, repair: await offerRepair(request, blocker: .signerChanged))
            }
            return try await renew(request, admission: admission)
        }
    }

    private func renew(_ request: Request, admission: CertificateValidationBeforeRefresh.Admission) async throws -> Result {
        let journal: OperationSnapshot
        do { journal = try await start(request.plan) }
        catch { throw normalized(error, plan: request.plan, fallback: .unknownOutcome) }
        guard journal.executionMode == .normal else { throw manualRefreshFailure(.staleGeneration, request.plan) }
        let input = try ProfileOnlyRenewal.Request(plan: request.plan, previous: request.installed, journal: journal)
        let renewal = ProfileOnlyRenewal(prepare: prepare, current: { [self] input in
            try await currentRenewal(input)
            try await requireSigner(admission, request: request)
        }, perform: perform, drain: drain, persist: persist, publish: publish, clock: clock, date: date)
        switch try await renewal.execute(input) {
        case .committed(let event, let state, let confirmations):
            return .renewed(event, state, confirmations)
        case .recoveryRequired(let recovery):
            // An admitted attempt retains its journal and any confirmed profile observations.
            // A new plan must wait for the owner to resolve this attempt.
            return .recoveryRequired(recovery, signerBlocker: signerBlocker)
        }
    }

    private func requireSigner(_ admission: CertificateValidationBeforeRefresh.Admission, request: Request) async throws {
        if case .blocked(let blocker) = try await certificate.revalidate(admission, for: request.certificate) {
            signerBlocker = blocker
            let code: FailureCode = blocker == .signerChanged ? .staleGeneration : .unavailable
            throw manualRefreshFailure(code, request.plan)
        }
    }

    private func offerRepair(_ request: Request, blocker: SignerBlocker) async -> RepairAvailability {
        guard blocker != .installedCopyUnavailable, let prepareRepair,
              request.installed.artifactID != nil, request.installed.manifestID != nil else { return .unavailable }
        do {
            try await requireCurrent(request)
            let alternative = try await prepareRepair(request.plan.selection)
            try await requireCurrent(request)
            guard let alternative else { return .unavailable }
            try validateRepair(alternative, for: request)
            let original = request.plan.identity
            let decision = try DecisionRequest(id: .init(UUID()), operationID: original.operationID,
                attemptID: original.attemptID, generations: request.plan.selection.generations,
                deadline: request.plan.selection.deadline, choices: [.approve, .reject])
            let offer = RepairOffer(decision: decision, target: request.certificate.installed)
            pendingRepair = PendingRepair(request: request, offer: offer, plan: alternative)
            return .offered(offer)
        } catch { return .failed(normalized(error, plan: request.plan)) }
    }

    /// A valid decline consumes the offer and returns nil. Approval selects the already
    /// prepared plan after an exact current-slot read. No signer or device effect runs here.
    public func selectRepair(_ offer: RepairOffer, answer: DecisionAnswer) async throws -> AppPlan? {
        guard let pending = pendingRepair, pending.offer == offer else {
            throw Failure(classification: .init(domain: .authorization, code: .userRejected, phase: .awaitingDecision,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none),
                operationID: offer.decision.operationID, attemptID: offer.decision.attemptID)
        }
        let refresh = pending.request.plan
        try check(refresh)
        let choice: DecisionChoice
        do {
            choice = try offer.decision.validate(answer, in: .init(operationID: refresh.operationID,
                attemptID: refresh.attemptID, generations: refresh.selection.generations), at: clock.now())
        } catch { throw manualRefreshFailure(.staleGeneration, refresh) }
        pendingRepair = nil
        guard choice == .approve else { return nil }
        do {
            try await requireCurrent(pending.request)
            try validateRepair(pending.plan, for: pending.request)
            return pending.plan
        } catch { throw normalized(error, plan: refresh) }
    }

    private func requireCurrent(_ request: Request) async throws {
        try check(request.plan)
        let current = try await currentSelection(request.plan.identity)
        try check(request.plan)
        guard current == request.plan.selection else { throw manualRefreshFailure(.staleGeneration, request.plan) }
        let installed = try await readInstalled(request.certificate)
        try check(request.plan)
        guard installed == request.installed,
              try await currentSelection(request.plan.identity) == current else {
            throw manualRefreshFailure(.staleGeneration, request.plan)
        }
        try check(request.plan)
    }

    private func validateRepair(_ plan: AppPlan, for request: Request) throws {
        let original = request.plan
        guard plan.command == .fullResign, plan.selection == original.selection,
              plan.expectedInstalledApplications == original.expectedInstalledApplications,
              plan.operationID != original.operationID, plan.attemptID != original.attemptID,
              plan.operationPlan.requestID != original.operationPlan.requestID,
              plan.inputArtifact?.id == request.installed.artifactID, plan.manifest?.id == request.installed.manifestID,
              plan.signingArtifact == nil else {
            throw manualRefreshFailure(.staleGeneration, original)
        }
        try check(plan)
    }

    private func check(_ plan: AppPlan) throws {
        try plan.validate(currentScope: plan.selection.scope, currentSelections: plan.selection.selectedApplications,
            currentConfigurationRevision: plan.selection.configurationRevision, currentGenerations: plan.selection.generations,
            currentInstalledRevisions: Dictionary(uniqueKeysWithValues: plan.expectedInstalledApplications.map {
                ($0.installedApplicationID, $0.revision)
            }), consumedDecisionIDs: [], at: clock.now())
    }

    private func normalized(_ error: any Error, plan: AppPlan, fallback: FailureCode = .backendFailure) -> Failure {
        let code: FailureCode = error is CancellationError && fallback != .unknownOutcome ? .cancelled : fallback
        let value = Failure.normalized(error, as: manualRefreshFailure(code, plan).classification)
        return Failure(classification: value.classification, operationID: plan.operationID, attemptID: plan.attemptID,
            scope: plan.selection.scope, backendCode: value.backendCode)
    }
}

private func manualRefreshFailure(_ code: FailureCode, _ plan: AppPlan) -> Failure {
    let uncertain = code == .unknownOutcome
    let cancelled = code == .cancelled
    return Failure(classification: .init(domain: cancelled || code == .deadlineExceeded ? .cancellation : .application,
        code: code, phase: .validating, retry: uncertain ? .afterReconciliation : .never,
        effectCertainty: uncertain ? .unknown : cancelled ? .cancelled : .unavailable,
        recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: plan.operationID, attemptID: plan.attemptID, scope: plan.selection.scope)
}
