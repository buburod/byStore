import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows

final class BSTPRV0002Tests: XCTestCase {
    func testReusesExactPlannedAppIdWithoutRemoteMutation() async throws {
        try await withFixture { f in
            let row = try f.app("org.example.private.selected.OF9TEAM")
            f.peer.setApps([row])
            let request = try f.request(initial: [row])
            guard case .reused(let found) = try await f.resolve(request) else { return XCTFail("Expected exact reuse") }
            XCTAssertEqual(found, row)
            XCTAssertTrue(f.peer.sent.isEmpty)
            XCTAssertFalse(String(reflecting: found).contains("private"))
        }
    }

    func testCreatesCustomTeamSuffixedMainAndExtensionWithSanitizedNames() async throws {
        try await withFixture { f in
            for extensionTarget in [false, true] {
                let request = try f.request(extensionTarget: extensionTarget)
                guard case .registrationNeeded(let key, let name) = try await f.resolve(request) else {
                    return XCTFail("Expected a scoped creation candidate")
                }
                let bundle = "org.example.private.selected.OF9TEAM" + (extensionTarget ? ".share" : "")
                XCTAssertEqual(key.resourceID.rawValue, bundle)
                XCTAssertEqual(name.rawValue, extensionTarget ? "Cafe Demo Share" : "Cafe Demo")
                let create = try await f.registration(request, key: key, name: name)
                guard case .registered(let app, let receipt) = try await f.resolve(request, registration: create) else {
                    return XCTFail("Expected confirmed registration with exact owner readback")
                }
                XCTAssertEqual(app.bundleIdentifier.rawValue, bundle)
                XCTAssertEqual(app.displayName, name)
                XCTAssertEqual(receipt.resourceResults.map(\.createdResource), [app.key])
                XCTAssertEqual(receipt.effectID, create.intent.effectID)
                let wire = try XCTUnwrap(f.peer.sent.last)
                XCTAssertEqual(wire.url.lastPathComponent, "addAppId.action")
                let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: wire.body, format: nil) as? [String: Any])
                XCTAssertEqual(fields["identifier"] as? String, bundle)
                XCTAssertEqual(fields["name"] as? String, name.rawValue)
            }
            XCTAssertEqual(f.peer.sent.count, 2)
        }
    }

    func testSavedIdentifierWithNoAppendAndEmptySanitizedNameFallsBackToBundle() async throws {
        try await withFixture(append: false) { f in
            let request = try f.request(name: PortalDisplayName(rawValue: "⚡️🫧"))
            guard case .registrationNeeded(let key, let name) = try await f.resolve(request) else {
                return XCTFail("Expected the frozen saved identifier")
            }
            XCTAssertEqual(key.resourceID.rawValue, "org.example.private.selected")
            XCTAssertEqual(name.rawValue, "org example private selected")
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testExactOverrideSelectsLocalProfileWithoutRequestingPortalAuthority() async throws {
        try await withFixture { f in
            let request = try f.request(override: true)
            guard case .localProfileSelected(.exactOverride(let profile)) =
                try await f.workflow.resolve(request, session: f.provisioning) else {
                return XCTFail("Expected the already selected local profile reference")
            }
            XCTAssertEqual(profile, f.profile)
            XCTAssertEqual(f.peer.reads, 0)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testChangedCaseAndDifferentPortalIdentityDoNotSilentlyReuse() async throws {
        try await withFixture { f in
            let variant = try f.app("org.example.private.Selected.OF9TEAM")
            f.peer.setApps([variant])
            let initial = try f.request()
            await expect(.conflictingIdentity) { _ = try await f.resolve(initial) }

            let old = try f.app("org.example.private.selected.OF9TEAM", resource: "old")
            let current = try f.app(old.bundleIdentifier.rawValue, resource: "new")
            f.peer.setApps([current])
            let planned = try f.request(initial: [old])
            await expect(.staleGeneration) { _ = try await f.resolve(planned) }
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testCaseAliasObservedAfterPlanningCannotStartCreation() async throws {
        try await withFixture { f in
            let request = try f.request()
            let (key, name) = try await f.candidate(request)
            let registration = try await f.registration(request, key: key, name: name)
            let variant = try f.app("org.example.private.Selected.OF9TEAM")
            f.peer.setApps([variant])
            await expect(.staleGeneration) { _ = try await f.registration(request, key: key, name: name) }
            await expect(.staleGeneration) { _ = try await f.resolve(request, registration: registration) }
            XCTAssertTrue(f.peer.sent.isEmpty)
            let stored = try await f.store.readPortalMutation(registration.intent, schema: f.schema)
            XCTAssertNil(stored)
        }
    }

    func testAuthoritativeQuotaExhaustionAndWriterFailureRefuseDispatch() async throws {
        try await withFixture { f in
            let request = try f.request()
            let (key, name) = try await f.candidate(request)
            let create = try await f.registration(request, key: key, name: name)
            f.peer.exhaustQuota(true)
            await expect(.unavailable) { _ = try await f.resolve(request, registration: create) }
            f.peer.exhaustQuota(false)
            await f.store.armFaultForTesting(.diskFullBeforeSave)
            await expect(.persistenceFailure) { _ = try await f.resolve(request, registration: create) }
            XCTAssertTrue(f.peer.sent.isEmpty)
            let stored = try await f.store.readPortalMutation(create.intent, schema: f.schema)
            XCTAssertNil(stored)
        }
    }

    func testLostReplySurvivesReopeningWithoutRedispatch() async throws {
        try await withFixture { f in
            let request = try f.request()
            let (key, name) = try await f.candidate(request)
            let create = try await f.registration(request, key: key, name: name)
            f.peer.loseReply()
            guard case .recoveryRequired(let first, nil) = try await f.resolve(request, registration: create) else {
                return XCTFail("Expected the exact uncertain receipt")
            }
            XCTAssertTrue(first.requiresReconciliation)
            XCTAssertEqual(first.effectID, create.intent.effectID)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected ledger reopen") }
            guard case .recoveryRequired(let replay, nil) = try await f.resolve(request, registration: create) else {
                return XCTFail("Expected observation of the original effect")
            }
            XCTAssertEqual(replay, first)
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    func testUnresolvedAppIdHandoffBlocksAnotherCaseOfTheSameBundleIdentifier() async throws {
        try await withFixture { f in
            let request = try f.request()
            let (key, name) = try await f.candidate(request)
            let first = try await f.registration(request, key: key, name: name)
            f.peer.loseReply()
            guard case .recoveryRequired(let receipt, nil) = try await f.resolve(request, registration: first) else {
                return XCTFail("Expected an unresolved App ID handoff")
            }
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected ledger reopen") }
            let alias = try PortalResourceKey(accountTeam: f.team, kind: .appID,
                                             resourceID: "org.example.private.Selected.OF9TEAM")
            let next = try await f.registration(request, key: alias, name: name, operation: f.persistence.newOperation())
            await expect(.staleGeneration) {
                _ = try await f.portal.mutate(next.command, session: next.session, effect: next.intent)
            }
            XCTAssertEqual(f.peer.sent.count, 1)
            let stored = try await f.store.readPortalMutation(first.intent, schema: f.schema)
            XCTAssertEqual(stored?.claim.effectID, receipt.effectID)
            let later = try await f.store.readPortalMutation(next.intent, schema: f.schema)
            XCTAssertNil(later)

            let unrelated = try PortalResourceKey(accountTeam: f.team, kind: .appID, resourceID: "org.example.private.other")
            let independent = try await f.registration(request, key: unrelated, name: name, operation: f.persistence.newOperation())
            let independentReceipt = try await f.portal.mutate(independent.command, session: independent.session, effect: independent.intent)
            XCTAssertTrue(independentReceipt.requiresReconciliation)
            XCTAssertEqual(f.peer.sent.count, 2)
        }
    }

    func testMalformedStaleAndCancelledReadsNeverStartEffects() async throws {
        try await withFixture { f in
            let request = try f.request()
            f.peer.interruptRead(.integrityFailure)
            await expect(.integrityFailure) { _ = try await f.resolve(request) }
            f.peer.interruptRead(.cancelled)
            let task = Task { try await f.resolve(request) }
            await expect(.cancelled) { _ = try await task.value }
            f.peer.interruptRead(.staleGeneration)
            await expect(.staleGeneration) { _ = try await f.resolve(request) }
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testWrongPortalRoleAndExpiredPlanAreRefusedBeforeRead() async throws {
        try await withFixture { f in
            let request = try f.request()
            await expect(.staleGeneration) {
                _ = try await f.workflow.resolve(request, session: f.provisioning, readSession: f.write.lease)
            }

            let expired = AppIdCreationAndReuse(portal: f.portal,
                clock: ExpiredAppIdClock(instant: f.operation.deadline.instant),
                wallTime: { AppIdProvisioningFixture.wallTime },
                requireCurrent: { _, _, _ in
                    XCTFail("An expired operation must fail before authority checks")
                })
            await expect(.deadlineExceeded) {
                _ = try await expired.resolve(request, session: f.provisioning, readSession: f.read.lease)
            }
            XCTAssertEqual(f.peer.reads, 0)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    private func withFixture(append: Bool = true, _ body: (AppIdProvisioningFixture) async throws -> Void) async throws {
        let f = try await AppIdProvisioningFixture.open(append: append)
        defer { f.persistence.cleanup() }
        do {
            try await body(f)
            try await f.store.close()
        } catch {
            try? await f.store.close()
            throw error
        }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected a typed refusal", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(type(of: error))", file: file, line: line)
        }
    }
}

private struct AppIdProvisioningFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let store: PrivateStore
    let schema: StoreSchema
    let scope: AccountTeamScope
    let provisioning: SessionLease
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let operation: OperationPlan
    let identity: OperationIdentity
    let frozen: M07FrozenProvisioningConfiguration
    let stage: StageLease
    let manifest: BundleManifest
    let metadata: [BundleIdentifierCustomization.Metadata]
    let device: DeviceID
    let peer: AppIdProvisioningPeer
    let workflow: AppIdCreationAndReuse
    let portal: SideSignPortalAdapter
    let digest: ByStoreDomain.SHA256Digest
    let profile: ProfileID
    static let wallTime = Date(timeIntervalSince1970: 1_800_000_000)
    var team: AccountTeamKey { AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!) }

    static func open(append: Bool) async throws -> Self {
        let persistence = try ArtifactRepositoryFixture(teamScoped: true)
        do {
            let team = AccountTeamKey(accountID: try XCTUnwrap(persistence.scope.accountID), appleTeamID: AppleTeamID("OF9TEAM"))
            let scope = try AccountTeamScope(installationID: persistence.installation, accountID: team.accountID,
                accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
                teamID: team.appleTeamID, teamGeneration: .init(rawValue: 1))
            let clock = persistence.clock
            let deadline = persistence.deadline
            let reference = SessionReference(sessionID: .init(UUID()), accountID: team.accountID,
                accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
                providerPolicy: try .init(providerID: .init("fixture"), revision: .init(rawValue: 1)))
            let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
                scope: try Scope(installationID: persistence.installation, accountID: team.accountID),
                generations: .init(account: scope.generations.account, session: scope.generations.session),
                protectionClass: .accountCredential)
            func lease(_ purpose: ApplePurpose) throws -> SessionLease {
                try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                    credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
            }
            let provisioning = try lease(.provisioning)
            let read = try PortalReadAuthority(lease: lease(.portalRead), configuration: .init(rawValue: 0), program: .free)
            let write = try PortalReadAuthority(lease: lease(.portalMutation), configuration: .init(rawValue: 0), program: .free)
            let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
            let profile = ProfileID(digest: digest)
            let identity = persistence.newOperation()
            let context = try FrozenContext(operationID: identity.operationID, scope: scope.scope,
                configurationRevision: .init(rawValue: 0), generations: scope.generations,
                deadline: .init(instant: wallTime.addingTimeInterval(60)), interactionPolicy: .foreground,
                planDigests: .init(profile: .init(digest: digest)))
            let operation = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(identity.requestID),
                                             version: .init(revision: 1, digest: digest), deadline: deadline)
            let original = OriginalBundleID("org.example.private.original")
            let source = SourceID(UUID())
            let applicationScope = try SettingScope(identity: Scope(installationID: persistence.installation,
                accountID: team.accountID, teamID: team.appleTeamID, appID: .catalog(.init(sourceID: source, originalBundleID: original)),
                sourceID: source))
            let globalScope = try SettingScope(installationID: persistence.installation)
            let setting = try ConfigurationSetting(identity: .init(id: SettingID(M07Settings.set043), scope: globalScope),
                value: .init(boolean: true), businessOwner: .provisioning)
            let config = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1,
                revision: context.configurationRevision), scope: globalScope, settings: [setting])
            let global = try await M07Settings.loadGlobalConfiguration(from: AppIdProvisioningConfiguration(config),
                expectedScope: globalScope, expectedRevision: context.configurationRevision)
            let frozen = try M07FrozenProvisioningConfiguration(global: global,
                application: .init(scope: applicationScope, revision: .init(rawValue: 1),
                                   customBundleIdentifier: .init("org.example.private.selected")),
                session: .init(appendTeamID: append, context: context), context: context, expectedApplicationScope: applicationScope)
            let main = try BundleRelativePath(rawValue: "Payload/Private.app")
            let child = try BundleRelativePath(rawValue: "Payload/Private.app/PlugIns/Share.appex")
            let childID = OriginalBundleID(original.rawValue + ".share")
            func node(_ path: BundleRelativePath, id: OriginalBundleID, parent: BundleRelativePath?) throws -> ManifestTarget {
                try ManifestTarget(path: path, kind: parent == nil ? .mainApplication : .appExtension,
                    parentPath: parent, originalBundleID: id, executablePath: .init(rawValue: path.rawValue + "/Private"),
                    executableDigest: digest, infoPlistDigest: digest, byteCount: 2)
            }
            let nodes = try [node(main, id: original, parent: nil), node(child, id: childID, parent: main)]
            let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
                byteCount: 128, manifestID: .init(digest: digest), storageReferenceID: UUID())
            let manifest = try BundleManifest(id: .init(digest: digest), artifactID: artifact.id, revision: 1,
                originalMainBundleID: original, targets: nodes, platform: .init("ios"), expandedByteCount: 8)
            let stage = try StageLease(id: UUID(), source: artifact, manifest: manifest, operation: identity,
                context: context, deadline: deadline, stageRevision: 1, issuedAt: clock.now())
            let metadata = try nodes.map {
                let id = try XCTUnwrap($0.originalBundleID)
                let target = try BundleTarget(path: $0.path, kind: $0.kind == .mainApplication ? .application : .appExtension,
                    parentPath: $0.parentPath, originalBundleID: id, effectiveBundleID: .init(id.rawValue),
                    entitlements: .init(entries: []))
                return BundleIdentifierCustomization.Metadata(target: target, infoPlistDigest: $0.infoPlistDigest)
            }
            let schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.portalMutationWriterSchemaVersion,
                                         minimumReadableVersion: 1)
            let store = try await persistence.open(version: schema.version)
            let peer = AppIdProvisioningPeer(read: read.lease, write: write.lease, clock: clock, digest: digest)
            let adapter = SideSignPortalAdapter(transport: peer,
                readAuthority: { lease in
                    if lease == read.lease { return read }
                    if lease == write.lease { return write }
                    throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
                }, clock: clock, wallTime: { wallTime }, recordID: { try peer.recordID($0) },
                mutationAdmission: ScopedPortalMutationAdmission(store: store, schema: schema,
                    configurationScope: globalScope, exchange: peer, fence: peer, clock: clock, wallTime: { wallTime }))
            let workflow = AppIdCreationAndReuse(portal: adapter, clock: clock, wallTime: { wallTime },
                requireCurrent: { _, _, _ in try peer.requireCurrent() })
            return .init(persistence: persistence, store: store, schema: schema, scope: scope,
                provisioning: provisioning, read: read, write: write, operation: operation, identity: identity,
                frozen: frozen, stage: stage, manifest: manifest, metadata: metadata, device: .init(UUID()),
                peer: peer, workflow: workflow, portal: adapter, digest: digest, profile: profile)
        } catch {
            persistence.cleanup()
            throw error
        }
    }

    func request(extensionTarget: Bool = false, initial: [PortalAppIDDescriptor] = [], override: Bool = false,
                 name: PortalDisplayName? = nil) throws -> AppIdCreationAndReuse.Request {
        let page = try PortalSnapshot(scope: scope, kind: .appID, revision: .init(rawValue: 1),
            page: .init(), resources: initial.map(PortalResource.appID), nextPage: nil, fetchedAt: Self.wallTime)
        let plan = try BundleIdentifierCustomization.plan(stage: stage, manifest: manifest, configuration: frozen,
            inventory: .init(context: frozen.context, applicationScope: frozen.application.scope,
                applicationRevision: frozen.application.revision, portalScope: scope, appIDPages: [page], device: device),
            metadata: metadata, discoveryNamespace: .init(rawValue: "com.example.bystore.local"), at: persistence.clock.now())
        let kind: BundleTargetKind = extensionTarget ? .appExtension : .application
        let target = try XCTUnwrap(plan.targets.first { $0.kind == kind })
        let signer = SigningIdentityKey(certificateID: .init(digest: digest), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: digest), accountTeam: team)
        let keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        let selection = try IdentitySelection(identityID: .init(UUID()), signingKey: signer, keyOwner: .team(team),
            keyGenerations: keyGenerations, policy: .init(use: .appleService, requiresTrustedIssuer: false,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: signer.certificateID, publicKeyFingerprint: signer.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: .init(notBefore: Self.wallTime.addingTimeInterval(-30), notAfter: Self.wallTime.addingTimeInterval(3_600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .serviceAcknowledged, observedAt: Self.wallTime))
        let report = try IdentityReport(identityID: selection.identityID, signingKey: signer, keyOwner: .team(team), scope: scope.scope,
            generations: keyGenerations, revision: .init(rawValue: 1), lifecycleStatus: .active, keyAvailability: .available,
            keyCorrespondence: .verified, certificate: certificate, profileMembership: .init(status: .none, profileIDs: []),
            observedAt: Self.wallTime)
        let device = try PortalDeviceIdentifier(rawValue: "private-fixture-device")
        let registered = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-FIXTURE"),
            identifier: device, displayName: .init(rawValue: "Fixture"), status: .enabled, version: .unversioned)
        let devicePage = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1),
            page: .init(), resources: [.device(registered)], nextPage: nil, fetchedAt: Self.wallTime)
        let overrides = override ? [ProfileOverrideReference(accountTeam: team, targetPath: target.path, profileID: profile)] : []
        let request = try ProvisionRequest(scope: scope, expectedDevice: device, identity: selection, identityReport: report,
            targetGraph: plan.targets, profileOverrides: overrides, portalSnapshots: [page, devicePage], operation: identity,
            context: operation.context, deadline: operation.deadline)
        let provisioning = try ProvisionPlan(authorization: BundleAuthorizationPlan(request: request, planRevision: .init(digest: digest)),
            profileSources: plan.targets.map { .init(targetPath: $0.path,
                source: override && $0 == target ? .exactOverride(profile) : .acquireNew) })
        return .init(provisioning: provisioning, identifiers: plan, operation: operation, target: target.path,
                     applicationName: try name ?? PortalDisplayName(rawValue: "Café—Demo⚡"),
                     extensionName: try extensionTarget ? PortalDisplayName(rawValue: "Share") : nil)
    }

    func app(_ identifier: String, resource: String = "fixture-existing-id") throws -> PortalAppIDDescriptor {
        try .init(recordID: .init(UUID()), key: .init(accountTeam: team, kind: .appID, resourceID: resource),
            bundleIdentifier: .init(rawValue: identifier), displayName: .init(rawValue: "Private fixture"),
            capabilities: [], appGroupKeys: [], version: .unversioned)
    }

    func candidate(_ request: AppIdCreationAndReuse.Request) async throws -> (PortalResourceKey, PortalDisplayName) {
        guard case .registrationNeeded(let key, let name) = try await resolve(request) else {
            throw PortalTransportFailure.make(.invariantViolation)
        }
        return (key, name)
    }

    func resolve(_ request: AppIdCreationAndReuse.Request, registration: AppIdCreationAndReuse.Registration? = nil)
    async throws -> AppIdCreationAndReuse.Result {
        try await workflow.resolve(request, session: provisioning, readSession: read.lease, registration: registration)
    }

    func registration(_ request: AppIdCreationAndReuse.Request, key: PortalResourceKey, name: PortalDisplayName,
                      operation: OperationIdentity? = nil) async throws -> AppIdCreationAndReuse.Registration {
        let identity = operation ?? self.identity
        let effectID = EffectID(UUID())
        let identifier = try PortalBundleIdentifier(rawValue: key.resourceID.rawValue)
        func bind(_ previous: ByStoreDomain.SHA256Digest) throws -> AppIdCreationAndReuse.Registration {
            let command = try PortalCommand(scope: scope, operation: identity, effectID: effectID,
                mutation: .registerAppID(key: key, bundleID: identifier, name: name, capabilities: []),
                preconditions: [.init(key: key, expectedRevision: nil)], expectedPriorStateDigest: previous,
                desiredStateDigest: digest, observedPolicy: .create)
            let intent = EffectIntent(operationID: identity.operationID, effectID: effectID, attemptID: identity.attemptID,
                planVersion: request.operation.version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
                subjectIDs: [.team(team), key.evidenceSubject], desiredDigest: digest, priorDigest: previous,
                deadline: request.operation.deadline, requiresObservation: true)
            return .init(command: command, intent: intent, session: write.lease)
        }
        let draft = try bind(digest)
        let observed = try await peer.inspect(draft.command, effect: draft.intent, authority: write)
        let request = try SideSignPortalMutations.request(for: draft.command, effect: draft.intent, authority: write,
                                                         facts: observed.facts, now: persistence.clock.now())
        return try bind(observed.digest(submission: request, command: draft.command))
    }
}

