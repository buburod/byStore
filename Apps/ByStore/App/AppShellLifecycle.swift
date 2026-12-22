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
    private let installationID: InstallationID
    private let installationScope: SettingScope
    private let configuration: any ConfigurationPort
    private let launchStatePersistence: any M01LaunchStatePersistencePort
    private let identityHygiene: FirstLaunchIdentityHygiene
    private let recoveryCoordinator: any ResourceRecoveryCoordinatorPort
    private let clock: any MonotonicClock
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
        let operationID = try beginBootstrapOperation()
        let snapshot = try await performBootstrap(launch, operationID: operationID)
        try checkBootstrapOperation(operationID)
        return snapshot
    }

    public func resume() async throws -> AppShellLifecycleSnapshot {
        let operationID = try beginBootstrapOperation()
        let snapshot = try await performBootstrap(
            LaunchInput(sceneReason: .sceneConnection),
            operationID: operationID
        )
        try checkBootstrapOperation(operationID)
        return snapshot
    }

    private func performBootstrap(
        _ launch: LaunchInput,
        operationID: UUID
    ) async throws -> AppShellLifecycleSnapshot {
        try checkBootstrapOperation(operationID)
        var current = try await configuration.snapshot(installationScope)
        try checkBootstrapOperation(operationID)
        try validateInstallationSnapshot(current)

        let identity = try await identityHygiene.observe(current, operationID: OperationID(operationID))
        try checkBootstrapOperation(operationID)

        if identity.isFirstLaunch {
            let previous = current.applicationLaunchState
            let initial = try M01LaunchState(
                firstLaunch: now(),
                hasCompletedOnboarding: previous?.hasCompletedOnboarding ?? false,
                lastGoodScope: previous?.lastGoodScope
            )
            current = try await persist(initial, basedOn: current.id)
            // A committed marker remains durable if this observer retires before recovery.
            try checkBootstrapOperation(operationID)
        }

        let report: ResourceRecoveryReport
        do {
            let deadline = try MonotonicDeadline.after(
                nanoseconds: recoveryLifetimeNanoseconds,
                using: clock
            )
            report = try await recoveryCoordinator.recover(
                ResourceRecoveryRequest(installationID: installationID, deadline: deadline)
            )
        } catch let failure as Failure where failure.code == .cancelled {
            try checkBootstrapOperation(operationID)
            throw failure
        } catch let failure as Failure {
            try checkBootstrapOperation(operationID)
            let fresh = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID)
            try checkSameSnapshot(current.id, fresh)
            return try lifecycleSnapshot(
                launch,
                current: fresh,
                identity: identity,
                restoration: .unavailable(failure.code),
                recovery: .unavailable(failure.code),
                report: try emptyRecoveryReport(coverage: .incomplete(.unavailable))
            )
        } catch {
            try checkBootstrapOperation(operationID)
            let fresh = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID)
            try checkSameSnapshot(current.id, fresh)
            return try lifecycleSnapshot(
                launch,
                current: fresh,
                identity: identity,
                restoration: .unavailable(.unavailable),
                recovery: .unavailable(.unavailable),
                report: try emptyRecoveryReport(coverage: .incomplete(.unavailable))
            )
        }

        try checkBootstrapOperation(operationID)
        guard report.installationID == installationID else {
            throw AppShellLifecycleFailure.make(.integrityFailure, operationID: nil, scope: installationScope.identity)
        }
        let recoveryStatus: AppShellRecoveryStatus = report.isPendingRecovery ? .pending : .complete

        var fresh = try await configuration.snapshot(installationScope)
        try checkBootstrapOperation(operationID)
        try checkSameSnapshot(current.id, fresh)
        var restoration = try await restorationStatus(for: current.applicationLaunchState?.lastGoodScope)
        try checkBootstrapOperation(operationID)

        // A suspension during scope read may coincide with a global configuration edit. Do not
        // publish a lifecycle projection whose launch state came from an obsolete revision.
        fresh = try await configuration.snapshot(installationScope)
        try checkBootstrapOperation(operationID)
        try checkSameSnapshot(current.id, fresh)
        if fresh.applicationLaunchState?.lastGoodScope != current.applicationLaunchState?.lastGoodScope {
            restoration = .stale
        } else if let reference = fresh.applicationLaunchState?.lastGoodScope {
            // The global read above is an asynchronous suspension during which the target scope
            // could advance. Revalidate it after that read. Availability is an observation at
            // this exact M02 target snapshot, not an indefinitely valid restoration capability.
            restoration = try await restorationStatus(for: reference)
            try checkBootstrapOperation(operationID)

            // The target read above is also an asynchronous suspension. Confirm that the
            // installation snapshot is still the same immutable revision after it, so this
            // projection cannot combine the earlier launch metadata with a later scope result.
            // A change after this observation boundary belongs to a later lifecycle read.
            let confirmed = try await configuration.snapshot(installationScope)
            try checkBootstrapOperation(operationID)
            try checkSameSnapshot(current.id, confirmed)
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
        try checkCancellation()
        let current = try await configuration.snapshot(installationScope)
        try checkCancellation()
        try checkSameSnapshot(expectedSnapshotID, current)
        let previous = current.applicationLaunchState
        let next = try M01LaunchState(
            firstLaunch: previous?.firstLaunch,
            hasCompletedOnboarding: true,
            lastGoodScope: previous?.lastGoodScope
        )
        let committed = try await persist(next, basedOn: current.id)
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

    private func persist(_ state: M01LaunchState, basedOn snapshotID: ConfigSnapshotID) async throws -> ConfigSnapshot {
        try checkCancellation()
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
            deadline: OperationDeadline(instant: currentDate.addingTimeInterval(operationLifetime)),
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

    private func beginBootstrapOperation() throws -> UUID {
        try checkCancellation()
        let operationID = UUID()
        activeBootstrapOperationID = operationID
        return operationID
    }

    private func checkBootstrapOperation(_ operationID: UUID) throws {
        try checkCancellation()
        guard activeBootstrapOperationID == operationID else {
            throw AppShellLifecycleFailure.make(.staleGeneration, scope: installationScope.identity)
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
