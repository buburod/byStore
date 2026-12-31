@_spi(ProviderRegistryTransfer) import ByStoreInfrastructure
@_spi(ProviderRegistryTransfer) import ByStoreDomain
@_spi(ProviderRegistryTransfer) import ByStoreWorkflows
import Foundation

/// One review of a user-selected file. The M04 preview and M02 retention receipt
/// refer to the same M08 file, operation, and saved registry revision.
struct ProviderRegistryImportReview: Sendable, Equatable, CustomDebugStringConvertible {
    let plan: ChangePlan
    let artifact: ArtifactRef
    let operation: OperationIdentity

    var debugDescription: String { "ProviderRegistryImportReview(<redacted>)" }
}

actor ProviderRegistryComposition {
    private let scope: SettingScope
    private let configuration: ConfigurationRepository
    private let files: ProviderRegistryFileAccess
    private let owner: AnisetteRegistryAndOfflineList
    private let clock: any MonotonicClock
    private let wallClock: any ConfigurationWorkflowClock
    private var review: ProviderRegistryImportReview?
    private var active = false
    private var uncertain: ChangePlan?

    init(scope: SettingScope, configuration: ConfigurationRepository, files: ProviderRegistryFileAccess,
         activity: any ProviderRegistrySyncStore, reader: any ProviderListReader, clock: any MonotonicClock,
         wallClock: any ConfigurationWorkflowClock = SystemConfigurationWorkflowClock()) throws {
        self.scope = scope
        self.configuration = configuration
        self.files = files
        self.clock = clock
        self.wallClock = wallClock
        owner = try AnisetteRegistryAndOfflineList(installationID: scope.identity.installationID,
            configuration: configuration, listReader: reader, activity: activity,
            monotonic: clock, wallClock: wallClock)
    }

    func prepareImport(_ url: URL, expected: ConfigSnapshotID) async throws -> ProviderRegistryImportReview {
        guard !active, review == nil, uncertain == nil, expected.scope == scope.identity else {
            throw registryCompositionFailure(.unavailable)
        }
        active = true
        defer { active = false }
        let current = try await configuration.snapshot(scope)
        guard current.id == expected else { throw registryCompositionFailure(.staleGeneration) }
        try Task.checkCancellation()
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let deadline = try MonotonicDeadline.after(nanoseconds: 120_000_000_000, using: clock)
        let context = try FrozenContext(operationID: operation.operationID, scope: scope.identity,
            configurationRevision: current.revision, generations: .init(),
            deadline: OperationDeadline(instant: wallClock.now().addingTimeInterval(120)),
            interactionPolicy: .foreground)
        let artifact = try await files.retainSelectedFile(url, operation: operation, deadline: deadline)
        do {
            let plan = try await owner.previewFileImport(artifact, fileName: url.lastPathComponent,
                expected: expected, context: context, operation: operation, deadline: deadline)
            try Task.checkCancellation()
            let candidate = ProviderRegistryImportReview(plan: plan, artifact: artifact, operation: operation)
            review = candidate
            return candidate
        } catch {
            await files.closeSelection(artifact, operation: operation)
            throw error
        }
    }

    func commit(_ authorized: ChangePlan, review expected: ProviderRegistryImportReview) async throws -> ConfigSnapshot {
        guard !active, review == expected, authorized.id == expected.plan.id,
              authorized.validation == expected.plan.validation, authorized.importCandidate == expected.plan.importCandidate,
              uncertain == nil || uncertain == authorized else { throw registryCompositionFailure(.staleGeneration) }
        try Task.checkCancellation()
        active = true
        defer { active = false }
        do {
            let saved = try await configuration.commit(authorized)
            uncertain = nil
            await close(expected)
            return saved
        } catch let failure as Failure where failure.code == .unknownOutcome || failure.code == .partialEffect {
            uncertain = authorized
            throw failure
        }
    }

    func discard(_ expected: ProviderRegistryImportReview) async {
        guard !active, review == expected, uncertain == nil else { return }
        active = true
        defer { active = false }
        await close(expected)
    }

    func ordinaryExport(expected: ConfigSnapshotID) async throws -> ProviderRegistryJSON {
        let deadline = try MonotonicDeadline.after(nanoseconds: 30_000_000_000, using: clock)
        return try await owner.exportRegistry(expected: expected, deadline: deadline)
    }

    func protectedExport(
        expected: ConfigSnapshotID, context: FrozenContext, operation: OperationIdentity,
        protection: ExportProtection, transfer: any ProtectedProviderRegistryTransfer, deadline: MonotonicDeadline
    ) async throws -> ExportLease {
        try await owner.exportProtectedRegistry(expected: expected, context: context, operation: operation,
            protection: protection, transfer: transfer, deadline: deadline)
    }

    func prepareProvider(
        owner account: ProviderStateOwner, decisions: any DecisionPort, runtime: any AnisettePreparationRuntime
    ) async throws -> AnisettePreparationWorkflow {
        try await owner.preparation(owner: account, decisions: decisions, runtime: runtime)
    }

    func uncertainImport() -> (ProviderRegistryImportReview, ChangePlan)? {
        guard let review, let uncertain else { return nil }
        return (review, uncertain)
    }

    func observeRegistry() async throws -> AsyncStream<ProviderRegistryObservation> {
        try await owner.observeRegistry()
    }

    func refreshRegistry(expected: ConfigSnapshotID, deadline: MonotonicDeadline) async throws -> ProviderRegistryObservation {
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        switch try await owner.refresh(.manual, expected: expected, operation: operation, deadline: deadline) {
        case .observed(let value), .offline(let value): return value
        case .notDue, .inFlight: throw registryCompositionFailure(.unavailable)
        }
    }

    private func close(_ expected: ProviderRegistryImportReview) async {
        await files.closeSelection(expected.artifact, operation: expected.operation)
        review = nil
    }
}

