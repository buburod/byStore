import ByStoreDomain
@_spi(RemoteAccountComposition) import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation

/// Selection, consent, activation and draining remain with the M04 lifecycle.
/// Acquisition in this composition can only reach the selected remote adapter.
struct RemoteAccountProvider: AnisettePreparationRuntime {
    struct Registration: Sendable {
        let scope: ProviderScope
        let lifecycle: any AnisettePreparationRuntime
        let client: RemoteAnisetteAdapter.ClientRegistration
        let current: AnisetteRemoteAcquisition.Current
        let reconcile: AnisetteRemoteAcquisition.Reconcile
    }

    let scope: ProviderScope
    private let lifecycle: any AnisettePreparationRuntime
    private let remote: AnisetteRemoteAcquisition

    init(registration: Registration, clock: any MonotonicClock) {
        scope = registration.scope
        lifecycle = registration.lifecycle
        let adapter = RemoteAnisetteAdapter(clock: clock, registration: registration.client)
        remote = AnisetteRemoteAcquisition(scope: scope, clock: clock, current: registration.current,
            readHeaders: { try await adapter.headers(for: $0, using: $1, expectedGenerations: $2) },
            reconcile: registration.reconcile)
    }

    func readStatus(for scope: ProviderScope, selection: AnisetteSelection?) async throws -> ProviderRuntimeStatus? {
        guard self.scope == scope, selection?.mode != .local else { return nil }
        guard let status = try await lifecycle.readStatus(for: scope, selection: selection),
              status.selection.mode == .remote else { return nil }
        return status
    }

    func acquire(_ request: AnisetteRequest, matching status: ProviderRuntimeStatus) async throws -> AnisetteLease {
        try await remote.acquire(request, matching: status)
    }

    func release(_ lease: AnisetteLease) async throws {
        try await remote.release(lease)
    }

    func reconcileAcquisition(_ request: AnisetteRequest) async throws {
        try await remote.reconcileAcquisition(request)
    }

    func drain(_ activation: ProviderActivation) async throws {
        try requireRemote(activation)
        try await requireQuiescent(activation)
        try await lifecycle.drain(activation)
    }

    func abandonDrain(_ activation: ProviderActivation) async throws {
        try requireRemote(activation)
        try await lifecycle.abandonDrain(activation)
    }

    func activate(_ activation: ProviderActivation) async throws -> ProviderActivationReceipt {
        try requireRemote(activation)
        try await requireQuiescent(activation)
        return try await lifecycle.activate(activation)
    }

    private func requireQuiescent(_ activation: ProviderActivation) async throws {
        guard await remote.isQuiescent else {
            throw remoteAccountFailure(.unavailable, operation: activation.preview.intent.operation)
        }
    }

    private func requireRemote(_ activation: ProviderActivation) throws {
        let intent = activation.preview.intent
        guard intent.scope == scope else { throw remoteAccountFailure(.staleGeneration, operation: intent.operation) }
        guard intent.selection.mode == .remote else {
            throw remoteAccountFailure(.unavailable, operation: intent.operation)
        }
    }
}

/// Binds the existing M03 authentication workflow and M04 preparation to the same frozen
/// account/attempt. An owner-issued session lease is the only downstream authenticated input.
struct RemoteAccountComposition: Sendable {
    private typealias CredentialSignIn = AppleCredentialSignIn<AppleAuthenticationAdapter.Prepared>
    private let clock: any MonotonicClock
    private let expected: AccountTeamScope
    private let authenticate: AppleAuthenticationAdapter
    private let signIn: CredentialSignIn
    private let requireAdmission: @Sendable () async throws -> Void

