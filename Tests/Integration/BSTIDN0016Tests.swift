@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import CryptoKit
import Foundation
import XCTest

final class BSTIDN0016Tests: XCTestCase {
    func testInventoryDistinguishesLiveEligibilityFromStoredIdentityMetadata() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let local = try f.request()
        let workflow = f.workflow(probe, live: try f.report(lifecycle: .retainedLocalOnly))
        let page = try await workflow.choices(for: local)
        guard case .complete(let attestation) = page.source.end,
              case .eligible(let pick) = try XCTUnwrap(page.choices.first) else {
            return XCTFail("Expected a complete inventory with the exact local candidate")
        }
        XCTAssertEqual(attestation.scannedCount, 1)
        XCTAssertEqual(pick.reference, f.reference)
        XCTAssertEqual(pick.selection.policy.use, .localSigning)
        XCTAssertEqual(pick.currentReport.lifecycleStatus, .retainedLocalOnly)
        XCTAssertEqual(pick.selection.signingKey, f.key)
        let unknown = try f.report(lifecycle: .unknown, availability: .unknown, correspondence: .unknown)
        let unresolved = try await f.workflow(probe, live: unknown).choices(for: local)
        guard case .unavailable(let reference, let issue) = try XCTUnwrap(unresolved.choices.first) else {
            return XCTFail("Inventory metadata must not become current authority")
        }
        XCTAssertEqual(reference, f.reference)
        XCTAssertEqual(issue.code, .userRejected)
        XCTAssertFalse(String(reflecting: pick).contains(f.team.appleTeamID.rawValue))
    }

    func testUnrelatedPortalTeamAndForeignInventoryScopeAreRefusedBeforeReading() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let foreign = try AppleTeamID("FOREIGNM06")
        let session = try f.session(teamID: foreign)
        XCTAssertThrowsError(try f.request(use: .appleService, session: session)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let allowed = try f.request(use: .appleService, session: f.session())
        let outsider = try IdentityReference(identityID: f.reference.identityID,
            scope: .init(installationID: f.base.installation, accountID: f.team.accountID, teamID: foreign),
            generations: f.reference.generations, inventoryRevision: f.reference.inventoryRevision,
            identityRevision: f.reference.identityRevision)
        let probe = CertificateChoiceProbe()
        let workflow = f.workflow(probe, live: try f.report())
        await f.expect(.staleGeneration) { _ = try await workflow.candidate(outsider, for: allowed) }
        let counts = await probe.counts()
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.observations, 0)
    }

    func testPortalUseRequiresCurrentActiveIdentityAndPurposeBoundSession() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let portal = try f.request(use: .appleService, session: f.session())
        let active = try await f.workflow(probe, live: f.report()).candidate(f.reference, for: portal)
        XCTAssertEqual(active.selection.policy.use, .appleService)
        let retained = try f.workflow(probe, live: f.report(lifecycle: .retainedLocalOnly))
        await f.expect(.userRejected) { _ = try await retained.candidate(f.reference, for: portal) }
        XCTAssertThrowsError(try f.request(use: .appleService, session: f.session(purpose: .portalRead))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testLiveObservationCannotReplaceSelectedKeyOrRevision() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let request = try f.request()
        let wrongKey = SigningIdentityKey(certificateID: f.key.certificateID, keyID: .init(UUID()),
            publicKeyFingerprint: f.key.publicKeyFingerprint, accountTeam: f.team)
        let substituted = try f.workflow(probe, live: f.report(key: wrongKey))
        await f.expect(.staleGeneration) { _ = try await substituted.candidate(f.reference, for: request) }
        let laterRevision = try IdentityRevision(rawValue: f.reference.identityRevision.rawValue + 1)
        let replaced = try f.workflow(probe, live: f.report(revision: laterRevision))
        await f.expect(.staleGeneration) { _ = try await replaced.candidate(f.reference, for: request) }
        let old = try f.workflow(probe, live: f.report(observedAt: CustomCertificateFixture.wall.addingTimeInterval(-1)))
        await f.expect(.staleGeneration) { _ = try await old.candidate(f.reference, for: request) }
        let mismatch = try f.workflow(probe, live: f.report(correspondence: .mismatch))
        await f.expect(.userRejected) { _ = try await mismatch.candidate(f.reference, for: request) }
    }

    func testCandidateRejectsInventoryAdvanceDuringProtectedObservation() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let workflow = try f.workflow(probe, live: f.report(), advanceInventoryOnObservation: true)
        let request = try f.request()
        await f.expect(.staleGeneration) { _ = try await workflow.candidate(f.reference, for: request) }
    }

    func testPartialInventoryCannotBecomeCompleteOrTriggerKeyObservation() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let request = try f.request()
        let workflow = f.workflow(probe, live: try f.report(), incomplete: true)
        let page = try await workflow.choices(for: request)
        XCTAssertEqual(page.source.end, .incomplete(.partial))
        XCTAssertTrue(page.choices.isEmpty)
        let observed = await probe.counts()
        XCTAssertEqual(observed.reads, 0)
        XCTAssertEqual(observed.observations, 0)
    }

    func testCancellationAndExpiryPreventDeliveryOfAnObservedCandidate() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let request = try f.request()
        let expired = try f.workflow(probe, live: f.report(), clock: CertificateExpiredClock())
        await f.expect(.deadlineExceeded) { _ = try await expired.candidate(f.reference, for: request) }
        let cancelling = try f.workflow(probe, live: f.report(), cancelObservation: true)
        let task = Task {
            do {
                _ = try await cancelling.candidate(f.reference, for: request)
                return nil as FailureCode?
            } catch {
                return (error as? Failure)?.code
            }
        }
        let cancellation = await task.value
        let observed = await probe.counts()
        XCTAssertEqual(cancellation, .cancelled)
        XCTAssertEqual(observed.reads, 0)
        XCTAssertEqual(observed.observations, 1)
    }

    func testPersistedProfileReadbackBindsTheExplicitLocalSignerAndOriginalScope() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let store = try await f.base.open(version: f.schema.version)
        let probe = CertificateChoiceProbe()
        let request = try f.request()
        let workflow = try f.workflow(probe, live: f.report())
        let selected = try await workflow.candidate(f.reference, for: request)
        XCTAssertNil(request.context.planDigests.profile)
        let (plan, prepared) = try await f.prepare(selected, in: store)
        let assigned = try await workflow.assign(selected, to: plan, prepared: prepared)
        XCTAssertEqual(assigned.candidate.selection, selected.selection)
        XCTAssertEqual(assigned.candidate.reference, f.reference)
        XCTAssertEqual(assigned.context.planDigests.profile, plan.planRevision)
        XCTAssertEqual(assigned.context.generations, request.context.generations)
        XCTAssertEqual(assigned.context.scope, request.context.scope)
        XCTAssertEqual(assigned.profileRevision, prepared.profiles.revision)
        XCTAssertEqual(assigned.bindings.map(\.targetPath), [f.target.path])
        XCTAssertEqual(assigned.bindings.map(\.profileID), [.init(digest: f.digest)])
        let rejected = try f.workflow(probe, live: f.report(lifecycle: .revoked))
        await f.expect(.userRejected) { _ = try await rejected.assign(selected, to: plan, prepared: prepared) }
        try await store.close()
        let reopened = try await f.base.open(version: f.schema.version)
        let readback = try await f.repository(reopened).historicalDraft(f.operation, revision: assigned.profileRevision,
            scope: f.scope, deadline: f.base.deadline)
        XCTAssertTrue(readback?.hasExactFileBindings == true)
        guard let certificateIDs = readback?.profiles.profile(for: f.target.path)?.certificateIDs else {
            return XCTFail("Expected the original exact profile after reopening")
        }
        XCTAssertEqual(certificateIDs, [f.key.certificateID])
        try await reopened.close()
    }

    func testPrivateStorageErrorDoesNotExposePayloadOrPublishAPartialChoice() async throws {
        let f = try CustomCertificateFixture()
        defer { f.base.cleanup() }
        let probe = CertificateChoiceProbe()
        let request = try f.request()
        let working = try f.workflow(probe, live: f.report())
        let original = try await working.choices(for: request)
        let interrupted = try f.workflow(probe, live: f.report(), failObservation: true)
        await f.expect(.persistenceFailure) { _ = try await interrupted.choices(for: request) }
        XCTAssertEqual(original.choices.count, 1)
        XCTAssertEqual(original.source.entries, [f.reference])
    }
}

