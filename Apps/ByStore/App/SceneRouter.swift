import Foundation
import Dispatch
import SwiftUI
import ByStoreDomain

/// A transient identity for one SwiftUI scene. It is not persisted or shared with domain state.
struct ScenePresentationID: Hashable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// A lifecycle token fences all broker mutations to the registration that created them.
struct SceneRegistrationIdentity: Hashable, Sendable {
    let generation: UInt64
    let nonce: UUID

    init(generation: UInt64, nonce: UUID = UUID()) {
        self.generation = generation
        self.nonce = nonce
    }
}

/// A fresh token is minted for every assignment, including reassignment to the same scene.
struct DecisionPresentationIdentity: Hashable, Sendable {
    let rawValue: UUID

    init(_ rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// The exact active registration that initiated one protected identity action.
struct IdentityDecisionScene: Hashable, Sendable {
    let sceneID: ScenePresentationID
    let registration: SceneRegistrationIdentity
    let activitySequence: UInt64
}

enum IdentityDecisionPurpose: Hashable, Sendable {
    case revocation, importIdentity, export, keyCopy, exportPolicy
}

enum IdentityDecisionTarget: Hashable, Sendable {
    case revocation(IdentityCertificateRevocationRequest)
    case importIdentity
    case transfer(IdentityProtectedDestinationRequest)
    case exportPolicy(IdentityExportabilityChange)
}

/// Invalidated synchronously when the initiating presentation loses its authority.
final class IdentityDecisionValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    var isCurrent: Bool { lock.withLock { valid } }

    func invalidate() {
        lock.withLock { valid = false }
    }
}

private struct SceneDecisionFence: Sendable {
    let scene: IdentityDecisionScene
    let validity: IdentityDecisionValidity
}

struct IdentityDecisionOrigin: Sendable {
    @TaskLocal static var current: IdentityDecisionOrigin?

    let scene: IdentityDecisionScene
    let purpose: IdentityDecisionPurpose
    let operation: OperationIdentity
    let scope: Scope
    let target: IdentityDecisionTarget
    let validity: IdentityDecisionValidity
    let generations: ContextGenerations
    let deadline: MonotonicDeadline
    let didAnswer: (@MainActor @Sendable () -> Void)?
}

/// Only the safe text needed to understand the typed owner decision reaches the view.
enum IdentityDecisionDisclosure: Hashable, Sendable {
    case revocation(String)
    case importRisks(Set<IdentityImportRisk>)
    case export(ExportProtection.Destination)
    case keyCopy(ExportProtection.Destination)
    case exportPolicy(IdentityKeyExportability)

    var purpose: IdentityDecisionPurpose {
        switch self {
        case .revocation: .revocation
        case .importRisks: .importIdentity
        case .export: .export
        case .keyCopy: .keyCopy
        case .exportPolicy: .exportPolicy
        }
    }

    var title: String {
        switch self {
        case .revocation: "Revoke certificate"
        case .importRisks: "Review identity import risks"
        case .export: "Export protected identity"
        case .keyCopy: "Copy key to protected recipient"
        case .exportPolicy: "Change key export policy"
        }
    }

    var details: [String] {
        switch self {
        case .revocation(let certificate):
            ["Certificate fingerprint ending in " + certificate,
             "Revocation can stop apps signed with this certificate from working. It cannot be undone here. The local private key is retained."]
        case .importRisks(let risks):
            IdentityImportRisk.allCases.filter { risks.contains($0) }.map {
                switch $0 {
                case .missingMacData: "The file has no integrity authenticator."
                case .plaintextKeyBag: "The file contains an unencrypted private key."
                case .emptyPassword: "The file uses an empty password."
                case .sha1Protection: "The file uses legacy SHA-1 protection."
                case .reducedProtection: "The file uses a reduced password protection work factor."
                case .aes128Protection: "The file uses the legacy AES-128 profile."
                case .tripleDESProtection: "The file uses legacy Triple DES protection."
                case .rc2_40Protection: "The file uses legacy RC2 protection."
                }
            }
        case .export(let destination):
            ["Deliver an encrypted PKCS#12 identity to " + destination.identityDestinationLabel + "."]
        case .keyCopy(let destination):
            ["Deliver an encrypted PKCS#12 copy to " + destination.identityDestinationLabel + ". The clipboard is not used."]
        case .exportPolicy(let policy):
            [policy == .exportable
                ? "Allow future protected transfers of this key with separate consent for every transfer."
                : "Disallow future protected transfers of this key."]
        }
    }
}

private extension ExportProtection.Destination {
    var identityDestinationLabel: String {
        switch self {
        case .documentPicker: "the selected document destination"
        case .shareBridge: "the selected protected share destination"
        case .helperTransfer: "the selected protected helper"
        }
    }
}

/// A short public certificate fingerprint suffix for comparing detail and revocation sheets.
func identityCertificateLabel(_ certificate: CertificateID) -> String {
    String(certificate.digest.hex.suffix(12)).uppercased()
}

struct SceneDecisionAssignment: Hashable, Sendable {
    let request: DecisionRequest
    let sceneID: ScenePresentationID
    let registration: SceneRegistrationIdentity
    let presentationID: DecisionPresentationIdentity
    let focusReturnOrigin: UUID?
    let providerDisclosure: RemoteProviderDisclosure?
    let identityDisclosure: IdentityDecisionDisclosure?
    let catalogDisclosure: CatalogDecisionDisclosure?
    let installedDisclosure: InstalledOperationDisclosure?
    let deepLinkDisclosure: DeepLinkInstallDisclosure?
    let backupDisclosure: BackupDecisionDisclosure?
    let developerToolsDisclosure: DeveloperToolsDisclosure?

