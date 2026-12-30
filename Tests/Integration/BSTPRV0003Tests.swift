import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows

final class BSTPRV0003Tests: XCTestCase {
    func testDefaultsSavedOverrideAndApprovedCustomizationAreScopedToOneTarget() async throws {
        try await withFixture { f in
            let source = try f.target([(f.audio, .boolean(true)), ("fixture.private.original", .string("source"))])
            let empty = try ProvisioningEntitlements(entries: [])
            let saved = try f.entitlements([(f.audio, .boolean(false))])
            let shared = try f.entitlements([(f.audio, .strings(["private-extra"]))])
            let defaults = try await f.freeze(source, editor: false, saved: saved)
            XCTAssertEqual(defaults.entitlements, source.entitlements)
            XCTAssertEqual(defaults.capabilities, try [f.setting(f.group, true), f.setting(f.audioFlag, true)])
            let restored = try await f.freeze(source, saved: saved)
            XCTAssertEqual(restored.entitlements, saved)
            XCTAssertEqual(restored.capabilities, try [f.setting(f.group, true), f.setting(f.audioFlag, false)])
            let confirmed = try await f.freeze(source, customization: empty, additional: shared, saved: saved)
            XCTAssertEqual(confirmed.entitlements, shared)
            XCTAssertEqual(confirmed.capabilities, defaults.capabilities)
            let other = try await f.freeze(source, saved: saved, forOtherBundle: true)
            XCTAssertEqual(other.entitlements, source.entitlements)
            let extensionSource = try f.target([(f.audio, .boolean(false))], child: true)
            let extensionFrozen = try await f.freeze(extensionSource, editor: true, additional: shared)
            XCTAssertEqual(extensionFrozen.parentPath, source.path)
            XCTAssertEqual(extensionFrozen.capabilities, defaults.capabilities)
            await expect(.invalidInput) { _ = try await f.freeze(source, editor: false, customization: empty) }
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testPaidAndFreeFeaturePolicyCannotTurnAnEntitlementIntoAuthority() async throws {
        try await withFixture { f in
            let source = try f.target([("aps-environment", .string("development")),
                                       ("com.apple.developer.associated-domains", .strings([]))])
            await expect(.unavailable, recovery: .chooseSupportedCapability) { _ = try await f.freeze(source, program: .free) }
            await expect(.unavailable, recovery: .chooseSupportedCapability) { _ = try await f.freeze(source, program: .unknown) }
            let paid = try await f.freeze(source, program: .paid)
            XCTAssertEqual(paid.capabilities, try [f.setting(f.group, true), f.setting("associatedDomains", true),
                                                  f.setting("push", true)])
            XCTAssertEqual(paid.entitlements, source.entitlements)
            let unsupported = try await f.request(source, frozen: false)
            await expect(.unavailable, recovery: .chooseSupportedCapability) { _ = try await f.prepare(unsupported) }
            let missingMandatory = try await f.request(f.target([]), frozen: false)
            await expect(.invalidInput) { _ = try await f.prepare(missingMandatory) }
            XCTAssertEqual(f.peer.reads, 0)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testExactDeltaRunsThroughM05ConsentAndM17JournalAndReopensWithoutDispatch() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([(f.audio, .boolean(false))]))
            let old = try f.app(flags: [f.setting(f.audioFlag, true), f.setting("ownerUnrelated", true)])
            f.peer.setApp(old)
            let change = try await f.change(request)
            XCTAssertEqual(change.mutation, try .updateAppID(key: old.key, name: nil,
                capabilities: [f.setting(f.group, true), f.setting(f.audioFlag, false)]))
            let (command, intent) = try await f.bind(change, request)
            guard case .updated(let app, let receipt) = try await f.register(change, command, intent) else {
                return XCTFail("Expected independent readback")
            }
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(receipt.effectID, intent.effectID)
            XCTAssertEqual(app.capabilities.filter(\.enabled), try [f.setting(f.group, true), f.setting("ownerUnrelated", true)])
            let wire = try XCTUnwrap(f.peer.sent.first)
            XCTAssertEqual(wire.url.lastPathComponent, "updateAppId.action")
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: wire.body, format: nil) as? [String: Any])
            XCTAssertEqual(fields["appIdId"] as? String, old.key.resourceID.rawValue)
            XCTAssertEqual(fields[f.group] as? Bool, true)
            XCTAssertEqual(fields[f.audioFlag] as? Bool, false)
            XCTAssertNil(fields["ownerUnrelated"])
            XCTAssertEqual(f.peer.consents, 1)
            try await f.reopen()
            guard case .updated(_, let reopened) = try await f.register(change, command, intent),
                  case .unchanged(let observed) = try await f.prepare(request) else { return XCTFail("Expected stable state") }
            XCTAssertEqual(receipt, reopened)
            XCTAssertEqual(observed, app)
            XCTAssertEqual(f.peer.sent.count, 1)
            XCTAssertEqual(f.peer.consents, 1)
        }
    }

    func testAlreadyEnabledAndDisabledAbsentAreNoOpsOnTheExactExtension() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([(f.audio, .boolean(false))], child: true))
            let extensionKey = try PortalResourceKey(accountTeam: f.team, kind: .appID, resourceID: "private-extension")
            let app = try f.app(key: extensionKey, bundle: "org.example.private.selected.share", flags: [f.setting(f.group, true)])
            f.peer.setApp(app)
            guard case .unchanged(let existing) = try await f.workflow.prepare(request, session: f.provisioning,
                readSession: f.read.lease, appID: extensionKey) else { return XCTFail("Expected extension reuse") }
            XCTAssertEqual(existing, app)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testLocalOverrideIsOnlyASelectionAndProfileMustIndependentlyCoverGrants() async throws {
        try await withFixture { f in
            let target = try f.target([(f.audio, .boolean(true)), ("fixture.private.required", .string("secret-sentinel"))])
            let request = try await f.request(target, override: true)
            guard case .localProfileSelected(.exactOverride(let id)) = try await f.workflow.prepare(request,
                session: f.provisioning) else { return XCTFail("Expected exact local reference") }
            XCTAssertEqual(id, ProfileID(digest: f.digest))
            let plan = request.provisioning.authorization
            let frozen = try XCTUnwrap(plan.targets.first)
            let trust = try ProfileTrustEvidence(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: f.now)
            let profile = try ProvisioningProfile(profileID: id, profileUUID: UUID(), accountTeam: f.team,
                bundlePattern: .exact(frozen.effectiveBundleID), createdAt: f.now.addingTimeInterval(-2),
                expiresAt: f.now.addingTimeInterval(60), certificateIDs: [plan.identityReport.certificate.certificateID],
                deviceIdentifiers: [plan.expectedDevice], appGroups: [], capabilities: [try .init(rawValue: f.group)],
                entitlements: .init(entries: []), signatureTrust: .cryptographicallyVerified, trustEvidence: trust)
            let receipt = try ProvisioningReceipt(operation: plan.operation, scope: plan.scope, outcome: .noEffect,
                certainty: .unavailable, recovery: .none)
            let profiles = try ProfileSet(scope: plan.scope, operation: plan.operation, planRevision: plan.planRevision,
                revision: 1, assignments: [.init(targetPath: frozen.path, profile: profile)], receipt: receipt)
            let checked = try ProfileValidation.evaluate(profiles, against: plan, at: f.now)
            XCTAssertEqual(checked.outcome, .incompatible)
            XCTAssertEqual(Set(checked.targets[0].issues), [.missingEntitlement, .unsupportedCapability])
            XCTAssertEqual(f.peer.reads, 0)
            XCTAssertTrue(f.peer.sent.isEmpty)
            XCTAssertFalse(String(reflecting: checked).contains("secret-sentinel"))
        }
    }

    func testScopeCaseAndStaleOrCancelledObservationNeverAuthorizeAnUpdate() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([]))
            let wrongBundle = try f.app(bundle: "org.example.private.Selected")
            f.peer.setApp(wrongBundle)
            await expect(.conflictingIdentity) { _ = try await f.prepare(request) }
            let otherTeam = AccountTeamKey(accountID: f.team.accountID, appleTeamID: .init("OTHERTEAM"))
            let other = try PortalResourceKey(accountTeam: otherTeam, kind: .appID, resourceID: "private-app")
            await expect(.invalidInput) {
                _ = try await f.workflow.prepare(request, session: f.provisioning, readSession: f.read.lease, appID: other)
            }
            f.peer.setApp(try f.app())
            f.peer.interruptRead(.staleGeneration)
            await expect(.staleGeneration) { _ = try await f.prepare(request) }
            f.peer.interruptRead(.cancelled)
            await expect(.cancelled) {
                _ = try await Task { try await f.prepare(request) }.value
            }
            f.peer.interruptRead(nil)
            let expired = EntitlementCapabilityRegistration(portal: f.portal, clock: f.persistence.clock,
                wallTime: { f.now.addingTimeInterval(61) }, requireCurrent: { _, _ in })
            await expect(.deadlineExceeded) { _ = try await expired.prepare(request, session: f.provisioning) }
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testWrongCommandDeniedConsentAndFailedWriteAheadPreserveLastGood() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([]))
            let old = try f.app()
            f.peer.setApp(old)
            let change = try await f.change(request)
            let (wrong, badIntent) = try await f.bind(change, request, substitute: .updateAppID(key: old.key,
                name: old.displayName, capabilities: [try f.setting(f.group, true)]))
            await expect(.invalidInput) { _ = try await f.register(change, wrong, badIntent) }
            let (command, intent) = try await f.bind(change, request)
            f.peer.behavior(.rejected)
            await expect(.userRejected) { _ = try await f.register(change, command, intent) }
            f.peer.behavior(.normal)
            await f.store.armFaultForTesting(.diskFullBeforeSave)
            await expect(.persistenceFailure) { _ = try await f.register(change, command, intent) }
            let journal = try await f.store.readPortalMutation(intent, schema: f.schema)
            XCTAssertNil(journal)
            XCTAssertEqual(f.peer.app, old)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testLostReplyRetainsItsReceiptThroughReopening() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([]))
            f.peer.setApp(try f.app())
            let change = try await f.change(request)
            let (command, intent) = try await f.bind(change, request)
            f.peer.behavior(.lost)
            guard case .recoveryRequired(let first, nil) = try await f.register(change, command, intent) else {
                return XCTFail("Lost reply must retain its receipt")
            }
            try await f.reopen()
            guard case .recoveryRequired(let replay, nil) = try await f.register(change, command, intent) else {
                return XCTFail("Reopen must observe the original effect")
            }
            XCTAssertEqual(first, replay)
            XCTAssertTrue(replay.requiresReconciliation)
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    func testAcknowledgementWithoutMatchingCapabilityReadbackIsRecoverable() async throws {
        try await withFixture { f in
            let request = try await f.request(f.target([]))
            f.peer.setApp(try f.app())
            let change = try await f.change(request)
            let (command, intent) = try await f.bind(change, request)
            f.peer.behavior(.noUpdate)
            guard case .recoveryRequired(let receipt, let issue) = try await f.register(change, command, intent) else {
                return XCTFail("Acknowledgement alone cannot assert success")
            }
            XCTAssertEqual(receipt.effectID, intent.effectID)
            XCTAssertEqual(issue?.classification.code, .integrityFailure)
            XCTAssertFalse(String(reflecting: issue).contains("private"))
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    private func withFixture(_ body: (EntitlementFixture) async throws -> Void) async throws {
        let f = try await EntitlementFixture.open()
        do {
            try await body(f)
            try await f.close()
        } catch {
            try? await f.close()
            throw error
        }
    }

    private func expect(_ code: FailureCode, recovery: RecoveryAction? = nil,
                        _ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected a typed failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, code, file: file, line: line)
            if let recovery { XCTAssertEqual(failure.classification.recoveryAction, recovery, file: file, line: line) }
            XCTAssertFalse(String(reflecting: failure).contains("private"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(type(of: error))", file: file, line: line)
        }
    }
}

private struct EntitlementFixture: Sendable {
    let persistence: ArtifactRepositoryFixture
    let store: PrivateStore
    let schema: StoreSchema
    let scope: AccountTeamScope
    let provisioning: SessionLease
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let operation: OperationPlan
    let identity: OperationIdentity
    let peer: EntitlementPortalPeer
    let workflow: EntitlementCapabilityRegistration
    let portal: SideSignPortalAdapter
    let digest: ByStoreDomain.SHA256Digest
    static let wallTime = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { Self.wallTime }
    var team: AccountTeamKey { AccountTeamKey(accountID: scope.accountID, appleTeamID: scope.teamID!) }
    var audio: String { "inter-app-audio" }
    var audioFlag: String { "IAD53UNK2F" }
    var group: String { "APG3427HIY" }
    var appKey: PortalResourceKey { get throws { try .init(accountTeam: team, kind: .appID, resourceID: "private-app") } }

    static func open() async throws -> Self {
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
            let identity = persistence.newOperation()
            let context = try FrozenContext(operationID: identity.operationID, scope: scope.scope,
                configurationRevision: .init(rawValue: 0), generations: scope.generations,
                deadline: .init(instant: wallTime.addingTimeInterval(60)), interactionPolicy: .foreground,
                planDigests: .init(profile: .init(digest: digest)))
            let operation = try OperationPlan(kind: .install, context: context, requestID: XCTUnwrap(identity.requestID),
                                             version: .init(revision: 1, digest: digest), deadline: deadline)
            let globalScope = try SettingScope(installationID: persistence.installation)
            let schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.portalMutationWriterSchemaVersion,
                                         minimumReadableVersion: 1)
            let store = try await persistence.open(version: schema.version)
            let peer = EntitlementPortalPeer(read: read.lease, write: write.lease, clock: clock, digest: digest)
            let adapter = SideSignPortalAdapter(transport: peer,
                readAuthority: { lease in
                    if lease == read.lease { return read }
                    if lease == write.lease { return write }
                    throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
                }, clock: clock, wallTime: { wallTime }, recordID: { try peer.recordID($0) },
                mutationAdmission: ScopedPortalMutationAdmission(store: store, schema: schema,
                    configurationScope: globalScope, exchange: peer, fence: peer, clock: clock, wallTime: { wallTime }))
            let workflow = EntitlementCapabilityRegistration(portal: adapter, clock: clock, wallTime: { wallTime },
                requireCurrent: { _, _ in try peer.requireCurrent() })
            return .init(persistence: persistence, store: store, schema: schema, scope: scope, provisioning: provisioning,
                read: read, write: write, operation: operation, identity: identity, peer: peer, workflow: workflow,
                portal: adapter, digest: digest)
        } catch {
            persistence.cleanup()
            throw error
        }
    }

    func close() async throws {
        defer { persistence.cleanup() }
        try await store.close()
    }

    func reopen() async throws {
        try await store.close()
        guard case .ready = try await store.open(schema) else { throw CocoaError(.fileReadUnknown) }
    }

    func entitlements(_ entries: [(String, ProvisioningEntitlementValue)]) throws -> ProvisioningEntitlements {
        try .init(entries: entries.map { try .init(key: $0.0, value: $0.1) })
    }

    func target(_ entries: [(String, ProvisioningEntitlementValue)], child: Bool = false) throws -> BundleTarget {
        let main = try BundleRelativePath(rawValue: "Payload/Private.app")
        let path = child ? try BundleRelativePath(rawValue: main.rawValue + "/PlugIns/Share.appex") : main
        let suffix = child ? ".share" : ""
        return try BundleTarget(path: path, kind: child ? .appExtension : .application, parentPath: child ? main : nil,
            originalBundleID: .init("org.example.private.original" + suffix),
            effectiveBundleID: .init("org.example.private.selected" + suffix), entitlements: entitlements(entries))
    }

    func membership(_ program: AppleDeveloperProgram) throws -> TeamMembershipSnapshot {
        try .init(reference: .init(membershipID: .init(UUID()), accountTeam: team, revision: .init(rawValue: 1)),
            displayName: "Private membership", kind: .individual, program: program, fetchedAt: now)
    }

    func setting(_ capability: String, _ enabled: Bool) throws -> PortalCapabilitySetting {
        try .init(identifier: .init(rawValue: capability), enabled: enabled)
    }

    func freeze(_ target: BundleTarget, editor: Bool = true, customization: ProvisioningEntitlements? = nil,
                additional: ProvisioningEntitlements? = nil, saved: ProvisioningEntitlements? = nil,
                forOtherBundle: Bool = false, program: AppleDeveloperProgram = .free) async throws -> BundleTarget {
        let context = operation.context
        let globalScope = try SettingScope(installationID: persistence.installation)
        let setting = try ConfigurationSetting(identity: .init(id: SettingID(M07Settings.set041), scope: globalScope),
            value: .init(boolean: editor), businessOwner: .provisioning)
        let config = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1, revision: context.configurationRevision),
            scope: globalScope, settings: [setting])
        let global = try await M07Settings.loadGlobalConfiguration(from: EntitlementConfiguration(config),
            expectedScope: globalScope, expectedRevision: context.configurationRevision)
        let source = SourceID(UUID())
        let appScope = try SettingScope(identity: Scope(installationID: persistence.installation, accountID: team.accountID,
            teamID: team.appleTeamID, appID: .catalog(.init(sourceID: source, originalBundleID: target.originalBundleID)),
            sourceID: source))
        let overrides = try saved.map { [try M07EntitlementOverride(bundleIdentifier:
            forOtherBundle ? .init("org.example.other") : target.effectiveBundleID, requestedEntitlements: $0)] }
        let configuration = try M07FrozenProvisioningConfiguration(global: global,
            application: .init(scope: appScope, revision: .init(rawValue: 1), entitlementOverrides: overrides),
            session: .init(context: context), context: context, expectedApplicationScope: appScope)
        return try EntitlementCapabilityRegistration.freezeTarget(target, configuration: configuration,
            membership: membership(program), approvedCustomization: customization, additionalEntitlements: additional ?? entitlements([]))
    }

    func request(_ proposed: BundleTarget, frozen: Bool = true, override: Bool = false) async throws
    -> EntitlementCapabilityRegistration.Request {
        let target = frozen ? try await freeze(proposed) : proposed
        let main = target.kind == .application ? target : try await freeze(self.target([]))
        let targets = target == main ? [main] : [main, target]
        let signer = SigningIdentityKey(certificateID: .init(digest: digest), keyID: .init(UUID()),
            publicKeyFingerprint: .init(digest: digest), accountTeam: team)
        let keyGenerations = ContextGenerations(account: scope.generations.account, team: scope.generations.team)
        let selection = try IdentitySelection(identityID: .init(UUID()), signingKey: signer, keyOwner: .team(team),
            keyGenerations: keyGenerations, policy: .init(use: .appleService, requiresTrustedIssuer: false,
                requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        let certificate = try CertificateMetadata(certificateID: signer.certificateID, publicKeyFingerprint: signer.publicKeyFingerprint,
            subject: nil, issuer: nil, teamClaim: team, remoteCertificateID: nil,
            validity: .init(notBefore: now.addingTimeInterval(-30), notAfter: now.addingTimeInterval(3_600)),
            issuerTrust: .trusted, revocation: .init(status: .good, evidenceLevel: .serviceAcknowledged, observedAt: now))
        let report = try IdentityReport(identityID: selection.identityID, signingKey: signer, keyOwner: .team(team), scope: scope.scope,
            generations: keyGenerations, revision: .init(rawValue: 1), lifecycleStatus: .active, keyAvailability: .available,
            keyCorrespondence: .verified, certificate: certificate, profileMembership: .init(status: .none, profileIDs: []), observedAt: now)
        let device = try PortalDeviceIdentifier(rawValue: "private-fixture-device")
        let registered = try PortalDeviceDescriptor(key: .init(accountTeam: team, kind: .device, resourceID: "DEVICE-FIXTURE"),
            identifier: device, displayName: .init(rawValue: "Fixture"), status: .enabled, version: .unversioned)
        let devicePage = try PortalSnapshot(scope: scope, kind: .device, revision: .init(rawValue: 1),
            page: .init(), resources: [.device(registered)], fetchedAt: now)
        let profile = ProfileID(digest: digest)
        let overrides = override ? [ProfileOverrideReference(accountTeam: team, targetPath: target.path, profileID: profile)] : []
        let request = try ProvisionRequest(scope: scope, expectedDevice: device, identity: selection, identityReport: report,
            targetGraph: targets, profileOverrides: overrides, portalSnapshots: [devicePage], operation: identity,
            context: operation.context, deadline: operation.deadline)
        let provisioning = try ProvisionPlan(authorization: BundleAuthorizationPlan(request: request, planRevision: .init(digest: digest)),
            profileSources: targets.map { .init(targetPath: $0.path, source: override && $0 == target ? .exactOverride(profile) : .acquireNew) })
        return try .init(provisioning: provisioning, operation: operation, membership: membership(.free), target: target.path)
    }

    func app(key: PortalResourceKey? = nil, bundle: String = "org.example.private.selected",
             flags: [PortalCapabilitySetting] = []) throws -> PortalAppIDDescriptor {
        try .init(recordID: .init(UUID()), key: key ?? appKey, bundleIdentifier: .init(rawValue: bundle),
            displayName: .init(rawValue: "Private fixture"), capabilities: flags, appGroupKeys: [], version: .unversioned)
    }

    func prepare(_ request: EntitlementCapabilityRegistration.Request) async throws -> EntitlementCapabilityRegistration.Preparation {
        try await workflow.prepare(request, session: provisioning, readSession: read.lease, appID: appKey)
    }

    func change(_ request: EntitlementCapabilityRegistration.Request) async throws -> EntitlementCapabilityRegistration.Change {
        guard case .changeNeeded(let change) = try await prepare(request) else {
            throw PortalTransportFailure.make(.invariantViolation)
        }
        return change
    }

    func bind(_ change: EntitlementCapabilityRegistration.Change, _ request: EntitlementCapabilityRegistration.Request,
              substitute: PortalMutation? = nil) async throws -> (PortalCommand, EffectIntent) {
        let key = change.original.key
        let effectID = EffectID(UUID())
        func bindPrior(_ prior: ByStoreDomain.SHA256Digest) throws -> (PortalCommand, EffectIntent) {
            let command = try PortalCommand(scope: scope, operation: identity, effectID: effectID,
                mutation: substitute ?? change.mutation, preconditions: [.init(key: key, expectedRevision: nil)],
                expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: .edit)
            let intent = EffectIntent(operationID: identity.operationID, effectID: effectID, attemptID: identity.attemptID,
                planVersion: request.operation.version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
                subjectIDs: [.team(team), key.evidenceSubject], desiredDigest: digest, priorDigest: prior,
                deadline: request.operation.deadline, requiresObservation: true)
            return (command, intent)
        }
        let (draft, effect) = try bindPrior(digest)
        let facts = try await peer.inspect(draft, effect: effect, authority: write)
        let submission = try SideSignPortalMutations.request(for: draft, effect: effect, authority: write,
                                                             facts: facts.facts, now: persistence.clock.now())
        return try bindPrior(facts.digest(submission: submission, command: draft))
    }

    func register(_ change: EntitlementCapabilityRegistration.Change, _ command: PortalCommand, _ intent: EffectIntent)
    async throws -> EntitlementCapabilityRegistration.Result {
        try await workflow.register(change, command: command, effect: intent, session: write.lease, readSession: read.lease)
    }
}

private struct EntitlementConfiguration: ConfigurationPort {
    let value: ConfigSnapshot
    init(_ value: ConfigSnapshot) { self.value = value }
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private final class EntitlementPortalPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    enum Behavior { case normal, rejected, lost, noUpdate }
    private let read: SessionLease
    private let write: SessionLease
    private let clock: ArtifactRepositoryClock
    private let digest: ByStoreDomain.SHA256Digest
    private let lock = NSLock()
    private var observed: PortalAppIDDescriptor?
    private var sends: [PortalWireRequest] = []
    private var listCount = 0
    private var consentCount = 0
    private var mode: Behavior = .normal
    private var interruption: FailureCode?
    private var stale = false

    init(read: SessionLease, write: SessionLease, clock: ArtifactRepositoryClock, digest: ByStoreDomain.SHA256Digest) {
        self.read = read
        self.write = write
        self.clock = clock
        self.digest = digest
    }

    var reads: Int { lock.withLock { listCount } }
    var consents: Int { lock.withLock { consentCount } }
    var sent: [PortalWireRequest] { lock.withLock { sends } }
    var app: PortalAppIDDescriptor? { lock.withLock { observed } }
    func setApp(_ app: PortalAppIDDescriptor) { lock.withLock { observed = app } }
    func behavior(_ mode: Behavior) { lock.withLock { self.mode = mode } }
    func interruptRead(_ code: FailureCode?) { lock.withLock { stale = false; interruption = code } }
    func requireCurrent() throws {
        if lock.withLock({ stale }) { throw PortalTransportFailure.make(.staleGeneration) }
    }

    func recordID(_ key: PortalResourceKey) throws -> PortalAppIDRecordID {
        let row = try XCTUnwrap(app)
        XCTAssertEqual(row.key, key)
        return row.recordID
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == read, request.url.lastPathComponent == "listAppIds.action" else {
            throw PortalTransportFailure.make(.userRejected)
        }
        let (app, interrupt) = lock.withLock {
            listCount += 1
            if interruption == .staleGeneration { stale = true }
            return (observed, interruption)
        }
        if interrupt == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        let rows: [[String: Any]] = app.map { row in
            [["appIdId": row.key.resourceID.rawValue, "identifier": row.bundleIdentifier.rawValue,
              "name": row.displayName.rawValue,
              "features": Dictionary(uniqueKeysWithValues: row.capabilities.map { ($0.identifier.rawValue, $0.enabled) })]]
        } ?? []
        let body = try JSONSerialization.data(withJSONObject: ["resultCode": 0, "appIds": rows])
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: body, complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        guard case .updateAppID(let key, _, _) = command.mutation, let app, app.key == key else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        let snapshot = try PortalRevisionSnapshot(scope: command.scope,
            resources: [.init(key: key, state: .present(.unversioned))], observedAt: EntitlementFixture.wallTime)
        let permitted = try Set(["APG3427HIY", "IAD53UNK2F"].map { try PortalCapabilityIdentifier(rawValue: $0) })
        return PortalMutationObservation(authority: authority, route: .updateAppID, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: [key: .appID(app)], appGroupMembership: nil, permittedCapabilities: permitted),
            quota: nil, dependentKeys: [], naturalKeyAbsent: nil, requestID: .init(UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let reject = lock.withLock { consentCount += 1; return mode == .rejected }
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: reject ? .reject : .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        let lose = lock.withLock { mode == .lost }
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
        guard case .updateAppID(let key, _, let flags?) = command.mutation, let app, app.key == key else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        if lock.withLock({ mode != .noUpdate }) {
            var combined = Dictionary(uniqueKeysWithValues: app.capabilities.map { ($0.identifier, $0) })
            for flag in flags { combined[flag.identifier] = flag }
            setApp(try .init(recordID: app.recordID, key: key, bundleIdentifier: app.bundleIdentifier,
                displayName: app.displayName, capabilities: Array(combined.values), appGroupKeys: app.appGroupKeys, version: .unversioned))
        }
        return PortalMutationReadback(resources: [.init(key: key, state: .present(version: .unversioned, stateDigest: digest))])
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == write else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }
}
