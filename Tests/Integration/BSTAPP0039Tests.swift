import Foundation
import XCTest
@_spi(PortalTransport) import ByStoreDomain
@_spi(PortalComposition) @_spi(PrivateStore) @testable import ByStoreInfrastructure
@testable import ByStore

@MainActor
final class BSTAPP0039Tests: XCTestCase {
    func testComposedReadsUseTheSuppliedLeaseAcrossAllResourcePanels() async throws {
        try await withPortal { f in
            let teams = try await f.portal.teams(f.read)
            XCTAssertEqual(teams.map(\.accountTeam), [f.source.team])
            let access = try await f.portal.readAccess(session: f.read)
            let context = try f.presentation()
            let scene = IdentityDecisionScene(sceneID: .init(), registration: .init(generation: 1), activitySequence: 1)
            let screen = PortalResourcesPresentationModel(access: access, scene: { scene })
            await screen.appear(context)?.value
            XCTAssertEqual(screen.inventory?.resources.first?.kind, .device)
            let kinds: [PortalResourceKind] = [.appID, .appGroup, .profile, .certificate]
            for kind in kinds {
                await screen.show(kind)?.value
                XCTAssertEqual(screen.phase, .current)
                XCTAssertEqual(screen.inventory?.resources.map(\.kind), [kind])
            }
            let certificate = try XCTUnwrap(screen.inventory?.resources.first)
            screen.selectionAction(certificate)()
            screen.previewAction(.remove)()
            XCTAssertNil(screen.preview)

            let calls = f.peer.readLeases
            XCTAssertEqual(calls, Array(repeating: f.read.leaseID, count: 6))
            let forged = try SessionLease(leaseID: UUID(), reference: f.read.reference, scope: f.read.scope,
                purpose: .portalRead, credentialReference: f.read.credentialReference, deadline: f.read.deadline,
                issuedAt: f.source.now)
            await expect(.staleGeneration) { _ = try await f.portal.teams(forged) }
            await expect(.staleGeneration) { _ = try await f.portal.teams(f.mutation) }
            f.peer.retireReadLease()
            await screen.refresh()?.value
            XCTAssertEqual(screen.phase, .failed(.stale))
            XCTAssertEqual(screen.inventory?.resources, [certificate])
            XCTAssertEqual(f.peer.readLeases, calls)
        }
    }

    func testFourObservedPoliciesUseTheComposedWriterAndConfirmOnlyIndependentReadback() async throws {
        for policy in PortalPolicyFixture.allCases {
            try await withPortal { f in
                let (command, effect) = try f.command(policy)
                let receipt = try await f.portal.mutate(command, session: f.mutation, effect: effect)
                XCTAssertEqual(receipt.certainty, .confirmed, String(describing: policy))
                XCTAssertEqual(receipt.operation, command.operation)
                XCTAssertEqual(receipt.effectID, effect.effectID)
                XCTAssertEqual(Set(receipt.resourceResults.map(\.key)), Set(command.resourceKeys))
                XCTAssertEqual(f.peer.sends, 1)
                XCTAssertEqual(f.peer.readbacks, 1)
                XCTAssertEqual(f.peer.disclosures.map(\.route), [policy.route])
                XCTAssertEqual(f.peer.disclosures.map(\.requiresDestructiveConsent), [policy.route.requiresDestructiveConsent])
            }
        }
    }

    func testChangedObservationDeniedConsentAndUnsupportedConditionalRouteDoNotDispatch() async throws {
        for scenario in [PortalPeer.Mode.changed, .denied, .partialRelationship] {
            try await withPortal(mode: scenario) { f in
                let (command, effect) = try f.command(scenario == .partialRelationship ? .relationship : .edit)
                let code: FailureCode = scenario == .changed ? .staleGeneration
                    : scenario == .denied ? .userRejected : .unavailable
                await expect(code) { _ = try await f.portal.mutate(command, session: f.mutation, effect: effect) }
                XCTAssertEqual(f.peer.sends, 0)
                let retained = try await f.store.readPortalMutation(effect, schema: f.schema)
                XCTAssertNil(retained)
            }
        }
        try await withPortal { f in
            let (conditional, effect) = try f.command(.edit, requiresServerCondition: true)
            await expect(.unavailable) { _ = try await f.portal.mutate(conditional, session: f.mutation, effect: effect) }
            XCTAssertEqual(f.peer.sends, 0)
            XCTAssertTrue(f.peer.disclosures.isEmpty)
        }
    }