private struct CustomCertificateFixture: Sendable {
    static let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let base: ArtifactRepositoryFixture
    let scope: AccountTeamScope
    let team: AccountTeamKey
    let key: SigningIdentityKey
    let reference: IdentityReference
    let operation: OperationIdentity
    let context: FrozenContext
    let target: BundleTarget
    let slot: InstalledApplicationKey
    let schema: StoreSchema
    let digest: ByStoreDomain.SHA256Digest
    let device: PortalDeviceDescriptor
    let protectedFiles: ProtectedFileStore
    private let bytes = Data("custom certificate test profile".utf8)

    init() throws {
        let base = try ArtifactRepositoryFixture(teamScoped: true)
        self.base = base
        let narrow = try XCTUnwrap(base.team)
        team = AccountTeamKey(accountID: narrow.accountID, appleTeamID: try XCTUnwrap(narrow.teamID))
        let bundleID = EffectiveBundleID("example.private.application")
        slot = InstalledApplicationKey(deviceID: .init(UUID()), effectiveBundleID: bundleID)
        scope = try AccountTeamScope(scope: .init(installationID: base.installation, accountID: team.accountID,
            teamID: team.appleTeamID, deviceID: slot.deviceID, appID: .installed(slot)),
            generations: .init(account: narrow.generations.account, session: narrow.generations.session,
                               team: narrow.generations.team, device: .init(rawValue: 1)))
        reference = try IdentityReference(identityID: .init(UUID()), scope: narrow.scope,
            generations: .init(account: narrow.generations.account, team: narrow.generations.team),
            inventoryRevision: .init(rawValue: 4), identityRevision: .init(rawValue: 2))
        let profileDigest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        digest = profileDigest
        let fingerprint = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 0x7f, count: 32))
        key = SigningIdentityKey(certificateID: .init(digest: fingerprint), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: fingerprint), accountTeam: team)
        operation = base.newOperation()
        context = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 3), generations: scope.generations,
            deadline: .init(instant: Self.wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        target = try .init(path: .init(rawValue: "Payload/Private.app"), kind: .application,
            originalBundleID: .init("example.private.application"), effectiveBundleID: bundleID, entitlements: .init(entries: []))
        device = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-KEY"),
            identifier: .init(rawValue: "PRIVATE-PROFILE-DEVICE"), displayName: .init(rawValue: "Fixture"),
            status: .enabled, version: .unversioned)
        schema = try StoreSchema(id: base.schemaID, version: PrivateStore.configurationWriterSchemaVersion, minimumReadableVersion: 1)
        protectedFiles = ProtectedFileStore(rootURL: base.root.appendingPathComponent("profile-files"),
            installationID: base.installation, sourceAccess: CustomCertificateFileSource(bytes: bytes), clock: base.clock)
    }

    func report(lifecycle: IdentityLifecycleStatus = .active, availability: IdentityKeyAvailability = .available,
                correspondence: IdentityKeyCorrespondence = .verified, key: SigningIdentityKey? = nil,
                revision: IdentityRevision? = nil, observedAt: Date = Self.wall) throws -> IdentityReport {
        let key = key ?? self.key
        let meta = try CertificateMetadata(certificateID: key.certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: .init(notBefore: Self.wall.addingTimeInterval(-30), notAfter: Self.wall.addingTimeInterval(3600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .independentlyObserved, observedAt: Self.wall))
        return try IdentityReport(identityID: reference.identityID, signingKey: key, keyOwner: .team(team),
            scope: reference.scope, generations: reference.generations, revision: revision ?? reference.identityRevision,
            lifecycleStatus: lifecycle, keyAvailability: availability, keyCorrespondence: correspondence, certificate: meta,
            profileMembership: .init(status: .none, profileIDs: []), observedAt: observedAt)
    }

    func request(use: IdentityUse = .localSigning, session: SessionLease? = nil) throws -> CustomCertificateAssignment.Request {
        try .init(operation: operation, context: context, policy: .init(use: use, requiresTrustedIssuer: true,
            requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil),
            deadline: base.deadline, provisioningSession: session)
    }

    func session(teamID: AppleTeamID? = nil, purpose: ApplePurpose = .provisioning) throws -> SessionLease {
        let useScope = try AccountTeamScope(scope: .init(installationID: base.installation, accountID: team.accountID,
            teamID: teamID ?? team.appleTeamID, deviceID: slot.deviceID, appID: .installed(slot)), generations: scope.generations)
        let reference = try SessionReference(sessionID: .init(UUID()), accountID: team.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            providerPolicy: .init(providerID: .init("private-fixture"), revision: .init(rawValue: 1)))
        let credential = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: base.installation, accountID: team.accountID),
            generations: .init(account: reference.accountGeneration, session: reference.sessionGeneration),
            protectionClass: .accountCredential)
        return try SessionLease(leaseID: UUID(), reference: reference, scope: useScope, purpose: purpose,
            credentialReference: credential, deadline: base.deadline, issuedAt: base.clock.now())
    }

    func workflow(_ probe: CertificateChoiceProbe, live: IdentityReport, clock: any MonotonicClock = ArtifactRepositoryClock(),
                  incomplete: Bool = false, cancelObservation: Bool = false, failObservation: Bool = false,
                  advanceInventoryOnObservation: Bool = false) -> CustomCertificateAssignment {
        CustomCertificateAssignment(clock: clock, wallTime: { Self.wall }, requireCurrent: { _ in },
            enumerate: { query in
                let end: IdentityInventoryPageEnd = incomplete ? .incomplete(.partial) :
                    .complete(.init(id: UUID(), scope: query.scope, generations: query.generations,
                        inventoryRevision: reference.inventoryRevision, scannedCount: 1))
                return try .init(request: query, inventoryRevision: reference.inventoryRevision, entries: [reference], end: end)
            },
            inspect: { value in
                await probe.recordRead()
                if advanceInventoryOnObservation, await probe.counts().observations > 0 {
                    throw Failure(classification: .init(domain: .persistence, code: .staleGeneration, phase: .identityResolved,
                        retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: reference.scope)
                }
                XCTAssertEqual(value, reference)
                return try report(lifecycle: .unknown, availability: .unknown, correspondence: .unknown)
            },
            observe: { value, _ in
                await probe.recordObservation()
                if cancelObservation { withUnsafeCurrentTask { $0?.cancel() } }
                if failObservation {
                    throw NSError(domain: "PRIVATE-PROFILE-DEVICE", code: 47, userInfo: [NSLocalizedDescriptionKey: "PRIVATE-KEY-SENTINEL"])
                }
                return .init(reference: value, report: live)
            })
    }

    func repository(_ store: PrivateStore) -> ProvisioningRepository {
        ProvisioningRepository(store: store, schema: schema, files: protectedFiles, rootID: base.rootID,
                               clock: base.clock, wallNow: { Self.wall })
    }

    func prepare(_ candidate: CustomCertificateAssignment.Candidate, in store: PrivateStore) async throws
        -> (BundleAuthorizationPlan, MainAndExtensionProfiles.Prepared) {
        let profile = try ProvisioningProfile(profileID: .init(digest: digest), profileUUID: UUID(), accountTeam: team,
            bundlePattern: .exact(target.effectiveBundleID), createdAt: Self.wall.addingTimeInterval(-20),
            expiresAt: Self.wall.addingTimeInterval(1800), certificateIDs: [key.certificateID],
            deviceIdentifiers: [device.identifier], appGroups: [], capabilities: [], entitlements: target.entitlements,
            signatureTrust: .cryptographicallyVerified,
            trustEvidence: .init(profileID: .init(digest: digest), evidenceLevel: .cryptographicallyVerified, verifiedAt: Self.wall))
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("mobileprovision")),
            byteCount: UInt64(bytes.count), storageReferenceID: UUID())
        let staging = try ProtectedFileStage(id: UUID(), source: .artifact(artifact), operation: operation, scope: scope.scope,
            generations: scope.generations, digest: digest, byteCount: artifact.byteCount, deadline: base.deadline)
        let grant = try FileScope(rootID: base.rootID, owner: .provisioning, operation: operation, scope: scope.scope,
            generations: scope.generations, allowedActions: [.write, .rename], deadline: base.deadline)
        guard case .staged(let physical) = try await protectedFiles.files(.stage(staging), authorization: grant).outcome,
              case .promoted(let file) = try await protectedFiles.files(.promote(physical, expectedRevision: physical.revision),
                                                                        authorization: grant).outcome else {
            throw CocoaError(.fileWriteUnknown)
        }
        let profilePlan = ProfilePlanDigest(digest: digest)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope.scope,
            configurationRevision: context.configurationRevision, generations: scope.generations, deadline: context.deadline,
            interactionPolicy: context.interactionPolicy, planDigests: .init(profile: profilePlan))
        let observedDevice = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1), page: .init(),
            resources: [.device(device)], fetchedAt: Self.wall)
        let request = try ProvisionRequest(scope: scope, expectedDevice: device.identifier, identity: candidate.selection,
            identityReport: candidate.currentReport, targetGraph: [target], portalSnapshots: [observedDevice],
            operation: operation, context: frozen, deadline: base.deadline)
        let authorization = BundleAuthorizationPlan(request: request, planRevision: profilePlan)
        let provision = try ProvisionPlan(authorization: authorization, profileSources: [
            .init(targetPath: target.path, source: .exactReusableProfile(profile.profileID))
        ])
        let operationPlan = try OperationPlan(kind: .profileRefresh, context: frozen, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: base.deadline)
        let binding = try InstalledProfileBinding(scope: scope, application: slot, device: device.identifier, target: target,
            profileID: profile.profileID, profileUUID: profile.profileUUID, identity: candidate.selection,
            certificateID: key.certificateID, revision: .init(rawValue: 1))
        let installed = try InstalledApplicationRecord(installedApplicationID: .init(UUID()), key: slot,
            revision: .init(rawValue: 1), scope: scope.scope, mainBundlePath: target.path, originalMainBundleID: target.originalBundleID,
            extensions: [], signer: .init(identityID: reference.identityID, signingKey: key), profileBindings: [binding],
            version: "1.0", installedAt: Self.wall, activity: .active, evidence: .init(level: .independentlyObserved))
        let observed = try await store.recoveryStoreRevision(schema: schema)
        let expected = try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope.scope,
            generations: scope.generations, value: observed.value)
        let owner = repository(store)
        let workflow = MainAndExtensionProfiles(portal: NoCustomCertificatePortal(), clock: base.clock, wallTime: { Self.wall },
            requireCurrent: { _, _ in },
            read: { _, _, _, _ in .init(profile: profile, file: file) },
            save: { try await owner.save($0, against: $1, protectedFiles: $2, batchID: $3, expected: $4) },
            readDraft: { request, revision in
                let row = try await owner.historicalDraft(request.plan.authorization.operation, revision: revision,
                    scope: scope, deadline: base.deadline)
                return row?.hasExactFileBindings == true ? row?.profiles : nil
            })
        let input = MainAndExtensionProfiles.Request(plan: provision, operation: operationPlan, targets: .installed(installed),
                                                     expectedRevision: expected, batchID: UUID())
        guard case .prepared(let prepared) = try await workflow.acquire(input, session: session()) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (authorization, prepared)
    }

    func expect(_ code: FailureCode, _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed refusal", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, file: file, line: line)
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains(team.appleTeamID.rawValue), file: file, line: line)
                XCTAssertFalse(output.contains(device.identifier.rawValue), file: file, line: line)
                XCTAssertFalse(output.contains("PRIVATE-KEY-SENTINEL"), file: file, line: line)
            }
        }
    }
}

private actor CertificateChoiceProbe {
    private var reads = 0
    private var observations = 0
    func recordRead() { reads += 1 }
    func recordObservation() { observations += 1 }
    func counts() -> (reads: Int, observations: Int) { (reads, observations) }
}

private struct CertificateExpiredClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 20_000_000_000) }
}

private struct NoCustomCertificatePortal: PortalPort {
    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw CocoaError(.featureUnsupported) }
    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot { throw CocoaError(.featureUnsupported) }
    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw CocoaError(.featureUnsupported)
    }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw CocoaError(.featureUnsupported)
    }
}

private struct CustomCertificateFileSource: ProtectedFileSourceAccess {
    let bytes: Data
    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact = source else { throw CocoaError(.fileReadNoSuchFile) }
        try bytes.withUnsafeBytes(body)
    }
}
