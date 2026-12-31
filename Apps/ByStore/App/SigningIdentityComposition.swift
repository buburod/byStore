import Foundation
@_spi(PrivateStore) import ByStoreDomain
@_spi(PortalComposition) @_spi(PrivateStore) @_spi(RemoteAccountComposition) import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows

/// M01 supplies presentation inputs and the already scoped M03/M05 services. Verified
/// profile material belongs to the M07 intake, including when a Portal effect is confirmed.
struct SigningIdentityOwnerRegistration: Sendable {
    typealias ReadIssuedProfile = @Sendable (
        PortalResourceKey, ProfileID, PortalReceipt, BundleTarget, MainAndExtensionProfiles.Request, SessionLease
    ) async throws -> MainAndExtensionProfiles.Material?

    let portal: PortalOwnerRegistration
    let decisions: any DecisionPort
    let inputs: any VaultSecretInputAccess
    let readIssuedProfile: ReadIssuedProfile?

    init(portal: PortalOwnerRegistration, decisions: any DecisionPort, inputs: any VaultSecretInputAccess,
         readIssuedProfile: ReadIssuedProfile? = nil) {
        self.portal = portal
        self.decisions = decisions
        self.inputs = inputs
        self.readIssuedProfile = readIssuedProfile
    }
}

/// Wires original M06/M07 owners to the exact M03 session and M05 observations.
/// Selections and results are returned to the caller. M01 keeps no second registry or writer.
struct SigningIdentityComposition: Sendable {
    struct Request: Sendable, CustomDebugStringConvertible {
        let signer: CertificateReuse.Request
        let certificatePage: PortalPageRequest
        let devicePage: PortalPageRequest
        let device: PortalDeviceIdentifier
        let targets: [BundleTarget]
        let overrides: [ProfileOverrideReference]
        let retained: [BundleRelativePath: ProfileID]

        var debugDescription: String { "SigningIdentityComposition.Request(<redacted>)" }
    }

    struct Planned: Sendable, CustomDebugStringConvertible {
        let plan: ProvisionPlan
        let signer: SigningLease
        fileprivate let identity: IdentityReference
        fileprivate let request: Request
        fileprivate let provisioning: SessionLease

        var debugDescription: String { "SigningIdentityComposition.Planned(<redacted>)" }
    }

    let portal: PortalComposition
    private let authentication: AppleAuthenticationAdapter
    private let identities: IdentitiesRepository
    private let profiles: ProvisioningRepository
    private let importer: P12IdentityImport
    private let exporter: P12IdentityExport
    private let creation: CertificateCreation?
    private let configurationScope: SettingScope
    private let clock: any MonotonicClock
    private let wallNow: @Sendable () -> Date
    private let evaluator: any CertificateStatusEvaluationPort
    private let requireAdmission: @Sendable () async throws -> Void
    private let readIssued: SigningIdentityOwnerRegistration.ReadIssuedProfile?

    init(portal: PortalComposition, registration: SigningIdentityOwnerRegistration,
         identities: IdentitiesRepository, profiles: ProvisioningRepository, clock: any MonotonicClock,
         wallNow: @escaping @Sendable () -> Date = { Date() },
         evaluator: any CertificateStatusEvaluationPort = OCSPClient(),
         requireAdmission: @escaping @Sendable () async throws -> Void) {
        self.portal = portal
        authentication = registration.portal.authentication
        configurationScope = registration.portal.configurationScope
        self.identities = identities
        self.profiles = profiles
        importer = P12IdentityImport(identities: ProtectedIdentityImportPort(inputAccess: registration.inputs,
            identities: identities), clock: clock)
        exporter = P12IdentityExport(identities: identities, clock: clock)
        let acquisition = portal.canMutate ? registration.portal.transport.port as? any CertificateAcquisitionPortal : nil
        creation = acquisition.map {
            CertificateCreation(custody: identities, portal: $0, clock: clock)
        }
        self.clock = clock
        self.wallNow = wallNow
        self.evaluator = evaluator
        self.requireAdmission = requireAdmission
        readIssued = registration.readIssuedProfile
    }

