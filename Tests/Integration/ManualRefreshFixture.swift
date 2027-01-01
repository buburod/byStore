@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStoreWorkflows
import Foundation
import XCTest

func withManualRefresh(
    _ mode: ManualRefreshFixture.Mode = .success,
    _ body: (ManualRefreshFixture) async throws -> Void
) async throws {
    let material = try InstallMaterialFixture()
    let store = try await material.open()
    do {
        let fixture = try await ManualRefreshFixture(material: material, store: store, mode: mode)
        try await body(fixture)
        try await store.close()
        material.cleanup()
    } catch {
        try? await store.close()
        material.cleanup()
        throw error
    }
}

final class ManualRefreshFixture: Sendable {
    enum Mode: Sendable {
        case success, changedSigner, unknownSigner, unknownStatus, unavailableStatus, revoked
        case staleIdentity, staleSelectionDuringStatus, cancelDuringStatus
        case keyLostAfterPreparation, keyLostAfterReadback, expiredAfterPreparation
        case lostSecond, acknowledgementOnly, wrongReadbackDigest, drainFailure
        case publishRollback, publishUnknown, startUnknown
    }

    let material: InstallMaterialFixture
    let store: PrivateStore
    let repository: AppManagementRepository
    let request: ManualAppRefresh.Request
    let repairPlan: AppPlan
    let originalFile: ProtectedFileReference
    let runtime: ManualRefreshRuntime
    let sourceProfiles: MainAndExtensionProfiles.Request
    let identity: IdentityReference
    let identityReport: IdentityReport
    let mode: Mode

    init(material: InstallMaterialFixture, store: PrivateStore, mode: Mode) async throws {
        self.material = material
        self.store = store
        self.mode = mode
        let runtime = ManualRefreshRuntime(deadline: material.deadline)
        self.runtime = runtime
        let fence = ConfigurationGenerationFenceCoordinator(initial: [material.scope.scope: material.scope.generations],
            clock: runtime)
        repository = try AppManagementRepository(store: store, schema: material.schema,
            installationID: material.base.installation, generations: fence, clock: runtime)
        let candidate = try await material.request(store, kind: .profileRefresh, sources: .new)
        sourceProfiles = candidate

        let owner = ArtifactsRepository(store: store, schema: material.schema, files: material.files,
            rootID: material.base.rootID, clock: material.clock)
        let original = try await SourcePipelineFixture.captureOriginal(material, store: store, artifacts: owner)
        let file = try SourcePipelineFixture.file(original.resource)
        originalFile = file
        let inspected = try ArtifactOwnershipRecord(subject: .inspected(material.manifest, parent: material.artifact), file: file)
        _ = try await owner.publish(inspected, operation: material.operation, expected: material.revision(store),
            batchID: UUID(), deadline: material.deadline)
        let boundProfiles = try material.targets.map { target in
            try InstalledProfileBinding(scope: material.scope, application: material.installed, device: material.device.identifier,
                target: target, profileID: .init(digest: material.digest), profileUUID: UUID(), identity: material.selection,
                certificateID: material.selection.signingKey.certificateID, revision: .init(rawValue: 1))
        }
        let main = material.targets[0]
        let extensions = try material.targets.dropFirst().map {
            try InstalledExtensionRecord(path: $0.path, parentPath: main.path, originalBundleID: $0.originalBundleID,
                effectiveBundleID: $0.effectiveBundleID, profileID: .init(digest: material.digest))
        }
        let signer: InstalledSignerReference? = mode == .unknownSigner ? nil : .init(
            identityID: material.selection.identityID, signingKey: material.selection.signingKey)
        let installed = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: material.installed,
            revision: .init(rawValue: 1), scope: material.scope.scope, mainBundlePath: main.path,
            originalMainBundleID: main.originalBundleID, extensions: extensions, artifactID: material.artifact.id,
            manifestID: material.manifest.id, signer: signer, profileBindings: boundProfiles, version: "1.1", build: "3",
            installedAt: InstallMaterialFixture.wall.addingTimeInterval(-120),
            expiresAt: InstallMaterialFixture.wall.addingTimeInterval(30), activity: .active, evidence: .init(level: .independentlyObserved))
        try await SourcePipelineFixture.seed(installed, file: file, f: material, repo: repository)
        await owner.releaseOriginal(original)

