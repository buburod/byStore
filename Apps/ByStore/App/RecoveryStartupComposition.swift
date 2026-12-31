import Dispatch
import Foundation
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) import ByStoreInfrastructure
#if canImport(UIKit)
import UIKit
#endif

/// The app entry point retains one composition across scene creation and retries. The only
/// production storage root and installation identity are supplied by M17.
struct RecoveryStartupComposition: AppShellPort, OnboardingCompletionPort {
    private let storage: RecoveryStartupStorage
    private let boot: BootDependencyInitialization

    static func application() throws -> RecoveryStartupComposition {
        let clock = StartupMonotonicClock()
        return try RecoveryStartupComposition(clock: clock) {
            try PrivateStore.applicationStartup(clock: clock)
        }
    }

    init(clock: any MonotonicClock, makeStore: @escaping @Sendable () throws -> PrivateStore.ApplicationBinding,
         makeVault: @escaping @Sendable (any MonotonicClock) throws -> ScopedVault = { try ScopedVault(clock: $0) },
         makeFiles: (@Sendable (InstallationID, any MonotonicClock) -> ProtectedFileStore)? = nil,
         checkProtection: @escaping @MainActor @Sendable () -> Bool = {
             #if canImport(UIKit)
             UIApplication.shared.isProtectedDataAvailable
             #else
             true
             #endif
         }) throws {
        let sources = ArtifactAcquisitionSources()
        let files = makeFiles ?? { installation, clock in
            ProtectedFileStore(installationID: installation, sourceAccess: sources, clock: clock)
        }
        let storage = RecoveryStartupStorage(clock: clock, makeStore: makeStore, makeVault: makeVault,
                                             makeFiles: files, artifactSources: sources, checkProtection: checkProtection)
        self.storage = storage
        boot = try BootDependencyInitialization(clock: clock) { deadline in
            try await storage.load(before: deadline)
        }
    }

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        try await observe(launch).launchSnapshot
    }

    func observe(_ launch: LaunchInput) async throws -> BootDependencyResult {
        try await boot.bootstrap(launch)
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        throw startupFailure(.unavailable)
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        throw startupFailure(.unavailable)
    }

    func transition(_ phase: AppScenePhase) async {
        await storage.transition(phase)
    }

    func readOnboardingCompletion() async throws -> OnboardingCompletion {
        try await storage.onboardingLifecycle().readOnboardingCompletion()
    }

    func writeOnboardingCompletion(
        _ isComplete: Bool, expected: ConfigSnapshotID, before deadline: MonotonicDeadline
    ) async throws -> OnboardingCompletion {
        let saved = try await storage.onboardingLifecycle().changeOnboardingCompletion(
            isComplete, expectedSnapshotID: expected, before: deadline
        )
        return OnboardingCompletion(snapshotID: saved.configurationSnapshotID,
                                    isComplete: saved.launchState.hasCompletedOnboarding)
    }

    func appearanceConfiguration(using projection: AppearanceThemeProjection) async throws
        -> AppearanceThemeConfiguration {
        try await storage.appearanceConfiguration(using: projection)
    }

    func settingsConfiguration() async throws -> SettingsConfigurationAccess {
        try await storage.settingsConfiguration()
    }

    func artifactOwners() async throws -> StartupArtifactOwners {
        try await storage.artifactOwners()
    }

    func catalogSourceOverrides(_ source: CatalogSourceRecord, context: CatalogRequestContext) async throws
        -> M09SourceOverrides {
        try await storage.catalogSourceOverrides(source, context: context)
    }

    /// The owner cohorts supply their own authenticated registrations to these hooks.
    func registerRecoveryOwner(_ registration: RecoveryOwnerAuthorityRegistration) async throws {
        try await storage.registerRecoveryOwner(registration)
    }

    func retireRecoveryOwner(_ id: UUID) async throws {
        try await storage.retireRecoveryOwner(id)
    }

    func registerGenerationOwner(_ registration: ApplicationGenerationOwnerRegistration) async throws -> UUID {
        try await storage.registerGenerationOwner(registration)
    }
}

struct StartupArtifactOwners: Sendable {
    let rootID: UUID
    let artifacts: ArtifactsRepository
    let catalog: CatalogRepository
    let files: ProtectedFileStore
    let sources: ArtifactAcquisitionSources
}

