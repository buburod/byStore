@_spi(PrivateStore) import ByStoreDomain
@_spi(RemoteAccountComposition) @_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreAnisetteRemote
import ByStoreWorkflows
import Foundation
import XCTest
@testable import ByStore

extension BSTAPP0032Tests {
    func testAppCompositionPublishesOnlyTheVerifiedAccountAndSuppliesTheExactSession() async throws {
        let fixture = try RemoteAccountStartupFixture()
        defer { fixture.removeFiles() }
        try await fixture.start()
        await expect(.unavailable) { try await fixture.services() }
        let noExchange = await fixture.signIn.events.names
        XCTAssertTrue(noExchange.isEmpty)
        try await fixture.admitOwnersAndRegistry()
        let composed = try await fixture.services()
        await expect(.unavailable) {
            try await composed.authenticatedSession(for: fixture.signIn.input.scope, purpose: .portalRead)
        }
        let result = try await composed.login(fixture.signIn.input)
        guard case .signedIn(let account) = result else { return XCTFail("Expected M03 publication.") }
        XCTAssertEqual(account.verifiedIdentity?.claim, fixture.signIn.exchange.reply.identity)
        let scope = fixture.signIn.input.scope
        let lease = try await composed.authenticatedSession(for: scope, purpose: .portalRead)
        XCTAssertEqual(lease.scope, scope)
        XCTAssertEqual(lease.purpose, .portalRead)
        XCTAssertEqual(lease.reference.sessionID, fixture.signIn.exchange.reply.sessionID)
        let checkpoint = try await fixture.signIn.store.configurationGenerationCheckpoint()
        let revision = try XCTUnwrap(checkpoint.committedReceipts.first(where: {
            $0.intent.registration.owner == .accounts
        })?.intent.proposed.ownerRevision)
        let teamState = TeamSelection.State(account: account, scope: scope, selectionRevision: revision)
        let teams = try ["FREE-TEAM", "OTHER-TEAM"].map { identity in
            try TeamDescriptor(accountTeam: .init(accountID: scope.accountID, appleTeamID: .init(rawValue: identity)),
                displayName: .init(rawValue: identity), kind: .individual, program: .free, status: .active)
        }
        let teamSelection = TeamSelection(portal: RemoteAccountTeamsFixture(lease: lease, listing: teams),
            clock: fixture.signIn.gsa.clock, readState: { _, _, _ in teamState },
            commit: { _ in throw remoteAccountFailure(.invariantViolation) })
        let selection = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        await expect(.cancelled) {
            try await teamSelection.select(operation: selection, expected: teamState, session: lease,
                interaction: .foreground, deadline: fixture.signIn.input.deadline) { candidates, operation, _ in
                    guard candidates == teams, operation == selection else { throw remoteAccountFailure(.staleGeneration) }
                    return nil
                }
        }
        let afterDecliningTeam = try await composed.authenticatedSession(for: scope, purpose: .portalRead)
        XCTAssertEqual(afterDecliningTeam, lease)
        let wrongAccount = try AccountTeamScope(installationID: scope.installationID, accountID: .init(UUID()),
            accountGeneration: .init(rawValue: 3), sessionGeneration: .init(rawValue: 2))
        await expect(.staleGeneration) { try await composed.authenticatedSession(for: wrongAccount, purpose: .portalRead) }
        let exchanges = await fixture.transport.requests
        XCTAssertEqual(exchanges, [fixture.signIn.input.operation])
        XCTAssertEqual(fixture.signIn.keychain.count, 1)
        try await fixture.signIn.store.close()
    }

    func testRemoteRefusalAndLocalModeNeverDispatchTheCredentialExchange() async throws {
        let fixture = try RemoteAccountStartupFixture(providerReply: .rejected)
        defer { fixture.removeFiles() }
        try await fixture.start()
        try await fixture.admitOwnersAndRegistry()
        let local = try await fixture.services(localSelection: true)
        await expect(.unavailable) { try await local.login(fixture.signIn.input) }
        let before = await fixture.transport.requests
        XCTAssertTrue(before.isEmpty)
        let remote = try await fixture.services()
        await expect(.userRejected) { try await remote.login(fixture.signIn.input) }
        let exchanges = await fixture.transport.requests
        XCTAssertEqual(exchanges, [fixture.signIn.input.operation])
        let credentialExchanges = await fixture.signIn.events.names
        XCTAssertTrue(credentialExchanges.isEmpty)
        XCTAssertEqual(fixture.signIn.keychain.count, 0)
        try await fixture.signIn.store.close()
    }