        let selection = try SelectionContext(scope: installed.scope, selectedApplications: [
            .installed(id: installed.installedApplicationID, key: installed.key, revision: installed.revision)
        ], configurationRevision: candidate.operation.context.configurationRevision, generations: material.scope.generations,
            interactionPolicy: .foreground, deadline: material.deadline)
        let expected = try InstalledApplicationExpectation(installedApplicationID: installed.installedApplicationID,
            key: installed.key, revision: installed.revision, originalMainBundleID: installed.originalMainBundleID,
            signer: installed.signer, extensionBundleIDs: extensions.map(\.effectiveBundleID))
        let context = DeviceRequestContext(operation: material.operation, scope: installed.scope,
            generations: selection.generations, deadline: selection.deadline)
        let capabilities = try [DeviceCapability.profileInstall, .profileList].map { kind in
            try Self.profileCapability(kind, context: context, digest: material.digest)
        }
        let plan = try AppPlan(command: .profileRefresh(trigger: .init(UUID())), selection: selection, operationPlan: candidate.operation,
            attemptID: material.operation.attemptID, expectedInstalledApplications: [expected], capabilitySnapshots: capabilities,
            provisionPlan: candidate.plan, issuedAt: runtime.now())
        let ownerScope = try Scope(installationID: installed.scope.installationID,
            accountID: installed.scope.accountID, teamID: installed.scope.teamID)
        identity = try IdentityReference(identityID: material.selection.identityID, scope: ownerScope,
            generations: material.selection.keyGenerations, inventoryRevision: .init(rawValue: 1),
            identityRevision: candidate.plan.authorization.identityReport.revision)
        identityReport = candidate.plan.authorization.identityReport
        request = try .init(plan: plan, installed: installed, identity: identity)