private actor RecoveryStartupStorage {
    private struct Assembly {
        let binding: PrivateStore.ApplicationBinding
        let configuration: ConfigurationRepository
        let settingSchema: SettingSchema
        let configurationFence: ConfigurationGenerationFenceCoordinator
        let recovery: StartupPreservation
        let lifecycle: AppShellLifecycle
        let artifactOwners: StartupArtifactOwners
    }

    private let clock: any MonotonicClock
    private let makeStore: @Sendable () throws -> PrivateStore.ApplicationBinding
    private let makeVault: @Sendable (any MonotonicClock) throws -> ScopedVault
    private let makeFiles: @Sendable (InstallationID, any MonotonicClock) -> ProtectedFileStore
    private let artifactSources: ArtifactAcquisitionSources
    private let checkProtection: @MainActor @Sendable () -> Bool
    private var binding: PrivateStore.ApplicationBinding?
    private var assembly: Assembly?
    private var appearance: AppearanceThemeConfiguration?
    private var phase: AppScenePhase = .inactive

    init(clock: any MonotonicClock, makeStore: @escaping @Sendable () throws -> PrivateStore.ApplicationBinding,
         makeVault: @escaping @Sendable (any MonotonicClock) throws -> ScopedVault,
         makeFiles: @escaping @Sendable (InstallationID, any MonotonicClock) -> ProtectedFileStore,
         artifactSources: ArtifactAcquisitionSources,
         checkProtection: @escaping @MainActor @Sendable () -> Bool) {
        self.clock = clock
        self.makeStore = makeStore
        self.makeVault = makeVault
        self.makeFiles = makeFiles
        self.artifactSources = artifactSources
        self.checkProtection = checkProtection
    }

    func load(before deadline: MonotonicDeadline) async throws -> BootDependencyLoad {
        let protectedDataAvailable = await checkProtection()
        try check(deadline)
        guard protectedDataAvailable else { return .storageBlocked(.locked(startupFailure(.unavailable))) }
        let current: PrivateStore.ApplicationBinding
        do {
            current = try binding ?? makeStore()
            binding = current
        } catch let failure as Failure {
            return .storageBlocked(failure.code == .integrityFailure ? .corrupt(failure) : .unavailable(failure))
        }
        try check(deadline)
        let readiness = try await current.store.open(current.schema)
        try check(deadline)
        guard let revision = readiness.revision else { return .storageBlocked(readiness) }

        let scope = try SettingScope(installationID: current.installationID)
        try revision.validate(schema: current.schema, scope: scope.identity, generations: ContextGenerations())
        if assembly == nil {
            assembly = try await install(current, scope: scope, before: deadline)
        }
        guard let assembly else { throw startupFailure(.unavailable) }
        await assembly.lifecycle.transition(phase)
        try check(deadline)
        return .opened(revision, schema: current.schema, lifecycle: assembly.lifecycle) { observation in
            let admitted = try await current.store.observeApplicationWriterAdmission(schema: current.schema)
            let confirmed = try await assembly.configuration.snapshot(scope)
            guard confirmed.id == observation.configurationSnapshotID,
                  confirmed.applicationLaunchState == observation.launchState else {
                throw startupFailure(.staleGeneration)
            }
            return admitted
        }
    }

    private func install(_ binding: PrivateStore.ApplicationBinding, scope: SettingScope,
                         before deadline: MonotonicDeadline) async throws -> Assembly {
        let store = binding.store
        let schema = binding.schema
        let installation = binding.installationID
        let vault = try makeVault(clock)
        let files = makeFiles(installation, clock)
        // The root identity belongs to this installation and must survive reopening.
        let rootID = installation.rawValue
        let artifacts = ArtifactsRepository(store: store, schema: schema, files: files, rootID: rootID,
                                             clock: clock, requiresApplicationAdmission: true)
        let catalog = try CatalogRepository(store: store, schema: schema, installationID: installation,
                                            artifacts: artifacts, clock: clock)
        let artifactOwners = StartupArtifactOwners(rootID: rootID, artifacts: artifacts, catalog: catalog,
                                                   files: files, sources: artifactSources)
        let inventory = try ResourceRecoveryStore(store: store, schema: schema, clock: clock,
                                                   vault: vault, protectedFiles: files, observesPartialStartupCatalog: true)
        let recovery = StartupPreservation(installation: installation, inventory: inventory, catalog: catalog, clock: clock)
        try await recovery.installOriginalOwners(before: deadline)
        try check(deadline)
        let fence = ConfigurationGenerationFenceCoordinator(initial: [scope.identity: ContextGenerations()], clock: clock)
        let settingSchema = try Self.settingSchema()
        let configuration = ConfigurationRepository(
            store: store, schema: schema, settingSchema: settingSchema,
            currentGenerations: { request in
                // Installation and catalog-source configuration contain no account, team
                // or device authority. A source must also be registered in the same fence.
                let catalogScope = try Scope(installationID: installation, sourceID: request.identity.sourceID)
                guard request == scope || request.kind == .source && request.identity == catalogScope else {
                    throw startupFailure(.unavailable)
                }
                return ContextGenerations()
            }, clock: clock, generationFence: fence, artifactReader: artifacts, retentionAuthority: artifacts
        )
        let lifecycle = try AppShellLifecycle(installationID: installation, configuration: configuration,
                                              launchStatePersistence: configuration, launchVault: vault,
                                              recoveryCoordinator: recovery, clock: clock)
        return Assembly(binding: binding, configuration: configuration, settingSchema: settingSchema,
                        configurationFence: fence, recovery: recovery, lifecycle: lifecycle, artifactOwners: artifactOwners)
    }

    private static func settingSchema() throws -> SettingSchema {
        // Use the canonical M02 descriptors. M03 and M18 include their header and logging slices.
        let contributors: [() throws -> [SettingDescriptor]] = [
            M01Settings.configurationDescriptors, M03Settings.configurationDescriptors, ProviderSettings.configurationDescriptors,
            M05Settings.configurationDescriptors, M06Settings.configurationDescriptors,
            M07Settings.configurationDescriptors, M08Settings.configurationDescriptors, M09Settings.configurationDescriptors,
            M10Settings.configurationDescriptors, M11Settings.configurationDescriptors, M12Settings.configurationDescriptors,
            M13Settings.configurationDescriptors, M14Settings.configurationDescriptors, M18Settings.configurationDescriptors
        ]
        return try SettingSchema(descriptors: contributors.flatMap { try $0() })
    }

    func onboardingLifecycle() throws -> AppShellLifecycle {
        guard let assembly else { throw startupFailure(.unavailable) }
        return assembly.lifecycle
    }

    func appearanceConfiguration(using projection: AppearanceThemeProjection) async throws
        -> AppearanceThemeConfiguration {
        guard await checkProtection(), let assembly else { throw startupFailure(.unavailable) }
        try Task.checkCancellation()
        if let appearance {
            guard appearance.projection === projection else { throw startupFailure(.staleGeneration) }
            return appearance
        }
        let scope = try SettingScope(installationID: assembly.binding.installationID)
        let owner = try AppearanceThemeConfiguration(scope: scope, repository: assembly.configuration,
            schema: assembly.settingSchema, projection: projection, clock: clock)
        appearance = owner
        return owner
    }

    func settingsConfiguration() async throws -> SettingsConfigurationAccess {
        guard await checkProtection(), let assembly else { throw startupFailure(.unavailable) }
        try Task.checkCancellation()
        let scope = try SettingScope(installationID: assembly.binding.installationID)
        return SettingsConfigurationAccess(scope: scope, configuration: assembly.configuration, schema: assembly.settingSchema)
    }

    func artifactOwners() async throws -> StartupArtifactOwners {
        guard await checkProtection(), let assembly else { throw startupFailure(.unavailable) }
        try Task.checkCancellation()
        return assembly.artifactOwners
    }

    func catalogSourceOverrides(_ source: CatalogSourceRecord, context: CatalogRequestContext) async throws
        -> M09SourceOverrides {
        guard await checkProtection(), let assembly else { throw startupFailure(.unavailable) }
        let exact = try Scope(installationID: assembly.binding.installationID, sourceID: source.id)
        try context.validate(currentScope: exact, currentGenerations: .init(),
                             currentSourceGeneration: source.generation, at: clock.now())
        let owner = assembly.artifactOwners.catalog
        guard !source.tombstoned, try await owner.source(source.id, deadline: context.deadline) == source else {
            throw startupFailure(.staleGeneration)
        }
        let scope = try SettingScope(identity: exact)
        try await assembly.configurationFence.replace(.init(), for: exact)
        let current = try await assembly.configuration.snapshot(scope)
        let overrides = try await M09Settings.loadSourceOverrides(from: assembly.configuration, expectedScope: scope,
                                                                 expectedRevision: current.revision)
        guard try await owner.source(source.id, deadline: context.deadline) == source else {
            throw startupFailure(.staleGeneration)
        }
        try check(context.deadline)
        return overrides
    }

    func transition(_ phase: AppScenePhase) async {
        self.phase = phase
        await assembly?.lifecycle.transition(phase)
    }

    func registerRecoveryOwner(_ registration: RecoveryOwnerAuthorityRegistration) async throws {
        guard let assembly else { throw startupFailure(.unavailable) }
        try await assembly.recovery.register(registration)
    }

    func retireRecoveryOwner(_ id: UUID) async throws {
        guard let assembly else { throw startupFailure(.unavailable) }
        try await assembly.recovery.retire(id)
    }

    func registerGenerationOwner(_ registration: ApplicationGenerationOwnerRegistration) async throws -> UUID {
        guard let assembly else { throw startupFailure(.unavailable) }
        return try await assembly.binding.store.registerApplicationGenerationOwner(registration)
    }

    private func check(_ deadline: MonotonicDeadline) throws {
        guard !Task.isCancelled else { throw startupFailure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw startupFailure(.deadlineExceeded) }
    }
}

