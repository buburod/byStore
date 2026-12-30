import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows

final class BSTPRV0004Tests: XCTestCase {
    func testFreeAndPaidPoliciesBindManualChoicesToExactCasing() async throws {
        let f = try GroupProvisioningFixture.make()
        let raw = try f.target(["group.org.example.private.APP", "group.org.example.shared"])
        let free = try await f.freeze(raw, program: .free, autoFix: false)
        XCTAssertEqual(try frozen(free).appGroups.map(\.identifier.rawValue),
                       ["group.org.example.private.app.TEAM9", "group.org.example.shared.TEAM9"])
        let paid = try await f.freeze(raw, program: .paid, autoFix: true)
        XCTAssertEqual(try frozen(paid), try frozen(free))
        guard case .decisionRequired(let options) = try await f.freeze(raw, program: .paid, autoFix: false) else {
            return XCTFail("Paid account with auto-fix disabled needs a decision")
        }
        let choice = try XCTUnwrap(options.first)
        XCTAssertEqual(options.count, 1)
        XCTAssertEqual(choice.declared.rawValue, "group.org.example.private.APP")
        XCTAssertEqual(choice.originalWithTeamSuffix.rawValue, "group.org.example.private.APP.TEAM9")
        let retain = try await f.freeze(raw, program: .paid, autoFix: false, choices: [choice.declared: .keepOriginal])
        XCTAssertTrue(try frozen(retain).appGroups.contains { $0.identifier == choice.originalWithTeamSuffix })
        let correct = try await f.freeze(raw, program: .paid, autoFix: false, choices: [choice.declared: .correct])
        XCTAssertEqual(try frozen(correct), try frozen(free))
        let reconstructed = try await f.freeze(frozen(correct), program: .paid, autoFix: false)
        XCTAssertEqual(try frozen(reconstructed), try frozen(correct))
        XCTAssertFalse(String(reflecting: choice).contains("private"))
        await expect(.invalidInput) {
            _ = try await f.freeze(raw, program: .free, autoFix: true, choices: [choice.declared: .keepOriginal])
        }
    }

    func testMissingMembershipClassificationAndUnexpandedPlaceholdersFailBeforeMutation() async throws {
        let f = try GroupProvisioningFixture.make()
        let unresolved = try f.target(["group.$(APP_GROUP_IDENTIFIER)"])
        await expect(.invalidInput) { _ = try await f.freeze(unresolved) }
        let raw = try f.target(["group.org.example.private.app"])
        await expect(.unavailable) { _ = try await f.freeze(raw, program: .unknown) }
        await expect(.staleGeneration) { _ = try await f.freeze(raw, foreignMembership: true) }
        let request = try f.request(raw)
        await expect(.invalidInput) { _ = try await f.prepare(request) }
        let sent = await f.peer.mutations
        XCTAssertTrue(sent.isEmpty)
    }

    func testCreationAndAssociationAreSeparateObservedEffectsAndPreserveUnrelatedGroups() async throws {
        let f = try GroupProvisioningFixture.make()
        let target = try await f.authorized()
        let request = try f.request(target)
        let unrelated = try f.group("group.org.example.unrelated")
        await f.peer.set(groups: [unrelated], membership: [unrelated.key])
        let first = try await f.change(request)
        XCTAssertEqual(first.policy, .create)
        let created: PortalAppGroupDescriptor
        guard case .created(let descriptor, let receipt) = try await f.apply(first) else {
            return XCTFail("Expected created group")
        }
        XCTAssertEqual(receipt.certainty, .confirmed)
        XCTAssertEqual(descriptor.identifier, f.wanted)
        created = descriptor
        let afterCreate = await f.peer.inventory.membership
        XCTAssertEqual(afterCreate, [unrelated.key])
        let second = try await f.change(request)
        XCTAssertEqual(second.mutation, .associateAppGroup(appID: f.app.key, appGroup: created.key))
        XCTAssertEqual(second.policy, .relationship)
        guard case .assigned(let assigned, let receipt) = try await f.apply(second),
              case .alreadyAssigned(let reused) = try await f.prepare(request) else { return XCTFail("Expected exact association") }
        XCTAssertEqual(assigned, reused)
        XCTAssertEqual(receipt.certainty, .confirmed)
        let final = await f.peer.inventory.membership
        let sends = await f.peer.mutations
        XCTAssertEqual(final, [unrelated.key, created.key])
        XCTAssertEqual(sends, [first.mutation, second.mutation])
    }