    init(
        request: DecisionRequest, sceneID: ScenePresentationID, registration: SceneRegistrationIdentity,
        presentationID: DecisionPresentationIdentity, providerDisclosure: RemoteProviderDisclosure? = nil,
        identityDisclosure: IdentityDecisionDisclosure? = nil, catalogDisclosure: CatalogDecisionDisclosure? = nil,
        installedDisclosure: InstalledOperationDisclosure? = nil,
        deepLinkDisclosure: DeepLinkInstallDisclosure? = nil,
        backupDisclosure: BackupDecisionDisclosure? = nil,
        developerToolsDisclosure: DeveloperToolsDisclosure? = nil, focusReturnOrigin: UUID? = nil
    ) {
        self.request = request
        self.sceneID = sceneID
        self.registration = registration
        self.presentationID = presentationID
        self.focusReturnOrigin = focusReturnOrigin
        self.providerDisclosure = providerDisclosure
        self.identityDisclosure = identityDisclosure
        self.catalogDisclosure = catalogDisclosure
        self.installedDisclosure = installedDisclosure
        self.deepLinkDisclosure = deepLinkDisclosure
        self.backupDisclosure = backupDisclosure
        self.developerToolsDisclosure = developerToolsDisclosure
    }
}

private struct SceneActivityTransition: Sendable {
    let id: UUID
    let lifecycleID: UUID
    let registration: SceneRegistrationIdentity
    let sequence: UInt64
    let phase: AppScenePhase
}

enum SceneDecisionEvent: Sendable {
    /// State snapshots may safely coalesce in the bounded stream buffer.
    case assignment(SceneDecisionAssignment?)
}

/// The router depends only on the app-shell broker boundary so lifecycle and dismissal handoffs
/// can be exercised with deterministic suspended calls in host tests.
protocol SceneDecisionBrokerPort: Sendable {
    func registerScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity
    ) async -> AsyncStream<SceneDecisionEvent>?
    func setScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity,
        transitionSequence: UInt64,
        active: Bool
    ) async
    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async
    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws
    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool
    func requestDeepLinkInstall(_ request: DecisionRequest, disclosure: DeepLinkInstallDisclosure,
                                scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer
    func requestBackup(_ request: DecisionRequest, disclosure: BackupDecisionDisclosure,
                       scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer
    func requestDeveloperTools(_ request: DecisionRequest, disclosure: DeveloperToolsDisclosure,
                               scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer
    func requestConfigurationChange(_ request: DecisionRequest, scene: IdentityDecisionScene,
                           validity: IdentityDecisionValidity) async throws -> DecisionAnswer
}

extension SceneDecisionBrokerPort {
    func requestDeepLinkInstall(_ request: DecisionRequest, disclosure: DeepLinkInstallDisclosure,
                                scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        throw SceneRouterFailure.unavailable(operationID: request.operationID, attemptID: request.attemptID)
    }

    func requestBackup(_ request: DecisionRequest, disclosure: BackupDecisionDisclosure,
                       scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        throw SceneRouterFailure.unavailable(operationID: request.operationID, attemptID: request.attemptID)
    }

    func requestDeveloperTools(_ request: DecisionRequest, disclosure: DeveloperToolsDisclosure,
                               scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        throw SceneRouterFailure.unavailable(operationID: request.operationID, attemptID: request.attemptID)
    }

    func requestConfigurationChange(_ request: DecisionRequest, scene: IdentityDecisionScene,
                           validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        throw SceneRouterFailure.unavailable(operationID: request.operationID, attemptID: request.attemptID)
    }
}

/// Bridges the one DecisionPort to currently active scenes. Requests stay in memory, are bound to
/// one foreground scene at a time, and are resumed exactly once. An answer is still validated and
/// consumed by its requesting owner after this rendezvous returns.
actor SceneDecisionBroker: DecisionPort, SceneDecisionBrokerPort {
    private struct SceneRegistration {
        let identity: SceneRegistrationIdentity
        let updates: AsyncStream<SceneDecisionEvent>.Continuation
        var isActive = false
        var latestActivityTransitionSequence: UInt64 = 0
        var activationOrder: UInt64 = 0
        var assignedDecisionID: DecisionID?
        var assignedPresentationID: DecisionPresentationIdentity?
    }

    private struct PendingDecision {
        let request: DecisionRequest
        let providerDisclosure: RemoteProviderDisclosure?
        let identityDisclosure: IdentityDecisionDisclosure?
        let catalogDisclosure: CatalogDecisionDisclosure?
        let installedDisclosure: InstalledOperationDisclosure?
        let deepLinkDisclosure: DeepLinkInstallDisclosure?
        let backupDisclosure: BackupDecisionDisclosure?
        let developerToolsDisclosure: DeveloperToolsDisclosure?
        let fence: SceneDecisionFence?
        let focusReturnOrigin: UUID?
        let token: UUID
        let order: UInt64
        let continuation: CheckedContinuation<DecisionAnswer, any Error>
        var assignment: SceneDecisionAssignment?
    }

    private let clock: any MonotonicClock
    private let waitForDeadline: @Sendable (UInt64) async throws -> Void
    private var scenes: [ScenePresentationID: SceneRegistration] = [:]
    private var latestLifecycleGeneration: [ScenePresentationID: UInt64] = [:]
    private var pending: [DecisionID: PendingDecision] = [:]
    private var timeoutTasks: [DecisionID: Task<Void, Never>] = [:]
    private var nextOrder: UInt64 = 0

    init(
        clock: any MonotonicClock = SceneRouterMonotonicClock(),
        waitForDeadline: @escaping @Sendable (UInt64) async throws -> Void = SceneDecisionBroker.sleep
    ) {
        self.clock = clock
        self.waitForDeadline = waitForDeadline
    }

    func registerScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity
    ) async -> AsyncStream<SceneDecisionEvent>? {
        guard identity.generation > latestLifecycleGeneration[sceneID, default: 0] else { return nil }
        latestLifecycleGeneration[sceneID] = identity.generation
        if let old = scenes.removeValue(forKey: sceneID) {
            detachAssignment(from: sceneID, registration: old)
            old.updates.finish()
        }
        let pair = AsyncStream<SceneDecisionEvent>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let registration = SceneRegistration(identity: identity, updates: pair.continuation)
        pair.continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.unregisterScene(sceneID, identity: identity) }
        }
        scenes[sceneID] = registration
        return pair.stream
    }

    func setScene(
        _ sceneID: ScenePresentationID,
        identity: SceneRegistrationIdentity,
        transitionSequence: UInt64,
        active: Bool
    ) async {
        guard var scene = scenes[sceneID],
              scene.identity == identity,
              transitionSequence > scene.latestActivityTransitionSequence else { return }
        let activityTransitionWasSkipped = transitionSequence - scene.latestActivityTransitionSequence > 1
        scene.latestActivityTransitionSequence = transitionSequence
        guard scene.isActive != active else {
            if active, activityTransitionWasSkipped {
                scene.activationOrder = nextActivationOrder()
                let detached = detachAssignment(from: sceneID, registration: scene)
                scene.assignedDecisionID = nil
                scene.assignedPresentationID = nil
                scenes[sceneID] = scene
                if detached != nil { scene.updates.yield(.assignment(nil)) }
                assignWaitingDecisions()
                return
            }
            scenes[sceneID] = scene
            if active { assignWaitingDecisions() }
            return
        }
        if active {
            scene.activationOrder = nextActivationOrder()
            scene.isActive = true
            scenes[sceneID] = scene
        } else {
            scene.isActive = false
            let detached = detachAssignment(from: sceneID, registration: scene)
            scene.assignedDecisionID = nil
            scene.assignedPresentationID = nil
            scenes[sceneID] = scene
            if detached != nil { scene.updates.yield(.assignment(nil)) }
        }
        assignWaitingDecisions()
    }

    func unregisterScene(_ sceneID: ScenePresentationID, stoppedAt generation: UInt64) async {
        guard generation > latestLifecycleGeneration[sceneID, default: 0] else { return }
        latestLifecycleGeneration[sceneID] = generation
        guard let scene = scenes[sceneID], scene.identity.generation < generation else { return }
        scenes.removeValue(forKey: sceneID)
        detachAssignment(from: sceneID, registration: scene)
        scene.updates.finish()
        assignWaitingDecisions()
    }

    private func unregisterScene(_ sceneID: ScenePresentationID, identity: SceneRegistrationIdentity) {
        guard let scene = scenes[sceneID], scene.identity == identity else { return }
        scenes.removeValue(forKey: sceneID)
        detachAssignment(from: sceneID, registration: scene)
        scene.updates.finish()
        assignWaitingDecisions()
    }

    @discardableResult
    private func detachAssignment(
        from sceneID: ScenePresentationID,
        registration scene: SceneRegistration
    ) -> SceneDecisionAssignment? {
        guard let decisionID = scene.assignedDecisionID,
              var waiter = pending[decisionID],
              let assignment = waiter.assignment,
              assignment.sceneID == sceneID,
              assignment.registration == scene.identity else { return nil }
        waiter.assignment = nil
        pending[decisionID] = waiter
        return assignment
    }

    func request(
        _ request: DecisionRequest,
        interaction: InteractionPolicy
    ) async throws -> DecisionAnswer {
        try await self.request(request, disclosure: nil, interaction: interaction)
    }

    func request(
        _ prompt: ProviderConsentPrompt, interaction: InteractionPolicy
    ) async throws -> DecisionAnswer {
        try await request(prompt.request, disclosure: prompt.disclosure, interaction: interaction)
    }

    func request(_ prompt: IdentityCertificateRevocationPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let selection = prompt.selection
        return try await requestIdentity(prompt.request, target: .revocation(selection), scope: selection.identity.scope,
            disclosure: .revocation(identityCertificateLabel(selection.certificateID)), interaction: interaction)
    }

    func request(_ prompt: IdentityImportRiskPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await requestIdentity(prompt.request, target: .importIdentity, scope: prompt.scope,
            disclosure: .importRisks(prompt.risks), interaction: interaction)
    }

    func request(_ prompt: IdentityExportConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let proposal = prompt.admission.request
        return try await requestIdentity(prompt.request, target: .transfer(proposal), scope: proposal.identity.scope,
            disclosure: .export(proposal.destination), interaction: interaction)
    }

    func request(_ prompt: IdentityKeyCopyConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        let proposal = prompt.admission.request
        return try await requestIdentity(prompt.request, target: .transfer(proposal), scope: proposal.identity.scope,
            disclosure: .keyCopy(proposal.destination), interaction: interaction)
    }

    func request(_ prompt: IdentityExportabilityConsentPrompt, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        try await requestIdentity(prompt.request, target: .exportPolicy(prompt.change), scope: prompt.change.identity.scope,
            disclosure: .exportPolicy(prompt.change.state), interaction: interaction)
    }

    private func requestIdentity(_ request: DecisionRequest, target: IdentityDecisionTarget, scope: Scope,
                                 disclosure: IdentityDecisionDisclosure, interaction: InteractionPolicy) async throws -> DecisionAnswer {
        guard let origin = IdentityDecisionOrigin.current, origin.purpose == disclosure.purpose,
              origin.operation.operationID == request.operationID, origin.operation.attemptID == request.attemptID,
              origin.scope == scope, origin.target == target, origin.generations == request.generations,
              request.deadline.instant <= origin.deadline.instant else {
            throw SceneRouterFailure.stale(operationID: request.operationID, attemptID: request.attemptID)
        }
        let fence = SceneDecisionFence(scene: origin.scene, validity: origin.validity)
        let answer = try await self.request(request, disclosure: nil, identityDisclosure: disclosure,
            fence: fence, interaction: interaction)
        if answer.choice == .approve { await origin.didAnswer?() }
        guard !Task.isCancelled, isCurrent(fence) else {
            throw SceneRouterFailure.cancelled(operationID: request.operationID, attemptID: request.attemptID)
        }
        return answer
    }

    func requestCatalog(_ request: DecisionRequest, disclosure: CatalogDecisionDisclosure, scene: IdentityDecisionScene,
                        validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, catalog: disclosure, scene: scene, validity: validity)
    }

    func requestInstalled(_ request: DecisionRequest, disclosure: InstalledOperationDisclosure, scene: IdentityDecisionScene,
                          validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, installed: disclosure, scene: scene, validity: validity)
    }

    func requestDeepLinkInstall(_ request: DecisionRequest, disclosure: DeepLinkInstallDisclosure,
                                scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, deepLink: disclosure, scene: scene, validity: validity)
    }

    func requestBackup(_ request: DecisionRequest, disclosure: BackupDecisionDisclosure,
                       scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, backup: disclosure, scene: scene, validity: validity)
    }

    func requestDeveloperTools(_ request: DecisionRequest, disclosure: DeveloperToolsDisclosure,
                               scene: IdentityDecisionScene, validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, developerTools: disclosure, scene: scene, validity: validity)
    }

    func requestConfigurationChange(_ request: DecisionRequest, scene: IdentityDecisionScene,
                           validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(request, scene: scene, validity: validity)
    }

    func requestProviderConsent(_ prompt: ProviderConsentPrompt, scene: IdentityDecisionScene,
                                validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        try await requestScopedScreen(prompt.request, provider: prompt.disclosure, scene: scene, validity: validity)
    }

    private func requestScopedScreen(_ request: DecisionRequest, provider: RemoteProviderDisclosure? = nil,
                                     catalog: CatalogDecisionDisclosure? = nil,
                                     installed: InstalledOperationDisclosure? = nil, deepLink: DeepLinkInstallDisclosure? = nil,
                                     backup: BackupDecisionDisclosure? = nil, developerTools: DeveloperToolsDisclosure? = nil,
                                     scene: IdentityDecisionScene,
                                     validity: IdentityDecisionValidity) async throws -> DecisionAnswer {
        let fence = SceneDecisionFence(scene: scene, validity: validity)
        let answer = try await self.request(request, disclosure: provider, catalogDisclosure: catalog,
            installedDisclosure: installed, deepLinkDisclosure: deepLink, backupDisclosure: backup,
            developerToolsDisclosure: developerTools, fence: fence, interaction: .foreground)
        guard !Task.isCancelled, isCurrent(fence) else {
            throw SceneRouterFailure.cancelled(operationID: request.operationID, attemptID: request.attemptID)
        }
        guard !request.deadline.isExpired(at: clock.now()) else {
            throw SceneRouterFailure.deadline(operationID: request.operationID, attemptID: request.attemptID)
        }
        return answer
    }

    private func isCurrent(_ fence: SceneDecisionFence) -> Bool {
        guard fence.validity.isCurrent, let scene = scenes[fence.scene.sceneID] else { return false }
        return scene.isActive && scene.identity == fence.scene.registration
            && scene.latestActivityTransitionSequence == fence.scene.activitySequence
    }

    private func request(
        _ request: DecisionRequest,
        disclosure: RemoteProviderDisclosure?,
        identityDisclosure: IdentityDecisionDisclosure? = nil,
        catalogDisclosure: CatalogDecisionDisclosure? = nil,
        installedDisclosure: InstalledOperationDisclosure? = nil,
        deepLinkDisclosure: DeepLinkInstallDisclosure? = nil,
        backupDisclosure: BackupDecisionDisclosure? = nil,
        developerToolsDisclosure: DeveloperToolsDisclosure? = nil,
        fence: SceneDecisionFence? = nil,
        interaction: InteractionPolicy
    ) async throws -> DecisionAnswer {
        guard interaction == .foreground, fence.map({ isCurrent($0) }) ?? activeSceneAvailable else {
            throw SceneRouterFailure.unavailable(operationID: request.operationID, attemptID: request.attemptID)
        }
        guard !Task.isCancelled else {
            throw SceneRouterFailure.cancelled(operationID: request.operationID, attemptID: request.attemptID)
        }
        let firstRead = clock.now()
        guard !request.deadline.isExpired(at: firstRead) else {
            throw SceneRouterFailure.deadline(operationID: request.operationID, attemptID: request.attemptID)
        }
        guard pending[request.id] == nil else {
            throw SceneRouterFailure.invalidInput(operationID: request.operationID, attemptID: request.attemptID)
        }

        let token = UUID()
        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DecisionAnswer, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: SceneRouterFailure.cancelled(
                        operationID: request.operationID,
                        attemptID: request.attemptID
                    ))
                    return
                }
                let now = clock.now()
                guard !request.deadline.isExpired(at: now) else {
                    continuation.resume(throwing: SceneRouterFailure.deadline(
                        operationID: request.operationID,
                        attemptID: request.attemptID
                    ))
                    return
                }
                guard fence.map({ isCurrent($0) }) ?? activeSceneAvailable,
                      pending[request.id] == nil else {
                    continuation.resume(throwing: SceneRouterFailure.unavailable(
                        operationID: request.operationID,
                        attemptID: request.attemptID
                    ))
                    return
                }

                let order = nextRequestOrder()
                pending[request.id] = PendingDecision(
                    request: request,
                    providerDisclosure: disclosure,
                    identityDisclosure: identityDisclosure,
                    catalogDisclosure: catalogDisclosure,
                    installedDisclosure: installedDisclosure,
                    deepLinkDisclosure: deepLinkDisclosure,
                    backupDisclosure: backupDisclosure,
                    developerToolsDisclosure: developerToolsDisclosure,
                    fence: fence,
                    focusReturnOrigin: SceneDecisionFocus.origin,
                    token: token,
                    order: order,
                    continuation: continuation,
                    assignment: nil
                )
                scheduleDeadline(for: request, token: token, now: now)
                assignWaitingDecisions()
            }
        } onCancel: {
            Task { await self.cancel(request.id, token: token) }
        }
        guard !Task.isCancelled else {
            throw SceneRouterFailure.cancelled(operationID: request.operationID, attemptID: request.attemptID)
        }
        return answer
    }

    func submitAnswer(_ assignment: SceneDecisionAssignment, answer: DecisionAnswer) async throws {
        guard let waiter = currentWaiter(for: assignment) else {
            throw SceneRouterFailure.stale(operationID: answer.operationID, attemptID: answer.attemptID)
        }

        do {
            _ = try waiter.request.validate(
                answer,
                in: DecisionValidationContext(
                    operationID: waiter.request.operationID,
                    attemptID: waiter.request.attemptID,
                    generations: waiter.request.generations
                ),
                at: clock.now()
            )
        } catch DecisionValidationError.expired {
            finish(
                assignment.request.id,
                token: waiter.token,
                with: .failure(SceneRouterFailure.deadline(
                    operationID: waiter.request.operationID,
                    attemptID: waiter.request.attemptID
                ))
            )
            throw SceneRouterFailure.deadline(
                operationID: waiter.request.operationID,
                attemptID: waiter.request.attemptID
            )
        } catch {
            throw SceneRouterFailure.stale(operationID: answer.operationID, attemptID: answer.attemptID)
        }

        // A scope transition can invalidate the origin before the broker's asynchronous
        // cancellation handler runs. The synchronized validity read fences this answer.
        if let fence = waiter.fence, !isCurrent(fence) {
            finish(assignment.request.id, token: waiter.token, with: .failure(SceneRouterFailure.cancelled(
                operationID: answer.operationID, attemptID: answer.attemptID
            )))
            throw SceneRouterFailure.stale(operationID: answer.operationID, attemptID: answer.attemptID)
        }
        finish(assignment.request.id, token: waiter.token, with: .success(answer))
    }

    func dismiss(_ assignment: SceneDecisionAssignment) async -> Bool {
        guard let waiter = currentWaiter(for: assignment),
              waiter.fence.map({ isCurrent($0) }) ?? true else { return false }
        finish(
            assignment.request.id,
            token: waiter.token,
            with: .failure(SceneRouterFailure.cancelled(
                operationID: waiter.request.operationID,
                attemptID: waiter.request.attemptID
            ))
        )
        return true
    }

    private func currentWaiter(for assignment: SceneDecisionAssignment) -> PendingDecision? {
        guard let waiter = pending[assignment.request.id],
              waiter.request.id == assignment.request.id,
              waiter.assignment == assignment,
              let scene = scenes[assignment.sceneID],
              scene.identity == assignment.registration,
              scene.isActive,
              scene.assignedDecisionID == assignment.request.id,
              scene.assignedPresentationID == assignment.presentationID else { return nil }
        return waiter
    }

    private var activeSceneAvailable: Bool {
        scenes.values.contains { $0.isActive }
    }

    private func nextActivationOrder() -> UInt64 {
        if nextOrder == UInt64.max {
            for sceneID in Array(scenes.keys) {
                guard var scene = scenes[sceneID] else { continue }
                scene.activationOrder = 0
                scenes[sceneID] = scene
            }
            nextOrder = 0
        }
        nextOrder += 1
        return nextOrder
    }

    private func nextRequestOrder() -> UInt64 {
        if nextOrder == UInt64.max { nextOrder = 0 }
        nextOrder += 1
        return nextOrder
    }

    private func scheduleDeadline(for request: DecisionRequest, token: UUID, now: MonotonicInstant) {
        let duration = request.deadline.instant.uptimeNanoseconds - now.uptimeNanoseconds
        let wait = waitForDeadline
        timeoutTasks[request.id] = Task { [weak self] in
            do {
                try await wait(duration)
                await self?.expire(request.id, token: token)
            } catch {
                // Cancellation is expected when the waiter completes or its scene/request ends.
            }
        }
    }

    private func expire(_ requestID: DecisionID, token: UUID) {
        guard let waiter = pending[requestID], waiter.token == token else { return }
        finish(
            requestID,
            token: token,
            with: .failure(SceneRouterFailure.deadline(
                operationID: waiter.request.operationID,
                attemptID: waiter.request.attemptID
            ))
        )
    }

    private func cancel(_ requestID: DecisionID, token: UUID) {
        guard let waiter = pending[requestID], waiter.token == token else { return }
        finish(
            requestID,
            token: token,
            with: .failure(SceneRouterFailure.cancelled(
                operationID: waiter.request.operationID,
                attemptID: waiter.request.attemptID
            ))
        )
    }

    private func finish(
        _ requestID: DecisionID,
        token: UUID,
        with result: Result<DecisionAnswer, any Error>,
        reassign: Bool = true
    ) {
        guard let waiter = pending[requestID], waiter.token == token else { return }
        pending.removeValue(forKey: requestID)
        timeoutTasks.removeValue(forKey: requestID)?.cancel()
        if let assignment = waiter.assignment,
           var scene = scenes[assignment.sceneID],
           scene.identity == assignment.registration,
           scene.assignedDecisionID == requestID,
           scene.assignedPresentationID == assignment.presentationID {
            scene.assignedDecisionID = nil
            scene.assignedPresentationID = nil
            scenes[assignment.sceneID] = scene
            scene.updates.yield(.assignment(nil))
        }
        waiter.continuation.resume(with: result)
        if reassign { assignWaitingDecisions() }
    }

    private func assignWaitingDecisions() {
        let expiredOrigins = pending.values.filter { $0.fence.map { !isCurrent($0) } ?? false }
        for waiter in expiredOrigins {
            finish(waiter.request.id, token: waiter.token, with: .failure(SceneRouterFailure.cancelled(
                operationID: waiter.request.operationID, attemptID: waiter.request.attemptID
            )), reassign: false)
        }
        let waiting = pending.values
            .filter { $0.assignment == nil }
            .sorted {
                if $0.order == $1.order {
                    return $0.request.id.rawValue.uuidString < $1.request.id.rawValue.uuidString
                }
                return $0.order < $1.order
            }

        for waiter in waiting {
            let eligibleScene = scenes
                .filter { entry in
                    entry.value.isActive && entry.value.assignedDecisionID == nil
                        && (waiter.fence.map { $0.scene.sceneID == entry.key } ?? true)
                }
                .sorted {
                    if $0.value.activationOrder == $1.value.activationOrder {
                        return $0.key.rawValue.uuidString > $1.key.rawValue.uuidString
                    }
                    return $0.value.activationOrder > $1.value.activationOrder
                }
                .first?.key
            guard let eligibleScene,
                  var scene = scenes[eligibleScene],
                  var current = pending[waiter.request.id], current.assignment == nil else { continue }
            let assignment = SceneDecisionAssignment(
                request: current.request,
                sceneID: eligibleScene,
                registration: scene.identity,
                presentationID: DecisionPresentationIdentity(),
                providerDisclosure: current.providerDisclosure,
                identityDisclosure: current.identityDisclosure,
                catalogDisclosure: current.catalogDisclosure,
                installedDisclosure: current.installedDisclosure,
                deepLinkDisclosure: current.deepLinkDisclosure,
                backupDisclosure: current.backupDisclosure,
                developerToolsDisclosure: current.developerToolsDisclosure,
                focusReturnOrigin: current.focusReturnOrigin
            )
            current.assignment = assignment
            scene.assignedDecisionID = waiter.request.id
            scene.assignedPresentationID = assignment.presentationID
            pending[waiter.request.id] = current
            scenes[eligibleScene] = scene
            scene.updates.yield(.assignment(assignment))
        }
    }

    private static func sleep(_ nanoseconds: UInt64) async throws {
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}