/// One revision-bound M17 view serves the existing journal, outbox and physical inventories.
/// Registration can expose exact partial partitions. Completeness and effect approval remain
/// under the owning contracts, independent of startup.
private actor StartupPreservation: ResourceRecoveryCoordinatorPort {
    private let installation: InstallationID
    private let inventory: ResourceRecoveryStore
    private let catalog: CatalogRepository
    private let clock: any MonotonicClock
    private var occupied = false
    private var originalRegistration: RecoveryOwnerAuthorityRegistration?

    init(installation: InstallationID, inventory: ResourceRecoveryStore, catalog: CatalogRepository,
         clock: any MonotonicClock) {
        self.installation = installation
        self.inventory = inventory
        self.catalog = catalog
        self.clock = clock
    }

    func installOriginalOwners(before deadline: MonotonicDeadline) async throws {
        _ = try await refreshOriginalRegistration(before: deadline)
    }

    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        guard !occupied, request.installationID == installation else { throw startupFailure(.unavailable) }
        occupied = true
        defer { occupied = false }
        let revision = try await refreshOriginalRegistration(before: request.deadline)
        let participants = await inventory.startupOwnerParticipants()
        let ports = try AppRecoveryPorts(persistence: inventory, journalDiscovery: inventory,
                                         outboxDiscovery: inventory, ownerParticipants: participants)
        let report = try await ports.preservationCoordinator(clock: clock).recover(request)
        guard try await catalog.startupRecoveryRevision(before: request.deadline) == revision else {
            throw startupFailure(.staleGeneration)
        }
        return report
    }

    private func refreshOriginalRegistration(before deadline: MonotonicDeadline) async throws -> StoreRevision {
        let (candidate, revision) = try await catalog.startupRecoveryRegistration(before: deadline)
        if let originalRegistration {
            if originalRegistration.partitions == candidate.partitions { return revision }
            try await inventory.removeOwnerAuthority(originalRegistration.id)
            self.originalRegistration = nil
        }
        try await inventory.registerOwnerAuthority(candidate)
        originalRegistration = candidate
        return revision
    }

    func register(_ registration: RecoveryOwnerAuthorityRegistration) async throws {
        guard !occupied, registration.scopes.allSatisfy({ $0.installationID == installation }) else {
            throw startupFailure(.unavailable)
        }
        occupied = true
        defer { occupied = false }
        // CON-M01 routes inventory through one original port for each business owner.
        let participants = await inventory.startupOwnerParticipants()
        guard !participants.contains(where: { $0.owner == registration.owner }) else {
            throw startupFailure(.unavailable)
        }
        try await inventory.registerOwnerAuthority(registration)
    }

    func retire(_ id: UUID) async throws {
        guard !occupied, id != originalRegistration?.id else { throw startupFailure(.unavailable) }
        occupied = true
        defer { occupied = false }
        try await inventory.removeOwnerAuthority(id)
    }
}

private struct StartupMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private func startupFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(
        domain: code == .cancelled ? .cancellation : .application,
        code: code, phase: .acquiring, retry: code == .cancelled ? .never : .userAction,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable,
        recoveryAction: .none
    ))
}

/// Used when assembling the app-owned startup seam itself fails.
struct UnavailableBootstrapShell: AppShellPort {
    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        LaunchSnapshot(
            schemaReadiness: .notReady,
            configurationReadiness: .notReady,
            interruptedOperationIDs: [],
            onboardingSteps: []
        )
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        throw unavailableFailure
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        throw unavailableFailure
    }

    func transition(_ phase: AppScenePhase) async {}

    private var unavailableFailure: Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .validating,
            retry: .never,
            effectCertainty: .unavailable,
            recoveryAction: .none
        ))
    }
}