    func testRepairRetainsTheOriginalAttemptWithoutPublishingSessionAuthority() async throws {
        let fixture = try RemoteAccountStartupFixture(mode: .repair)
        defer { fixture.removeFiles() }
        try await fixture.start()
        try await fixture.admitOwnersAndRegistry()
        let composed = try await fixture.services()
        let result = try await composed.login(fixture.signIn.input)
        guard case .interactionRequired(let progress) = result,
              case .repairRequired(let requirement) = progress.progress else {
            return XCTFail("Expected the M03 repair state.")
        }
        XCTAssertEqual(requirement.operation, fixture.signIn.input.operation)
        XCTAssertEqual(progress.scope, fixture.signIn.input.scope)
        await expect(.unavailable) {
            try await composed.authenticatedSession(for: progress.scope, purpose: .portalRead)
        }
        XCTAssertEqual(fixture.signIn.keychain.count, 0)
        try await fixture.signIn.store.close()
    }

    func testChallengeRetainsTheOriginalAttemptWithoutPublishingSessionAuthority() async throws {
        let fixture = try RemoteAccountStartupFixture(mode: .challenge)
        defer { fixture.removeFiles() }
        try await fixture.start()
        try await fixture.admitOwnersAndRegistry()
        let composed = try await fixture.services()
        let result = try await composed.login(fixture.signIn.input)
        guard case .interactionRequired(let progress) = result, case .waiting(let challenge) = progress.progress else {
            return XCTFail("Expected the M03 challenge.")
        }
        XCTAssertEqual(challenge.operation, fixture.signIn.input.operation)
        XCTAssertEqual(challenge.scope, fixture.signIn.input.scope)
        XCTAssertEqual(challenge.permittedMethods, [.pushedCode])
        await expect(.unavailable) {
            try await composed.authenticatedSession(for: progress.scope, purpose: .portalRead)
        }
        XCTAssertEqual(fixture.signIn.keychain.count, 0)
        try await fixture.signIn.store.close()
    }

    func testCancelledOrStaleRemoteReadNeverStartsCredentialExchange() async throws {
        for cancel in [true, false] {
            let fixture = try RemoteAccountStartupFixture()
            defer { fixture.removeFiles() }
            try await fixture.start()
            try await fixture.admitOwnersAndRegistry()
            let composed = try await fixture.services()
            let transport = fixture.transport
            let input = fixture.signIn.input
            await transport.pauseRead()
            let task = Task { try await composed.login(input) }
            await transport.waitForRead()
            if cancel {
                task.cancel()
            } else {
                await transport.withdrawAuthority()
            }
            await transport.finishRead()
            await expect(cancel ? .cancelled : .staleGeneration) { try await task.value }
            let exchanges = await fixture.signIn.events.names
            XCTAssertTrue(exchanges.isEmpty)
            XCTAssertEqual(fixture.signIn.keychain.count, 0)
            try await fixture.signIn.store.close()
        }
    }

    func testUncertainPublicationRetainsExactM03RecoveryAndNoLiveSession() async throws {
        let fixture = try RemoteAccountStartupFixture()
        defer { fixture.removeFiles() }
        try await fixture.start()
        try await fixture.admitOwnersAndRegistry()
        let composed = try await fixture.services()
        let input = fixture.signIn.input
        await fixture.signIn.store.armFaultForTesting(.unknownAfterSave)
        await expect(.unknownOutcome) { try await composed.login(input) }
        await expect(.unavailable) { try await fixture.services() }
        let pending = try await fixture.signIn.store.configurationGenerationCheckpoint().state.pending
        XCTAssertEqual(pending?.intent.mutationOperation, input.operation)
        XCTAssertEqual(pending?.intent.proposed.scope, input.scope.scope)
        let readback = try await fixture.signIn.owner.reconcile(input.operation)
        XCTAssertEqual(readback.ownerCommit, pending?.ownerCommit)
        await expect(.unavailable) { try await composed.authenticatedSession(for: input.scope, purpose: .portalRead) }
        let exchanges = await fixture.transport.requests
        XCTAssertEqual(exchanges, [input.operation])
        XCTAssertEqual(fixture.signIn.keychain.count, 1)
        try await fixture.signIn.store.close()
    }

