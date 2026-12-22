import Dispatch
import Foundation
import ByStoreDomain

public enum AppShellRestorationStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case none
    case available(ConfigSnapshotID)
    case stale
    case unavailable(FailureCode)

    public var description: String { "AppShellRestorationStatus(<redacted>)" }
    public var debugDescription: String { description }
}

public enum AppShellRecoveryStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case complete
    case pending
    case unavailable(FailureCode)

    public var description: String { "AppShellRecoveryStatus(<redacted>)" }
    public var debugDescription: String { description }
}

/// A read-only M01 launch projection. The configuration body and private identifiers are not
/// exposed; consumers receive only its immutable revision and redacted lifecycle decisions.
public struct AppShellLifecycleSnapshot: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let launchReason: LaunchReason
    public let configurationSnapshotID: ConfigSnapshotID
    public let launchState: M01LaunchState
    public let firstLaunchIdentity: FirstLaunchIdentityObservation
    public let onboardingSteps: [OnboardingStep]
    public let restoration: AppShellRestorationStatus
    public let recovery: AppShellRecoveryStatus
    public let recoveryReport: ResourceRecoveryReport
    public let scenePhase: AppScenePhase

    fileprivate init(
        launchReason: LaunchReason,
        configurationSnapshotID: ConfigSnapshotID,
        launchState: M01LaunchState,
        firstLaunchIdentity: FirstLaunchIdentityObservation,
        onboardingSteps: [OnboardingStep],
        restoration: AppShellRestorationStatus,
        recovery: AppShellRecoveryStatus,
        recoveryReport: ResourceRecoveryReport,
        scenePhase: AppScenePhase
    ) {
        self.launchReason = launchReason
        self.configurationSnapshotID = configurationSnapshotID
        self.launchState = launchState
        self.firstLaunchIdentity = firstLaunchIdentity
        self.onboardingSteps = onboardingSteps
        self.restoration = restoration
        self.recovery = recovery
        self.recoveryReport = recoveryReport
        self.scenePhase = scenePhase
    }

    public var description: String { "AppShellLifecycleSnapshot(<redacted>)" }
    public var debugDescription: String { description }
}

/// The result of an M01 owner mutation committed by the existing M02 compare-and-swap boundary.
public struct AppShellLifecycleMutation: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let configurationSnapshotID: ConfigSnapshotID
    public let launchState: M01LaunchState

    fileprivate init(configurationSnapshotID: ConfigSnapshotID, launchState: M01LaunchState) {
        self.configurationSnapshotID = configurationSnapshotID
        self.launchState = launchState
    }

    public var description: String { "AppShellLifecycleMutation(<redacted>)" }
    public var debugDescription: String { description }
}