    func testSelectedLocalProfileAndEmptyGroupsMakeNoPortalCalls() async throws {
        let f = try GroupProvisioningFixture.make()
        let empty = try f.request(f.target([]))
        let local = try await f.request(f.authorized(), override: true)
        for request in [empty, local] {
            guard case .unnecessary = try await f.workflow.prepare(request, group: nil, session: f.provisioning) else {
                return XCTFail("Expected no Portal group work")
            }
        }
        let reads = await f.peer.reads
        XCTAssertEqual(reads, 0)
    }

    func testOwnerAndCasingAliasesAndIncompleteMembershipFailClosed() async throws {
        let f = try GroupProvisioningFixture.make()
        let request = try await f.request(f.authorized())
        await f.peer.set(groups: [], membership: nil)
        await expect(.unavailable) { _ = try await f.prepare(request) }
        let alias = try f.group("group.org.example.private.APP.TEAM9")
        await f.peer.set(groups: [alias], membership: [])
        await expect(.conflictingIdentity) { _ = try await f.prepare(request) }
        let foreign = try f.group("group.org.example.private.app.TEAM9", foreign: true)
        await f.peer.set(groups: [foreign], membership: [])
        await expect(.conflictingIdentity) { _ = try await f.prepare(request) }
        let sends = await f.peer.mutations
        XCTAssertTrue(sends.isEmpty)
    }

    func testExtensionRepairsACasingAliasOfTheFrozenMainBundle() async throws {
        let f = try GroupProvisioningFixture.make()
        let child = try f.target(["group.org.example.private.APP"], child: true)
        let result = try await f.freeze(child, autoFix: true)
        XCTAssertEqual(try frozen(result).appGroups.map(\.identifier.rawValue),
                       ["group.org.example.private.app.TEAM9.share"])
        await expect(.invalidInput) { _ = try await f.freeze(child, omitMain: true) }
    }

    func testWrongAppCannotReceiveAnExtensionGroup() async throws {
        let f = try GroupProvisioningFixture.make()
        let child = try await f.authorized(child: true)
        let request = try f.request(child)
        await expect(.staleGeneration) { _ = try await f.prepare(request) }
        let extensionRow = try PortalAppIDDescriptor(recordID: .init(UUID()), key: f.app.key,
            bundleIdentifier: .init(rawValue: child.effectiveBundleID.rawValue), displayName: f.app.displayName,
            capabilities: [], appGroupKeys: [], version: .unversioned)
        await f.peer.set(app: extensionRow)
        guard case .changeNeeded = try await f.prepare(request) else { return XCTFail("Expected exact extension admission") }
        let sends = await f.peer.mutations
        XCTAssertTrue(sends.isEmpty)
    }

    func testSubstitutedAndStorageRejectedEffectsDoNotChangeTheObservedState() async throws {
        let f = try GroupProvisioningFixture.make()
        let request = try await f.request(f.authorized())
        let change = try await f.change(request)
        let unexpected = try f.group("group.org.example.private.extra")
        await expect(.invalidInput) {
            _ = try await f.apply(change, substitute: .createAppGroup(key: unexpected.key,
                identifier: unexpected.identifier, name: unexpected.displayName))
        }
        await f.peer.set(mode: .storageDenied)
        await expect(.persistenceFailure) { _ = try await f.apply(change) }
        let state = await f.peer.inventory
        let sent = await f.peer.mutations
        XCTAssertTrue(state.groups.isEmpty && sent.isEmpty)
    }