        let repair = try await material.request(store, kind: .fullResign, sources: .retained, changedSigner: true)
        let repairOperation = repair.plan.authorization.operation
        let repairContext = DeviceRequestContext(operation: repairOperation, scope: selection.scope,
            generations: selection.generations, deadline: selection.deadline)
        let repairCapabilities = try [DeviceCapability.artifactTransfer, .installedAppQuery, .ipaInstall].map {
            try SourcePipelineFixture.capability($0, context: repairContext, hash: material.digest)
        }
        repairPlan = try AppPlan(command: .fullResign, selection: selection, operationPlan: repair.operation,
            attemptID: repairOperation.attemptID, expectedInstalledApplications: [expected], capabilitySnapshots: repairCapabilities,
            inputArtifact: material.artifact, manifest: material.manifest, provisionPlan: repair.plan, issuedAt: runtime.now())
    }

    var before: InstalledApplicationRecord { request.installed }
    var events: [String] { runtime.events }

    func read() async throws -> InstalledApplicationRecord? {
        try await repository.record(before.installedApplicationID, scope: before.scope,
            generations: material.scope.generations, deadline: material.deadline)
    }

    func journal() async throws -> OperationSnapshot {
        try await repository.recoverySnapshot(request.plan.operationID, scope: before.scope,
            generations: material.scope.generations, deadline: material.deadline)
    }

    func workflow(repair: Bool = true, planner: ManualAppRefresh.PrepareRepair? = nil,
                  start: ManualAppRefresh.Start? = nil,
                  installed: CertificateValidationBeforeRefresh.ReadInstalled? = nil) -> ManualAppRefresh {
        let status = ManualRefreshStatus(fixture: self)
        let readRepair: ManualAppRefresh.PrepareRepair = { [self] selection in
            runtime.note("repair-plan")
            XCTAssertEqual(selection, request.plan.selection)
            return repairPlan
        }
        return ManualAppRefresh(currentSelection: { [self] operation in
                runtime.note("selection-read")
                XCTAssertEqual(operation, request.plan.identity)
                let selected = request.plan.selection
                if runtime.selectionChanged {
                    return try .init(scope: selected.scope, selectedApplications: selected.selectedApplications,
                        configurationRevision: .init(rawValue: selected.configurationRevision.rawValue + 1),
                        generations: selected.generations, interactionPolicy: selected.interactionPolicy, deadline: selected.deadline)
                }
                return selected
            }, readInstalled: installed ?? { [self] _ in
                runtime.note("installed-read")
                return try await read()
            }, identities: status, evaluator: status,
            start: start ?? { [self] plan in
                runtime.note("renewal-start")
                XCTAssertEqual(plan, request.plan)
                if mode == .startUnknown { throw NSError(domain: "private-refresh-start", code: 93) }
                return try await SourcePipelineFixture.start(plan.operationPlan, plan.identity, f: material, repo: repository)
            }, currentRenewal: { [self] input in
                let state = try await journal()
                guard state.plan == input.plan.operationPlan, state.attemptID == input.plan.attemptID,
                      state.state == .running, state.executionMode == .normal, !state.cancellationRequested else {
                    throw failure(.staleGeneration)
                }
            }, prepare: { [self] input in
                try await prepare(input)
            }, perform: { [self] delivery, effect in
                try await perform(delivery, effect: effect)
            }, drain: { [self] delivery in
                runtime.drained(delivery.lease.id)
                if mode == .drainFailure { throw NSError(domain: "private-refresh-drain", code: 92) }
            }, persist: { [self] command in
                try await repository.persist(command, recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, publish: { [self] event, installed in
                runtime.note("publish")
                if mode == .publishRollback { await store.armFaultForTesting(.failAfterOutboxWrite) }
                if mode == .publishUnknown { await store.armFaultForTesting(.unknownAfterSave) }
                let hold = InstalledArtifactHold(ownerKey: .manifest(material.manifest.id), artifactID: material.artifact.id,
                    manifestID: material.manifest.id, file: originalFile)
                return try await repository.commitOutcome(event, installedState: installed, holds: [hold],
                    recovery: .init(operationResources: .unchanged, eventResources: .resourceFree))
            }, prepareRepair: repair ? (planner ?? readRepair) : nil, clock: runtime, date: { InstallMaterialFixture.wall })
    }

    func prepare(_ input: ProfileOnlyRenewal.Request) async throws -> ProfileOnlyRenewal.Prepared {
        runtime.note("profile-prepare")
        let provision = try XCTUnwrap(input.plan.provisionPlan)
        let ownerRequest = MainAndExtensionProfiles.Request(plan: provision, operation: sourceProfiles.operation,
            targets: .installed(input.previous), expectedRevision: try await material.revision(store), batchID: UUID())
        let commands = try await material.commands(ownerRequest, renewing: true)
        let prepared = try material.prepared(await material.acquire(store, ownerRequest, commands: commands))
        let context = DeviceRequestContext(operation: input.plan.identity, scope: input.plan.selection.scope,
            generations: input.plan.selection.generations, deadline: input.plan.selection.deadline)
        let deliveries = try material.targets.reversed().map { target in
            let profile = try XCTUnwrap(prepared.profiles.profile(for: target.path))
            let file = try XCTUnwrap(prepared.file(for: target.path))
            let candidate = try ProfileCandidate(input: .init(referenceID: file.id, expectedDigest: profile.profileID,
                scope: material.scope, operation: input.plan.identity, deadline: material.deadline),
                target: target, profile: profile, at: runtime.now())
            let binding = try InstalledProfileBinding(scope: material.scope, application: before.key,
                device: material.device.identifier, target: target, profileID: profile.profileID, profileUUID: profile.profileUUID,
                identity: material.selection, certificateID: material.selection.signingKey.certificateID, revision: .init(rawValue: 2))
            let command = DeviceCommand.installProfile(target: before.key.deviceID, profile: profile.profileID, expectedPriorState: .absent)
            let capability = try Self.profileCapability(.profileInstall, context: context, digest: material.digest)
            let leaseRequest = try CapabilityRequest(target: before.key.deviceID, capability: .profileInstall, key: capability.key, context: context)
            let lease = try DeviceLease(id: UUID(), request: leaseRequest, capability: capability,
                serviceGeneration: .init(serviceID: capability.key.service, generation: .init(rawValue: 1)),
                expiresAt: capability.expiresAt, now: runtime.now())
            let effect = EffectIntent(operationID: input.plan.operationID, effectID: .init(UUID()), attemptID: input.plan.attemptID,
                planVersion: input.plan.operationPlan.version, kind: .profileMutation, scope: before.scope,
                generations: context.generations, subjectIDs: command.subjectIDs, desiredDigest: command.desiredDigest,
                priorDigest: command.expectedPriorDigest, deadline: context.deadline, requiresObservation: true)
            return ProfileOnlyRenewal.Delivery(candidate: candidate, binding: binding, command: command, lease: lease, effect: effect)
        }
        if mode == .expiredAfterPreparation { runtime.expire() }
        return .init(profiles: prepared.profiles, deliveries: deliveries)
    }

    private func perform(_ delivery: ProfileOnlyRenewal.Delivery, effect: OperationEffect) async throws -> DeviceObservation {
        XCTAssertEqual(effect.status, .submitted)
        XCTAssertEqual(effect.intent, delivery.effect)
        guard case .installProfile = delivery.command else { throw failure(.invalidInput) }
        let profile = try await material.owner(store).historicalProfile(delivery.binding.profileID,
            scope: material.scope, deadline: material.deadline)
        XCTAssertEqual(profile?.profile, delivery.candidate.profile)
        XCTAssertEqual(profile?.file.id, delivery.candidate.inputReferenceID)
        let count = runtime.note("profile-install")
        if mode == .lostSecond && count == 2 { throw NSError(domain: "private-refresh-misagent", code: 94) }
        let acknowledged = mode == .acknowledgementOnly
        let digest = mode == .wrongReadbackDigest ? material.digest : profile?.file.digest
        if !acknowledged { runtime.note("profile-readback") }
        let receipt = EffectReceipt(operationID: delivery.effect.operationID, effectID: delivery.effect.effectID,
            scope: delivery.effect.scope, generations: delivery.effect.generations,
            serviceGeneration: delivery.lease.serviceGeneration, subjectIDs: delivery.effect.subjectIDs,
            recordedAt: InstallMaterialFixture.wall, certainty: acknowledged ? .unknown : .confirmed,
            evidence: .init(level: acknowledged ? .serviceAcknowledged : .independentlyObserved,
                expectedDigest: delivery.effect.desiredDigest, actualDigest: acknowledged ? nil : digest))
        return try DeviceObservation(result: .effect(receipt), observedSubjects: delivery.effect.subjectIDs,
            backendCode: nil, evidence: acknowledged ? .serviceCompleted : .readBackVerified)
    }

    private static func profileCapability(_ kind: DeviceCapability, context: DeviceRequestContext,
                                          digest: ByStoreDomain.SHA256Digest) throws -> CapabilitySnapshot {
        let key = try CapabilityKey(backend: .init(identifier: "idevice", revision: "fixture"), artifactDigest: digest,
            osBuild: "fixture", deviceFamily: "phone", protocolKind: .lockdown, route: .usb,
            service: .init("com.apple.misagent"), featureVariant: "fixture")
        return try .init(target: XCTUnwrap(context.scope.deviceID), capability: kind, key: key, status: .qualified(.init(UUID())),
            generations: context.generations, observedAt: .init(uptimeNanoseconds: 1), expiresAt: context.deadline.instant)
    }

    func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .application, code: code, phase: .observing,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
    }
}