/// AppShellPort adapter for one scene. UI answers must use the exact broker-issued presentation;
/// the protocol's request-only overload fails closed because it cannot prove presentation identity.
struct SceneBoundAppShell: AppShellPort {
    private let base: any AppShellPort
    private let broker: any SceneDecisionBrokerPort
    private let sceneID: ScenePresentationID

    init(base: any AppShellPort, broker: any SceneDecisionBrokerPort, sceneID: ScenePresentationID) {
        self.base = base
        self.broker = broker
        self.sceneID = sceneID
    }

    func bootstrap(_ launch: LaunchInput) async throws -> LaunchSnapshot {
        try await base.bootstrap(launch)
    }

    func route(_ input: UntrustedRoute, interaction: InteractionPolicy) async throws -> RouteDecision {
        try await base.route(input, interaction: interaction)
    }

    func answer(_ request: DecisionID, with answer: DecisionAnswer) async throws {
        throw SceneRouterFailure.stale(operationID: answer.operationID, attemptID: answer.attemptID)
    }

    func answer(_ assignment: SceneDecisionAssignment, with answer: DecisionAnswer) async throws {
        guard assignment.sceneID == sceneID else {
            throw SceneRouterFailure.stale(operationID: answer.operationID, attemptID: answer.attemptID)
        }
        try await broker.submitAnswer(assignment, answer: answer)
    }