    init(
        accountScope: AccountTeamScope, authentication: AppleAuthenticationAdapter,
        provider: RemoteAccountProvider, preparation: AnisettePreparationWorkflow,
        clock: any MonotonicClock, current: @escaping @Sendable (LoginInput) async throws -> AccountTeamScope,
        requireAdmission: @escaping @Sendable () async throws -> Void
    ) {
        expected = accountScope
        authenticate = authentication
        self.clock = clock
        self.requireAdmission = requireAdmission
        signIn = CredentialSignIn(anisette: preparation, clock: clock, current: { input in
            try await requireAdmission()
            let account = try await current(input)
            let remote = try await activeRemoteProvider(preparation, scope: provider.scope, operation: input.operation)
            return (account, remote)
        }, authenticate: { input, request, lease in
            switch try await authentication.prepare(input, request: request, lease: lease) {
            case .authenticated(let prepared): return .authenticated(prepared)
            case .interactionRequired(let progress): return .interactionRequired(progress)
            }
        }, publish: { input, prepared in
            try await requireAdmission()
            return try await authentication.publish(input, prepared: prepared)
        }, discard: { await authentication.discard($0) })
    }

    func login(_ input: LoginInput) async throws -> AccountSignInObservation {
        guard input.scope == expected else {
            throw remoteAccountFailure(.staleGeneration, operation: input.operation, scope: input.scope.scope)
        }
        switch try await signIn.signIn(input) {
        case .signedIn(let snapshot): return .signedIn(snapshot)
        case .interactionRequired(let progress): return .interactionRequired(progress)
        }
    }

    func authenticatedSession(for scope: AccountTeamScope, purpose: ApplePurpose) async throws -> SessionLease {
        guard scope == expected else { throw remoteAccountFailure(.staleGeneration, scope: scope.scope) }
        try await requireAdmission()
        let lease = try await authenticate.sessionLease(scope, purpose: purpose)
        try await requireAdmission()
        try lease.validate(scope: scope, purpose: purpose, at: clock.now())
        return lease
    }
}

/// Binds restore requests to their admitted account selection. M03 assembles the
/// verification and writer callbacks using the supplied M04 preparation workflow.
struct RemoteAccountRestoration: Sendable {
    let scope: AccountTeamScope
    let workflow: SessionRestoreAndExpiry
    let requireAdmission: @Sendable () async throws -> Void

    func restore(_ request: SessionRestoreAndExpiry.Request) async throws -> SessionRestoreAndExpiry.Outcome {
        guard request.scope == scope else {
            throw remoteAccountFailure(.staleGeneration, operation: request.operation, scope: request.scope.scope)
        }
        try await requireAdmission()
        return try await workflow.restore(request)
    }
}

func activeRemoteProvider(
    _ preparation: AnisettePreparationWorkflow, scope: ProviderScope, operation: OperationIdentity
) async throws -> ProviderScope {
    guard let status = try await preparation.activeProviderStatus(for: scope), status.isEligible else {
        throw remoteAccountFailure(.unavailable, operation: operation)
    }
    return status.scope
}

func remoteAccountFailure(_ code: FailureCode, operation: OperationIdentity? = nil, scope: Scope? = nil) -> Failure {
    Failure(classification: .init(domain: code == .cancelled ? .cancellation : .authentication,
        code: code, phase: .validating, retry: .newAttempt,
        effectCertainty: code == .cancelled ? .cancelled : .unavailable, recoveryAction: .none),
        operationID: operation?.operationID, attemptID: operation?.attemptID, scope: scope)
}

/// Readback and the lifecycle port come from the registered M03 owner. The credential
/// factory supplies the two original adapters for the exact submitted LoginInput.
@MainActor
struct RemoteAccountPresentation {
    struct CredentialOwners: Sendable {
        let account: AppleAuthenticationAdapter
        let provider: RemoteAccountProvider.Registration
        let current: @Sendable (LoginInput) async throws -> AccountTeamScope
    }

    struct Readback: Sendable {
        let selectionRevision: UInt64
        let snapshots: [AccountSnapshot]
        let selection: AccountID?
        let loginScope: AccountTeamScope?
        let progress: AccountChallengeProgress?