    func testPartialUnknownAndAcknowledgementOnlyRemainRecoverable() async throws {
        for mode in [GroupPortal.Mode.partial, .unknown, .noReadback] {
            let f = try GroupProvisioningFixture.make()
            let request = try await f.request(f.authorized())
            let change = try await f.change(request)
            await f.peer.set(mode: mode)
            let (command, effect) = try f.command(change)
            guard case .recoveryRequired(let first, let issue) = try await f.workflow.apply(change, command: command,
                effect: effect, session: f.write, readSession: f.read),
                case .recoveryRequired(let replay, _) = try await f.workflow.apply(change, command: command,
                    effect: effect, session: f.write, readSession: f.read) else {
                return XCTFail("Expected the retained exact effect")
            }
            XCTAssertEqual(first, replay)
            XCTAssertEqual(first.effectID, effect.effectID)
            if mode == .noReadback { XCTAssertEqual(issue?.classification.code, .integrityFailure) }
            else { XCTAssertTrue(first.requiresReconciliation) }
            let sent = await f.peer.mutations
            XCTAssertEqual(sent, [change.mutation])
        }
    }

    func testCancellationStaleReadAndDeadlineRetainNoPartialPlan() async throws {
        let f = try GroupProvisioningFixture.make()
        let request = try await f.request(f.authorized())
        await f.peer.set(mode: .stale)
        await expect(.staleGeneration) { _ = try await f.prepare(request) }
        let reads = await f.peer.reads
        XCTAssertEqual(reads, 1)
        await f.peer.set(mode: .cancelled)
        await expect(.cancelled) {
            _ = try await Task { try await f.prepare(request) }.value
        }
        let expired = f.workflow(at: f.now.addingTimeInterval(61))
        await expect(.deadlineExceeded) { _ = try await expired.prepare(request, group: f.wanted, session: f.provisioning) }
        let sent = await f.peer.mutations
        XCTAssertTrue(sent.isEmpty)
    }

    func testRealM05AssociationUsesTheCompleteMembershipAndCommitsThroughM17() async throws {
        let persistence = try ArtifactRepositoryFixture(teamScoped: true)
        defer { persistence.cleanup() }
        let f = try GroupProvisioningFixture.make(installation: persistence.installation, account: XCTUnwrap(persistence.scope.accountID))
        let schema = try StoreSchema(id: persistence.schemaID, version: PrivateStore.portalMutationWriterSchemaVersion,
                                     minimumReadableVersion: 1)
        let store = try await persistence.open(version: schema.version)
        do {
            try await exerciseAuthorizedAssociation(f, store: store, schema: schema)
            try await store.close()
        } catch {
            try? await store.close()
            throw error
        }
    }

    private func exerciseAuthorizedAssociation(_ f: GroupProvisioningFixture, store: PrivateStore,
                                               schema: StoreSchema) async throws {
        let global = try SettingScope(installationID: f.scope.installationID)
        let mutationAuthority = PortalReadAuthority(lease: f.write, configuration: .init(rawValue: 0), program: .free)
        let readAuthority = PortalReadAuthority(lease: f.read, configuration: .init(rawValue: 0), program: .free)
        let adapter = SideSignPortalAdapter(transport: f.peer, readAuthority: { lease in
            if lease == f.write { return mutationAuthority }
            if lease == f.read { return readAuthority }
            throw PortalTransportFailure.make(.staleGeneration)
        }, clock: f.clock, wallTime: { f.now }, recordID: { _ in f.app.recordID },
            mutationAdmission: ScopedPortalMutationAdmission(store: store, schema: schema,
                configurationScope: global, exchange: f.peer, fence: f.peer,
                clock: f.clock, wallTime: { f.now }))
        let workflow = f.workflow(at: f.now, portal: adapter)
        let requested = try f.group(f.wanted.rawValue)
        let other = try f.group("group.org.example.private.unrelated")
        await f.peer.set(groups: [requested, other], membership: [other.key])
        let request = try await f.request(f.authorized())
        guard case .changeNeeded(let change) = try await workflow.prepare(request, group: f.wanted,
            session: f.provisioning, readSession: f.read, appID: f.app.key) else { return XCTFail("Expected a delta") }
        let (draft, draftEffect) = try f.command(change)
        let original = try await f.peer.inspect(draft, effect: draftEffect, authority: mutationAuthority)
        let wire = try SideSignPortalMutations.request(for: draft, effect: draftEffect, authority: mutationAuthority,
                                                       facts: original.facts, now: f.clock.now())
        let prior = try original.digest(submission: wire, command: draft)
        let (command, effect) = try f.command(change, prior: prior)
        guard case .assigned(let observed, let receipt) = try await workflow.apply(change, command: command,
            effect: effect, session: f.write, readSession: f.read) else { return XCTFail("Expected durable confirmation") }
        XCTAssertEqual(observed, requested)
        XCTAssertEqual(receipt.certainty, .confirmed)
        let committed = try await store.readPortalMutation(effect, schema: schema)
        XCTAssertEqual(committed?.status, .confirmed)
        try await store.close()
        guard case .ready = try await store.open(schema) else { return XCTFail("Expected same journal after reopening") }
        guard case .assigned(_, let replay) = try await workflow.apply(change, command: command, effect: effect,
            session: f.write, readSession: f.read) else { return XCTFail("Expected reopened confirmation") }
        XCTAssertEqual(receipt, replay)
        let membership = await f.peer.inventory.membership
        let sent = await f.peer.mutations
        XCTAssertEqual(membership, [requested.key, other.key])
        XCTAssertEqual(sent, [change.mutation])
    }