    func testWriteAuthorityCannotBeSubstitutedAndReadAvailabilityDoesNotGrantMutation() async throws {
        try await withPortal(writable: false) { f in
            let teams = try await f.portal.teams(f.read)
            XCTAssertFalse(teams.isEmpty)
            let (command, effect) = try f.command(.create)
            await expect(.staleGeneration) { _ = try await f.portal.mutate(command, session: f.read, effect: effect) }
            await expect(.unavailable) { _ = try await f.portal.mutate(command, session: f.mutation, effect: effect) }
            XCTAssertEqual(f.peer.sends, 0)
            XCTAssertTrue(f.peer.disclosures.isEmpty)
        }
    }

    func testLostOutcomeRetainsItsDispatchAfterReopenAndReadOnlyReconciliation() async throws {
        try await withPortal(mode: .lost) { f in
            let (command, effect) = try f.command(.create)
            let original = try await f.portal.mutate(command, session: f.mutation, effect: effect)
            XCTAssertEqual(original.certainty, .unknown)
            XCTAssertTrue(original.requiresReconciliation)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected M17 to reopen") }
            let reopened = try f.compose()
            let replay = try await reopened.mutate(command, session: f.mutation, effect: effect)
            XCTAssertEqual(replay, original)
            let observed = try await reopened.reconcile(effect, session: f.read)
            XCTAssertEqual(observed.certainty, .unknown)
            XCTAssertEqual(observed.resources.map(\.key), command.resourceKeys)
            XCTAssertEqual(f.peer.sends, 1)
            XCTAssertEqual(f.peer.disclosures.count, 1)
        }
    }

    func testPersonalTeamRevocationUsesTheM06OwnerBehindTheComposedPortal() async throws {
        try await BSTIDN0008Tests.verifyPersonalTeamRevocationThroughComposition {
            store, schema, request, transport, revocations, clock in
            let owner = request.owner
            let binding = PrivateStore.ApplicationBinding(store: store, schema: schema, installationID: owner.installationID)
            let config = ConfigSnapshotID(scope: request.configurationScope.identity, schemaVersion: SettingSchema.v1Version,
                                          revision: request.configurationRevision)
            return try AppComposition.portal(owner: owner, configuration: config, binding: binding, transport: transport,
                revocations: revocations, clock: clock, validateSession: { _ in
                    throw portalCompositionFailure(.unavailable)
                })
        }
    }

    private func withPortal(mode: PortalPeer.Mode = .success, writable: Bool = true,
                            _ run: (ComposedPortalFixture) async throws -> Void) async throws {
        let fixture = try ComposedPortalFixture(mode: mode, writable: writable)
        do {
            guard case .ready = try await fixture.store.open(fixture.schema) else {
                throw portalCompositionFailure(.unavailable)
            }
            try await run(fixture)
            try await fixture.store.close()
            try FileManager.default.removeItem(at: fixture.root)
        } catch {
            try? await fixture.store.close()
            try? FileManager.default.removeItem(at: fixture.root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected Portal refusal", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("FIXTURE-TEAM"), file: file, line: line)
        } catch {
            XCTFail("Expected typed Portal refusal", file: file, line: line)
        }
    }
}

private enum PortalPolicyFixture: CaseIterable {
    case create, edit, relationship, profile

    var policy: PortalObservedPolicy {
        switch self {
        case .create: .create
        case .edit: .edit
        case .relationship: .relationship
        case .profile: .profileGeneration
        }
    }

    var route: SideSignPortalMutationRoute {
        switch self {
        case .create: .addDevice
        case .edit: .disableDevice
        case .relationship: .replaceAppGroups
        case .profile: .generateTeamProfile
        }
    }

    func operation(_ source: MutationFixture) throws -> (PortalMutation, [PortalResourceKey]) {
        switch self {
        case .create:
            let id = try PortalDeviceIdentifier(rawValue: "app-fixture-new-device")
            let key = try source.key(.device, id.rawValue)
            return (.registerDevice(key: key, identifier: id, name: source.device.displayName), [key])
        case .edit:
            return (.disableDevice(key: source.device.key), [source.device.key])
        case .relationship:
            return (.associateAppGroup(appID: source.app.key, appGroup: source.otherGroup.key),
                    [source.app.key, source.otherGroup.key])
        case .profile:
            let key = try source.key(.profile, "app-fixture-new-profile")
            let specification = try PortalProfileSpecification(appIDKey: source.app.key,
                certificateKeys: [source.certificate.key], deviceKeys: [source.device.key], appGroupKeys: [source.group.key],
                bundleIdentifier: source.app.bundleIdentifier, name: source.app.displayName,
                approvedEntitlements: ProvisioningEntitlements(entries: []))
            return (.createProfile(key: key, specification: specification), [key])
        }
    }
}

private struct PortalRouteClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 1) }
}

