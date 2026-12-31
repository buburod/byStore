import Foundation
import SwiftUI
@_spi(PortalTransport) import ByStoreDomain
@_spi(PortalComposition) @_spi(RemoteAccountComposition) import ByStoreInfrastructure

typealias PortalSessionValidation = @Sendable (SessionLease) async throws -> Void

/// M01 binds the selected Portal owner to one application writer and configuration.
/// Transport policy, prompt construction, dispatch and reconciliation remain owner operations.
struct PortalComposition: PortalPort, IdentityCertificateRevocationPort {
    let owner: AccountTeamScope
    let configuration: ConfigSnapshotID

    private let portal: any PortalPort
    private let cache: PortalRepository
    private let current: PortalSessionValidation
    private let clock: any MonotonicClock
    private let admitsMutation: Bool
    private var revocations: (any IdentityCertificateRevocationPort)?
    var canMutate: Bool { admitsMutation }

    init(owner: AccountTeamScope, configuration: ConfigSnapshotID, store: PrivateStore, schema: StoreSchema,
         transport: ApplicationPortalTransport, revocations: (any IdentityCertificateRevocationPort)?,
         clock: any MonotonicClock, validateSession: @escaping PortalSessionValidation) throws {
        guard configuration.scope.installationID == owner.installationID,
              configuration.schemaVersion == SettingSchema.v1Version else {
            throw portalCompositionFailure(.staleGeneration, scope: owner.scope)
        }
        self.owner = owner
        self.configuration = configuration
        portal = transport.port
        current = validateSession
        self.clock = clock
        admitsMutation = transport.admitsMutation(in: store, schema: schema)
        self.revocations = revocations
        cache = PortalRepository(store: store, schema: schema, validateCurrentSession: validateSession,
                                 portal: transport.port, clock: clock)
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] {
        try await require(session, purpose: .portalRead)
        let teams = try await portal.teams(session)
        try await require(session, purpose: .portalRead)
        return teams
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        try query.validate(session: session, at: clock.now())
        try await require(session, purpose: .portalRead)
        let snapshot = try await portal.resources(query, session: session)
        try await require(session, purpose: .portalRead)
        try snapshot.validate(query: query, session: session, at: clock.now())
        return snapshot
    }

    func cachedAppID(_ key: PortalResourceKey, session: SessionLease,
                     before deadline: MonotonicDeadline) async throws -> PortalAppIDRecord? {
        try await require(session, purpose: .portalRead)
        return try await cache.read(key, scope: owner, session: session, deadline: deadline)
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        try command.validateFrozenBindings(session: session, effect: effect, at: clock.now())
        try await require(session, purpose: .portalMutation)
        guard admitsMutation else { throw portalCompositionFailure(.unavailable, scope: owner.scope) }
        return try await portal.mutate(command, session: session, effect: effect)
    }

    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        try await require(session, purpose: .portalRead)
        let observation = try await portal.reconcile(intent, session: session)
        try await require(session, purpose: .portalRead)
        try observation.validate(intent: intent, session: session, at: clock.now())
        return observation
    }

    func revokeCertificate(_ request: IdentityCertificateRevocationRequest,
                           interaction: InteractionPolicy) async throws -> IdentityCertificateRevocationResult {
        try Task.checkCancellation()
        guard request.owner == owner, request.configurationScope.identity == configuration.scope,
              request.configurationRevision == configuration.revision else {
            throw portalCompositionFailure(.staleGeneration, scope: owner.scope)
        }
        guard let revocations else { throw portalCompositionFailure(.unavailable, scope: owner.scope) }
        return try await revocations.revokeCertificate(request, interaction: interaction)
    }

    func reconcileCertificateRevocation(_ request: IdentityCertificateRevocationRequest,
                                        resolution: IdentityCertificateRevocationResolution) async throws
        -> IdentityCertificateRevocationResult {
        try Task.checkCancellation()
        guard resolution.owner == owner, resolution.configurationRevision == configuration.revision else {
            throw portalCompositionFailure(.staleGeneration, scope: owner.scope)
        }
        guard let revocations else { throw portalCompositionFailure(.unavailable, scope: owner.scope) }
        return try await revocations.reconcileCertificateRevocation(request, resolution: resolution)
    }

    func readAccess(session: SessionLease) async throws -> PortalResourcesAccess {
        try await require(session, purpose: .portalRead)
        return PortalResourcesAccess(lease: session, portal: self, clock: clock, deadline: { session.deadline })
    }

    mutating func useScopedIdentityOwner(_ identities: IdentitiesRepository) {
        revocations = identities
    }

    private func require(_ session: SessionLease, purpose: ApplePurpose) async throws {
        try Task.checkCancellation()
        try session.validate(scope: owner, purpose: purpose, at: clock.now())
        try await current(session)
        try Task.checkCancellation()
        try session.validate(scope: owner, purpose: purpose, at: clock.now())
    }
}

struct PortalOwnerRegistration: Sendable {
    let authentication: AppleAuthenticationAdapter
    let configurationScope: SettingScope
    let transport: ApplicationPortalTransport
    let revocations: (any IdentityCertificateRevocationPort)?
}

typealias PortalOwnerLoader = @Sendable (AccountTeamScope) async throws -> PortalOwnerRegistration

func portalCompositionFailure(_ code: FailureCode, scope: Scope? = nil) -> Failure {
    Failure(classification: .init(domain: .transport, code: code, phase: .validating,
        retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .none), scope: scope)
}

#if os(iOS)
struct PortalResourcesRouteView: View {
    let startup: RecoveryStartupComposition
    let scene: @MainActor @Sendable () -> IdentityDecisionScene?
    @State private var presentation: PortalPresentation?

    var body: some View {
        Group {
            if let presentation {
                PortalResourcesView(context: presentation.context, access: presentation.access, scene: scene)
                    .id(presentation.context)
            } else {
                PortalResourcesView(context: nil, access: nil, scene: scene)
            }
        }
        .task(id: scene()) {
            presentation = nil
            guard let expected = scene() else { return }
            if let result = try? await startup.portalPresentation(),
               !Task.isCancelled, scene() == expected {
                presentation = result
            }
        }
        .onDisappear { presentation = nil }
    }
}
#endif

struct PortalPresentation: Sendable {
    let context: PortalResourcesContext
    let access: PortalResourcesAccess
}