private struct ExpiredAppIdClock: MonotonicClock {
    let instant: MonotonicInstant

    func now() -> MonotonicInstant { instant }
}

private struct AppIdProvisioningConfiguration: ConfigurationPort {
    let value: ConfigSnapshot
    init(_ value: ConfigSnapshot) { self.value = value }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private final class AppIdProvisioningPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    private let read: SessionLease
    private let write: SessionLease
    private let clock: ArtifactRepositoryClock
    private let digest: ByStoreDomain.SHA256Digest
    private let lock = NSLock()
    private var apps: [PortalAppIDDescriptor] = []
    private var sends: [PortalWireRequest] = []
    private var listCount = 0
    private var disallow = false
    private var lost = false
    private var readInterruption: FailureCode?
    private var stale = false

    init(read: SessionLease, write: SessionLease, clock: ArtifactRepositoryClock, digest: ByStoreDomain.SHA256Digest) {
        self.read = read
        self.write = write
        self.clock = clock
        self.digest = digest
    }

    var reads: Int { lock.withLock { listCount } }
    var sent: [PortalWireRequest] { lock.withLock { sends } }
    func setApps(_ apps: [PortalAppIDDescriptor]) { lock.withLock { self.apps = apps } }
    func exhaustQuota(_ flag: Bool) { lock.withLock { disallow = flag } }
    func loseReply() { lock.withLock { lost = true } }
    func interruptRead(_ code: FailureCode) { lock.withLock { stale = false; readInterruption = code } }
    func requireCurrent() throws {
        if lock.withLock({ stale }) { throw PortalTransportFailure.make(.staleGeneration) }
    }

