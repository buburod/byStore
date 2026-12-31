import CryptoKit
import Foundation
import XCTest
@_spi(PortalTransport) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0010Tests: XCTestCase {
    func testRegistrationAndDisableHaveDistinctExactBoundRequests() throws {
        let f = try MutationFixture()
        let proposed = try PortalDeviceIdentifier(rawValue: "fixture-new-device")
        let name = try PortalDisplayName(rawValue: "Fixture Device")
        let registration = try f.request(.registerDevice(key: f.key(.device, proposed.rawValue), identifier: proposed, name: name),
                                         policy: .create)
        let disable = try f.request(.disableDevice(key: f.device.key), policy: .edit)
        XCTAssertEqual(registration.route, .addDevice)
        XCTAssertEqual(disable.route, .disableDevice)
        let createFields = try f.fields(registration)
        let disableFields = try f.fields(disable)
        XCTAssertEqual(createFields["deviceNumber"] as? String, proposed.rawValue)
        XCTAssertEqual(createFields["DTDK_Platform"] as? String, "ios")
        XCTAssertNil(createFields["deviceId"])
        XCTAssertEqual(disableFields["deviceId"] as? String, f.device.key.resourceID.rawValue)
        XCTAssertEqual(disableFields["deviceNumber"] as? String, f.device.identifier.rawValue)
        XCTAssertEqual(disableFields["status"] as? String, "d")
        XCTAssertTrue(disable.route.requiresDestructiveConsent)
        XCTAssertTrue(registration.route.requiresQuota)
    }

    func testAssociationReplacementRequiresCompleteMembershipAndPreservesUnrelatedGroups() throws {
        let f = try MutationFixture()
        let add = PortalMutation.associateAppGroup(appID: f.app.key, appGroup: f.otherGroup.key)
        XCTAssertThrowsError(try f.request(add, policy: .relationship)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        let plan = try f.request(add, policy: .relationship, membership: [f.group.key])
        XCTAssertEqual(plan.route, .replaceAppGroups)
        XCTAssertEqual(plan.appGroupMembership, [f.group.key, f.otherGroup.key])
        XCTAssertEqual(try f.fields(plan)["applicationGroups"] as? [String],
                       [f.group.key.resourceID.rawValue, f.otherGroup.key.resourceID.rawValue].sorted())
        let remove = PortalMutation.dissociateAppGroup(appID: f.app.key, appGroup: f.group.key)
        XCTAssertEqual(try f.request(remove, policy: .relationship, membership: [f.group.key, f.otherGroup.key])
            .appGroupMembership, [f.otherGroup.key])
        XCTAssertThrowsError(try f.request(remove, policy: .relationship, membership: [f.otherGroup.key])) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testCapabilityFieldsCannotReplaceProtocolBindings() throws {
        let f = try MutationFixture()
        for field in ["teamId", "requestId", "appIdId", "applicationGroups"] {
            let capability = PortalCapabilitySetting(identifier: try PortalCapabilityIdentifier(rawValue: field), enabled: true)
            XCTAssertThrowsError(try f.request(.updateAppID(key: f.app.key, name: nil, capabilities: [capability]), policy: .edit)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
        let capability = PortalCapabilitySetting(identifier: try PortalCapabilityIdentifier(rawValue: "fixtureFeature"), enabled: false)
        let request = try f.request(.updateAppID(key: f.app.key, name: nil, capabilities: [capability]), policy: .edit)
        XCTAssertEqual(try f.fields(request)["fixtureFeature"] as? Bool, false)
    }

    func testUnsupportedRenameAndUnqualifiedConditionalCommandHaveNoWireRequest() throws {
        let f = try MutationFixture()
        let name = try PortalDisplayName(rawValue: "different fixture name")
        XCTAssertThrowsError(try f.request(.updateAppID(key: f.app.key, name: name, capabilities: nil), policy: .edit)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        XCTAssertThrowsError(try f.request(.registerDevice(key: f.device.key, identifier: PortalDeviceIdentifier(rawValue: "fixture-new-device"), name: name),
                                           policy: nil)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
    }

    func testProfileGenerationIsConsequentialAndBindsExactApplicationAndGroups() throws {
        let f = try MutationFixture()
        let key = try f.key(.profile, "fixture-profile")
        let spec = try PortalProfileSpecification(appIDKey: f.app.key,
            certificateKeys: [f.certificate.key], deviceKeys: [f.device.key], appGroupKeys: [f.group.key],
            bundleIdentifier: f.app.bundleIdentifier, name: PortalDisplayName(rawValue: "Fixture Profile"),
            approvedEntitlements: ProvisioningEntitlements(entries: []))
        let mutation = PortalMutation.createProfile(key: key, specification: spec)
        XCTAssertThrowsError(try f.request(mutation, policy: .profileGeneration, membership: [])) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let generation = try f.request(mutation, policy: .profileGeneration, membership: [f.group.key])
        let manual = try f.request(mutation, policy: .create, membership: [f.group.key])
        XCTAssertEqual(generation.route, .generateTeamProfile)
        XCTAssertTrue(generation.route.requiresDestructiveConsent)
        XCTAssertEqual(try f.fields(generation)["appIdId"] as? String, f.app.key.resourceID.rawValue)
        XCTAssertNil(try f.fields(generation)["provisioningProfileName"])
        XCTAssertEqual(manual.route, .createProfile)
        XCTAssertEqual(try f.fields(manual)["provisioningProfileName"] as? String, "Fixture Profile")
        XCTAssertEqual(try f.fields(manual)["certificateIds"] as? [String], [f.certificate.key.resourceID.rawValue])
    }

    func testWrongPurposeAndUnknownProgramRefuseConstruction() throws {
        let f = try MutationFixture()
        let command = PortalMutation.disableDevice(key: f.device.key)
        XCTAssertThrowsError(try f.request(command, policy: .edit, purpose: .portalRead))
        XCTAssertThrowsError(try f.request(command, policy: .edit, program: .unknown)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
    }
}

struct MutationFixture: Sendable {
    let owner: AccountTeamScope
    let team: AccountTeamKey
    let device: PortalDeviceDescriptor
    let app: PortalAppIDDescriptor
    let group: PortalAppGroupDescriptor
    let otherGroup: PortalAppGroupDescriptor
    let certificate: PortalCertificateDescriptor
    let profile: PortalProfileDescriptor
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20))
    let now = MonotonicInstant(uptimeNanoseconds: 1)
    let digest: ByStoreDomain.SHA256Digest

    init() throws {
        let account = AccountID(rawValue: UUID())
        let teamID = AppleTeamID(rawValue: "FIXTURE-TEAM")
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        self.team = team
        owner = try AccountTeamScope(installationID: InstallationID(rawValue: UUID()),
            accountID: account, accountGeneration: AccountGeneration(rawValue: 1),
            sessionGeneration: SessionGeneration(rawValue: 2), teamID: teamID, teamGeneration: TeamGeneration(rawValue: 3))
        func key(_ kind: AccountTeamResourceKind, _ id: String) throws -> PortalResourceKey {
            try PortalResourceKey(accountTeam: team, kind: kind, resourceID: id)
        }
        let label = try PortalDisplayName(rawValue: "Fixture")
        device = try PortalDeviceDescriptor(key: key(.device, "fixture-device-row"),
            identifier: PortalDeviceIdentifier(rawValue: "fixture-device-id"), displayName: label,
            status: .enabled, version: .unversioned)
        app = try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: UUID()), key: key(.appID, "fixture-app-id"),
            bundleIdentifier: PortalBundleIdentifier(rawValue: "example.fixture.app"), displayName: label,
            capabilities: [], appGroupKeys: [], version: .unversioned)
        group = try PortalAppGroupDescriptor(key: key(.appGroup, "fixture-group-first"),
            identifier: PortalGroupIdentifier(rawValue: "group.example.fixture.one"), displayName: label, version: .unversioned)
        otherGroup = try PortalAppGroupDescriptor(key: key(.appGroup, "fixture-group-second"),
            identifier: PortalGroupIdentifier(rawValue: "group.example.fixture.two"), displayName: label, version: .unversioned)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        self.digest = digest
        certificate = try PortalCertificateDescriptor(key: key(.certificate, "fixture-cert-row"),
            certificateID: CertificateID(digest: digest), publicKeyFingerprint: PublicKeyFingerprint(digest: digest),
            status: .active, version: .unversioned, expiresAt: nil)
        profile = try PortalProfileDescriptor(key: key(.profile, "fixture-profile-row"), profileID: nil,
            profileUUID: UUID(), bundleIdentifier: app.bundleIdentifier, certificateIDs: [],
            certificateKeys: [certificate.key], deviceKeys: [device.key], appGroupKeys: [group.key],
            version: .unversioned, expiresAt: nil)
    }

    func key(_ kind: AccountTeamResourceKind, _ id: String) throws -> PortalResourceKey {
        try PortalResourceKey(accountTeam: team, kind: kind, resourceID: id)
    }

    func request(_ mutation: PortalMutation, policy: PortalObservedPolicy?,
                 membership: Set<PortalResourceKey>? = nil, purpose: ApplePurpose = .portalMutation,
                 program: AppleDeveloperProgram = .paid,
                 expectedQuota: Bool? = nil) throws -> SideSignPortalMutationRequest {
        let keys: [PortalResourceKey]
        switch mutation {
        case .registerDevice(let key, _, _), .updateDevice(let key, _, _), .disableDevice(let key), .removeDevice(let key),
             .registerAppID(let key, _, _, _), .updateAppID(let key, _, _), .removeAppID(let key),
             .createAppGroup(let key, _, _), .updateAppGroup(let key, _, _), .removeAppGroup(let key),
             .submitCertificateCSR(let key, _), .revokeCertificate(let key),
             .createProfile(let key, _), .updateProfile(let key, _), .removeProfile(let key):
            keys = [key]
        case .associateAppGroup(let app, let group), .dissociateAppGroup(let app, let group): keys = [app, group]
        }
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        let prior = policy.map { _ in digest }
        let command = try PortalCommand(scope: owner, operation: operation, effectID: effectID,
            mutation: mutation, preconditions: keys.map { PortalResourcePrecondition(key: $0, expectedRevision: nil) },
            expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: policy)
        let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: digest), kind: .portalMutation, scope: owner.scope, generations: owner.generations,
            subjectIDs: [.team(team)] + keys.map(\.evidenceSubject), desiredDigest: digest, priorDigest: prior,
            deadline: deadline, requiresObservation: true)
        let authority = try authority(purpose: purpose, program: program)
        let state = SideSignPortalMutationFacts(resources: [
            device.key: .device(device), app.key: .appID(app), group.key: .appGroup(group),
            otherGroup.key: .appGroup(otherGroup), certificate.key: .certificate(certificate), profile.key: .profile(profile)
        ], appGroupMembership: membership,
            permittedCapabilities: [try PortalCapabilityIdentifier(rawValue: "fixtureFeature")])
        let request = try SideSignPortalMutations.request(for: command, effect: effect,
            authority: authority, facts: state, now: now)
        if let expectedQuota {
            try checkAdmission(request, command: command, authority: authority, facts: state, quotaRequired: expectedQuota)
        }
        return request
    }

    private func checkAdmission(_ request: SideSignPortalMutationRequest, command: PortalCommand,
                                authority: PortalReadAuthority, facts: SideSignPortalMutationFacts,
                                quotaRequired: Bool) throws {
        let date = Date(timeIntervalSince1970: 100)
        let observations = command.resourceKeys.map {
            PortalResourceRevisionObservation(key: $0, state: facts.resources[$0] == nil ? .absent : .present(.unversioned))
        }
        let snapshot = try PortalRevisionSnapshot(scope: owner, resources: observations, observedAt: date)
        func prior(used: UInt64?, absent: Bool = true) throws -> ByStoreDomain.SHA256Digest {
            let quota = try used.map {
                try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "fixture.limit"), observedValue: $0, limit: 1,
                                      evidenceLevel: .independentlyObserved, observedAt: date)
            }
            return try PortalMutationObservation(authority: authority, route: request.route, snapshot: snapshot, facts: facts,
                quota: quota, dependentKeys: [], naturalKeyAbsent: absent, requestID: RequestID(rawValue: UUID()),
                started: now, completed: now).digest(submission: request, command: command)
        }
        XCTAssertEqual(request.route.requiresQuota, quotaRequired)
        if quotaRequired {
            XCTAssertNoThrow(try prior(used: 0))
            for used: UInt64? in [nil, 1] {
                XCTAssertThrowsError(try prior(used: used)) { XCTAssertEqual(($0 as? Failure)?.code, .unavailable) }
            }
        } else {
            XCTAssertNoThrow(try prior(used: nil))
        }
        if observations.contains(where: { $0.state == .absent }) {
            XCTAssertThrowsError(try prior(used: 0, absent: false)) { XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration) }
        }
        let wire = request.wire
        func acknowledge(_ id: RequestID) throws {
            let reply = PortalWireReply(requestID: id, url: wire.url, status: 200,
                                        body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            try SideSignPortalAdapter.validateMutationAcknowledgement(reply, request: wire)
        }
        XCTAssertNoThrow(try acknowledge(wire.id))
        XCTAssertThrowsError(try acknowledge(RequestID(rawValue: UUID()))) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }
    }

    func authority(purpose: ApplePurpose = .portalMutation, program: AppleDeveloperProgram = .paid) throws
    -> PortalReadAuthority {
        let reference = SessionReference(sessionID: SessionID(rawValue: UUID()), accountID: owner.accountID,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                revision: ProviderConfigurationRevision(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: owner.scope.installationID, accountID: owner.accountID),
            generations: ContextGenerations(account: owner.generations.account, session: owner.generations.session),
            protectionClass: .accountCredential)
        let lease = try SessionLease(leaseID: UUID(), reference: reference, scope: owner,
            purpose: purpose, credentialReference: credentials, deadline: deadline, issuedAt: now)
        return PortalReadAuthority(lease: lease, configuration: ConfigurationRevision(rawValue: 0), program: program)
    }

    func fields(_ submission: SideSignPortalMutationRequest) throws -> [String: Any] {
        let result = try XCTUnwrap(PropertyListSerialization.propertyList(from: submission.wire.body, format: nil) as? [String: Any])
        XCTAssertEqual(result["teamId"] as? String, team.appleTeamID.rawValue)
        XCTAssertEqual(result["requestId"] as? String, submission.wire.id.rawValue.uuidString.uppercased())
        XCTAssertEqual(submission.wire.method, "POST")
        return result
    }

}