    private func frozen(_ selection: AppGroupProvisioning.TargetSelection) throws -> BundleTarget {
        guard case .frozen(let result) = selection else { throw CocoaError(.coderInvalidValue) }
        return result
    }

    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected typed failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.classification.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("private"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(type(of: error))", file: file, line: line)
        }
    }
}

private struct GroupProvisioningFixture: Sendable {
    let scope: AccountTeamScope
    let provisioning: SessionLease
    let read: SessionLease
    let write: SessionLease
    let operation: OperationPlan
    let identity: OperationIdentity
    let clock: ArtifactRepositoryClock
    let peer: GroupPortal
    let digest: ByStoreDomain.SHA256Digest
    let app: PortalAppIDDescriptor
    let wanted: PortalGroupIdentifier
    static let wallTime = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { Self.wallTime }
    var team: AccountTeamKey { app.key.accountTeam }

    static func make(installation: InstallationID = .init(UUID()), account: AccountID = .init(UUID())) throws -> Self {
        let team = AccountTeamKey(accountID: account, appleTeamID: AppleTeamID("TEAM9"))
        let scope = try AccountTeamScope(installationID: installation, accountID: team.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            teamID: team.appleTeamID, teamGeneration: .init(rawValue: 1))
        let clock = ArtifactRepositoryClock()
        let deadline = try MonotonicDeadline.after(nanoseconds: 60_000_000_000, using: clock)
        let reference = SessionReference(sessionID: .init(UUID()), accountID: team.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 1),
            providerPolicy: try .init(providerID: .init("fixture"), revision: .init(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: installation, accountID: team.accountID),
            generations: .init(account: scope.generations.account, session: scope.generations.session),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose) throws -> SessionLease {
            try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
        }
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let requestID = RequestID(UUID())
        let identity = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: requestID)
        let context = try FrozenContext(operationID: identity.operationID, scope: scope.scope,
            configurationRevision: .init(rawValue: 0), generations: scope.generations,
            deadline: .init(instant: wallTime.addingTimeInterval(60)), interactionPolicy: .foreground,
            planDigests: .init(profile: .init(digest: digest)))
        let operation = try OperationPlan(kind: .install, context: context, requestID: requestID,
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let app = try PortalAppIDDescriptor(recordID: .init(UUID()),
            key: .init(accountTeam: team, kind: .appID, resourceID: "PRIVATE-APP"),
            bundleIdentifier: .init(rawValue: "org.example.private.app.TEAM9"), displayName: .init(rawValue: "Private"),
            capabilities: [], appGroupKeys: [], version: .unversioned)
        return try Self(scope: scope, provisioning: lease(.provisioning), read: lease(.portalRead),
            write: lease(.portalMutation), operation: operation, identity: identity, clock: clock,
            peer: GroupPortal(scope: scope, app: app), digest: digest, app: app,
            wanted: .init(rawValue: "group.org.example.private.app.TEAM9"))
    }