    func testReopenedSessionRequiresAControlledReadThroughTheRemoteComposition() async throws {
        let fixture = try RemoteAccountStartupFixture()
        defer { fixture.removeFiles() }
        try await fixture.start()
        try await fixture.admitOwnersAndRegistry()
        let signedIn = try await fixture.services()
        let scope = fixture.signIn.input.scope
        _ = try await signedIn.login(fixture.signIn.input)
        let original = try await signedIn.authenticatedSession(for: scope, purpose: .portalRead)
        try await fixture.signIn.store.close()

        let binding = PrivateStore.ApplicationBinding(store: fixture.signIn.makeStore(), schema: fixture.binding.schema,
                                                       installationID: fixture.binding.installationID)
        let app = try fixture.startup(binding: binding)
        _ = try await app.observe(LaunchInput(sceneReason: .processStart, pendingAction: nil))
        try await fixture.generationOwners.register(in: binding, through: app, clock: fixture.signIn.gsa.clock)
        let accounts = AccountsRepository(store: binding.store, schema: binding.schema, clock: fixture.signIn.gsa.clock)
        let parked = try await accounts.restore(original.reference, scope: scope)
        XCTAssertEqual(parked, .storedUnverified(original.reference))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()))
        let providerScope = ProviderScope(installationID: scope.installationID, owner: .account(scope.accountID),
                                         revision: fixture.signIn.provider.initial.revision)
        let transport = AccountRemoteTransportFixture(operation: operation, scope: providerScope,
                                                       reply: try RemoteAccountStartupFixture.headerReply())
        let provider = try await fixture.provider(for: app, scope: providerScope, transport: transport)
        let auth = fixture.authentication(binding: binding, accounts: accounts, scope: providerScope)
        let verifiedIdentity = fixture.signIn.exchange.reply.identity
        let clock = fixture.signIn.gsa.clock
        let store = AppleSessionRestorationStore(store: binding.store, accounts: accounts,
                                                clock: clock, wallTime: { Date() })
        let restoration = try await app.remoteSessionRestoration(accountScope: scope, authentication: auth,
            provider: provider, decisions: UnavailableHeadlessDecisionPort(), makeWorkflow: { preparation in
                Self.sessionWorkflow(store: store, preparation: preparation, provider: providerScope, clock: clock) {
                    request, stored, lease in
                    guard request.session == original.reference, stored.record.credentialReference == original.credentialReference,
                          request.operation == lease.operation, providerScope == lease.scope else {
                        throw remoteAccountFailure(.staleGeneration, operation: request.operation)
                    }
                    return .init(operation: request.operation, session: request.session, scope: scope,
                        provider: providerScope, leaseID: lease.leaseID, result: .accepted(verifiedIdentity))
                }
            })
        let request = SessionRestoreAndExpiry.Request(operation: operation, scope: scope, session: original.reference,
            purpose: .portalRead, interaction: .foreground, deadline: fixture.signIn.input.deadline)
        let result = try await restoration.restore(request)
        guard case .accepted(let renewed) = result else { return XCTFail("Expected M03 to revalidate the session.") }
        XCTAssertEqual(renewed.reference, original.reference)
        XCTAssertEqual(renewed.credentialReference, original.credentialReference)
        XCTAssertNotEqual(renewed.leaseID, original.leaseID)
        let requests = await transport.requests
        XCTAssertEqual(requests, [operation])
        try await binding.store.close()
    }

    private static func sessionWorkflow(
        store: AppleSessionRestorationStore, preparation: AnisettePreparationWorkflow, provider: ProviderScope,
        clock: any MonotonicClock, probe: @escaping SessionRestoreAndExpiry.Probe
    ) -> SessionRestoreAndExpiry {
        let read: @Sendable (SessionRestoreAndExpiry.Request) async throws
            -> (SessionStatus, AppleSessionRestorationStore.Binding?) = { request in
            try await store.read(request.session, scope: request.scope, purpose: request.purpose,
                operation: request.operation, deadline: request.deadline)
        }
        let requireOriginal: @Sendable (SessionRestoreAndExpiry.Request, SessionRestoreAndExpiry.Stored) async throws
            -> AppleSessionRestorationStore.Binding = { request, stored in
            let (_, binding) = try await read(request)
            guard let binding, binding.session == stored.record, binding.revision == stored.revision,
                  binding.selection.ownerRevision == stored.selectionRevision else {
                throw remoteAccountFailure(.staleGeneration, operation: request.operation, scope: request.scope.scope)
            }
            return binding
        }
        return SessionRestoreAndExpiry(anisette: preparation, clock: clock, wallTime: { Date() },
            read: { request in
                let (status, binding) = try await read(request)
                guard let binding else { return .status(status) }
                return .stored(.init(record: binding.session, revision: binding.revision,
                                     selectionRevision: binding.selection.ownerRevision))
            }, currentProvider: { request in
                try await activeRemoteProvider(preparation, scope: provider, operation: request.operation)
            }, probe: probe, adopt: { request, stored, observation in
                guard case .accepted(let identity) = observation.result else {
                    throw remoteAccountFailure(.staleGeneration, operation: request.operation)
                }
                let original = try await requireOriginal(request, stored)
                return try await store.accept(identity, for: original, scope: request.scope, purpose: request.purpose,
                    operation: request.operation, deadline: request.deadline)
            }, invalidate: { request, stored, _ in
                let original = try await requireOriginal(request, stored)
                try await store.reject(original, scope: request.scope, operation: request.operation, deadline: request.deadline)
            })
    }
}