extension BSTPOR0010Tests {
    func testLostReplySurvivesReopeningWithoutResubmissionOrConflictingClaim() async throws {
        try await withAdmission(mode: .lostReply) { f in
            let (command, effect) = try await f.registration()
            let uncertain = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            XCTAssertEqual(uncertain.certainty, .unknown)
            XCTAssertTrue(uncertain.requiresReconciliation)
            XCTAssertEqual(f.peer.counts, [.consent: 1, .prepare: 1, .send: 1, .inspect: 3])

            try await f.store.close()
            let reopened = try await f.store.open(f.schema)
            guard case .ready = reopened else { return XCTFail("Expected journal to reopen") }
            let replay = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            XCTAssertEqual(replay, uncertain)
            await expect(.staleGeneration) {
                let (replacement, replacementEffect) = try await f.registration()
                _ = try await f.adapter.mutate(replacement, session: f.authority.lease, effect: replacementEffect)
            }
            XCTAssertEqual(f.peer.counts[.send], 1)
        }
    }

    func testMalformedAndWrongRequestAcknowledgementsRemainUncertain() async throws {
        for mode in [MutationPeer.Mode.badAcknowledgement, .wrongCorrelation, .wrongState] {
            try await withAdmission(mode: mode) { f in
                let (command, effect) = try await f.registration()
                let result = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                XCTAssertEqual(result.certainty, .unknown)
                XCTAssertEqual(f.peer.counts[.send], 1)
            }
        }
    }