    func transition(_ phase: AppScenePhase) async {
        await base.transition(phase)
    }
}

enum SceneRouterScreen: Equatable {
    case loading
    case onboarding
    case empty
    case ready
    case unavailable
    case recovery
    case recoveryBlocked
    case failure(FailureCode)
}

enum SceneRouteDestination: Hashable {
    case preview(PendingActionReference)
    case confirmation(PendingActionReference)
    case operation(OperationID)
}

struct SceneRouteInstance: Hashable, Identifiable {
    let id: UUID
    let destination: SceneRouteDestination
    let isDeepLinkInstall: Bool

    init(destination: SceneRouteDestination, isDeepLinkInstall: Bool = false) {
        id = UUID()
        self.destination = destination
        self.isDeepLinkInstall = isDeepLinkInstall
    }
}

enum SceneStatusSheet: Hashable, Sendable {
    case loading
    case empty
    case onboarding
    case unavailable
    case recovery
    case preservationRequired
    case preservationBlocked
    case failure(FailureCode)

    var title: String {
        switch self {
        case .loading: String(localized: "Loading")
        case .empty: String(localized: "Nothing to review")
        case .onboarding: String(localized: "Setup required")
        case .unavailable: String(localized: "Unavailable")
        case .recovery, .preservationRequired: String(localized: "Recovery required")
        case .preservationBlocked: String(localized: "Recovery check unavailable")
        case .failure: String(localized: "Unable to continue")
        }
    }

    var canRecheckRecovery: Bool {
        self == .preservationRequired || self == .preservationBlocked
    }

    var message: String {
        switch self {
        case .loading: String(localized: "Loading the current application state.")
        case .empty: String(localized: "There is no staged action to open.")
        case .onboarding: String(localized: "Setup must be completed before this destination is available.")
        case .unavailable: String(localized: "The required application service is unavailable. No action was started.")
        case .recovery: String(localized: "An interrupted operation needs review by its owning workflow. No recovery action was started.")
        case .preservationRequired:
            String(localized: "Some protected work still needs review. Recheck recovery status before continuing.")
        case .preservationBlocked:
            String(localized: "The recovery check could not finish. Check that the device is unlocked, then recheck recovery status.")
        case .failure: String(localized: "The request could not be completed. The current view remains available.")
        }
    }
}

enum SceneRouterModal: Identifiable, Hashable {
    case status(SceneStatusPresentation)
    case decision(SceneDecisionAssignment)

    var id: String {
        switch self {
        case .status(let presentation): "status-\(presentation.id.uuidString)"
        case .decision(let assignment): "decision-\(assignment.presentationID.rawValue.uuidString)"
        }
    }

    var statusValue: SceneStatusSheet? {
        guard case .status(let presentation) = self else { return nil }
        return presentation.status
    }
}

struct SceneStatusPresentation: Hashable, Sendable {
    let id: UUID
    let status: SceneStatusSheet

    init(status: SceneStatusSheet, id: UUID = UUID()) {
        self.id = id
        self.status = status
    }
}

/// Per-scene presentation state. It owns navigation presentation only; routes, readiness,
/// operation state, authorization, configuration and effects remain with injected owners.
@MainActor
final class SceneRouter: ObservableObject {
    @Published private(set) var screen: SceneRouterScreen = .loading
    @Published private(set) var activeRoute: SceneRouteInstance?
    @Published private(set) var pendingDecision: SceneDecisionAssignment?
    @Published private(set) var modal: SceneRouterModal?
    @Published private(set) var isRouting = false
    @Published private(set) var recoveryStatus: SceneStatusSheet?

    let sceneID: ScenePresentationID
    let onboarding: OnboardingPagesAndReplay?
    private let installation: DeepLinkInstallation?
    private let shell: SceneBoundAppShell
    private let broker: any SceneDecisionBrokerPort
    private var eventTask: Task<Void, Never>?
    private var latestBootstrapID: UUID?
    private var latestRouteID: UUID?
    private var lifecycleID = UUID()
    private var lifecycleGeneration: UInt64 = 0
    private var registrationIdentity: SceneRegistrationIdentity?
    private var statusPresentation: SceneStatusPresentation?
    private var latestTransitionID: UUID?
    private var activityTransitionSequence: UInt64 = 0
    /// A fast UI-side rejection fence for an observed scene loss while its broker update is queued.
    /// The broker remains authoritative for assignment and response admission.
    private var observedScenePhase: AppScenePhase = .inactive
    private var answerInFlight: DecisionPresentationIdentity?
    private var isStarted = false
    private var hasAcceptedLaunchSnapshot = false
    private var installReady = false
    private var installIngress: Result<UntrustedRoute, Failure>?
    private var installTask: Task<Void, Never>?
    private var installPresentation: DeepLinkInstallation.Presentation?
    private var installStatus: SceneStatusPresentation?
    private var installActiveScene: IdentityDecisionScene?

    init(
        sceneID: ScenePresentationID, appShell: any AppShellPort, broker: any SceneDecisionBrokerPort,
        onboarding: OnboardingPagesAndReplay? = nil, installation: DeepLinkInstallation? = nil
    ) {
        self.sceneID = sceneID
        self.broker = broker
        self.onboarding = onboarding
        self.installation = installation
        shell = SceneBoundAppShell(base: appShell, broker: broker, sceneID: sceneID)
    }

    func start(
        phase: AppScenePhase,
        launchReason: LaunchReason = .sceneConnection
    ) async {
        guard !isStarted,
              lifecycleGeneration < UInt64.max - 1,
              let generation = nextLifecycleGeneration() else { return }
        isStarted = true
        let expectedLifecycleID = UUID()
        lifecycleID = expectedLifecycleID
        observedScenePhase = phase
        let registration = SceneRegistrationIdentity(generation: generation)
        let updates = await broker.registerScene(sceneID, identity: registration)
        guard let updates else {
            if isStarted, lifecycleID == expectedLifecycleID {
                isStarted = false
                lifecycleID = UUID()
            }
            return
        }
        guard isStarted, lifecycleID == expectedLifecycleID else { return }
        registrationIdentity = registration
        activityTransitionSequence = 0
        let observer = Task { @MainActor [weak self] in
            for await event in updates {
                guard !Task.isCancelled else { return }
                self?.receive(event, lifecycleID: expectedLifecycleID, registration: registration)
            }
        }
        guard isStarted, lifecycleID == expectedLifecycleID else {
            observer.cancel()
            return
        }
        eventTask = observer
        // Scene observations may reenter the MainActor while registration is suspended. Publish
        // the latest phase observed by this lifecycle, never the stale start() argument.
        await transitionScene(to: observedScenePhase)
        guard isStarted, lifecycleID == expectedLifecycleID else { return }
        await bootstrap(LaunchInput(sceneReason: launchReason))
    }

    func stop() async {
        guard isStarted || registrationIdentity != nil else { return }
        let stopGeneration = nextLifecycleGeneration() ?? lifecycleGeneration
        isStarted = false
        lifecycleID = UUID()
        latestTransitionID = nil
        latestBootstrapID = nil
        latestRouteID = UUID()
        isRouting = false
        observedScenePhase = .inactive
        // A route is scene-local presentation state, not one of M02's persisted restoration refs.
        activeRoute = nil
        screen = .loading
        hasAcceptedLaunchSnapshot = false
        recoveryStatus = nil
        installReady = false
        installActiveScene = nil
        if case .success(let route) = installIngress { installation?.discard(route, in: sceneID) }
        installIngress = nil
        retireInstallPresentation()
        onboarding?.stopScene()
        answerInFlight = nil
        registrationIdentity = nil
        eventTask?.cancel()
        eventTask = nil
        pendingDecision = nil
        statusPresentation = nil
        refreshModal()
        await broker.unregisterScene(sceneID, stoppedAt: stopGeneration)
    }

    func transitionScene(to phase: AppScenePhase) async {
        guard let transition = beginSceneTransition(to: phase) else { return }
        await applySceneActivityTransition(transition)
    }