    func importIdentity(_ input: ProtectedIdentityInput, interaction: InteractionPolicy) async throws
        -> P12IdentityImportOutcome {
        try check(input.scope, keyGenerations: input.generations, before: input.deadline)
        _ = try await session(.signingIdentity, before: input.deadline)
        return await importer.run(input, interaction: interaction)
    }

    func exportIdentity(_ request: IdentityProtectedDestinationRequest, protection: ExportProtection,
                        interaction: InteractionPolicy) async throws -> P12IdentityExportOutcome {
        try check(request.identity.scope, keyGenerations: request.identity.generations, before: request.deadline)
        _ = try await session(.signingIdentity, before: request.deadline)
        return await exporter.run(request, protection: protection, interaction: interaction)
    }

    func changeExportability(_ change: IdentityExportabilityChange, interaction: InteractionPolicy) async throws
        -> IdentityReference {
        guard change.ownerScope == portal.owner else { throw failure(.staleGeneration, change.operation) }
        try check(change.identity.scope, keyGenerations: change.identity.generations, before: change.deadline)
        _ = try await session(.signingIdentity, before: change.deadline)
        return try await identities.changeKeyExportability(change, interaction: interaction)
    }

    func prepareCertificate(_ request: IdentityAcquisition, name: PortalDisplayName,
                            usage: PortalCertificateUsage) async throws -> IdentityLifecycleRecord {
        guard request.scope == portal.owner, let creation else { throw failure(.unavailable, request.operation) }
        let signing = try await session(.signingIdentity, before: request.deadline)
        return try await creation.prepare(request, signing: signing, name: name, usage: usage,
            configurationScope: configurationScope, configurationRevision: portal.configuration.revision)
    }

    func issueCertificate(_ prepared: IdentityLifecycleRecord, dispatch: CertificateAcquisitionDispatch,
                          request: IdentityAcquisition) async throws -> CertificateCreation.Result {
        guard request.scope == portal.owner, let creation else { throw failure(.unavailable, request.operation) }
        let signing = try await session(.signingIdentity, before: request.deadline)
        let reading = try await session(.portalRead, before: request.deadline)
        let mutation = try await session(.portalMutation, before: request.deadline)
        return try await creation.issue(prepared, dispatch: dispatch, request: request,
            signing: signing, mutation: mutation, reading: reading)
    }

    func cancelCertificate(_ request: IdentityAcquisition) async throws -> CertificateCreation.Result? {
        guard request.scope == portal.owner else { throw failure(.staleGeneration, request.operation) }
        guard let creation else { throw failure(.unavailable, request.operation) }
        let signing = try await session(.signingIdentity, before: request.deadline)
        try await requireAdmission()
        return try await creation.cancel(request, signing: signing)
    }

    func reconcileCertificate(_ request: IdentityAcquisition) async throws -> CertificateCreation.Result? {
        guard request.scope == portal.owner, let creation else { throw failure(.unavailable, request.operation) }
        let signing = try await session(.signingIdentity, before: request.deadline)
        let reading = try await session(.portalRead, before: request.deadline)
        return try await creation.reconcile(request, signing: signing, reading: reading)
    }