private struct ComposedPortalFixture {
    let source: MutationFixture
    let read: SessionLease
    let mutation: SessionLease
    let store: PrivateStore
    let schema: StoreSchema
    let root: URL
    let configuration: ConfigSnapshotID
    let portal: PortalComposition
    let peer: PortalPeer
    private let adapter: SideSignPortalAdapter
    private let writeAuthority: PortalReadAuthority
    private let clock = PortalRouteClock()

    init(mode: PortalPeer.Mode, writable: Bool) throws {
        let source = try MutationFixture()
        self.source = source
        let writeAuthority = try source.authority()
        self.writeAuthority = writeAuthority
        mutation = writeAuthority.lease
        let read = try SessionLease(leaseID: UUID(), reference: mutation.reference, scope: mutation.scope,
            purpose: .portalRead, credentialReference: mutation.credentialReference, deadline: mutation.deadline,
            issuedAt: source.now)
        self.read = read
        let install = source.owner.installationID
        root = FileManager.default.temporaryDirectory.appendingPathComponent("app-portal-\(UUID().uuidString)")
        let schema = try StoreSchema(id: .init(rawValue: UUID()), version: 27, minimumReadableVersion: 26)
        self.schema = schema
        let clock = PortalRouteClock()
        let store = PrivateStore(rootURL: root, installationID: install, clock: clock)
        self.store = store
        let configScope = try SettingScope(installationID: install)
        configuration = ConfigSnapshotID(scope: configScope.identity, schemaVersion: SettingSchema.v1Version,
                                         revision: .init(rawValue: 0))
        let peer = try PortalPeer(source: source, read: read, mutation: mutation, mode: mode)
        self.peer = peer
        let admission = writable ? ScopedPortalMutationAdmission(store: store, schema: schema, configurationScope: configScope,
            exchange: peer, fence: peer, clock: clock, wallTime: { PortalPeer.observedAt }) : nil
        let readAuthority = PortalReadAuthority(lease: read, configuration: .init(rawValue: 0), program: .paid)
        let adapter = SideSignPortalAdapter(transport: peer, readAuthority: { session in
            try peer.validate(session)
            return session == read ? readAuthority : writeAuthority
        }, clock: clock, wallTime: { PortalPeer.observedAt }, recordID: { _ in .init(rawValue: UUID()) },
           mutationAdmission: admission)
        self.adapter = adapter
        portal = try Self.compose(source.owner, config: configuration, store: store, schema: schema,
                                  adapter: adapter, peer: peer, clock: clock)
    }

    func compose() throws -> PortalComposition {
        try Self.compose(source.owner, config: configuration, store: store, schema: schema,
                         adapter: adapter, peer: peer, clock: clock)
    }

    private static func compose(_ owner: AccountTeamScope, config: ConfigSnapshotID,
        store: PrivateStore, schema: StoreSchema, adapter: SideSignPortalAdapter, peer: PortalPeer,
        clock: PortalRouteClock) throws -> PortalComposition {
        let binding = PrivateStore.ApplicationBinding(store: store, schema: schema, installationID: owner.installationID)
        return try AppComposition.portal(owner: owner, configuration: config, binding: binding,
            transport: adapter.applicationTransport, clock: clock, validateSession: { try peer.validate($0) })
    }