    /// The current scene registration used when an injected screen starts a protected operation.
    var identityDecisionScene: IdentityDecisionScene? {
        guard isStarted, observedScenePhase == .active, let registrationIdentity else { return nil }
        return IdentityDecisionScene(sceneID: sceneID, registration: registrationIdentity,
            activitySequence: activityTransitionSequence)
    }

    /// Sequence assignment follows observation order even if broker calls are scheduled out of order.
    func observeScenePhase(_ phase: AppScenePhase) {
        guard let transition = beginSceneTransition(to: phase) else { return }
        Task { @MainActor [weak self] in
            await self?.applySceneActivityTransition(transition)
        }
    }

    private func beginSceneTransition(to phase: AppScenePhase) -> SceneActivityTransition? {
        guard isStarted,
              activityTransitionSequence < UInt64.max else { return nil }
        observedScenePhase = phase
        installActiveScene = nil
        retireInstallPresentation()
        onboarding?.setSceneActive(phase == .active)
        if phase != .active {
            pendingDecision = nil
            answerInFlight = nil
            refreshModal()
        }
        // The broker creates new registrations inactive. Until this lifecycle receives its exact
        // registration identity, retain phase locally and keep broker admission closed.
        guard let registration = registrationIdentity else { return nil }
        activityTransitionSequence += 1
        let transition = SceneActivityTransition(
            id: UUID(),
            lifecycleID: lifecycleID,
            registration: registration,
            sequence: activityTransitionSequence,
            phase: phase
        )
        latestTransitionID = transition.id
        return transition
    }

    private func applySceneActivityTransition(_ transition: SceneActivityTransition) async {
        let active = transition.phase == .active
        if !active {
            await broker.setScene(
                sceneID,
                identity: transition.registration,
                transitionSequence: transition.sequence,
                active: false
            )
        }
        guard isCurrentTransition(transition.id, lifecycleID: transition.lifecycleID) else { return }
        await shell.transition(transition.phase)
        guard isCurrentTransition(transition.id, lifecycleID: transition.lifecycleID) else { return }
        if active {
            await broker.setScene(
                sceneID,
                identity: transition.registration,
                transitionSequence: transition.sequence,
                active: true
            )
            if isCurrentTransition(transition.id, lifecycleID: transition.lifecycleID) {
                installActiveScene = identityDecisionScene
                presentPendingInstall()
            }
        }
    }

    static func recoveryStatus(for snapshot: LaunchSnapshot) -> SceneStatusSheet? {
        if !snapshot.interruptedOperationIDs.isEmpty { return .recovery }
        switch snapshot.recovery {
        case .requiresReview: return .preservationRequired
        case .observationBlocked: return .preservationBlocked
        case .notObserved, .complete: return nil
        }
    }

    func bootstrap(_ launch: LaunchInput) async {
        guard isStarted else { return }
        let requestID = UUID()
        let expectedLifecycleID = lifecycleID
        latestBootstrapID = requestID
        installReady = false
        retireInstallPresentation()
        if !hasAcceptedLaunchSnapshot { screen = .loading }
        let loadingPresentation = setStatus(.loading)
        do {
            let snapshot = try await shell.bootstrap(launch)
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestBootstrapID == requestID else { return }
            hasAcceptedLaunchSnapshot = true
            recoveryStatus = Self.recoveryStatus(for: snapshot)
            installReady = snapshot.schemaReadiness == .ready && snapshot.configurationReadiness == .ready
                && recoveryStatus == nil
            onboarding?.startupDidFinish(schemaReady: snapshot.schemaReadiness == .ready)
            if let recoveryStatus {
                if activeRoute != nil { navigateBack() }
                screen = recoveryStatus == .preservationBlocked ? .recoveryBlocked : .recovery
                replaceStatus(loadingPresentation, with: screen == .recoveryBlocked && onboarding != nil
                              && snapshot.schemaReadiness == .ready ? nil : recoveryStatus)
            } else if snapshot.schemaReadiness != .ready || snapshot.configurationReadiness != .ready {
                screen = .unavailable
                // Keep the blocked service status visible without covering the walkthrough
                // once the private store is able to supply committed onboarding metadata.
                replaceStatus(loadingPresentation, with: onboarding != nil && snapshot.schemaReadiness == .ready ? nil : .unavailable)
            } else if !snapshot.onboardingSteps.isEmpty, onboarding == nil {
                screen = .onboarding
                replaceStatus(loadingPresentation, with: .onboarding)
            } else {
                screen = .empty
                replaceStatus(loadingPresentation, with: onboarding == nil ? .empty : nil)
            }
            presentPendingInstall()
        } catch is CancellationError {
            guard isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestBootstrapID == requestID else { return }
            if hasAcceptedLaunchSnapshot {
                replaceStatus(loadingPresentation, with: nil)
            } else {
                screen = .failure(.cancelled)
                replaceStatus(loadingPresentation, with: .failure(.cancelled))
            }
        } catch let failure as Failure {
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestBootstrapID == requestID else { return }
            apply(failure, replaceScreen: !hasAcceptedLaunchSnapshot, expectedStatus: loadingPresentation)
        } catch {
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestBootstrapID == requestID else { return }
            apply(SceneRouterFailure.generic, replaceScreen: !hasAcceptedLaunchSnapshot, expectedStatus: loadingPresentation)
        }
    }

    /// SwiftUI calls this on the receiving scene, including before its bootstrap has returned.
    /// Retain a single bounded input and present it only after that scene becomes active.
    func receiveInstallLink(_ raw: String) {
        guard let installation, installIngress == nil, installTask == nil else { return }
        do {
            installIngress = .success(try installation.stage(raw, in: sceneID))
        } catch {
            installIngress = .failure((error as? Failure) ?? SceneRouterFailure.generic)
        }
        presentPendingInstall()
    }