    func recordID(_ key: PortalResourceKey) throws -> PortalAppIDRecordID {
        try lock.withLock { try XCTUnwrap(apps.first { $0.key == key }).recordID }
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == read, request.url.lastPathComponent == "listAppIds.action" else {
            throw PortalTransportFailure.make(.userRejected)
        }
        let (rows, interrupt) = lock.withLock {
            listCount += 1
            if readInterruption == .staleGeneration { stale = true }
            return (apps.map { ["appIdId": $0.key.resourceID.rawValue, "identifier": $0.bundleIdentifier.rawValue,
                                "name": $0.displayName.rawValue] }, readInterruption)
        }
        if interrupt == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        let body = try JSONSerialization.data(withJSONObject: ["resultCode": 0, "appIds": rows])
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: body,
                               complete: interrupt != .integrityFailure)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        guard case .registerAppID(let key, let bundle, _, _) = command.mutation else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        let (listed, exhaustion) = lock.withLock { (apps, disallow) }
        let exact = listed.contains { $0.bundleIdentifier == bundle }
        let resources = Dictionary(uniqueKeysWithValues: listed.map { ($0.key, PortalResource.appID($0)) })
        let time = AppIdProvisioningFixture.wallTime
        let snapshot = try PortalRevisionSnapshot(scope: command.scope,
            resources: [.init(key: key, state: exact ? .present(.unversioned) : .absent)], observedAt: time)
        let quota = try TeamQuotaEvidence(code: .init(rawValue: "fixture.app.id.quota"),
            observedValue: exhaustion ? 10 : 1, limit: 10, evidenceLevel: .independentlyObserved, observedAt: time)
        return PortalMutationObservation(authority: authority, route: .addAppID, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: resources, appGroupMembership: nil), quota: quota,
            dependentKeys: [], naturalKeyAbsent: !exact, requestID: .init(UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        let lose = lock.withLock { lost }
        return PortalMutationSubmission(requestID: request.id) {
            self.lock.withLock { self.sends.append(request) }
            return PortalMutationResponse {
                if lose { throw PortalTransportFailure.make(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        guard case .registerAppID(let key, let id, let name, let capabilities) = command.mutation else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        let created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .appID,
                                          resourceID: "SERVER-\(key.resourceID.rawValue)")
        let app = try PortalAppIDDescriptor(recordID: .init(UUID()), key: created, bundleIdentifier: id, displayName: name,
            capabilities: capabilities, appGroupKeys: [], version: .unversioned)
        lock.withLock { apps.append(app) }
        return PortalMutationReadback(resources: [.init(key: key,
            state: .present(version: .unversioned, stateDigest: digest), createdResource: created)])
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == write else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }
}