private struct RemoteAccountTeamsFixture: PortalPort {
    let lease: SessionLease
    let listing: [TeamDescriptor]

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        guard session == lease else { throw remoteAccountFailure(.staleGeneration) }
        return listing
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        throw remoteAccountFailure(.unavailable)
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw remoteAccountFailure(.unavailable)
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw remoteAccountFailure(.unavailable)
    }
}

/// The application uses its real M17 writer, M02 registry and M03/M04 adapters. The
/// fixture provides only owner registration, protected inputs and in-process peer replies.
private struct RemoteAccountStartupFixture: Sendable {
    let signIn: SignInFixture
    let app: RecoveryStartupComposition
    let binding: PrivateStore.ApplicationBinding
    let vault: ScopedVault
    let transport: AccountRemoteTransportFixture
    let generationOwners: CheckpointGenerationOwners

    init(mode: SignInExchange.Mode = .accepted, providerReply: RemoteHeaderReply? = nil) throws {
        let directory = try RegistryStartupFixture()
        let auth = try SignInFixture(mode: mode, providerMode: .ready,
                                      schemaVersion: PrivateStore.configurationWriterSchemaVersion, root: directory.root)
        signIn = auth
        let protected = try ScopedVault(keychain: auth.keychain, clock: auth.gsa.clock, inputAccess: auth.exchange)
        vault = protected
        let startup = PrivateStore.ApplicationBinding(store: auth.store, schema: auth.schema,
                                                       installationID: auth.input.scope.installationID)
        binding = startup
        app = try Self.startup(binding: startup, auth: auth, vault: protected)
        generationOwners = try CheckpointGenerationOwners(installation: startup.installationID)
        let reply = try providerReply ?? Self.headerReply()
        transport = AccountRemoteTransportFixture(operation: auth.input.operation, scope: auth.provider.initial, reply: reply)
    }

    private static func startup(binding: PrivateStore.ApplicationBinding, auth: SignInFixture, vault: ScopedVault)
        throws -> RecoveryStartupComposition {
        try RecoveryStartupComposition(clock: auth.gsa.clock, makeStore: { binding },
            makeVault: { _ in vault }, makeFiles: { ProtectedFileStore(rootURL: auth.root.appendingPathComponent("Files"),
                installationID: $0, clock: $1) }, checkProtection: { true })
    }