    func presentation() throws -> PortalResourcesContext {
        let selected = TeamMembershipReference(membershipID: .init(rawValue: UUID()), accountTeam: source.team,
                                                revision: .init(rawValue: 1))
        let membership = try TeamMembershipSnapshot(reference: selected, displayName: "Fixture Team",
            kind: .individual, program: .paid, quotaEvidence: [], fetchedAt: PortalPeer.observedAt)
        let account = try AccountSnapshot(reference: AccountReference(accountID: source.owner.accountID,
            revision: .init(rawValue: 1), generation: XCTUnwrap(source.owner.generations.account)),
            emailLocator: AccountEmailLocator(rawValue: "fixture@example.invalid"), displayName: "Fixture Account",
            verifiedIdentity: VerifiedAppleAccountIdentity(claim: AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: "FIXTURE-REALM"), dsid: AppleDSID(rawValue: "FIXTURE-DSID"))),
            status: .verified, selectedMembership: selected, memberships: [membership])
        return try PortalResourcesContext(account: account, owner: source.owner, configuration: configuration)
    }

    func command(_ policy: PortalPolicyFixture, requiresServerCondition: Bool = false) throws -> (PortalCommand, EffectIntent) {
        let (mutation, keys) = try policy.operation(source)
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        func pair(_ prior: ByStoreDomain.SHA256Digest?) throws -> (PortalCommand, EffectIntent) {
            let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
                planVersion: .init(revision: 1, digest: source.digest), kind: .portalMutation, scope: source.owner.scope,
                generations: source.owner.generations, subjectIDs: [.team(source.team)] + keys.map(\.evidenceSubject),
                desiredDigest: source.digest, priorDigest: prior, deadline: source.deadline, requiresObservation: true)
            let token = requiresServerCondition ? try PortalResourceRevision(rawValue: "fixture-server-revision") : nil
            let command = try PortalCommand(scope: source.owner, operation: operation, effectID: effectID, mutation: mutation,
                preconditions: keys.map { PortalResourcePrecondition(key: $0, expectedRevision: token) },
                expectedPriorStateDigest: prior, desiredStateDigest: source.digest,
                observedPolicy: requiresServerCondition ? nil : policy.policy)
            return (command, effect)
        }
        let (draft, effect) = try pair(source.digest)
        guard !requiresServerCondition else { return (draft, effect) }
        let observation = try peer.observation(draft, route: policy.route, authority: writeAuthority, changed: false)
        let request = try SideSignPortalMutations.request(for: draft, effect: effect, authority: writeAuthority,
                                                         facts: observation.facts, now: source.now)
        return try pair(observation.digest(submission: request, command: draft))
    }
}