/// M01 lifecycle owner over the immutable M02 configuration port and its narrow launch-state
/// persistence operation. It does not own routes, UI, recovery registration, or recovery effects.
public actor AppShellLifecycle: CustomStringConvertible, CustomDebugStringConvertible {
    nonisolated let installationID: InstallationID
    private let installationScope: SettingScope
    private let configuration: any ConfigurationPort
    private let launchStatePersistence: any M01LaunchStatePersistencePort
    private let identityHygiene: FirstLaunchIdentityHygiene
    private let recoveryCoordinator: any ResourceRecoveryCoordinatorPort
    nonisolated let clock: any MonotonicClock
    private let now: @Sendable () -> Date
    private let makeOperationID: @Sendable () -> UUID
    private let operationLifetime: TimeInterval
    private let recoveryLifetimeNanoseconds: UInt64
    private var scenePhase: AppScenePhase = .inactive
    private var activeBootstrapOperationID: UUID?

    public init(
        installationID: InstallationID,
        configuration: any ConfigurationPort,
        launchStatePersistence: any M01LaunchStatePersistencePort,
        launchVault: any LaunchVaultObservationPort,
        recoveryCoordinator: any ResourceRecoveryCoordinatorPort,
        clock: (any MonotonicClock)? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        makeOperationID: @escaping @Sendable () -> UUID = UUID.init,
        operationLifetime: TimeInterval = 30,
        recoveryLifetimeNanoseconds: UInt64 = 30_000_000_000
    ) throws {
        guard operationLifetime.isFinite, operationLifetime > 0,
              recoveryLifetimeNanoseconds > 0 else {
            throw AppShellLifecycleFailure.make(.invalidInput)
        }
        self.installationID = installationID
        installationScope = try SettingScope(installationID: installationID)
        self.configuration = configuration
        self.launchStatePersistence = launchStatePersistence
        self.recoveryCoordinator = recoveryCoordinator
        let clock = clock ?? AppShellLifecycleClock()
        self.clock = clock
        identityHygiene = FirstLaunchIdentityHygiene(vault: launchVault, clock: clock,
                                                    lifetimeNanoseconds: recoveryLifetimeNanoseconds)
        self.now = now
        self.makeOperationID = makeOperationID
        self.operationLifetime = operationLifetime
        self.recoveryLifetimeNanoseconds = recoveryLifetimeNanoseconds
    }

    /// Reads installation-bound M02 state and observes the private M17 vault before initializing
    /// an absent first-launch marker. Recovery and exact last-good validation run independently
    /// on each boot. Onboarding completion never confers readiness.
    public func bootstrap(_ launch: LaunchInput) async throws -> AppShellLifecycleSnapshot {
        try await bootstrap(launch, before: nil)
    }

    public func resume() async throws -> AppShellLifecycleSnapshot {
        try await bootstrap(LaunchInput(sceneReason: .sceneConnection))
    }

    /// The startup owner supplies the same absolute deadline across storage and lifecycle reads.
    func bootstrap(_ launch: LaunchInput, before deadline: MonotonicDeadline?) async throws -> AppShellLifecycleSnapshot {
        try checkCancellation()
        let operationID = UUID()
        activeBootstrapOperationID = operationID
        let snapshot = try await performBootstrap(launch, operationID: operationID, deadline: deadline)
        try checkBootstrapOperation(operationID, before: deadline)
        return snapshot
    }

    private func performBootstrap(
        _ launch: LaunchInput,
        operationID: UUID,
        deadline: MonotonicDeadline?
    ) async throws -> AppShellLifecycleSnapshot {
        try checkBootstrapOperation(operationID, before: deadline)
        var current = try await configuration.snapshot(installationScope)
        try checkBootstrapOperation(operationID, before: deadline)
        try validateInstallationSnapshot(current)

        let identity = try await identityHygiene.observe(current, operationID: OperationID(operationID))
        try checkBootstrapOperation(operationID, before: deadline)

        if identity.isFirstLaunch {
            let previous = current.applicationLaunchState
            let initial = try M01LaunchState(
                firstLaunch: now(),
                hasCompletedOnboarding: previous?.hasCompletedOnboarding ?? false,
                lastGoodScope: previous?.lastGoodScope
            )
            current = try await persist(initial, basedOn: current.id)
            // A committed marker remains durable if this observer retires before recovery.
            try checkBootstrapOperation(operationID, before: deadline)
        }

        // Resolve the historical reference before recovery, then revalidate it before delivery.
        let reference = current.applicationLaunchState?.lastGoodScope
        if let reference {
            _ = try await restorationStatus(for: reference)
            try checkBootstrapOperation(operationID, before: deadline)
            let confirmed = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID, before: deadline)
            try checkUnchangedBootstrapSnapshot(current, confirmed)
        }

        let report: ResourceRecoveryReport
        do {
            let recoveryLimit = try MonotonicDeadline.after(nanoseconds: recoveryLifetimeNanoseconds, using: clock)
            let recoveryDeadline = deadline.map { $0.instant < recoveryLimit.instant ? $0 : recoveryLimit }
                ?? recoveryLimit
            try checkBootstrapOperation(operationID, before: recoveryDeadline)
            report = try await recoveryCoordinator.recover(
                ResourceRecoveryRequest(installationID: installationID, deadline: recoveryDeadline)
            )
            try checkBootstrapOperation(operationID, before: recoveryDeadline)
        } catch {
            // A stale or cancelled bootstrap must not use a recovery result or start another read.
            try checkBootstrapOperation(operationID, before: deadline)
            if let failure = error as? Failure, failure.code == .cancelled { throw failure }
            if error is CancellationError {
                throw AppShellLifecycleFailure.make(.cancelled, scope: installationScope.identity)
            }
            let code = (error as? Failure)?.code ?? .unavailable
            let fresh = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID, before: deadline)
            try checkUnchangedBootstrapSnapshot(current, fresh)
            return try lifecycleSnapshot(
                launch,
                current: fresh,
                identity: identity,
                restoration: .unavailable(code),
                recovery: .unavailable(code),
                report: try emptyRecoveryReport(coverage: .incomplete(.unavailable))
            )
        }

        guard report.installationID == installationID else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
        let recoveryStatus: AppShellRecoveryStatus = report.isPendingRecovery ? .pending : .complete

        var fresh = try await configuration.snapshot(installationScope)
        try checkBootstrapOperation(operationID, before: deadline)
        try checkUnchangedBootstrapSnapshot(current, fresh)
        let restoration = try await restorationStatus(for: reference)
        try checkBootstrapOperation(operationID, before: deadline)
        if reference != nil {
            // The target read suspended. Confirm the installation snapshot still binds this result.
            let confirmed = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID, before: deadline)
            try checkUnchangedBootstrapSnapshot(current, confirmed)
            fresh = confirmed
        }
        return try lifecycleSnapshot(
            launch,
            current: fresh,
            identity: identity,
            restoration: restoration,
            recovery: recoveryStatus,
            report: report
        )
    }

    /// Completing onboarding is one M01 metadata transaction. It does not claim that setup
    /// prerequisites, installation, authorization, or recovery are ready.
    public func completeOnboarding(
        expectedSnapshotID: ConfigSnapshotID
    ) async throws -> AppShellLifecycleMutation {
        try await changeOnboardingCompletion(true, expectedSnapshotID: expectedSnapshotID, before: nil)
    }

    /// Reads P01 in isolation. Returning to the flow must not call bootstrap, observe the
    /// Vault, or run the recovery coordinator a second time.
    func readOnboardingCompletion() async throws -> OnboardingCompletion {
        try checkCancellation()
        let current = try await configuration.snapshot(installationScope)
        try checkCancellation()
        try validateInstallationSnapshot(current)
        guard let state = current.applicationLaunchState else {
            throw AppShellLifecycleFailure.make(.unavailable, scope: installationScope.identity)
        }
        return OnboardingCompletion(snapshotID: current.id, isComplete: state.hasCompletedOnboarding)
    }

    func changeOnboardingCompletion(
        _ isComplete: Bool, expectedSnapshotID: ConfigSnapshotID, before deadline: MonotonicDeadline?
    ) async throws -> AppShellLifecycleMutation {
        try checkLifecycleDeadline(deadline)
        let current = try await configuration.snapshot(installationScope)
        try checkLifecycleDeadline(deadline)
        try checkSameSnapshot(expectedSnapshotID, current)
        let previous = current.applicationLaunchState
        let next = try M01LaunchState(
            firstLaunch: previous?.firstLaunch,
            hasCompletedOnboarding: isComplete,
            lastGoodScope: previous?.lastGoodScope
        )
        let committed = try await persist(next, basedOn: current.id, before: deadline)
        return AppShellLifecycleMutation(configurationSnapshotID: committed.id, launchState: next)
    }

    /// Records only a same-installation, non-global snapshot that M02 currently returns at the
    /// exact requested revision. Later changes leave this historical reference intact; bootstrap
    /// reports it stale and never treats it as live authority.
    public func recordLastGoodScope(
        _ targetScope: SettingScope,
        expectedTargetSnapshotID: ConfigSnapshotID,
        expectedInstallationSnapshotID: ConfigSnapshotID
    ) async throws -> AppShellLifecycleMutation {
        try checkCancellation()
        guard targetScope.kind != .global,
              targetScope.identity.installationID == installationID,
              expectedTargetSnapshotID.scope == targetScope.identity,
              expectedInstallationSnapshotID.scope == installationScope.identity else {
            throw AppShellLifecycleFailure.make(.invalidInput, scope: installationScope.identity)
        }
        let target = try await configuration.snapshot(targetScope)
        try checkCancellation()
        try checkSameSnapshot(expectedTargetSnapshotID, target)
        guard target.revision.rawValue > 0 else {
            throw AppShellLifecycleFailure.make(.staleGeneration, scope: targetScope.identity)
        }
        let current = try await configuration.snapshot(installationScope)
        try checkCancellation()
        try checkSameSnapshot(expectedInstallationSnapshotID, current)

        let previous = current.applicationLaunchState
        let reference = try M01LastGoodScope(
            settingScope: targetScope,
            schemaVersion: target.schemaVersion,
            revision: target.revision
        )
        let next = try M01LaunchState(
            firstLaunch: previous?.firstLaunch,
            hasCompletedOnboarding: previous?.hasCompletedOnboarding ?? false,
            lastGoodScope: reference
        )
        let committed = try await persist(next, basedOn: current.id)
        return AppShellLifecycleMutation(configurationSnapshotID: committed.id, launchState: next)
    }

    /// Scene state is process-local and never persisted as a preference or owner record.
    public func transition(_ phase: AppScenePhase) {
        scenePhase = phase
    }

    private func persist(
        _ state: M01LaunchState, basedOn snapshotID: ConfigSnapshotID, before deadline: MonotonicDeadline? = nil
    ) async throws -> ConfigSnapshot {
        try checkCancellation()
        let lifetime: TimeInterval
        if let deadline {
            let time = clock.now().uptimeNanoseconds
            guard time < deadline.instant.uptimeNanoseconds else {
                throw AppShellLifecycleFailure.make(.deadlineExceeded, scope: installationScope.identity)
            }
            lifetime = min(operationLifetime, TimeInterval(deadline.instant.uptimeNanoseconds - time) / 1_000_000_000)
        } else {
            lifetime = operationLifetime
        }
        let expectedRevision: ConfigurationRevision
        do {
            expectedRevision = try snapshotID.revision.successor()
        } catch {
            throw AppShellLifecycleFailure.make(.invariantViolation, scope: installationScope.identity)
        }
        let currentDate = now()
        guard currentDate.timeIntervalSinceReferenceDate.isFinite else {
            throw AppShellLifecycleFailure.make(.invalidInput, scope: installationScope.identity)
        }
        let context = try FrozenContext(
            operationID: OperationID(makeOperationID()),
            scope: installationScope.identity,
            configurationRevision: snapshotID.revision,
            generations: ContextGenerations(),
            deadline: OperationDeadline(instant: currentDate.addingTimeInterval(lifetime)),
            interactionPolicy: .backgroundReadOnly
        )
        let committed = try await launchStatePersistence.persistApplicationLaunchState(
            state,
            installationScope: installationScope,
            expectedSnapshotID: snapshotID,
            context: context
        )
        try validateInstallationSnapshot(committed)
        guard committed.schemaVersion == snapshotID.schemaVersion, committed.revision == expectedRevision,
              committed.applicationLaunchState == state else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
        return committed
    }

    private func restorationStatus(for reference: M01LastGoodScope?) async throws -> AppShellRestorationStatus {
        guard let reference else { return .none }
        guard reference.settingScope.kind != .global,
              reference.settingScope.identity.installationID == installationID else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
        do {
            let target = try await configuration.snapshot(reference.settingScope)
            try checkCancellation()
            return target.id == reference.snapshotID ? .available(target.id) : .stale
        } catch let failure as Failure where failure.code == .cancelled {
            throw failure
        } catch let failure as Failure where failure.code == .staleGeneration {
            return .stale
        } catch let failure as Failure {
            return .unavailable(failure.code)
        } catch {
            return .unavailable(.unavailable)
        }
    }

    private func lifecycleSnapshot(
        _ launch: LaunchInput,
        current: ConfigSnapshot,
        identity: FirstLaunchIdentityObservation,
        restoration: AppShellRestorationStatus,
        recovery: AppShellRecoveryStatus,
        report: ResourceRecoveryReport
    ) throws -> AppShellLifecycleSnapshot {
        guard let state = current.applicationLaunchState else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
        let steps: [OnboardingStep] = state.hasCompletedOnboarding ? [] : OnboardingStep.allCases
        return AppShellLifecycleSnapshot(
            launchReason: launch.sceneReason,
            configurationSnapshotID: current.id,
            launchState: state,
            firstLaunchIdentity: identity,
            onboardingSteps: steps,
            restoration: restoration,
            recovery: recovery,
            recoveryReport: report,
            scenePhase: scenePhase
        )
    }

    private func validateInstallationSnapshot(_ snapshot: ConfigSnapshot) throws {
        guard snapshot.scope == installationScope,
              snapshot.id.scope == installationScope.identity else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
    }

    private func checkLifecycleDeadline(_ deadline: MonotonicDeadline?) throws {
        try checkCancellation()
        if let deadline, deadline.isExpired(at: clock.now()) {
            throw AppShellLifecycleFailure.make(.deadlineExceeded, scope: installationScope.identity)
        }
    }

    private func checkBootstrapOperation(_ operationID: UUID, before deadline: MonotonicDeadline?) throws {
        try checkCancellation()
        guard activeBootstrapOperationID == operationID else {
            throw AppShellLifecycleFailure.make(.staleGeneration, scope: installationScope.identity)
        }
        if let deadline, deadline.isExpired(at: clock.now()) {
            throw AppShellLifecycleFailure.make(.deadlineExceeded, scope: installationScope.identity)
        }
    }

    private func checkUnchangedBootstrapSnapshot(_ expected: ConfigSnapshot, _ actual: ConfigSnapshot) throws {
        try checkSameSnapshot(expected.id, actual)
        guard actual == expected else {
            throw AppShellLifecycleFailure.make(.integrityFailure, scope: installationScope.identity)
        }
    }

    private func checkSameSnapshot(_ expected: ConfigSnapshotID, _ actual: ConfigSnapshot) throws {
        guard actual.id == expected, actual.scope.identity == expected.scope else {
            throw AppShellLifecycleFailure.make(.staleGeneration, scope: expected.scope)
        }
    }

    private func checkCancellation() throws {
        guard !Task.isCancelled else {
            throw AppShellLifecycleFailure.make(.cancelled, scope: installationScope.identity)
        }
    }

    private func emptyRecoveryReport(coverage: ResourceRecoveryReport.Coverage) throws -> ResourceRecoveryReport {
        // Failure to obtain a report is explicitly represented as incomplete. This empty summary
        // is never interpreted as an all-clear recovery result.
        try ResourceRecoveryReport(
            installationID: installationID,
            coverage: coverage,
            findings: [],
            omittedFindingCount: 0
        )
    }

    nonisolated public var description: String { "AppShellLifecycle(<redacted>)" }
    nonisolated public var debugDescription: String { "AppShellLifecycle(<redacted>)" }
}

private struct AppShellLifecycleClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private enum AppShellLifecycleFailure {
    static func make(
        _ code: FailureCode,
        operationID: OperationID? = nil,
        scope: Scope? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: code == .cancelled ? .cancellation : .application,
                code: code,
                phase: .observing,
                retry: code == .staleGeneration ? .safeRead : .userAction,
                effectCertainty: .unavailable,
                recoveryAction: code == .staleGeneration ? .retrySafeRead : .repairConfiguration
            ),
            operationID: operationID,
            scope: scope
        )
    }
}