    func startup(binding: PrivateStore.ApplicationBinding) throws -> RecoveryStartupComposition {
        try Self.startup(binding: binding, auth: signIn, vault: vault)
    }

    static func headerReply() throws -> RemoteHeaderReply {
        try .fields([
            .init(key: .oneTimePassword, value: ProviderHeaderValue(rawValue: "fixture-otp")),
            .init(key: .machineID, value: ProviderHeaderValue(rawValue: "fixture-machine"))
        ])
    }

    func start() async throws {
        _ = try await app.observe(LaunchInput(sceneReason: .processStart, pendingAction: nil))
    }

    func admitOwnersAndRegistry() async throws {
        let input = signIn.input
        let generations = ContextGenerations(account: input.scope.generations.account)
        let account = try AccountRecord(reference: .init(accountID: input.scope.accountID, revision: .init(rawValue: 1),
            generation: XCTUnwrap(generations.account)), installationID: input.scope.installationID,
            emailLocator: input.emailLocator, displayName: "Controlled account",
            verifiedIdentity: VerifiedAppleAccountIdentity(claim: signIn.exchange.reply.identity),
            status: .verified, selectedMembership: nil, credentialReference: nil)
        let deadline = try MonotonicDeadline.after(nanoseconds: 20_000_000_000, using: signIn.gsa.clock)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .accounts,
            operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: input.scope.scope, generations: generations, deadline: deadline, mutations: [.upsert(.account(account))])
        _ = try await signIn.owner.commit(plan, expectedRevision: signIn.store.revision(for: plan.scope, generations: generations),
            proposed: .init(scope: plan.scope, generations: generations, ownerRevision: 1))
        try await generationOwners.establishDevice(in: binding, clock: signIn.gsa.clock)
        let editor = try RegistryStartupFixture(clock: signIn.gsa.clock)
        defer { editor.cleanup() }
        let owners = try await app.providerRegistryOwners()
        let saved = try await owners.configuration.snapshot(owners.scope)
        let review = try await owners.registry.prepareImport(editor.writePublicRegistry(isHidden: false), expected: saved.id)
        _ = try await owners.registry.commit(editor.authorize(review.plan), review: review)
    }

    func services(localSelection: Bool = false) async throws -> RemoteAccountComposition {
        let input = signIn.input
        let scope = signIn.provider.initial
        let runtime = try await provider(for: app, scope: scope, transport: transport, localSelection: localSelection)
        let authentication = authentication(binding: binding, accounts: signIn.owner, scope: scope)
        return try await app.remoteAccountServices(accountScope: input.scope, authentication: authentication,
            provider: runtime, decisions: UnavailableHeadlessDecisionPort(), current: { _ in input.scope })
    }

    func provider(for app: RecoveryStartupComposition, scope: ProviderScope, transport: AccountRemoteTransportFixture,
                  localSelection: Bool = false) async throws -> RemoteAccountProvider.Registration {
        let input = signIn.input
        let owners = try await app.providerRegistryOwners()
        let saved = try await owners.configuration.snapshot(owners.scope)
        let row = saved.providerRegistry?.entries.first
        let selection: AnisetteSelection = localSelection
            ? .local(providerID: scope.providerID)
            : .remote(rowID: row?.id ?? UUID(), providerID: scope.providerID)
        let endpoint = try ProviderEndpoint(url: XCTUnwrap(URL(string: "https://provider.example.com/")))
        let config = try ProviderConfiguration(scope: scope, mode: .remote, endpoint: endpoint,
            metadataPolicy: .authenticatedOnly, headerOverrides: ProviderHeaderOverrides(),
            consent: .approved(.init(UUID())), deadline: input.deadline)
        let status = ProviderRuntimeStatus(scope: scope, revision: .init(rawValue: 1), generations: input.scope.generations,
            selection: selection, availability: .available, localCapability: .unknown,
            endpointDigest: row?.endpoint.digest, registryID: saved.id, requiresDrain: false)
        let plan = AnisetteRemoteAcquisition.Plan(status: status, selected: config, alternatives: [], rotationDisabled: true)
        let lifecycle = AccountRemoteLifecycleFixture(status: status)
        let client = RemoteAnisetteAdapter.ClientRegistration(
            authorize: { request, _ in try await transport.authorize(request, generations: status.generations) },
            readState: { _ in nil },
            transport: transport, currentConfiguration: { _ in config }, query: { _, _ in .legacy })
        return RemoteAccountProvider.Registration(scope: scope, lifecycle: lifecycle,
            client: client, current: { _ in plan }, reconcile: { _, _, _ in throw remoteAccountFailure(.unavailable) })
    }

    func authentication(binding: PrivateStore.ApplicationBinding, accounts: AccountsRepository, scope: ProviderScope)
        -> AppleAuthenticationAdapter {
        AppleAuthenticationAdapter(proof: signIn.gsa.adapter(), exchange: signIn.exchange,
            vault: vault, store: binding.store, accounts: accounts, realm: .init(rawValue: "apple"),
            clock: signIn.gsa.clock, wallTime: { Date() }, currentProvider: { _ in scope })
    }

    func removeFiles() { try? FileManager.default.removeItem(at: signIn.root) }
}