    private func presentPendingInstall() {
        guard isStarted, let scene = installActiveScene, scene == identityDecisionScene, hasAcceptedLaunchSnapshot,
              let ingress = installIngress, installTask == nil else { return }
        installIngress = nil
        if screen == .recovery {
            if case .success(let route) = ingress { installation?.discard(route, in: sceneID) }
            return
        }
        switch ingress {
        case .failure(let failure): apply(failure)
        case .success(let route):
            guard installReady else {
                installation?.discard(route, in: sceneID)
                if let recoveryStatus {
                    setStatus(recoveryStatus)
                } else {
                    apply(SceneRouterFailure.unavailable(operationID: nil, attemptID: nil))
                }
                return
            }
            installTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.installation?.discard(route, in: self.sceneID)
                    self.installTask = nil
                    self.presentPendingInstall()
                }
                _ = await self.route(route)
            }
        }
    }

    private func retireInstallPresentation() {
        if let installPresentation {
            installPresentation.validity.invalidate()
            if !installPresentation.submitted { installTask?.cancel() }
        } else {
            installTask?.cancel()
        }
        if let installStatus { replaceStatus(installStatus, with: nil) }
    }

    func installProgress(_ id: OperationID) -> DeepLinkInstallation.Progress? { installation?.progress(id) }

    func refreshInstall(_ id: OperationID) async throws -> DeepLinkInstallation.Progress? {
        guard let installation, let scene = identityDecisionScene, let route = activeRoute,
              route.isDeepLinkInstall, route.destination == .operation(id) else { return nil }
        do {
            let progress = try await installation.refresh(id)
            guard !Task.isCancelled, identityDecisionScene == scene, activeRoute == route else { return nil }
            return progress
        } catch {
            guard !Task.isCancelled, identityDecisionScene == scene, activeRoute == route else { return nil }
            throw error
        }
    }

    @discardableResult
    func route(_ input: UntrustedRoute, interaction: InteractionPolicy = .foreground) async -> RouteDecision? {
        guard isStarted else { return nil }
        let installation = input.host == .install ? self.installation : nil
        let presentation: DeepLinkInstallation.Presentation?
        if let installation {
            guard !Task.isCancelled, installReady, let scene = installActiveScene, scene == identityDecisionScene,
                  installPresentation == nil else {
                installation.discard(input, in: sceneID)
                return nil
            }
            presentation = DeepLinkInstallation.Presentation(scene: scene)
            installPresentation = presentation
        } else {
            retireInstallPresentation()
            presentation = nil
        }
        let requestID = UUID()
        let expectedLifecycleID = lifecycleID
        latestRouteID = requestID
        isRouting = true
        let loadingPresentation = setStatus(.loading)
        if presentation != nil { installStatus = loadingPresentation }
        defer {
            if latestRouteID == requestID { isRouting = false }
            if let presentation, installPresentation === presentation {
                installPresentation = nil
                installStatus = nil
            }
        }
        do {
            let decision: RouteDecision
            if let installation, let presentation {
                let broker = self.broker
                decision = try await installation.route(input, interaction: interaction, presentation: presentation) { request, disclosure, scene, validity in
                    try await broker.requestDeepLinkInstall(request, disclosure: disclosure, scene: scene, validity: validity)
                }
            } else {
                decision = try await shell.route(input, interaction: interaction)
            }
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestRouteID == requestID,
                  presentation.map({ $0.validity.isCurrent && identityDecisionScene == $0.scene }) ?? true else { return nil }
            let destination: SceneRouteDestination
            switch decision {
            case .preview(let reference): destination = .preview(reference)
            case .confirmation(let reference): destination = .confirmation(reference)
            case .operationNavigation(let operationID): destination = .operation(operationID)
            }
            activeRoute = SceneRouteInstance(destination: destination, isDeepLinkInstall: presentation != nil)
            replaceStatus(loadingPresentation, with: nil)
            return decision
        } catch is CancellationError {
            guard isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestRouteID == requestID else { return nil }
            replaceStatus(loadingPresentation, with: nil)
            return nil
        } catch let failure as Failure {
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestRouteID == requestID,
                  presentation.map({ $0.validity.isCurrent && identityDecisionScene == $0.scene }) ?? true else { return nil }
            if presentation != nil, let id = failure.operationID, installation?.progress(id) == .recoveryRequired {
                activeRoute = SceneRouteInstance(destination: .operation(id), isDeepLinkInstall: true)
                replaceStatus(loadingPresentation, with: nil)
            } else if presentation != nil && (failure.code == .userRejected || failure.code == .cancelled) {
                replaceStatus(loadingPresentation, with: nil)
            } else {
                apply(failure, expectedStatus: loadingPresentation)
            }
            return nil
        } catch {
            guard !Task.isCancelled,
                  isStarted,
                  lifecycleID == expectedLifecycleID,
                  latestRouteID == requestID,
                  presentation.map({ $0.validity.isCurrent && identityDecisionScene == $0.scene }) ?? true else { return nil }
            apply(SceneRouterFailure.generic, expectedStatus: loadingPresentation)
            return nil
        }
    }

    func navigateBack() {
        retireInstallPresentation()
        latestRouteID = UUID()
        activeRoute = nil
        isRouting = false
    }

    func answerHandler(for assignment: SceneDecisionAssignment) -> (DecisionChoice) async -> Void {
        { [weak self] choice in
            await self?.answer(choice, from: assignment)
        }
    }

    func answer(_ choice: DecisionChoice, from assignment: SceneDecisionAssignment) async {
        guard isStarted,
              observedScenePhase == .active,
              assignment.sceneID == sceneID,
              registrationIdentity == assignment.registration,
              pendingDecision == assignment,
              assignment.request.choices.contains(choice),
              answerInFlight == nil else { return }
        let expectedLifecycleID = lifecycleID
        answerInFlight = assignment.presentationID
        let answer = DecisionAnswer(
            requestID: assignment.request.id,
            operationID: assignment.request.operationID,
            attemptID: assignment.request.attemptID,
            generations: assignment.request.generations,
            choice: choice
        )
        do {
            try await shell.answer(assignment, with: answer)
        } catch let failure as Failure {
            guard isStarted,
                  lifecycleID == expectedLifecycleID,
                  pendingDecision == assignment else { return }
            if answerInFlight == assignment.presentationID { answerInFlight = nil }
            apply(failure)
        } catch {
            guard isStarted,
                  lifecycleID == expectedLifecycleID,
                  pendingDecision == assignment else { return }
            if answerInFlight == assignment.presentationID { answerInFlight = nil }
            apply(SceneRouterFailure.generic)
        }
    }

    func dismissModal(_ expected: SceneRouterModal? = nil) async {
        guard let presented = expected ?? modal, modal == (expected ?? modal) else { return }
        switch presented {
        case .decision(let assignment):
            _ = await broker.dismiss(assignment)
            guard pendingDecision == assignment else { return }
            pendingDecision = nil
            if answerInFlight == assignment.presentationID { answerInFlight = nil }
            refreshModal()
        case .status(let status):
            guard statusPresentation == status else { return }
            statusPresentation = nil
            refreshModal()
        }
    }

    private func receive(
        _ event: SceneDecisionEvent,
        lifecycleID expectedLifecycleID: UUID,
        registration: SceneRegistrationIdentity
    ) {
        guard isStarted,
              lifecycleID == expectedLifecycleID,
              registrationIdentity == registration else { return }
        switch event {
        case .assignment(let assignment):
            if let assignment {
                guard observedScenePhase == .active,
                      assignment.sceneID == sceneID,
                      assignment.registration == registration else { return }
                pendingDecision = assignment
                answerInFlight = nil
            } else if pendingDecision?.registration == registration {
                pendingDecision = nil
                answerInFlight = nil
            }
            refreshModal()
        }
    }

    @discardableResult
    private func nextLifecycleGeneration() -> UInt64? {
        guard lifecycleGeneration < UInt64.max else { return nil }
        lifecycleGeneration += 1
        return lifecycleGeneration
    }

    @discardableResult
    private func setStatus(_ status: SceneStatusSheet) -> SceneStatusPresentation {
        let presentation = SceneStatusPresentation(status: status)
        statusPresentation = presentation
        refreshModal()
        return presentation
    }

    private func replaceStatus(_ expected: SceneStatusPresentation, with status: SceneStatusSheet?) {
        guard statusPresentation == expected else { return }
        statusPresentation = status.map { SceneStatusPresentation(status: $0) }
        refreshModal()
    }

    private func refreshModal() {
        if let pendingDecision {
            modal = .decision(pendingDecision)
        } else if let statusPresentation {
            modal = .status(statusPresentation)
        } else {
            modal = nil
        }
    }

    private func apply(
        _ failure: Failure,
        replaceScreen: Bool = false,
        expectedStatus: SceneStatusPresentation? = nil
    ) {
        let status: SceneStatusSheet
        switch failure.code {
        case .unavailable:
            if replaceScreen { screen = .unavailable }
            status = .unavailable
        case .partialEffect, .unknownOutcome:
            if replaceScreen { screen = .recovery }
            status = .recovery
        default:
            if replaceScreen { screen = .failure(failure.code) }
            status = .failure(failure.code)
        }
        if let expectedStatus {
            replaceStatus(expectedStatus, with: status)
        } else {
            _ = setStatus(status)
        }
    }

    private func isCurrentTransition(_ transitionID: UUID, lifecycleID: UUID) -> Bool {
        isStarted && registrationIdentity != nil && self.lifecycleID == lifecycleID && latestTransitionID == transitionID
    }
}

/// MainActor UI renders fixed choices and the owner-supplied typed provider disclosure.
typealias ScopedAccountScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> RemoteAccountRouteView

typealias ScopedIdentityScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> IdentityView

typealias ScopedPortalResourcesScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> PortalResourcesRouteView

typealias ScopedCatalogScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> CatalogRouteView

typealias ScopedInstalledAppsScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> InstalledAppsView

typealias ScopedDeviceSetupScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> DeviceSetupView

typealias ScopedBackupManagementScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
    _ decide: BackupManagementDecision
) -> BackupManagementView

typealias ScopedDeveloperToolsScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?,
    _ decide: DeveloperToolsDecision
) -> DeveloperToolsView

typealias ScopedProviderSettingsScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> ProviderSettingsRouteView

typealias ScopedDiagnosticsScreen = @MainActor (
    _ scene: @escaping @MainActor @Sendable () -> IdentityDecisionScene?
) -> DiagnosticsView

