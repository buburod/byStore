import ByStoreDomain
import Foundation

/// A device removal stays distinct from a request to forget a tracked record.
public struct DeviceUninstallIntent: Sendable, CustomDebugStringConvertible {
    public let plan: AppPlan
    public let command: DeviceCommand
    public let lease: DeviceLease
    public let effect: EffectIntent
    public let journal: OperationSnapshot

    public init(plan: AppPlan, command: DeviceCommand, lease: DeviceLease,
                effect: EffectIntent, journal: OperationSnapshot) throws {
        guard plan.command == .remove, plan.expectedInstalledApplications.count == 1,
              let expected = plan.expectedInstalledApplications.first,
              case .removeApplication(let application, let prior) = command,
              application == expected.key,
              case .present(let revision, _) = prior, revision == expected.revision.rawValue,
              plan.operationPlan == journal.plan, plan.attemptID == journal.attemptID,
              journal.state == .running, journal.executionMode == .normal, !journal.cancellationRequested,
              journal.effects.contains(where: { $0.intent == effect && $0.status == .intended }),
              effect.kind == .deviceRemove, effect.operationID == journal.operationID,
              effect.attemptID == journal.attemptID else {
            throw removalFailure(.invalidInput, plan)
        }
        self.plan = plan
        self.command = command
        self.lease = lease
        self.effect = effect
        self.journal = journal
    }

    public var debugDescription: String { "DeviceUninstallIntent(<redacted>)" }
}