/// Controlled authenticated observations. The real M05 adapter constructs every wire request and
/// the real M17 writer makes every dispatch decision. The peer never accesses the network.
private final class PortalPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    enum Mode: Equatable { case success, changed, denied, partialRelationship, lost }

    static let observedAt = Date(timeIntervalSince1970: 100)
    private let source: MutationFixture
    private let read: SessionLease
    private let mutation: SessionLease
    private let mode: Mode
    private let leaf: Data
    private let lock = NSLock()
    private var readIsLive = true
    private var reads: [UUID] = []
    private var consents: [PortalMutationDisclosure] = []
    private var sendsCount = 0
    private var readbacksCount = 0

    var readLeases: [UUID] { lock.withLock { reads } }
    var disclosures: [PortalMutationDisclosure] { lock.withLock { consents } }
    var sends: Int { lock.withLock { sendsCount } }
    var readbacks: Int { lock.withLock { readbacksCount } }

    init(source: MutationFixture, read: SessionLease, mutation: SessionLease, mode: Mode) throws {
        self.source = source
        self.read = read
        self.mutation = mutation
        self.mode = mode
        leaf = try Data(contentsOf: XCTUnwrap(Bundle(for: BSTAPP0039Tests.self)
            .url(forResource: "synthetic-cert", withExtension: "der")))
    }

    func retireReadLease() { lock.withLock { readIsLive = false } }

    func validate(_ session: SessionLease) throws {
        guard session == mutation || (session == read && lock.withLock { readIsLive }) else {
            throw portalCompositionFailure(.staleGeneration, scope: session.scope.scope)
        }
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        try validate(session)
        guard session == read else { throw portalCompositionFailure(.userRejected) }
        lock.withLock { reads.append(session.leaseID) }
        let body: String
        switch request.url.path.split(separator: "/").last {
        case "listTeams.action":
            body = #"{"resultCode":0,"teams":[{"teamId":"FIXTURE-TEAM","name":"Fixture","teamType":3}]}"#
        case "listDevices.action":
            body = #"{"resultCode":0,"devices":[{"deviceId":"DEV-RESULT","deviceNumber":"app-fixture-new-device","name":"Fixture"}]}"#
        case "listAppIds.action":
            body = #"{"appIds":[{"appIdId":"APP-1","identifier":"org.example.one","name":"Fixture"}]}"#
        case "listApplicationGroups.action":
            body = #"{"applicationGroupList":[{"applicationGroup":"GRP-1","identifier":"group.org.example.one","name":"Fixture"}]}"#
        case "listProvisioningProfiles.action":
            body = #"{"provisioningProfiles":[{"provisioningProfileId":"PRO-1","UUID":"01000000-0000-0000-0000-000000000001","dateExpire":"2030-01-01T00:00:00Z","appId":{"identifier":"org.example.one"}}]}"#
        case "certificates":
            body = #"{"data":[{"id":"CERT-1","type":"certificates","attributes":{"certificateContent":"\#(leaf.base64EncodedString())"}}]}"#
        default:
            throw portalCompositionFailure(.unavailable)
        }
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: Data(body.utf8), complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw portalCompositionFailure(.unavailable)
    }

    func observation(_ command: PortalCommand, route: SideSignPortalMutationRoute, authority: PortalReadAuthority,
                     changed: Bool, missingMembership: Bool = false) throws -> PortalMutationObservation {
        var resources: [PortalResourceKey: PortalResource] = [source.device.key: .device(source.device),
            source.app.key: .appID(source.app), source.group.key: .appGroup(source.group),
            source.otherGroup.key: .appGroup(source.otherGroup), source.certificate.key: .certificate(source.certificate)]
        if changed {
            resources[source.device.key] = .device(try PortalDeviceDescriptor(key: source.device.key,
                identifier: source.device.identifier, displayName: .init(rawValue: "New external state"),
                status: source.device.status, version: .unversioned))
        }
        let membership: Set<PortalResourceKey>? = missingMembership ? nil : [source.group.key]
        let revisions = command.resourceKeys.map {
            PortalResourceRevisionObservation(key: $0, state: resources[$0] == nil ? .absent : .present(.unversioned))
        }
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "fixture.limit"), observedValue: 0, limit: 3,
                                           evidenceLevel: .independentlyObserved, observedAt: Self.observedAt)
        return try PortalMutationObservation(authority: authority, route: route,
            snapshot: PortalRevisionSnapshot(scope: source.owner, resources: revisions, observedAt: Self.observedAt),
            facts: SideSignPortalMutationFacts(resources: resources, appGroupMembership: membership),
            quota: route.requiresQuota ? quota : nil, dependentKeys: [], naturalKeyAbsent: true,
            requestID: .init(rawValue: UUID()), started: source.now, completed: source.now)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let policy: PortalPolicyFixture
        switch command.mutation {
        case .registerDevice: policy = .create
        case .disableDevice: policy = .edit
        case .associateAppGroup: policy = .relationship
        case .createProfile: policy = .profile
        default: throw portalCompositionFailure(.unavailable)
        }
        return try observation(command, route: policy.route, authority: authority,
                               changed: mode == .changed && !disclosures.isEmpty,
                               missingMembership: mode == .partialRelationship)
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        lock.withLock { consents.append(disclosure) }
        let prompt = disclosure.decision
        return DecisionAnswer(requestID: prompt.id, operationID: prompt.operationID, attemptID: prompt.attemptID,
                              generations: prompt.generations, choice: mode == .denied ? .reject : .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        guard session == mutation else { throw portalCompositionFailure(.userRejected) }
        return PortalMutationSubmission(requestID: request.id) {
            self.lock.withLock { self.sendsCount += 1 }
            return PortalMutationResponse {
                if self.mode == .lost { throw portalCompositionFailure(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        lock.withLock { readbacksCount += 1 }
        let rows = try command.resourceKeys.map { key in
            let created = submission.route.assignsResourceID ? try source.key(key.kind, "issued-" + key.resourceID.rawValue) : nil
            return PortalResourceResult(key: key, state: .present(version: .unversioned, stateDigest: source.digest),
                                        createdResource: created)
        }
        let profile: ProvisioningProfile?
        if case .createProfile(_, let spec) = command.mutation {
            let id = ProfileID(digest: source.digest)
            profile = try ProvisioningProfile(profileID: id, profileUUID: UUID(), accountTeam: source.team,
                bundlePattern: .exact(spec.bundleIdentifier.value), createdAt: Date(timeIntervalSince1970: 50),
                expiresAt: Date(timeIntervalSince1970: 200), certificateIDs: [XCTUnwrap(source.certificate.certificateID)],
                deviceIdentifiers: [source.device.identifier],
                appGroups: [ProvisioningGroupAuthorization(accountTeam: source.team, identifier: source.group.identifier)],
                capabilities: [], entitlements: XCTUnwrap(spec.approvedEntitlements), signatureTrust: .cryptographicallyVerified,
                trustEvidence: ProfileTrustEvidence(profileID: id, evidenceLevel: .cryptographicallyVerified, verifiedAt: Self.observedAt))
        } else {
            profile = nil
        }
        return PortalMutationReadback(resources: rows, membership: submission.appGroupMembership, verifiedProfile: profile)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == mutation else { throw portalCompositionFailure(.staleGeneration) }
        return try await body()
    }
}