    var workflow: AppGroupProvisioning { workflow(at: now) }

    func workflow(at date: Date, portal: (any PortalPort)? = nil) -> AppGroupProvisioning {
        AppGroupProvisioning(portal: portal ?? peer, clock: clock, wallTime: { date }, readInventory: { _, _, _ in
            try await peer.observe()
        }, requireCurrent: { _, _, _ in try await peer.requireCurrent() })
    }

    func target(_ groups: [String], child: Bool = false) throws -> BundleTarget {
        let main = try BundleRelativePath(rawValue: "Payload/Private.app")
        let path = child ? try BundleRelativePath(rawValue: main.rawValue + "/PlugIns/Share.appex") : main
        let suffix = child ? ".share" : ""
        let original = "org.example.private.app" + suffix
        let effective = "org.example.private.app.TEAM9" + suffix
        return try BundleTarget(path: path, kind: child ? .appExtension : .application, parentPath: child ? main : nil,
            originalBundleID: .init(original), effectiveBundleID: .init(effective),
            entitlements: .init(entries: [.init(key: "com.apple.security.application-groups", value: .strings(groups))]))
    }

    func freeze(_ target: BundleTarget, program: AppleDeveloperProgram = .free, autoFix: Bool = true,
                choices: [PortalGroupIdentifier: AppGroupProvisioning.CasingChoice] = [:],
                foreignMembership: Bool = false, omitMain: Bool = false) async throws -> AppGroupProvisioning.TargetSelection {
        let context = operation.context
        let globalScope = try SettingScope(installationID: scope.installationID)
        let setting = try ConfigurationSetting(identity: .init(id: SettingID(M07Settings.set050), scope: globalScope),
            value: .init(boolean: autoFix), businessOwner: .provisioning)
        let config = try ConfigSnapshot(id: .init(scope: globalScope.identity, schemaVersion: 1, revision: context.configurationRevision),
            scope: globalScope, settings: [setting])
        let global = try await M07Settings.loadGlobalConfiguration(from: GroupConfiguration(value: config),
            expectedScope: globalScope, expectedRevision: context.configurationRevision)
        let source = SourceID(UUID())
        let appScope = try SettingScope(identity: Scope(installationID: scope.installationID, accountID: team.accountID,
            teamID: team.appleTeamID, appID: .catalog(.init(sourceID: source, originalBundleID: target.originalBundleID)),
            sourceID: source))
        let configuration = try M07FrozenProvisioningConfiguration(global: global,
            application: .init(scope: appScope, revision: .init(rawValue: 1)),
            session: .init(context: context), context: context, expectedApplicationScope: appScope)
        let membership = try TeamMembershipSnapshot(reference: .init(membershipID: .init(UUID()), accountTeam: team,
            revision: .init(rawValue: 1)), displayName: "Private membership", kind: .individual, program: program, fetchedAt: now)
        let expected = foreignMembership
            ? TeamMembershipReference(membershipID: membership.reference.membershipID, accountTeam: team, revision: .init(rawValue: 2))
            : membership.reference
        return try AppGroupProvisioning.freezeTarget(target, configuration: configuration,
            membership: membership, expectedMembership: expected,
            mainTarget: target.kind == .appExtension && !omitMain ? self.target([]) : nil, choices: choices)
    }

    func authorized(child: Bool = false) async throws -> BundleTarget {
        guard case .frozen(let result) = try await freeze(target(["group.org.example.private.app"], child: child)) else {
            throw CocoaError(.coderInvalidValue)
        }
        return result
    }

    func request(_ proposed: BundleTarget, override: Bool = false) throws
    -> AppGroupProvisioning.Request {
        let target = proposed
        let main = target.kind == .application ? target : try self.target([])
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
        return .init(provisioning: provisioning, operation: operation, target: target.path)
    }