    func testCurrentFreeAndPaidClaimsRequireConsentAndReturnVerifiedResults() async throws {
        for program in [AppleDeveloperProgram.free, .paid] {
            try await withAdmission(program: program) { f in
                let (command, effect) = try await f.registration()
                let receipt = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                XCTAssertEqual(receipt.certainty, .confirmed)
                XCTAssertEqual(receipt.resourceResults.map(\.createdResource), [f.peer.createdResource])
                XCTAssertEqual(f.peer.counts[.send], 1)
                let stored = try await f.store.readPortalMutation(effect, schema: f.schema)
                XCTAssertEqual(stored?.status, .confirmed)
                XCTAssertFalse(String(reflecting: stored).contains("fixture-new-device"))
                let same = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                XCTAssertEqual(same, receipt)
                XCTAssertEqual(f.peer.counts[.send], 1)
                let differentPlan = EffectIntent(operationID: effect.operationID, effectID: effect.effectID,
                    attemptID: effect.attemptID, planVersion: OperationPlanVersion(revision: 2, digest: f.source.digest),
                    kind: effect.kind, scope: effect.scope, generations: effect.generations, subjectIDs: effect.subjectIDs,
                    desiredDigest: effect.desiredDigest, priorDigest: effect.priorDigest, deadline: effect.deadline,
                    requiresObservation: effect.requiresObservation)
                await expect(.staleGeneration) {
                    _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: differentPlan)
                }
                let substituted = try f.command(replacingName: command)
                await expect(.staleGeneration) {
                    _ = try await f.adapter.mutate(substituted, session: f.authority.lease, effect: effect)
                }
                XCTAssertEqual(f.peer.counts[.send], 1)
            }
        }
    }

    func testChangedOutsideStateWithdrawnAuthorityAndConsentRefuseHandoff() async throws {
        for (mode, code) in [(MutationPeer.Mode.changedPrior, FailureCode.staleGeneration),
                             (.denied, .userRejected), (.differentAuthority, .staleGeneration), (.expired, .deadlineExceeded)] {
            try await withAdmission(mode: mode) { f in
                let (command, effect) = try await f.registration()
                await expect(code) {
                    _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                }
                XCTAssertNil(f.peer.counts[.send])
                let stored = try await f.store.readPortalMutation(effect, schema: f.schema)
                XCTAssertNil(stored)
            }
        }
    }

    func testClaimWriteFailureAndUncertainClaimCannotSubmit() async throws {
        for (fault, code) in [(PrivateStoreFault.diskFullBeforeSave, FailureCode.persistenceFailure),
                              (.unknownAfterSave, .unknownOutcome)] {
            try await withAdmission { f in
                let (command, effect) = try await f.registration()
                await f.store.armFaultForTesting(fault)
                await expect(code) {
                    _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                }
                XCTAssertNil(f.peer.counts[.send])
                let stored = try await f.store.readPortalMutation(effect, schema: f.schema)
                if fault == .unknownAfterSave {
                    XCTAssertEqual(stored?.status, .claimed)
                    let replay = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                    XCTAssertEqual(replay.certainty, .unknown)
                    XCTAssertNil(f.peer.counts[.send])
                } else {
                    XCTAssertNil(stored)
                }
            }
        }
    }

    func testConcurrentIdenticalAttemptsShareOneClaimWithoutReplay() async throws {
        try await withAdmission { f in
            let (command, effect) = try await f.registration()
            async let first = f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            async let second = f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            let outcomes = try await [first.certainty, second.certainty]
            XCTAssertTrue(outcomes.contains(.confirmed))
            XCTAssertEqual(f.peer.counts[.send], 1)
        }
    }

    func testReadOnlyReconciliationDoesNotGrantDispatchOrConfirmCreation() async throws {
        try await withAdmission(mode: .lostReply) { f in
            let (command, effect) = try await f.registration()
            _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            let state = try await f.adapter.reconcile(effect, session: f.readAuthority.lease)
            XCTAssertEqual(state.certainty, .unknown)
            XCTAssertEqual(state.resources.map(\.key), command.resourceKeys)
            guard case .present? = state.resources.first?.state else {
                return XCTFail("Expected observation by the original natural key")
            }
            XCTAssertEqual(f.peer.counts[.send], 1)
        }
    }

    func testExhaustedOrAbsentQuotaDoesNotOfferReplacementOrPrepareARequest() async throws {
        for mode in [MutationPeer.Mode.exhausted, .noQuota] {
            try await withAdmission { f in
                let (command, effect) = try await f.registration()
                f.peer.changeMode(mode)
                await expect(.unavailable) {
                    _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                }
                XCTAssertNil(f.peer.counts[.consent])
                XCTAssertNil(f.peer.counts[.prepare])
                XCTAssertNil(f.peer.counts[.send])
            }
        }
    }

    private func withAdmission(mode: MutationPeer.Mode = .success, program: AppleDeveloperProgram = .paid,
                               _ body: (MutationAdmissionFixture) async throws -> Void) async throws {
        let f = try MutationAdmissionFixture(mode: mode, program: program)
        do {
            let opened = try await f.store.open(f.schema)
            guard case .ready = opened else {
                XCTFail("Expected a V27 writer fixture")
                try? FileManager.default.removeItem(at: f.root)
                return
            }
            try await body(f)
            try await f.store.close()
            try FileManager.default.removeItem(at: f.root)
        } catch {
            try? await f.store.close()
            try? FileManager.default.removeItem(at: f.root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, _ work: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("Expected a typed mutation refusal", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("fixture-new-device"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type \(type(of: error))", file: file, line: line)
        }
    }
}

private struct MutationAdmissionFixture: Sendable {
    let source: MutationFixture
    let authority: PortalReadAuthority
    let readAuthority: PortalReadAuthority
    let root: URL
    let schema: StoreSchema
    let store: PrivateStore
    let adapter: SideSignPortalAdapter
    let peer: MutationPeer

    init(mode: MutationPeer.Mode, program: AppleDeveloperProgram) throws {
        let source = try MutationFixture()
        self.source = source
        let authority = try source.authority(program: program)
        self.authority = authority
        let read = try source.authority(purpose: .portalRead, program: program)
        readAuthority = read
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("portal-mutation-" + UUID().uuidString)
        self.root = root
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: 27, minimumReadableVersion: 26)
        self.schema = schema
        let clock = MutationClock()
        let store = PrivateStore(rootURL: root, installationID: source.owner.scope.installationID, clock: clock)
        self.store = store
        let peer = try MutationPeer(source: source, mode: mode, authority: authority, clock: clock)
        self.peer = peer
        let configurationScope = try SettingScope(installationID: source.owner.scope.installationID)
        let admission = ScopedPortalMutationAdmission(store: store, schema: schema, configurationScope: configurationScope,
            exchange: peer, fence: peer, clock: clock)
        adapter = SideSignPortalAdapter(transport: peer,
            readAuthority: { lease in
                if lease == authority.lease { return authority }
                if lease == read.lease { return read }
                throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
            }, clock: clock, recordID: { _ in PortalAppIDRecordID(rawValue: UUID()) }, mutationAdmission: admission)
    }

    func registration(identifier: String = "fixture-new-device") async throws -> (PortalCommand, EffectIntent) {
        let key = try source.key(.device, identifier)
        let identity = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        let mutation = PortalMutation.registerDevice(key: key, identifier: try PortalDeviceIdentifier(rawValue: identifier),
                                                     name: try PortalDisplayName(rawValue: "Fixture Device"))
        func pair(_ prior: ByStoreDomain.SHA256Digest) throws -> (PortalCommand, EffectIntent) {
            let command = try PortalCommand(scope: source.owner, operation: identity, effectID: effectID, mutation: mutation,
                preconditions: [PortalResourcePrecondition(key: key, expectedRevision: nil)],
                expectedPriorStateDigest: prior, desiredStateDigest: source.digest, observedPolicy: .create)
            let effect = EffectIntent(operationID: identity.operationID, effectID: effectID, attemptID: identity.attemptID,
                planVersion: OperationPlanVersion(revision: 1, digest: source.digest), kind: .portalMutation, scope: source.owner.scope,
                generations: source.owner.generations, subjectIDs: [.team(source.team), key.evidenceSubject],
                desiredDigest: source.digest, priorDigest: prior, deadline: source.deadline, requiresObservation: true)
            return (command, effect)
        }
        let (draft, effect) = try pair(source.digest)
        let observed = try await peer.inspect(draft, effect: effect, authority: authority)
        let request = try SideSignPortalMutations.request(for: draft, effect: effect, authority: authority,
                                                         facts: observed.facts, now: source.now)
        return try pair(observed.digest(submission: request, command: draft))
    }

    func command(replacingName command: PortalCommand) throws -> PortalCommand {
        guard case .registerDevice(let key, let id, _) = command.mutation else {
            throw PortalTransportFailure.make(.invariantViolation)
        }
        return try PortalCommand(scope: command.scope, operation: command.operation, effectID: command.effectID,
            mutation: .registerDevice(key: key, identifier: id, name: PortalDisplayName(rawValue: "Replaced")),
            preconditions: command.preconditions, expectedPriorStateDigest: command.expectedPriorStateDigest,
            desiredStateDigest: command.desiredStateDigest, observedPolicy: command.observedPolicy)
    }
}

private final class MutationClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 1

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 21 } }
}