    func plan(_ request: Request) async throws -> Planned {
        let signer = request.signer
        try check(signer.retained.scope, keyGenerations: signer.retained.generations, before: signer.deadline)
        guard signer.owner == portal.owner, signer.context.scope == portal.owner.scope,
              signer.context.generations == portal.owner.generations,
              signer.context.configurationRevision == portal.configuration.revision else {
            throw failure(.staleGeneration, signer.operation)
        }
        guard let revision = signer.context.planDigests.profile,
              (1...ProvisionRequest.maximumTargets).contains(request.targets.count),
              request.overrides.count <= ProvisionRequest.maximumOverrides,
              request.retained.count <= ProvisionRequest.maximumTargets else {
            throw failure(.invalidInput, signer.operation)
        }
        let reading = try await session(.portalRead, before: signer.deadline)
        let certificate = try await observe(.certificate, page: request.certificatePage, lease: reading, before: signer.deadline)
        let devices = try await observe(.device, page: request.devicePage, lease: reading, before: signer.deadline)
        let resolved = try await resolve(signer, certificate: certificate)
        let provisioning = try await session(.provisioning, before: signer.deadline)
        let input = try ProvisionRequest(scope: portal.owner, expectedDevice: request.device,
            identity: resolved.lease.selection, identityReport: resolved.report, targetGraph: request.targets,
            profileOverrides: request.overrides, portalSnapshots: [certificate, devices], operation: signer.operation,
            context: signer.context, deadline: resolved.lease.deadline)
        try await authentication.validateProvisioningSession(provisioning)
        try await requireAdmission()
        try resolved.lease.validate(selection: input.identity, operation: input.operation, context: input.context, at: clock.now())
        let result = try MainAndExtensionProfiles.plan(input, revision: revision, retained: request.retained,
            session: provisioning, at: clock.now(), wallTime: wallNow())
        // A successful Portal listing is not authority to generate a profile on a route with
        // no protected intake. Existing exact profiles remain subject to M07 authorization.
        if result.profileSources.contains(where: { $0.source == .acquireNew }), readIssued == nil || !portal.canMutate {
            throw failure(.unavailable, signer.operation)
        }
        return Planned(plan: result, signer: resolved.lease, identity: resolved.current,
                       request: request, provisioning: provisioning)
    }

    func acquire(_ planned: Planned, operation: OperationPlan, targets: MainAndExtensionProfiles.Targets,
                 expected: StoreRevision, batchID: UUID, generation: [MainAndExtensionProfiles.Generation] = []) async throws
        -> MainAndExtensionProfiles.Result {
        let selected = planned.request.signer
        guard operation.context == planned.signer.context, planned.plan.authorization.scope == portal.owner,
              generation.isEmpty || readIssued != nil else { throw failure(.staleGeneration, selected.operation) }
        try await authentication.validateProvisioningSession(planned.provisioning)
        let reading = try await session(.portalRead, before: planned.plan.authorization.deadline)
        let certificate = try await observe(.certificate, page: planned.request.certificatePage,
                                            lease: reading, before: planned.plan.authorization.deadline)
        let fresh = try await resolve(selected, certificate: certificate)
        guard fresh.current == planned.identity, fresh.lease.keyReference == planned.signer.keyReference,
              fresh.lease.selection == planned.signer.selection else { throw failure(.staleGeneration, selected.operation) }
        let workflow = MainAndExtensionProfiles(portal: portal, clock: clock, wallTime: wallNow,
            requireCurrent: { request, lease in
                try await requireAdmission()
                _ = try await identities.inspect(planned.identity)
                try await authentication.validateProvisioningSession(lease)
                try planned.signer.validate(selection: request.plan.authorization.identity, operation: selected.operation,
                                            context: operation.context, at: clock.now())
                try fresh.lease.validate(selection: planned.signer.selection, operation: selected.operation,
                                          context: operation.context, at: clock.now())
            }, read: { source, target, request, lease in
                switch source {
                case .retained(let id):
                    let row = try await profiles.historicalProfile(id, scope: portal.owner,
                                                                  deadline: request.plan.authorization.deadline)
                    guard let row, !row.retired else { return nil }
                    return .init(profile: row.profile, file: row.file)
                case .issued(let key, let id, let receipt):
                    return try await readIssued?(key, id, receipt, target, request, lease)
                }
            }, save: { set, plan, files, batch, revision in
                try await profiles.save(set, against: plan, protectedFiles: files, batchID: batch, expected: revision)
            }, readDraft: { request, revision in
                let plan = request.plan.authorization
                let draft = try await profiles.historicalDraft(plan.operation, revision: revision,
                                                               scope: plan.scope, deadline: plan.deadline)
                return draft?.hasExactFileBindings == true ? draft?.profiles : nil
            })
        let mutation = generation.isEmpty ? nil : try await session(.portalMutation, before: planned.plan.authorization.deadline)
        return try await workflow.acquire(.init(plan: planned.plan, operation: operation, targets: targets,
            expectedRevision: expected, batchID: batchID), session: planned.provisioning,
            generation: generation, mutationSession: mutation, readSession: mutation == nil ? nil : reading)
    }