    func group(_ identifier: String, foreign: Bool = false) throws -> PortalAppGroupDescriptor {
        let owner = foreign ? AccountTeamKey(accountID: team.accountID, appleTeamID: .init("FOREIGN")) : team
        return try .init(key: .init(accountTeam: owner, kind: .appGroup, resourceID: "SERVER-" + identifier),
            identifier: .init(rawValue: identifier), displayName: .init(rawValue: "Private"), version: .unversioned)
    }

    func prepare(_ request: AppGroupProvisioning.Request) async throws -> AppGroupProvisioning.Preparation {
        try await workflow.prepare(request, group: wanted, session: provisioning, readSession: read, appID: app.key)
    }

    func change(_ request: AppGroupProvisioning.Request) async throws -> AppGroupProvisioning.Change {
        guard case .changeNeeded(let change) = try await prepare(request) else { throw CocoaError(.coderInvalidValue) }
        return change
    }

    func command(_ change: AppGroupProvisioning.Change, substitute: PortalMutation? = nil,
                 prior: ByStoreDomain.SHA256Digest? = nil) throws -> (PortalCommand, EffectIntent) {
        let mutation = substitute ?? change.mutation
        let keys: [PortalResourceKey]
        switch mutation {
        case .createAppGroup(let key, _, _): keys = [key]
        case .associateAppGroup(let app, let group): keys = [app, group]
        default: throw CocoaError(.coderInvalidValue)
        }
        let command = try PortalCommand(scope: scope, operation: identity, effectID: .init(UUID()), mutation: mutation,
            preconditions: keys.map { .init(key: $0, expectedRevision: nil) }, expectedPriorStateDigest: prior ?? digest,
            desiredStateDigest: digest, observedPolicy: change.policy)
        let intent = EffectIntent(operationID: identity.operationID, effectID: command.effectID, attemptID: identity.attemptID,
            planVersion: operation.version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
            subjectIDs: [.team(team)] + keys.map(\.evidenceSubject), desiredDigest: digest, priorDigest: prior ?? digest,
            deadline: operation.deadline, requiresObservation: true)
        return (command, intent)
    }

    func apply(_ change: AppGroupProvisioning.Change, substitute: PortalMutation? = nil) async throws -> AppGroupProvisioning.Result {
        let (command, intent) = try command(change, substitute: substitute)
        return try await workflow.apply(change, command: command, effect: intent, session: write, readSession: read)
    }
}

private struct GroupConfiguration: ConfigurationPort {
    let value: ConfigSnapshot
    func snapshot(_ scope: SettingScope) async throws -> ConfigSnapshot { value }
    func preview(_ candidate: ConfigDraft, expectedRevision: UInt64) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
    func commit(_ plan: ChangePlan) async throws -> ConfigSnapshot { throw CocoaError(.featureUnsupported) }
    func importCandidate(_ file: ArtifactRef, scope: SettingScope) async throws -> ChangePlan { throw CocoaError(.featureUnsupported) }
}