func registryCompositionFailure(_ code: FailureCode) -> Failure {
    Failure(classification: .init(domain: .configuration, code: code, phase: .validating,
        retry: .safeRead, effectCertainty: .unavailable, recoveryAction: .retrySafeRead))
}

#if os(iOS)
import SwiftUI

struct ProviderSettingsRouteView: View {
    let startup: RecoveryStartupComposition
    let broker: SceneDecisionBroker
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var dependencies: ProviderSettingsPresentationDependencies?
    @State private var unavailable = false
    @State private var validity = IdentityDecisionValidity()

    var body: some View {
        Group {
            if let dependencies {
                ProviderSettingsView(dependencies: dependencies)
            } else if unavailable {
                Text("Provider settings are unavailable.")
            } else {
                ProgressView("Opening provider settings")
            }
        }
        .task {
            guard let expected = scene() else { unavailable = true; return }
            let fence = IdentityDecisionValidity()
            validity = fence
            do {
                let port = ScopedSettingsDecisionPort(broker: broker, initialScene: expected, scene: scene, validity: fence)
                let loaded = try await startup.providerSettingsForPresentation(decisions: port)
                guard !Task.isCancelled, fence.isCurrent, scene()?.registration == expected.registration else { return }
                dependencies = loaded
            } catch {
                if !Task.isCancelled, fence.isCurrent { unavailable = true }
            }
        }
        .onDisappear {
            validity.invalidate()
            dependencies = nil
        }
    }
}

struct ScopedSettingsDecisionPort: DecisionPort {
    let broker: SceneDecisionBroker
    let initialScene: IdentityDecisionScene
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    let validity: IdentityDecisionValidity

    func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let current = try await admit(interaction)
        return try await broker.requestConfigurationChange(request, scene: current, validity: validity)
    }

    func request(_ prompt: ProviderConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let current = try await admit(interaction)
        return try await broker.requestProviderConsent(prompt, scene: current, validity: validity)
    }

    func admit(_ interaction: InteractionPolicy) async throws -> IdentityDecisionScene {
        guard !Task.isCancelled, validity.isCurrent, interaction == .foreground, let current = await scene(),
              !Task.isCancelled, validity.isCurrent,
              current.sceneID == initialScene.sceneID, current.registration == initialScene.registration else {
            throw registryCompositionFailure(.unavailable)
        }
        return current
    }
}
#endif