    private func resolve(_ request: CertificateReuse.Request, certificate: PortalSnapshot) async throws
        -> CertificateReuse.Revalidated {
        guard request.owner == portal.owner, request.context.configurationRevision == portal.configuration.revision,
              request.policy.use == .appleService, request.policy.requiresTrustedIssuer,
              let team = request.signingKey.accountTeam, let resource = request.expectedPortalResource,
              let row = certificate.resources.compactMap({ item -> PortalCertificateDescriptor? in
                  guard case .certificate(let value) = item, value.key.accountTeam == team,
                        value.key.resourceID.rawValue == resource.rawValue else { return nil }
                  return value
              }).first, row.certificateID == request.signingKey.certificateID,
              row.publicKeyFingerprint.map({ $0 == request.signingKey.publicKeyFingerprint }) ?? true,
              row.status != .revoked, row.status != .expired else { throw failure(.unavailable, request.operation) }

        let signing = try await session(.signingIdentity, before: request.deadline)
        let account = try await authentication.signingAccount(signing)
        guard let verified = account.verifiedIdentity else { throw failure(.unavailable, request.operation) }
        let reuse = CertificateReuse(clock: clock, wallNow: wallNow, readAuthority: { _ in
            CertificateReuse.Authority(account: account, session: signing)
        }, inspectProtectedMaterial: { request, lease in
            let observation = try await identities.inspectForSigning(.init(identity: request.retained,
                operation: request.operation, deadline: request.deadline), session: lease,
                status: evaluator, wallNow: wallNow)
            let report = observation.report
            // The exact DER digest binds the key and dates even when the Portal listing
            // omits its metadata fields. Any supplied metadata must agree.
            guard row.expiresAt.map({ $0 == report.certificate.validity.notAfter }) ?? true,
                  row.status == .active || observation.status.status == .good else {
                throw failure(.unavailable, request.operation)
            }
            return .init(operation: request.operation, session: lease, retained: request.retained,
                retainedBinding: observation.binding, retainedAccount: verified, current: request.retained,
                currentReport: report, currentKey: observation.binding.keyReference,
                statusEvidence: observation.status, deadline: request.deadline)
        }, confirmCurrent: { request, _ in
            try await requireAdmission()
            _ = try await identities.inspect(request.retained)
            return CertificateReuse.Authority(account: try await authentication.signingAccount(signing), session: signing)
        })
        return try await reuse.resolve(request)
    }

    private func observe(_ kind: PortalResourceKind, page: PortalPageRequest, lease: SessionLease,
                         before deadline: MonotonicDeadline) async throws -> PortalSnapshot {
        try await portal.resources(.init(scope: portal.owner, kind: kind, page: page, deadline: deadline), session: lease)
    }

    private func session(_ purpose: ApplePurpose, before deadline: MonotonicDeadline) async throws -> SessionLease {
        try await requireAdmission()
        let lease = try await authentication.sessionLease(portal.owner, purpose: purpose)
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()), deadline.instant <= lease.deadline.instant else {
            throw failure(.deadlineExceeded)
        }
        try lease.validate(scope: portal.owner, purpose: purpose, at: clock.now())
        return lease
    }

    private func check(_ scope: Scope, keyGenerations: ContextGenerations, before deadline: MonotonicDeadline) throws {
        if Task.isCancelled { throw failure(.cancelled) }
        guard !deadline.isExpired(at: clock.now()) else { throw failure(.deadlineExceeded) }
        guard scope == portal.owner.scope,
              keyGenerations == ContextGenerations(account: portal.owner.generations.account, team: portal.owner.generations.team) else {
            throw failure(.staleGeneration)
        }
    }

    private func failure(_ code: FailureCode, _ operation: OperationIdentity? = nil) -> Failure {
        let cancelled = code == .cancelled || code == .deadlineExceeded
        return Failure(classification: .init(domain: cancelled ? .cancellation : .authorization, code: code,
            phase: .validating, retry: .newAttempt, effectCertainty: code == .cancelled ? .cancelled : .unavailable,
            recoveryAction: .none), operationID: operation?.operationID, attemptID: operation?.attemptID, scope: portal.owner.scope)
    }
}