private actor GroupPortal: PortalPort, PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence {
    enum Mode { case normal, storageDenied, partial, unknown, noReadback, stale, cancelled }
    let scope: AccountTeamScope
    private var app: PortalAppIDDescriptor
    private var groups: [PortalAppGroupDescriptor] = []
    private var membership: Set<PortalResourceKey>? = []
    private var mode: Mode = .normal
    private var stale = false
    private(set) var reads = 0
    private(set) var mutations: [PortalMutation] = []
    private var journal: [EffectID: PortalReceipt] = [:]

    init(scope: AccountTeamScope, app: PortalAppIDDescriptor) {
        self.scope = scope
        self.app = app
    }

    var inventory: AppGroupProvisioning.Inventory {
        .init(scope: scope, application: app, groups: groups, membership: membership)
    }

    func set(app: PortalAppIDDescriptor) { self.app = app }
    func set(mode: Mode) { self.mode = mode; stale = false }
    func set(groups: [PortalAppGroupDescriptor], membership: Set<PortalResourceKey>?) {
        self.groups = groups
        self.membership = membership
    }

    func observe() throws -> AppGroupProvisioning.Inventory {
        reads += 1
        if mode == .stale { stale = true }
        if mode == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        return inventory
    }

    func requireCurrent() throws {
        if stale { throw failure(.staleGeneration) }
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw failure(.unavailable) }
    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot { throw failure(.unavailable) }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation { throw failure(.unavailable) }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        if let prior = journal[effect.effectID] { return prior }
        if mode == .storageDenied { throw failure(.persistenceFailure) }
        mutations.append(command.mutation)
        let certainty: EffectCertainty = mode == .partial ? .partial : mode == .unknown ? .unknown : .confirmed
        let present = PortalResourceState.present(version: .unversioned, stateDigest: command.desiredStateDigest)
        var results: [PortalResourceResult] = []
        if certainty != .unknown {
            switch command.mutation {
            case .createAppGroup(let key, let identifier, let name):
                let created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .appGroup, resourceID: "CREATED-" + key.resourceID.rawValue)
                if mode == .normal {
                    groups.append(try .init(key: created, identifier: identifier, displayName: name, version: .unversioned))
                }
                results = [.init(key: key, state: present, createdResource: created)]
            case .associateAppGroup(let app, let key):
                if mode == .normal { membership?.insert(key) }
                results = [.init(key: app, state: present), .init(key: key, state: present)]
            default:
                throw failure(.invalidInput)
            }
        }
        let evidence = RedactedEvidence(level: certainty == .confirmed ? .independentlyObserved : .claim,
            expectedDigest: command.desiredStateDigest, actualDigest: certainty == .confirmed ? command.desiredStateDigest : nil)
        let effectReceipt = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, subjectIDs: effect.subjectIDs, recordedAt: GroupProvisioningFixture.wallTime,
            certainty: certainty, evidence: evidence)
        let result = try PortalReceipt(command: command, effect: effect, effectReceipt: effectReceipt, resourceResults: results)
        journal[effect.effectID] = result
        return result
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        throw failure(.unavailable)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw failure(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        guard case .associateAppGroup(let appKey, let groupKey) = command.mutation,
              appKey == app.key, groups.contains(where: { $0.key == groupKey }) else { throw failure(.invalidInput) }
        let snapshot = try PortalRevisionSnapshot(scope: command.scope,
            resources: command.resourceKeys.map { .init(key: $0, state: .present(.unversioned)) },
            observedAt: GroupProvisioningFixture.wallTime)
        var resources = Dictionary(uniqueKeysWithValues: groups.map { ($0.key, PortalResource.appGroup($0)) })
        resources[app.key] = .appID(app)
        return PortalMutationObservation(authority: authority, route: .replaceAppGroups, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: resources, appGroupMembership: membership),
            quota: nil, dependentKeys: [], naturalKeyAbsent: nil, requestID: .init(UUID()),
            started: MonotonicInstant(uptimeNanoseconds: 10), completed: MonotonicInstant(uptimeNanoseconds: 10))
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        PortalMutationSubmission(requestID: request.id) {
            PortalMutationResponse {
                PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        guard case .associateAppGroup(let app, let group) = command.mutation,
              let expected = submission.appGroupMembership, expected == membership?.union([group]) else {
            throw failure(.integrityFailure)
        }
        let body = try PropertyListSerialization.propertyList(from: submission.wire.body, format: nil)
        let fields = try XCTUnwrap(body as? [String: Any])
        XCTAssertEqual(fields["appIdId"] as? String, app.resourceID.rawValue)
        XCTAssertEqual(fields["applicationGroups"] as? [String], expected.map(\.resourceID.rawValue).sorted())
        membership = expected
        mutations.append(command.mutation)
        let results = command.resourceKeys.map {
            PortalResourceResult(key: $0, state: .present(version: .unversioned, stateDigest: command.desiredStateDigest))
        }
        return PortalMutationReadback(resources: results, membership: membership)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session.scope == scope, session.purpose == .portalMutation else { throw failure(.staleGeneration) }
        return try await body()
    }

    private func failure(_ code: FailureCode) -> Failure {
        Failure(classification: .init(domain: .authorization, code: code, phase: .validating,
            retry: .never, effectCertainty: .unavailable, recoveryAction: .none), scope: scope.scope)
    }
}