final class ManualRefreshRuntime: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: MonotonicDeadline
    private var ticks: UInt64 = 10
    private var log: [String] = []
    private var released: [UUID] = []
    private var changed = false

    init(deadline: MonotonicDeadline) { self.deadline = deadline }
    func now() -> MonotonicInstant { lock.withLock { .init(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = deadline.instant.uptimeNanoseconds } }
    var events: [String] { lock.withLock { log } }
    var drainedLeases: [UUID] { lock.withLock { released } }
    var selectionChanged: Bool { lock.withLock { changed } }
    func changeSelection() { lock.withLock { changed = true } }

    @discardableResult
    func note(_ event: String) -> Int {
        lock.withLock {
            log.append(event)
            return log.filter { $0 == event }.count
        }
    }

    func drained(_ lease: UUID) {
        lock.withLock {
            released.append(lease)
            log.append("drain")
        }
    }
}

private struct ManualRefreshStatus: IdentitiesPort, CertificateStatusEvaluationPort {
    let fixture: ManualRefreshFixture

    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        let f = fixture
        f.runtime.note("identity-read")
        XCTAssertEqual(reference, f.identity)
        let prior = f.identityReport
        let signingKey = f.mode == .changedSigner ? f.material.replacement.signingKey : prior.signingKey
        let certificate = try CertificateMetadata(certificateID: signingKey.certificateID,
            publicKeyFingerprint: signingKey.publicKeyFingerprint, subject: .init(rawValue: "private-executable-signer"),
            issuer: nil, teamClaim: signingKey.accountTeam, remoteCertificateID: nil, validity: prior.certificate.validity,
            issuerTrust: .trusted, revocation: .init(status: .unknown, evidenceLevel: nil, observedAt: nil))
        let events = f.events
        let missing = (f.mode == .keyLostAfterPreparation && events.contains("profile-prepare"))
            || (f.mode == .keyLostAfterReadback && events.contains("profile-readback"))
        return try IdentityReport(identityID: reference.identityID, signingKey: signingKey, keyOwner: prior.keyOwner,
            scope: reference.scope, generations: reference.generations,
            revision: f.mode == .staleIdentity ? .init(rawValue: 2) : reference.identityRevision,
            lifecycleStatus: .active, keyAvailability: missing ? .missing : .available,
            keyCorrespondence: missing ? .unknown : .verified, certificate: certificate,
            profileMembership: prior.profileMembership, observedAt: InstallMaterialFixture.wall)
    }

    func readCertificateMaterial(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityCertificateMaterialRead {
        let f = fixture
        f.runtime.note("material-read")
        XCTAssertEqual(request.identity, f.identity)
        XCTAssertEqual(request.operation, f.request.plan.identity)
        return try .init(identity: request.identity, certificateID: f.identityReport.certificate.certificateID,
            leafDER: Data("private-controlled-leaf".utf8), issuerDER: Data("private-controlled-issuer".utf8))
    }

    func evaluateCertificateStatus(_ request: CertificateStatusEvaluationRequest) async throws -> CertificateStatusEvidence {
        let f = fixture
        f.runtime.note("certificate-status")
        XCTAssertEqual(request.operation, f.request.plan.identity)
        XCTAssertEqual(request.material.identity, f.identity)
        if f.mode == .staleSelectionDuringStatus { f.runtime.changeSelection() }
        if f.mode == .cancelDuringStatus { withUnsafeCurrentTask { $0?.cancel() } }
        let status: CertificateRevocationStatus
        switch f.mode {
        case .unknownStatus: status = .unknown
        case .unavailableStatus: status = .unavailable
        case .revoked: status = .revoked
        default: status = .good
        }
        let checked = status == .good || status == .revoked
        return try .init(identity: f.identity, certificateID: request.material.certificateID, status: status,
            evidenceLevel: checked ? .cryptographicallyVerified : nil, observedAt: checked ? InstallMaterialFixture.wall : nil,
            platformValidUntil: checked ? InstallMaterialFixture.wall.addingTimeInterval(120) : nil,
            nextAction: status == .good ? nil : status == .revoked ? .replaceCertificate : .retryWhenAvailable)
    }

    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport { try unexpected() }
    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID { try unexpected() }
    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease { try unexpected() }
    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt { try unexpected() }
    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate { try unexpected() }
    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch { try unexpected() }
    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID { try unexpected() }

    private func unexpected<Value>() throws -> Value {
        fixture.runtime.note("unexpected-identity-effect")
        XCTFail("Manual profile renewal must only read identity authority")
        throw fixture.failure(.userRejected)
    }
}