/// Controlled authenticated fixtures, without an Apple account or a network client.
private final class MutationPeer: PortalMutationExchange, PortalMutationAuthorityFence, PortalScopedTransport, @unchecked Sendable {
    enum Mode: Equatable, Sendable {
        case success, lostReply, wrongCorrelation, badAcknowledgement, wrongState
        case changedPrior, denied, differentAuthority, expired, exhausted, noQuota, refused, incomplete, cancelled
    }
    enum Call: Hashable, Sendable { case inspect, consent, prepare, send }

    let source: MutationFixture
    let createdResource: PortalResourceKey
    let authority: PortalReadAuthority
    let clock: MutationClock
    private let lock = NSLock()
    private var callCounts: [Call: Int] = [:]
    private var mode: Mode

    var counts: [Call: Int] { lock.withLock { callCounts } }

    init(source: MutationFixture, mode: Mode, authority: PortalReadAuthority, clock: MutationClock) throws {
        self.source = source
        self.mode = mode
        self.authority = authority
        self.clock = clock
        createdResource = try source.key(.device, "fixture-issued-device-row")
    }

    func changeMode(_ mode: Mode) { lock.withLock { self.mode = mode } }

    private func called(_ call: Call) -> Mode {
        lock.withLock {
            callCounts[call, default: 0] += 1
            return mode
        }
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let currentMode = called(.inspect)
        let count = counts[.inspect, default: 0]
        let resources = command.resourceKeys.map { PortalResourceRevisionObservation(key: $0, state: .absent) }
        let date = Date(timeIntervalSince1970: 100)
        let snapshot = try PortalRevisionSnapshot(scope: source.owner, resources: resources, observedAt: date)
        var facts = [source.device.key: PortalResource.device(source.device)]
        if currentMode == .changedPrior && count >= 3 {
            facts[source.device.key] = .device(try PortalDeviceDescriptor(key: source.device.key,
                identifier: source.device.identifier, displayName: PortalDisplayName(rawValue: "Changed outside"),
                status: source.device.status, version: .unversioned))
        }
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "device.limit"),
            observedValue: currentMode == .exhausted ? 1 : 0, limit: 1, evidenceLevel: .independentlyObserved,
            observedAt: date)
        let observedAuthority = currentMode == .differentAuthority && count >= 3
            ? PortalReadAuthority(lease: authority.lease, configuration: ConfigurationRevision(rawValue: 5), program: authority.program)
            : authority
        return PortalMutationObservation(authority: observedAuthority, route: .addDevice, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: facts, appGroupMembership: nil), quota: currentMode == .noQuota ? nil : quota,
            dependentKeys: [], naturalKeyAbsent: true, requestID: RequestID(rawValue: UUID()),
            started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let currentMode = called(.consent)
        XCTAssertEqual(disclosure.route, .addDevice)
        XCTAssertFalse(disclosure.requiresDestructiveConsent)
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: currentMode == .denied ? .reject : .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        let currentMode = called(.prepare)
        if currentMode == .expired { clock.expire() }
        if currentMode == .cancelled {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return PortalMutationSubmission(requestID: request.id) {
            if currentMode == .refused { return nil }
            let mode = self.called(.send)
            return PortalMutationResponse {
                if mode == .lostReply { throw PortalTransportFailure.make(.transportFailure) }
                let body = mode == .badAcknowledgement ? Data() : Data(#"{"resultCode":0,"device":{"deviceId":"fixture-issued-device-row"}}"#.utf8)
                return PortalWireReply(requestID: mode == .wrongCorrelation ? RequestID(rawValue: UUID()) : request.id,
                                       url: request.url, status: 200, body: body, complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest,
                command: PortalCommand, prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let device = try XCTUnwrap(root["device"] as? [String: String])
        XCTAssertEqual(device["deviceId"], createdResource.resourceID.rawValue)
        let key = try XCTUnwrap(command.resourceKeys.first)
        let wrong = lock.withLock { mode == .wrongState }
        return PortalMutationReadback(resources: [PortalResourceResult(key: key,
            state: wrong ? .absent : .present(version: .unversioned, stateDigest: source.digest),
            createdResource: wrong || lock.withLock({ mode == .incomplete }) ? nil : createdResource)])
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == authority.lease else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session.purpose == .portalRead else { throw PortalTransportFailure.make(.userRejected) }
        return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                               body: Data(#"{"resultCode":0,"devices":[{"deviceId":"fixture-issued-device-row","deviceNumber":"fixture-new-device","name":"Fixture Device"}]}"#.utf8),
                               complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }
}

extension BSTPOR0010Tests {
    func testResourceEditsAndDeletionsRetainExactOriginalKeys() throws {
        let f = try MutationFixture()
        let replacement = try PortalDisplayName(rawValue: "Renamed")
        let device = try f.request(.updateDevice(key: f.device.key, identifier: nil, name: replacement), policy: .edit)
        XCTAssertEqual(device.route, .updateDevice)
        XCTAssertEqual(try f.fields(device)["deviceId"] as? String, f.device.key.resourceID.rawValue)
        XCTAssertEqual(try f.fields(device)["name"] as? String, replacement.rawValue)
        XCTAssertThrowsError(try f.request(.removeDevice(key: f.device.key), policy: .edit)) {
            XCTAssertEqual(($0 as? Failure)?.code, .unavailable)
        }
        let app = try f.request(.removeAppID(key: f.app.key), policy: .edit)
        XCTAssertEqual(app.route, .deleteAppID)
        XCTAssertEqual(try f.fields(app)["appIdId"] as? String, f.app.key.resourceID.rawValue)
        let group = try f.request(.updateAppGroup(key: f.group.key, identifier: nil, name: replacement), policy: .edit)
        XCTAssertEqual(group.route, .updateAppGroup)
        XCTAssertEqual(try f.fields(group)["identifier"] as? String, f.group.identifier.rawValue)
        let deletion = try f.request(.removeAppGroup(key: f.group.key), policy: .edit)
        XCTAssertEqual(deletion.route, .deleteAppGroup)
        XCTAssertEqual(try f.fields(deletion)["applicationGroup"] as? String, f.group.key.resourceID.rawValue)
        let removal = try f.request(.removeProfile(key: f.profile.key), policy: .edit)
        XCTAssertEqual(removal.route, .deleteProfile)
        XCTAssertEqual(try f.fields(removal)["provisioningProfileId"] as? String, f.profile.key.resourceID.rawValue)
        XCTAssertTrue([app, deletion, removal].allSatisfy(\.route.requiresDestructiveConsent))
    }

    func testAppAndGroupCreationHaveSeparateNaturalIdentitiesAndRejectExistingMatch() throws {
        let f = try MutationFixture()
        let name = try PortalDisplayName(rawValue: "New fixture")
        let bundle = try PortalBundleIdentifier(rawValue: "example.new.application")
        let app = try f.request(.registerAppID(key: f.key(.appID, bundle.rawValue), bundleID: bundle,
                                              name: name, capabilities: []), policy: .create, program: .free)
        let identifier = try PortalGroupIdentifier(rawValue: "group.example.new")
        let group = try f.request(.createAppGroup(key: f.key(.appGroup, identifier.rawValue), identifier: identifier,
                                                 name: name), policy: .create, program: .paid)
        XCTAssertEqual(app.route, .addAppID)
        XCTAssertEqual(group.route, .addAppGroup)
        XCTAssertEqual(try f.fields(app)["identifier"] as? String, bundle.rawValue)
        XCTAssertEqual(try f.fields(group)["identifier"] as? String, identifier.rawValue)
        XCTAssertThrowsError(try f.request(.registerAppID(key: f.key(.appID, f.app.bundleIdentifier.rawValue),
            bundleID: f.app.bundleIdentifier, name: name, capabilities: []), policy: .create)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testResourceRouteQuotaAndAcknowledgementBindingsForBothPrograms() throws {
        let f = try MutationFixture()
        let name = try PortalDisplayName(rawValue: "Fixture change")
        let device = try PortalDeviceIdentifier(rawValue: "fixture-new-device")
        let app = try PortalBundleIdentifier(rawValue: "example.new.app")
        let group = try PortalGroupIdentifier(rawValue: "group.example.new")
        let change = PortalCapabilitySetting(identifier: try PortalCapabilityIdentifier(rawValue: "fixtureFeature"), enabled: true)
        let spec = try PortalProfileSpecification(appIDKey: f.app.key,
            certificateKeys: [f.certificate.key], deviceKeys: [f.device.key], appGroupKeys: [f.group.key],
            bundleIdentifier: f.app.bundleIdentifier, name: name, approvedEntitlements: ProvisioningEntitlements(entries: []))
        let create = PortalMutation.createProfile(key: try f.key(.profile, "new-profile"), specification: spec)
        let cases: [(PortalMutation, PortalObservedPolicy, SideSignPortalMutationRoute, Bool)] = [
            (.registerDevice(key: try f.key(.device, device.rawValue), identifier: device, name: name), .create, .addDevice, true),
            (.updateDevice(key: f.device.key, identifier: nil, name: name), .edit, .updateDevice, false),
            (.disableDevice(key: f.device.key), .edit, .disableDevice, false),
            (.registerAppID(key: try f.key(.appID, app.rawValue), bundleID: app, name: name, capabilities: []), .create, .addAppID, true),
            (.updateAppID(key: f.app.key, name: nil, capabilities: [change]), .edit, .updateAppID, false),
            (.removeAppID(key: f.app.key), .edit, .deleteAppID, false),
            (.createAppGroup(key: try f.key(.appGroup, group.rawValue), identifier: group, name: name), .create, .addAppGroup, true),
            (.updateAppGroup(key: f.group.key, identifier: nil, name: name), .edit, .updateAppGroup, false),
            (.removeAppGroup(key: f.group.key), .edit, .deleteAppGroup, false),
            (.associateAppGroup(appID: f.app.key, appGroup: f.otherGroup.key), .relationship, .replaceAppGroups, false),
            (.dissociateAppGroup(appID: f.app.key, appGroup: f.group.key), .relationship, .replaceAppGroups, false),
            (create, .create, .createProfile, true),
            (create, .profileGeneration, .generateTeamProfile, true),
            (.updateProfile(key: f.profile.key, specification: spec), .edit, .updateProfile, false),
            (.removeProfile(key: f.profile.key), .edit, .deleteProfile, false)
        ]
        for program in [AppleDeveloperProgram.free, .paid] {
            for (mutation, policy, route, quota) in cases {
                let request = try f.request(mutation, policy: policy, membership: [f.group.key],
                                            program: program, expectedQuota: quota)
                XCTAssertEqual(request.route, route)
            }
        }
        XCTAssertEqual(Set(cases.map { $0.2 }).union([.issueDevelopmentCertificate, .issueDistributionCertificate]),
                       Set(SideSignPortalMutationRoute.allCases))
    }

    func testCertificateWireBindsExactPublicRequestAndRejectsFreeDistribution() throws {
        let f = try MutationFixture()
        let pem = """
        -----BEGIN CERTIFICATE REQUEST-----
        MIICYDCCAUgCAQAwGzEZMBcGA1UEAwwQYnlTdG9yZSBUZXN0IENTUjCCASIwDQYJ
        KoZIhvcNAQEBBQADggEPADCCAQoCggEBALwNHoth6kuHq/jtoR6GiOh2DTdTNz/z
        z2oHwox2Xt9is1FhVyq2LPC0uH51kFA8SJA87GAKO9TC/FbOOepXDBZTekKVW34p
        cnYb00ukMALSyeZA36W1d4W3DmEU1iGarNz3G0KzMmbP5J6mAD9jUS/KJfklDxe6
        wnrRPuYpgH+Kf0q6yTvDWl5f7npYExdmRgivMz7TxS67A3iXwBidosooNDfDsbkm
        nhAhkZf1TIZZgaTX47WTRKfyOVbq+iV2yrwVssxtVA4uxdycIS1LBQg5TqcEgTGd
        vOJkfjxkFM49Z1boBBYe2xrATevKyfG6b5zQBwcvcuiKugzyvjvIoY8CAwEAAaAA
        MA0GCSqGSIb3DQEBCwUAA4IBAQCKnqVVSTdRXBpcHY+lD+y97bAilTVgsFGUphvo
        04/Ep2NcwF/5eeElbVQhEN1nA6NQKP7wfEAXx+0ucl0/tUJ0YRtFvbljZKR2XwKj
        cZZtJhupTNivHaKQmM1BpYyc6LLrTSkubnM9dQ5nbtSxOw0rHb3WIBmYbqano5Bh
        HrdjVEs2X278CRrHPwJkUmWUajTpjE8hxpwWKB9ObN0UFCAfzREQMplcowBKepM9
        PYgz0YtFMaM0nGBmqGpla45vbjNmA39DeDzST6ue6fBPIDyl1H68mAo8bWkVoZ35
        0nuvVYfqT33X5fvNmZ24z6LQuY12dP4mdScLsaJTyrPkbBT2
        -----END CERTIFICATE REQUEST-----
        """ + "\n"
        let publicFixture = Data(pem.utf8)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: publicFixture)))
        let expected = PublicKeyFingerprint(digest: try ByStoreDomain.SHA256Digest(hex:
            "246154c8944664c6bcab6db84a164c7bda832ea44b79cac4d81743da37955035"))
        let name = try PortalDisplayName(rawValue: "Fixture Certificate")
        let key = try f.key(.certificate, expected.digest.hex)
        let development = try CertificateSigningRequest(bytes: publicFixture, digest: digest,
            machineName: name, usage: .development, expectedPublicKey: expected)
        let distribution = try CertificateSigningRequest(bytes: publicFixture, digest: digest,
            machineName: name, usage: .distribution, expectedPublicKey: expected)
        let personal = try f.request(.submitCertificateCSR(key: key, request: development),
                                     policy: .create, program: .free, expectedQuota: true)
        XCTAssertEqual(try f.request(.submitCertificateCSR(key: key, request: development),
                                     policy: .create, program: .paid, expectedQuota: true).route, .issueDevelopmentCertificate)
        XCTAssertEqual(personal.route, .issueDevelopmentCertificate)
        XCTAssertEqual(try f.fields(personal)["csrContent"] as? String, String(decoding: publicFixture, as: UTF8.self))
        XCTAssertEqual(try f.fields(personal)["machineName"] as? String, name.rawValue)
        let paid = try f.request(.submitCertificateCSR(key: key, request: distribution),
                                 policy: .create, program: .paid, expectedQuota: true)
        XCTAssertEqual(paid.route, .issueDistributionCertificate)
        XCTAssertThrowsError(try f.request(.submitCertificateCSR(key: key, request: distribution),
                                           policy: .create, program: .free)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let substituted = try CertificateSigningRequest(bytes: publicFixture, digest: f.digest,
            machineName: name, expectedPublicKey: expected)
        XCTAssertThrowsError(try f.request(.submitCertificateCSR(key: key, request: substituted), policy: .create)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        let wrongKey = PublicKeyFingerprint(digest: f.digest)
        let unrelatedKey = try CertificateSigningRequest(bytes: publicFixture, digest: digest,
            machineName: name, expectedPublicKey: wrongKey)
        let unrelatedSubject = try f.key(.certificate, wrongKey.digest.hex)
        XCTAssertThrowsError(try f.request(.submitCertificateCSR(key: unrelatedSubject, request: unrelatedKey),
                                            policy: .create, program: .free)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        for invalidPEM in [pem + "extra synthetic fixture metadata\n",
                           pem.replacingOccurrences(of: "MIICYD", with: "ZXICYD"),
                           pem.replacingOccurrences(of: "LsaJTyrPkbBT2", with: "LsaJTyrPkbBT3")] {
            let bytes = Data(invalidPEM.utf8)
            let invalid = try CertificateSigningRequest(bytes: bytes,
                digest: ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes))),
                machineName: name, expectedPublicKey: expected)
            XCTAssertThrowsError(try f.request(.submitCertificateCSR(key: key, request: invalid),
                                                policy: .create, program: .free)) {
                XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
            }
        }
    }

    func testManualProfileEditAndGenerationRetainDistinctIntent() throws {
        let f = try MutationFixture()
        let spec = try PortalProfileSpecification(appIDKey: f.app.key,
            certificateKeys: [f.certificate.key], deviceKeys: [f.device.key], appGroupKeys: [f.group.key],
            bundleIdentifier: f.app.bundleIdentifier, name: PortalDisplayName(rawValue: "Updated profile"),
            approvedEntitlements: ProvisioningEntitlements(entries: []))
        let edit = PortalMutation.updateProfile(key: f.profile.key, specification: spec)
        let manual = try f.request(edit, policy: .edit, membership: [f.group.key])
        let generated = try f.request(edit, policy: .profileGeneration, membership: [f.group.key])
        XCTAssertEqual(manual.route, .updateProfile)
        XCTAssertEqual(try f.fields(manual)["provisioningProfileId"] as? String, f.profile.key.resourceID.rawValue)
        XCTAssertEqual(try f.fields(manual)["deviceIds"] as? [String], [f.device.key.resourceID.rawValue])
        XCTAssertEqual(generated.route, .generateTeamProfile)
        XCTAssertNil(try f.fields(generated)["provisioningProfileId"])
        XCTAssertTrue(manual.route.requiresDestructiveConsent)
    }
}

extension BSTPOR0010Tests {
    func testCancellationAfterPreparationLeavesNoClaimAndNoHandoff() async throws {
        try await withAdmission(mode: .cancelled) { f in
            let (command, effect) = try await f.registration()
            await expect(.cancelled) {
                _ = try await Task {
                    try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
                }.value
            }
            XCTAssertEqual(f.peer.counts[.prepare], 1)
            XCTAssertNil(f.peer.counts[.send])
            let record = try await f.store.readPortalMutation(effect, schema: f.schema)
            XCTAssertNil(record)
        }
    }

    func testDefinitiveTransportRefusalAndIncompleteCreationStayDistinct() async throws {
        try await withAdmission(mode: .refused) { f in
            let (command, effect) = try await f.registration()
            await expect(.unavailable) {
                _ = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            }
            let record = try await f.store.readPortalMutation(effect, schema: f.schema)
            XCTAssertEqual(record?.status, .notDispatched)
            XCTAssertNil(f.peer.counts[.send])
        }
        try await withAdmission(mode: .incomplete) { f in
            let (command, effect) = try await f.registration()
            let receipt = try await f.adapter.mutate(command, session: f.authority.lease, effect: effect)
            XCTAssertEqual(receipt.certainty, .partial)
            XCTAssertTrue(receipt.requiresReconciliation)
            XCTAssertEqual(f.peer.counts[.send], 1)
        }
    }
}

extension BSTPOR0010Tests {
    func testUncertainDeviceRegistrationFencesCaseVariantUntilReconciliation() async throws {
        try await withAdmission(mode: .lostReply) { f in
            let (original, originalIntent) = try await f.registration()
            let uncertain = try await f.adapter.mutate(original, session: f.authority.lease, effect: originalIntent)
            XCTAssertTrue(uncertain.requiresReconciliation)
            let (duplicate, duplicateIntent) = try await f.registration(identifier: "FIXTURE-NEW-DEVICE")
            await expect(.staleGeneration) {
                _ = try await f.adapter.mutate(duplicate, session: f.authority.lease, effect: duplicateIntent)
            }
            XCTAssertEqual(f.peer.counts[.send], 1)

            let (distinct, distinctIntent) = try await f.registration(identifier: "fixture-distinct-device")
            let other = try await f.adapter.mutate(distinct, session: f.authority.lease, effect: distinctIntent)
            XCTAssertTrue(other.requiresReconciliation)
            XCTAssertEqual(f.peer.counts[.send], 2)
        }
    }
}