        func validate(installation: InstallationID) throws {
            guard selectionRevision > 0,
                  loginScope == nil || loginScope?.installationID == installation,
                  progress == nil || progress?.scope == loginScope,
                  selection == nil || snapshots.contains(where: { $0.reference.accountID == selection }),
                  Set(snapshots.map(\.reference.accountID)).count == snapshots.count else {
                throw remoteAccountFailure(.staleGeneration)
            }
        }
    }

    let readback: Readback
    let updates: AsyncStream<Readback>
    let owner: any AccountsPort
    let providerSettings: RemoteAccountProvider.Registration?
    let loginInput: AccountLoginInputFactory
    let challengeInput: AccountChallengeInputFactory
    let credentialOwners: @Sendable (LoginInput) async throws -> CredentialOwners
}

typealias RemoteAccountPresentationLoader =
    @MainActor @Sendable (InstallationID) async throws -> RemoteAccountPresentation

#if os(iOS)
import SwiftUI

struct RemoteAccountRouteView: View {
    let startup: RecoveryStartupComposition
    let broker: SceneDecisionBroker
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var presentation: RemoteAccountPresentation?
    @State private var decisionPort: ScopedSettingsDecisionPort?
    @State private var snapshots: [AccountSnapshot] = []
    @State private var selection: AccountID?
    @State private var progress: AccountChallengeProgress?
    @State private var scope: AccountTeamScope?
    @State private var unavailable = false
    @State private var validity = IdentityDecisionValidity()

    var body: some View {
        Group {
            if let presentation, let decisionPort {
                AccountView(accountSnapshots: $snapshots, activeAccountID: $selection, challengeProgress: $progress,
                    loginScope: $scope, accountsPort: presentation.owner, decisionPort: decisionPort,
                    makeLoginInput: presentation.loginInput, makeChallengeInput: presentation.challengeInput,
                    beginSignIn: { [startup, credentialOwners = presentation.credentialOwners] input, decisions in
                        let initial = try await decisionPort.admit(input.interactionPolicy)
                        let owners = try await credentialOwners(input)
                        let services = try await startup.remoteAccountServices(accountScope: input.scope,
                            authentication: owners.account, provider: owners.provider,
                            decisions: decisions, current: owners.current)
                        guard try await decisionPort.admit(input.interactionPolicy) == initial else {
                            throw remoteAccountFailure(.staleGeneration, operation: input.operation, scope: input.scope.scope)
                        }
                        return try await services.login(input)
                    })
            } else if unavailable {
                Text("The account service is unavailable.")
            } else {
                ProgressView("Opening accounts")
            }
        }
        .task {
            guard let expected = scene() else { unavailable = true; return }
            let fence = IdentityDecisionValidity()
            validity = fence
            do {
                let ready = try await startup.remoteAccountPresentation()
                guard !Task.isCancelled, fence.isCurrent, scene()?.registration == expected.registration else { return }
                apply(ready.readback)
                decisionPort = ScopedSettingsDecisionPort(broker: broker, initialScene: expected, scene: scene, validity: fence)
                presentation = ready
                let installation = try await startup.providerRegistryOwners().scope.identity.installationID
                var previous = ready.readback
                for await update in ready.updates {
                    guard !Task.isCancelled, fence.isCurrent, scene()?.registration == expected.registration else { return }
                    try update.validate(installation: installation)
                    guard update.selectionRevision >= previous.selectionRevision else { continue }
                    if update.selectionRevision == previous.selectionRevision {
                        guard update.selection == previous.selection, update.loginScope == previous.loginScope else { continue }
                    }
                    apply(update)
                    previous = update
                }
            } catch {
                if !Task.isCancelled, fence.isCurrent {
                    fence.invalidate()
                    presentation = nil
                    decisionPort = nil
                    unavailable = true
                }
            }
        }
        .onDisappear {
            validity.invalidate()
            presentation = nil
            decisionPort = nil
        }
    }

    private func apply(_ readback: RemoteAccountPresentation.Readback) {
        snapshots = readback.snapshots
        selection = readback.selection
        scope = readback.loginScope
        progress = readback.progress
    }
}
#endif