struct SceneRouterView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var originFocused: Bool
    @StateObject private var router: SceneRouter
    @StateObject private var support = SupportFeedbackModel()
    @StateObject private var decisionFocus = SceneDecisionFocus()
    @State private var focusReturnOrigin: UUID?
    @State private var headingVisible = false
    @ObservedObject private var appearanceTheme: AppearanceThemeProjection
    @State private var displayedModal: SceneRouterModal?
    private let launchReason: LaunchReason
    private let makeAccountScreen: ScopedAccountScreen?
    private let makeIdentityScreen: ScopedIdentityScreen?
    private let makePortalResourcesScreen: ScopedPortalResourcesScreen?
    private let makeCatalogScreen: ScopedCatalogScreen?
    private let makeInstalledAppsScreen: ScopedInstalledAppsScreen?
    private let makeDeviceSetupScreen: ScopedDeviceSetupScreen?
    private let makeBackupManagementScreen: ScopedBackupManagementScreen?
    private let backupDecision: BackupManagementDecision
    private let makeDeveloperToolsScreen: ScopedDeveloperToolsScreen?
    private let developerToolsDecision: DeveloperToolsDecision
    private let loadAppearance: AppearanceConfigurationLoader?
    private let appearanceIcons: AppearanceIconController?
    private let preferenceDecisions: any SceneDecisionBrokerPort
    private let loadSettings: SettingsConfigurationLoader?
    private let makeProviderSettingsScreen: ScopedProviderSettingsScreen?
    private let makeDiagnosticsScreen: ScopedDiagnosticsScreen?

    init(
        appShell: any AppShellPort,
        decisionBroker: any SceneDecisionBrokerPort,
        sceneID: ScenePresentationID = ScenePresentationID(),
        launchReason: LaunchReason = .processStart,
        onboardingCompletion: (any OnboardingCompletionPort)? = nil,
        onboardingOwners: OnboardingOwnerPresentation? = nil,
        deepLinkInstallation: DeepLinkInstallation? = nil,
        makeAccountScreen: ScopedAccountScreen? = nil,
        makeIdentityScreen: ScopedIdentityScreen? = nil,
        makePortalResourcesScreen: ScopedPortalResourcesScreen? = nil,
        makeCatalogScreen: ScopedCatalogScreen? = nil,
        makeInstalledAppsScreen: ScopedInstalledAppsScreen? = nil,
        makeDeviceSetupScreen: ScopedDeviceSetupScreen? = nil,
        makeBackupManagementScreen: ScopedBackupManagementScreen? = nil,
        makeDeveloperToolsScreen: ScopedDeveloperToolsScreen? = nil,
        appearanceTheme: AppearanceThemeProjection? = nil,
        appearanceIcons: AppearanceIconController? = nil,
        loadAppearance: AppearanceConfigurationLoader? = nil,
        loadSettings: SettingsConfigurationLoader? = nil,
        makeProviderSettingsScreen: ScopedProviderSettingsScreen? = nil,
        makeDiagnosticsScreen: ScopedDiagnosticsScreen? = nil
    ) {
        _router = StateObject(wrappedValue: SceneRouter(
            sceneID: sceneID,
            appShell: appShell,
            broker: decisionBroker,
            onboarding: onboardingCompletion.map { OnboardingPagesAndReplay(completion: $0, owners: onboardingOwners) },
            installation: deepLinkInstallation
        ))
        self.launchReason = launchReason
        self.makeAccountScreen = makeAccountScreen
        self.makeIdentityScreen = makeIdentityScreen
        self.makePortalResourcesScreen = makePortalResourcesScreen
        self.makeCatalogScreen = makeCatalogScreen
        self.makeInstalledAppsScreen = makeInstalledAppsScreen
        self.makeDeviceSetupScreen = makeDeviceSetupScreen
        self.makeBackupManagementScreen = makeBackupManagementScreen
        backupDecision = { request, disclosure, scene, validity in
            try await decisionBroker.requestBackup(request, disclosure: disclosure, scene: scene, validity: validity)
        }
        self.makeDeveloperToolsScreen = makeDeveloperToolsScreen
        developerToolsDecision = { request, disclosure, scene, validity in
            try await decisionBroker.requestDeveloperTools(request, disclosure: disclosure, scene: scene, validity: validity)
        }
        _appearanceTheme = ObservedObject(wrappedValue: appearanceTheme ?? AppearanceThemeProjection())
        self.appearanceIcons = appearanceIcons
        self.loadAppearance = loadAppearance
        preferenceDecisions = decisionBroker
        self.loadSettings = loadSettings
        self.makeProviderSettingsScreen = makeProviderSettingsScreen
        self.makeDiagnosticsScreen = makeDiagnosticsScreen
    }

    private var showsAppearance: Bool {
        loadAppearance != nil && (router.screen == .ready || router.screen == .empty)
    }

    var body: some View {
        NavigationView {
            ZStack {
                if let onboarding = router.onboarding, router.screen != .recovery {
                    OnboardingSceneContent(model: onboarding) { rootContent }
                } else {
                    rootContent
                }
                NavigationLink(
                    destination: router.activeRoute.map { route in
                        routeDestination(route)
                    },
                    isActive: Binding(
                        get: { router.activeRoute != nil },
                        set: { if !$0 { router.navigateBack() } }
                    ),
                    label: { EmptyView() }
                )
                .hidden()
                .accessibilityHidden(true)
            }
            .navigationTitle("byStore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if let loadSettings {
                        NavigationLink(destination: settingsScreen(loadSettings)) {
                            Label("Settings", systemImage: "gearshape")
                                .labelStyle(.iconOnly)
                        }
                        .accessibilityLabel("Settings")
                        .accessibilityIdentifier("scene-router-settings")
                    }
                    NavigationLink("Support", destination: SupportFeedbackAndLicensesView(model: support))
                        .accessibilityIdentifier("scene-router-support")
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .environment(\.sceneDecisionFocus, decisionFocus)
        .tint(appearanceTheme.controlTint(in: colorScheme, contrast: contrast))
        .transaction { PresentationAccessibility.applyMotionPreference(reduceMotion, to: &$0) }
        .task(id: showsAppearance && scenePhase == .active) {
            guard showsAppearance, scenePhase == .active, let loadAppearance else { return }
            // The editor can surface an unavailable reader. Existing scenes retain their last
            // accepted tint if protected storage or the observation stream becomes unavailable.
            try? await loadAppearance().watch()
        }
        .sheet(
            item: Binding(
                get: { router.modal },
                set: { newValue in
                    guard newValue == nil, let displayedModal else { return }
                    self.displayedModal = nil
                    Task { await router.dismissModal(displayedModal) }
                }
            ),
            onDismiss: {
                let origin = focusReturnOrigin
                focusReturnOrigin = nil
                guard scenePhase == .active else { return }
                if !decisionFocus.restore(origin), headingVisible {
                    originFocused = true
                }
            }
        ) { modal in
            switch modal {
            case .status(let presentation):
                SceneStatusView(status: presentation.status, onClose: { Task { await router.dismissModal(modal) } }, onRetry: {
                    Task { await router.bootstrap(LaunchInput(sceneReason: .sceneConnection)) }
                })
                .onAppear {
                    displayedModal = modal
                    focusReturnOrigin = nil
                }
            case .decision(let assignment):
                SceneDecisionView(
                    request: assignment.request,
                    providerDisclosure: assignment.providerDisclosure,
                    identityDisclosure: assignment.identityDisclosure,
                    catalogDisclosure: assignment.catalogDisclosure,
                    installedDisclosure: assignment.installedDisclosure,
                    deepLinkDisclosure: assignment.deepLinkDisclosure,
                    backupDisclosure: assignment.backupDisclosure,
                    developerToolsDisclosure: assignment.developerToolsDisclosure,
                    onAnswer: { choice in
                        Task { await router.answerHandler(for: assignment)(choice) }
                    },
                    onDismiss: { Task { await router.dismissModal(modal) } }
                )
                .onAppear {
                    displayedModal = modal
                    focusReturnOrigin = assignment.focusReturnOrigin
                }
            }
        }
        .onAppear {
            Task { await router.start(phase: Self.map(scenePhase), launchReason: launchReason) }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                focusReturnOrigin = nil
                decisionFocus.clear()
            }
            router.observeScenePhase(Self.map(phase))
        }
        .onOpenURL { url in
            router.receiveInstallLink(url.absoluteString)
        }
        .onDisappear {
            Task { await router.stop() }
        }
        .accessibilityIdentifier("scene-router-root")
    }

    @ViewBuilder
    private func routeDestination(_ route: SceneRouteInstance) -> some View {
        if route.isDeepLinkInstall, case .operation(let id) = route.destination, let progress = router.installProgress(id) {
            DeepLinkOperationView(initialProgress: progress) { try await router.refreshInstall(id) }
                .id(route.id)
        } else {
            SceneDestinationView(route: route.destination)
        }
    }

    @ViewBuilder
    private var rootContent: some View {
        ScrollView {
            VStack(spacing: 18) {
                rootStatus
                if ApplicationRoute.canPresentRoutes(from: router.screen) {
                    VStack(spacing: 8) {
                        ForEach(ApplicationRoute.allCases, id: \.self) { route in
                            NavigationLink(destination: ownerDestination(route)) {
                                Text(route.title)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                            .tint(appearanceTheme.controlTint(in: colorScheme, contrast: contrast, style: .bordered))
                            .accessibilityIdentifier(route.identifier)
                        }
                    }
                }
                if showsAppearance, let loadAppearance {
                    NavigationLink("Appearance", destination: appearanceScreen(loadAppearance))
                        .accessibilityIdentifier("scene-router-appearance")
                }
            }
            .frame(maxWidth: 520)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    @ViewBuilder
    private var rootStatus: some View {
        Text("byStore")
            .font(.largeTitle.weight(.semibold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($originFocused)
            .onAppear { headingVisible = true }
            .onDisappear { headingVisible = false }

        switch router.screen {
        case .loading:
            ProgressView("Loading")
                .accessibilityIdentifier("scene-router-loading")
        case .onboarding:
            Label("Setup is required", systemImage: "info.circle")
        case .empty:
            Text("No staged action is open.")
                .foregroundColor(.secondary)
        case .ready:
            Text("Ready")
        case .unavailable:
            Label("Application services are unavailable", systemImage: "exclamationmark.triangle")
                .accessibilityIdentifier("scene-router-unavailable")
        case .recovery, .recoveryBlocked:
            let status = router.recoveryStatus ?? .recovery
            Label(status.title, systemImage: "arrow.clockwise.circle")
                .accessibilityIdentifier(router.screen == .recovery ? "scene-router-recovery" : "scene-router-recovery-blocked")
            Text(status.message).foregroundStyle(.secondary)
            if status.canRecheckRecovery {
                Button("Recheck Recovery Status") {
                    Task { await router.bootstrap(LaunchInput(sceneReason: .sceneConnection)) }
                }
                .buttonStyle(.bordered)
            }
        case .failure:
            Label("The request could not be completed", systemImage: "xmark.circle")
        }

        if router.screen == .unavailable || isFailure(router.screen) {
            Button("Retry") {
                Task { await router.bootstrap(LaunchInput(sceneReason: .sceneConnection)) }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityHint("Reads the current application state again.")
        }
    }

    @ViewBuilder
    private func ownerDestination(_ route: ApplicationRoute) -> some View {
        let scene: @MainActor @Sendable () -> IdentityDecisionScene? = { [weak router] in
            guard let router, route.canPresentOwner(from: router.screen) else { return nil }
            return router.identityDecisionScene
        }
        if route.canPresentOwner(from: router.screen) {
            switch route {
            case .catalog: composedRoute(route, makeCatalogScreen.map { $0(scene) })
            case .installedApps: composedRoute(route, makeInstalledAppsScreen.map { $0(scene) })
            case .accounts: composedRoute(route, makeAccountScreen.map { $0(scene) })
            case .identities: composedRoute(route, makeIdentityScreen.map { $0(scene) })
            case .portal: composedRoute(route, makePortalResourcesScreen.map { $0(scene) })
            case .deviceSetup: composedRoute(route, makeDeviceSetupScreen.map { $0(scene) })
            case .backups: composedRoute(route, makeBackupManagementScreen.map { $0(scene, backupDecision) })
            case .developerTools: composedRoute(route, makeDeveloperToolsScreen.map { $0(scene, developerToolsDecision) })
            }
        } else {
            UnavailableApplicationRoute(route: route)
        }
    }

    @ViewBuilder
    private func composedRoute<Screen: View>(_ route: ApplicationRoute, _ screen: Screen?) -> some View {
        if let screen { screen } else { UnavailableApplicationRoute(route: route) }
    }

    private var settingsScene: @MainActor @Sendable () -> IdentityDecisionScene? {
        { [weak router] in
            guard let router, router.screen == .ready || router.screen == .empty else { return nil }
            return router.identityDecisionScene
        }
    }

    private var preferenceDecision: SettingsChangeDecision {
        { request, scene, validity in
            try await preferenceDecisions.requestConfigurationChange(request, scene: scene, validity: validity)
        }
    }

    private func appearanceScreen(_ load: @escaping AppearanceConfigurationLoader) -> AppearanceSettingsView {
        AppearanceSettingsView(icons: appearanceIcons, loadConfiguration: load, scene: settingsScene)
    }

    private func settingsScreen(_ load: @escaping SettingsConfigurationLoader) -> SettingsView {
        SettingsView(load: load, scene: settingsScene, decide: preferenceDecision,
                     appearance: loadAppearance.map { loader in { appearanceScreen(loader) } },
                     providers: makeProviderSettingsScreen.map { editor in { editor(settingsScene) } },
                     deviceSetup: makeDeviceSetupScreen.map { make in { make(settingsScene) } },
                     diagnostics: makeDiagnosticsScreen.map { make in { make(settingsScene) } }, support: support)
    }

    private static func map(_ phase: ScenePhase) -> AppScenePhase {
        switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        @unknown default: .inactive
        }
    }

    private func isFailure(_ screen: SceneRouterScreen) -> Bool {
        if case .failure = screen { return true }
        return false
    }
}

private struct SceneDestinationView: View {
    let route: SceneRouteDestination

    var body: some View {
        VStack(spacing: 16) {
            Text(title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Text(message)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var title: LocalizedStringKey {
        switch route {
        case .preview: "Action preview"
        case .confirmation: "Confirmation required"
        case .operation: "Operation"
        }
    }

    private var message: LocalizedStringKey {
        switch route {
        case .preview:
            "This staged action was opened for review. Navigation did not start an operation."
        case .confirmation:
            "The owning workflow must validate and authorize this action before it can continue."
        case .operation:
            "Operation state remains with its owning workflow. This route does not dispatch work."
        }
    }
}

private struct DeepLinkOperationView: View {
    @State private var progress: DeepLinkInstallation.Progress
    @State private var reading = false
    @State private var message: LocalizedStringKey?
    let read: () async throws -> DeepLinkInstallation.Progress?

    init(initialProgress: DeepLinkInstallation.Progress, read: @escaping () async throws -> DeepLinkInstallation.Progress?) {
        _progress = State(initialValue: initialProgress)
        self.read = read
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Installation status").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(verbatim: progress.message)
                if let message { Text(message).foregroundColor(.secondary) }
                Button("Check original operation") {
                    reading = true
                    Task { @MainActor in
                        defer { reading = false }
                        do {
                            guard let observation = try await read() else { return }
                            progress = observation
                            message = nil
                        } catch {
                            message = "The original operation could not be verified. Its last known status is shown."
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(reading)
            }
            .padding(24)
        }
    }
}

private struct SceneStatusView: View {
    let status: SceneStatusSheet
    let onClose: () -> Void
    let onRetry: () -> Void

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: icon)
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    Text(status.title)
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(status.message)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                    if status == .loading {
                        ProgressView()
                            .accessibilityLabel("Loading application state")
                    }
                    if status.canRecheckRecovery || status == .unavailable || isFailure(status) {
                        Button(status.canRecheckRecovery ? "Recheck Recovery Status" : "Retry", action: onRetry)
                            .buttonStyle(.borderedProminent)
                    }
                    Button("Close", role: .cancel, action: onClose)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(status.title)
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .background(PresentationKeyboardDismissal(dismiss: onClose).frame(width: 0, height: 0).accessibilityHidden(true))
        .accessibilityAction(.escape, onClose)
        .accessibilityIdentifier("scene-router-status-sheet")
    }

    private var icon: String {
        switch status {
        case .loading: "hourglass"
        case .empty: "tray"
        case .onboarding: "info.circle"
        case .unavailable: "exclamationmark.triangle"
        case .recovery, .preservationRequired, .preservationBlocked: "arrow.clockwise.circle"
        case .failure: "xmark.circle"
        }
    }

    private func isFailure(_ status: SceneStatusSheet) -> Bool {
        if case .failure = status { return true }
        return false
    }
}

struct SceneDecisionView: View {
    let request: DecisionRequest
    let providerDisclosure: RemoteProviderDisclosure?
    let identityDisclosure: IdentityDecisionDisclosure?
    let catalogDisclosure: CatalogDecisionDisclosure?
    let installedDisclosure: InstalledOperationDisclosure?
    let deepLinkDisclosure: DeepLinkInstallDisclosure?
    let backupDisclosure: BackupDecisionDisclosure?
    let developerToolsDisclosure: DeveloperToolsDisclosure?
    let onAnswer: (DecisionChoice) -> Void
    let onDismiss: () -> Void
    @AccessibilityFocusState private var focusedHeading: Bool

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundColor(Color("BrandBlue"))
                        .accessibilityHidden(true)
                    Text(identityDisclosure?.title ?? catalogDisclosure?.title ?? installedDisclosure?.title
                        ?? deepLinkDisclosure?.title ?? backupDisclosure?.title ?? developerToolsDisclosure?.title
                        ?? String(localized: "A decision is required"))
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityFocused($focusedHeading)
                        .accessibilityIdentifier("scene-decision-heading")
                    if let identityDisclosure {
                        ForEach(identityDisclosure.details, id: \.self) { detail in
                            Text(detail).multilineTextAlignment(.center)
                        }
                    } else if let catalogDisclosure {
                        ForEach(catalogDisclosure.details, id: \.self) { detail in
                            Text(verbatim: detail).multilineTextAlignment(.center)
                        }
                    } else if let installedDisclosure {
                        ForEach(installedDisclosure.details, id: \.self) { detail in
                            Text(verbatim: detail).multilineTextAlignment(.center)
                        }
                    } else if let deepLinkDisclosure {
                        ForEach(deepLinkDisclosure.details, id: \.self) { detail in
                            Text(verbatim: detail).multilineTextAlignment(.center)
                        }
                    } else if let backupDisclosure {
                        ForEach(backupDisclosure.details, id: \.self) { detail in
                            Text(verbatim: detail).multilineTextAlignment(.center)
                        }
                    } else if let developerToolsDisclosure {
                        ForEach(developerToolsDisclosure.details, id: \.self) { detail in
                            Text(verbatim: detail).multilineTextAlignment(.center).privacySensitive()
                        }
                    } else if let providerDisclosure {
                        Text("Remote Anisette provider")
                            .font(.headline)
                        Text(verbatim: providerDisclosure.operatorOrigin)
                        Text("This operator can receive your provider identifier, ADI state, and provisioning messages to supply Anisette for Apple sign-in.")
                            .multilineTextAlignment(.center)
                        Text("The full provider address can contain private information. Confirm that it contains no username, password, API key, token, or other authentication secret before approving.")
                            .multilineTextAlignment(.center)
                    } else {
                        Text("Choose one of the actions offered by the requesting workflow. It will validate your answer before acting.")
                            .multilineTextAlignment(.center)
                            .foregroundColor(.secondary)
                    }
                    ForEach(request.choices, id: \.self) { choice in
                        let destructive = choice == .approve
                            && (identityDisclosure?.purpose == .revocation || catalogDisclosure?.isDestructive == true
                                || installedDisclosure?.isDestructive == true || backupDisclosure?.isDestructive == true)
                        let label = choice == .approve
                            ? (identityDisclosure?.title ?? catalogDisclosure?.title ?? installedDisclosure?.title
                               ?? deepLinkDisclosure?.approvalTitle ?? backupDisclosure?.title
                               ?? developerToolsDisclosure?.approvalTitle
                               ?? (providerDisclosure != nil ? String(localized: "Confirm and approve") : choice.sceneLabel))
                            : choice.sceneLabel
                        Button(label, role: destructive ? .destructive : nil) { onAnswer(choice) }
                            .buttonStyle(.borderedProminent)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel(label)
                            .accessibilityHint("Returns this choice to the requesting workflow for validation.")
                            .accessibilityIdentifier("scene-decision-choice-" + choice.rawValue)
                    }
                    Button("Close without choosing", role: .cancel, action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityHint("Dismisses this prompt without returning an answer.")
                        .accessibilityIdentifier("scene-decision-dismiss")
                }
                .padding(28)
                .frame(maxWidth: .infinity)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Decision")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear { focusedHeading = true }
        .background(PresentationKeyboardDismissal(dismiss: onDismiss).frame(width: 0, height: 0).accessibilityHidden(true))
        .accessibilityAction(.escape, onDismiss)
        .accessibilityIdentifier("scene-router-decision-sheet")
    }
}

private extension DecisionChoice {
    var sceneLabel: String {
        switch self {
        case .approve: String(localized: "Approve")
        case .reject: String(localized: "Reject")
        case .continueOperation: String(localized: "Continue")
        case .cancelOperation: String(localized: "Cancel operation")
        case .retry: String(localized: "Retry")
        case .skip: String(localized: "Skip")
        case .deferOperation: String(localized: "Not now")
        case .chooseSupportedAlternative: String(localized: "Choose another option")
        }
    }
}

private struct SceneRouterMonotonicClock: MonotonicClock {
    func now() -> MonotonicInstant {
        MonotonicInstant(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
    }
}

private enum SceneRouterFailure {
    private static let unavailableClassification = FailureClassification(
        domain: .userInteraction,
        code: .unavailable,
        phase: .awaitingDecision,
        retry: .userAction,
        effectCertainty: .unavailable,
        recoveryAction: .chooseSupportedCapability
    )
    private static let staleClassification = FailureClassification(
        domain: .authorization,
        code: .staleGeneration,
        phase: .awaitingDecision,
        retry: .newAttempt,
        effectCertainty: .unavailable,
        recoveryAction: .startNewAttempt
    )
    private static let cancelledClassification = FailureClassification(
        domain: .cancellation,
        code: .cancelled,
        phase: .awaitingDecision,
        retry: .newAttempt,
        effectCertainty: .cancelled,
        recoveryAction: .startNewAttempt
    )
    private static let deadlineClassification = FailureClassification(
        domain: .userInteraction,
        code: .deadlineExceeded,
        phase: .awaitingDecision,
        retry: .newAttempt,
        effectCertainty: .unavailable,
        recoveryAction: .startNewAttempt
    )
    private static let invalidClassification = FailureClassification(
        domain: .application,
        code: .invalidInput,
        phase: .validating,
        retry: .never,
        effectCertainty: .unavailable,
        recoveryAction: .none
    )
    private static let genericClassification = FailureClassification(
        domain: .application,
        code: .backendFailure,
        phase: .observing,
        retry: .safeRead,
        effectCertainty: .unavailable,
        recoveryAction: .retrySafeRead
    )

    static var generic: Failure { Failure(classification: genericClassification) }

    static func unavailable(operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        Failure(classification: unavailableClassification, operationID: operationID, attemptID: attemptID)
    }

    static func stale(operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        Failure(classification: staleClassification, operationID: operationID, attemptID: attemptID)
    }

    static func cancelled(operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        Failure(classification: cancelledClassification, operationID: operationID, attemptID: attemptID)
    }

    static func deadline(operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        Failure(classification: deadlineClassification, operationID: operationID, attemptID: attemptID)
    }

    static func invalidInput(operationID: OperationID? = nil, attemptID: AttemptID? = nil) -> Failure {
        Failure(classification: invalidClassification, operationID: operationID, attemptID: attemptID)
    }
}