private actor AccountRemoteTransportFixture: RemoteAnisetteTransport {
    let operation: OperationIdentity
    let scope: ProviderScope
    let reply: RemoteHeaderReply
    private(set) var requests: [OperationIdentity] = []
    private var allowed = true
    private var paused = false
    private var readStarted: CheckedContinuation<Void, Never>?
    private var resumeRead: CheckedContinuation<Void, Never>?

    init(operation: OperationIdentity, scope: ProviderScope, reply: RemoteHeaderReply) {
        self.operation = operation
        self.scope = scope
        self.reply = reply
    }

    func authorize(_ request: AnisetteRequest, generations: ContextGenerations) throws -> ContextGenerations {
        guard allowed, request.operation == operation, request.scope == scope else {
            throw remoteAccountFailure(.staleGeneration, operation: request.operation)
        }
        return generations
    }

    func withdrawAuthority() { allowed = false }
    func pauseRead() { paused = true }

    func waitForRead() async {
        if requests.isEmpty {
            await withCheckedContinuation { readStarted = $0 }
        }
    }

    func finishRead() {
        paused = false
        resumeRead?.resume()
        resumeRead = nil
    }

    func readHeaders(_ query: RemoteHeaderQuery, endpoint: ProviderEndpoint, request: AnisetteRequest,
                     deadline: MonotonicDeadline) async throws -> RemoteHeaderReply {
        guard case .legacy = query, request.operation == operation, request.scope == scope,
              deadline == request.deadline, endpoint.url.host == "provider.example.com" else {
            throw remoteAccountFailure(.staleGeneration, operation: request.operation)
        }
        requests.append(request.operation)
        readStarted?.resume()
        readStarted = nil
        if paused {
            await withCheckedContinuation { resumeRead = $0 }
        }
        return reply
    }

    func openProvisioning(endpoint: ProviderEndpoint, request: AnisetteRequest, deadline: MonotonicDeadline)
        async throws -> any RemoteProvisioningConnection {
        throw remoteAccountFailure(.unavailable, operation: request.operation)
    }
}

private struct AccountRemoteLifecycleFixture: AnisettePreparationRuntime {
    let status: ProviderRuntimeStatus

    func readStatus(for scope: ProviderScope, selection: AnisetteSelection?) async throws -> ProviderRuntimeStatus? {
        guard scope == status.scope, selection == nil || status.selection == selection else { return nil }
        return status
    }

    func drain(_ activation: ProviderActivation) async throws { throw remoteAccountFailure(.unavailable) }
    func abandonDrain(_ activation: ProviderActivation) async throws { throw remoteAccountFailure(.unavailable) }
    func activate(_ activation: ProviderActivation) async throws -> ProviderActivationReceipt {
        throw remoteAccountFailure(.unavailable)
    }
    func acquire(_ request: AnisetteRequest, matching status: ProviderRuntimeStatus) async throws -> AnisetteLease {
        throw remoteAccountFailure(.unavailable, operation: request.operation)
    }
}