/// M11 composes the existing selected-device completion with independently
/// authorized M12 backup and M02/M08 customization cleanup. It writes no files.
public actor DeleteAppFromDevice {
    public enum Cleanup: String, Sendable, CaseIterable { case backup, customizations }

    /// The cleanup owner returns its durable, independently checked revision.
    /// This correlation value confers no deletion or configuration authority.
    public struct CleanupReceipt: Sendable, CustomDebugStringConvertible {
        public let kind: Cleanup
        public let operation: OperationIdentity
        public let application: InstalledApplicationRevisionBinding
        public let scope: Scope
        public let generations: ContextGenerations
        public let configurationRevision: ConfigurationRevision
        public let storeRevision: StoreRevision
        public let evidence: RedactedEvidence

        public init(kind: Cleanup, operation: OperationIdentity, application: InstalledApplicationRevisionBinding,
                    scope: Scope, generations: ContextGenerations, configurationRevision: ConfigurationRevision,
                    storeRevision: StoreRevision, evidence: RedactedEvidence) {
            self.kind = kind
            self.operation = operation
            self.application = application
            self.scope = scope
            self.generations = generations
            self.configurationRevision = configurationRevision
            self.storeRevision = storeRevision
            self.evidence = evidence
        }
        public var debugDescription: String { "RemovalCleanupReceipt(<redacted>)" }
    }

    public enum CleanupResult: Sendable {
        case confirmed(CleanupReceipt)
        case unresolved(Cleanup, Failure, CleanupReceipt?)
        case notRequested(Cleanup)
        case deferred(Cleanup)
    }

    public enum Result: Sendable, CustomDebugStringConvertible {
        case deviceUncertain(InstallationProxyCompletion.Recovery)
        case removed(CommittedOperationEvent, AppInstalledStateSnapshot, [CleanupResult])
        public var debugDescription: String { "DeleteAppFromDevice.Result(<redacted>)" }
    }

    public typealias Current = @Sendable (DeviceUninstallIntent) async throws -> Void
    public typealias CleanupOwner = @Sendable (Cleanup, DeviceUninstallIntent, CommittedOperationEvent) async throws -> CleanupReceipt

    private let configuration: any ConfigurationPort
    private let device: InstallationProxyCompletion
    private let current: Current
    private let cleanup: CleanupOwner
    private let clock: any MonotonicClock
    private var consumed = false

    public init(configuration: any ConfigurationPort, device: InstallationProxyCompletion,
                current: @escaping Current, cleanup: @escaping CleanupOwner, clock: any MonotonicClock) {
        self.configuration = configuration
        self.device = device
        self.current = current
        self.cleanup = cleanup
        self.clock = clock
    }

    public func execute(_ intent: DeviceUninstallIntent) async throws -> Result {
        do { return try await perform(intent) }
        catch {
            throw Failure.normalized(error, as: removalFailure(.backendFailure, intent.plan, phase: .validating).classification,
                operationID: intent.plan.operationID, attemptID: intent.plan.attemptID, scope: intent.plan.selection.scope)
        }
    }

    private func perform(_ intent: DeviceUninstallIntent) async throws -> Result {
        guard !consumed else { throw removalFailure(.unavailable, intent.plan) }
        consumed = true
        try await check(intent)
        let global = try SettingScope(identity: Scope(installationID: intent.plan.selection.scope.installationID))
        let snapshot = try await configuration.snapshot(global)
        try await check(intent)
        let frozen = try M11GlobalConfiguration(snapshot: snapshot, expectedScope: global,
            expectedRevision: intent.plan.selection.configurationRevision)
        let outcome = try await device.complete(command: intent.command, lease: intent.lease,
                                                 effect: intent.effect, journal: intent.journal)
        switch outcome {
        case .recoveryRequired(let recovery):
            // An unconfirmed uninstall cannot authorize backup or cache deletion.
            return .deviceUncertain(recovery)
        case .committed(let event, let installed):
            guard let terminal = event.terminalSnapshot, terminal.plan == intent.plan.operationPlan,
                  terminal.attemptID == intent.plan.attemptID, terminal.state == .succeeded,
                  !terminal.hasUnresolvedEffects, terminal.effectCertainty == .confirmed,
                  installed.scope == intent.plan.selection.scope, installed.generations == intent.plan.selection.generations,
                  installed.key == intent.plan.expectedInstalledApplications[0].key, installed.presence == .absent,
                  installed.evidence.level == .independentlyObserved || installed.evidence.level == .cryptographicallyVerified else {
                throw removalFailure(.integrityFailure, intent.plan, uncertain: true)
            }
            var results: [CleanupResult] = []
            for kind in Cleanup.allCases {
                if kind == .customizations && !frozen.isClearCustomizationsOnUninstallEnabled {
                    results.append(.notRequested(kind))
                    continue
                }
                var receipt: CleanupReceipt?
                var verified = false
                do {
                    try await check(intent)
                    let value = try await cleanup(kind, intent, event)
                    receipt = value
                    try validate(value, kind: kind, intent: intent)
                    verified = true
                    try await check(intent)
                    results.append(.confirmed(value))
                } catch {
                    let failure = normalized(error, intent)
                    if verified, let receipt, failure.code == .cancelled {
                        results.append(.confirmed(receipt))
                    } else { results.append(.unresolved(kind, failure, receipt)) }
                    // Preserve known and uncertain outcomes and start no later cleanup.
                    for later in Cleanup.allCases.drop(while: { $0 != kind }).dropFirst() {
                        results.append(later == .customizations && !frozen.isClearCustomizationsOnUninstallEnabled
                            ? .notRequested(later) : .deferred(later))
                    }
                    break
                }
            }
            return .removed(event, installed, results)
        }
    }

    private func validate(_ receipt: CleanupReceipt, kind: Cleanup, intent: DeviceUninstallIntent) throws {
        let plan = intent.plan
        let expected = plan.expectedInstalledApplications[0]
        guard receipt.kind == kind, receipt.scope == plan.selection.scope,
              receipt.generations == plan.selection.generations,
              receipt.operation == plan.identity,
              receipt.application == InstalledApplicationRevisionBinding(installedApplicationID: expected.installedApplicationID,
                  key: expected.key, revision: expected.revision),
              receipt.configurationRevision == plan.selection.configurationRevision,
              receipt.storeRevision.scope.installationID == plan.selection.scope.installationID,
              receipt.evidence.level == .independentlyObserved || receipt.evidence.level == .cryptographicallyVerified else {
            throw removalFailure(.staleGeneration, plan, uncertain: true)
        }
    }

    private func check(_ intent: DeviceUninstallIntent) async throws {
        if Task.isCancelled { throw removalFailure(.cancelled, intent.plan) }
        guard !intent.plan.selection.deadline.isExpired(at: clock.now()) else { throw removalFailure(.deadlineExceeded, intent.plan) }
        try await current(intent)
        if Task.isCancelled { throw removalFailure(.cancelled, intent.plan) }
        guard !intent.plan.selection.deadline.isExpired(at: clock.now()) else { throw removalFailure(.deadlineExceeded, intent.plan) }
    }

    private func normalized(_ error: Error, _ intent: DeviceUninstallIntent) -> Failure {
        error as? Failure ?? removalFailure(error is CancellationError ? .cancelled : .unknownOutcome, intent.plan, uncertain: true)
    }
}

private func removalFailure(_ code: FailureCode, _ plan: AppPlan, uncertain: Bool = false,
                            phase: FailurePhase = .cleaning) -> Failure {
    Failure(classification: .init(domain: code == .cancelled || code == .deadlineExceeded ? .cancellation : .application,
        code: code, phase: phase, retry: uncertain ? .afterReconciliation : .never,
        effectCertainty: uncertain ? .unknown : .unavailable, recoveryAction: uncertain ? .reconcileEffect : .none),
        operationID: plan.operationPlan.operationID, attemptID: plan.attemptID, scope: plan.selection.scope)
}
