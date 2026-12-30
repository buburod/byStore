import Foundation
import XCTest
@_spi(PortalTransport) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0003Tests: XCTestCase {
    func testListCommitsOneCompleteRevisionAndPreservesLastGoodOnInvalidRefresh() async throws {
        let f = try ProfileCRUDTestFixture(count: 101)
        let first = try await f.inventory()
        XCTAssertEqual(first.profiles.map(\.key), f.profiles.map(\.key))
        XCTAssertEqual(f.peer.requests.count, 1)
        XCTAssertFalse(String(reflecting: first).contains("PRIVATE-"))
        f.peer.setReadFailure(.backendFailure)
        await expect(.transportFailure) { _ = try await f.inventory() }
        try await f.adapter.requireCurrentProfileInventory(first, session: f.read.lease, deadline: f.deadline)
        f.peer.setReadFailure(nil)
        let refreshed = try await f.inventory()
        XCTAssertNotEqual(first.revision, refreshed.revision)
        await expect(.staleGeneration) {
            _ = try await f.crud.download(f.profiles[0].key, from: first, session: f.read.lease, deadline: f.deadline)
        }
        XCTAssertEqual(f.peer.requests.filter { $0.url.lastPathComponent == "downloadProvisioningProfile.action" }.count, 0)
    }

    func testDownloadExistingByIDBindsScopeUUIDAndExactBytes() async throws {
        let f = try ProfileCRUDTestFixture()
        let inventory = try await f.inventory()
        let profile = f.profiles[0]
        let bytes = try f.container()
        f.peer.setDownload(bytes)
        let downloaded = try await f.crud.download(profile.key, from: inventory, session: f.read.lease, deadline: f.deadline)
        XCTAssertEqual(downloaded.cms, bytes)
        XCTAssertEqual(downloaded.profileUUID, profile.profileUUID)
        XCTAssertEqual(downloaded.resource, profile.key)
        XCTAssertEqual(downloaded.scope, f.read.lease.scope)
        XCTAssertEqual(downloaded.inventoryRevision, inventory.revision)
        let request = try XCTUnwrap(f.peer.requests.last)
        let body = try XCTUnwrap(PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any])
        XCTAssertEqual(request.url.lastPathComponent, "downloadProvisioningProfile.action")
        XCTAssertEqual(body["teamId"] as? String, f.team.appleTeamID.rawValue)
        XCTAssertEqual(body["provisioningProfileId"] as? String, profile.key.resourceID.rawValue)
        XCTAssertNil(body["appIdId"])
        XCTAssertTrue(f.peer.sent.isEmpty)
        for value in [String(reflecting: downloaded), String(describing: request)] {
            XCTAssertFalse(value.contains("PRIVATE-"))
        }
    }

    func testWrongScopeMalformedEnvelopeAndForeignProfileLeaveLastGood() async throws {
        let f = try ProfileCRUDTestFixture()
        let inventory = try await f.inventory()
        let foreign = try ProfileCRUDTestFixture()
        await expect(.staleGeneration) {
            _ = try await f.crud.download(f.profiles[0].key, from: inventory, session: foreign.read.lease, deadline: f.deadline)
        }
        XCTAssertEqual(f.peer.requests.count, 1)
        let valid = try f.container()
        let invalid: [(Data, String?, String?)] = [
            (Data("PRIVATE-MALFORMED".utf8), nil, nil),
            (Data(repeating: 0, count: ManualProfileDownload.maximumBytes + 1), nil, nil),
            (valid, "PRIVATE-FOREIGN-PROFILE", nil),
            (valid, nil, "00000000-0000-0000-0000-000000000001"),
            (try f.container(team: "PRIVATE-FOREIGN-TEAM"), nil, nil),
            (try f.container(uuid: "00000000-0000-0000-0000-000000000002"), nil, nil),
        ]
        for (bytes, remoteID, uuid) in invalid {
            f.peer.setDownload(bytes, remoteID: remoteID, uuid: uuid)
            await expect(.integrityFailure) {
                _ = try await f.crud.download(f.profiles[0].key, from: inventory, session: f.read.lease, deadline: f.deadline)
            }
        }
        try await f.adapter.requireCurrentProfileInventory(inventory, session: f.read.lease, deadline: f.deadline)
        XCTAssertTrue(f.peer.sent.isEmpty)
    }

    func testCancellationDeadlineAndAuthorityChangeAfterDownloadRead() async throws {
        for (action, outcome) in [(ProfileCRUDPeer.ReadAction.cancel, FailureCode.cancelled),
                                  (.expire, .deadlineExceeded), (.changeAuthority, .staleGeneration)] {
            let f = try ProfileCRUDTestFixture()
            let inventory = try await f.inventory()
            f.peer.setDownload(try f.container())
            f.peer.actAfterRead(action)
            let task = Task {
                try await f.crud.download(f.profiles[0].key, from: inventory, session: f.read.lease, deadline: f.deadline)
            }
            await expect(outcome) { _ = try await task.value }
            XCTAssertEqual(f.peer.requests.count, 2)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testCreateUpdateAndSingleDeleteUseExactManualRoutesAndDurableReceipts() async throws {
        try await withStore { f in
            let existing = f.profiles[0].key
            let proposed = try PortalResourceKey(accountTeam: f.team, kind: .profile, resourceID: "PRIVATE-PROPOSED")
            let spec = try f.specification()
            let cases: [(PortalMutation, PortalObservedPolicy, SideSignPortalMutationRoute)] = [
                (.createProfile(key: proposed, specification: spec), .create, .createProfile),
                (.updateProfile(key: existing, specification: spec), .edit, .updateProfile),
                (.removeProfile(key: existing), .edit, .deleteProfile),
            ]
            for (mutation, policy, route) in cases {
                let change = try await f.change(mutation, policy: policy)
                let receipt = try await f.crud.apply(change, session: f.write.lease)
                XCTAssertEqual(receipt.certainty, .confirmed)
                XCTAssertEqual(receipt.scope, f.write.lease.scope)
                XCTAssertEqual(f.peer.sent.last?.url.lastPathComponent, route.rawValue)
                let record = try await f.store.readPortalMutation(change.effect, schema: f.schema)
                XCTAssertEqual(record?.status, .confirmed)
                XCTAssertEqual(record?.claim.effectID, change.effect.effectID)
            }
            XCTAssertEqual(f.peer.sent.count, 3)
            XCTAssertTrue(f.peer.disclosures.dropFirst().allSatisfy(\.requiresDestructiveConsent))
            let automatic = try await f.change(.createProfile(key: proposed, specification: spec),
                                               policy: .profileGeneration)
            await expect(.invalidInput) { _ = try await f.crud.apply(automatic, session: f.write.lease) }
            XCTAssertEqual(f.peer.sent.count, 3)
        }
    }

    func testDeleteAllLeavesPerItemConsentFailureAndLostReplySeparate() async throws {
        try await withStore(count: 3) { f in
            let inventory = try await f.inventory()
            let changes = try await f.deletions()
            f.peer.setDenied(f.profiles[0].key)
            f.peer.setLost(f.profiles[1].key)
            let results = try await f.crud.deleteAll(changes, from: inventory, readSession: f.read.lease,
                                                    mutationSession: f.write.lease, deadline: f.deadline)
            XCTAssertEqual(results.map(\.key), f.profiles.map(\.key))
            guard case .failed(let denied) = results[0].outcome,
                  case .receipt(let unknown) = results[1].outcome,
                  case .receipt(let removed) = results[2].outcome else { return XCTFail("Expected three exact outcomes") }
            XCTAssertEqual(denied.code, .userRejected)
            XCTAssertTrue(unknown.requiresReconciliation)
            XCTAssertEqual(unknown.effectID, changes[1].effect.effectID)
            XCTAssertEqual(removed.certainty, .confirmed)
            XCTAssertEqual(removed.resourceResults.first?.state, .absent)
            XCTAssertEqual(f.peer.sent.count, 2)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected to reopen the ledger") }
            let replay = try await f.crud.apply(changes[1], session: f.write.lease)
            XCTAssertEqual(replay, unknown)
            XCTAssertEqual(f.peer.sent.count, 2)
        }
    }

    func testStaleInventoryAndDuplicateOrIncompleteDeleteSelectionProduceNoDispatch() async throws {
        try await withStore(count: 2) { f in
            let inventory = try await f.inventory()
            let changes = try await f.deletions()
            for batch in [[changes[0]], [changes[0], changes[0]]] {
                await expect(.invalidInput) {
                    _ = try await f.crud.deleteAll(batch, from: inventory, readSession: f.read.lease,
                                                  mutationSession: f.write.lease, deadline: f.deadline)
                }
            }
            _ = try await f.inventory()
            await expect(.staleGeneration) {
                _ = try await f.crud.deleteAll(changes, from: inventory, readSession: f.read.lease,
                                              mutationSession: f.write.lease, deadline: f.deadline)
            }
            XCTAssertTrue(f.peer.disclosures.isEmpty)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testConfirmedMutationInvalidatesCurrentInventory() async throws {
        try await withStore { f in
            let inventory = try await f.inventory()
            let deleted = try await f.crud.apply(f.deletions()[0], session: f.write.lease)
            XCTAssertEqual(deleted.certainty, .confirmed)
            await expect(.staleGeneration) {
                try await f.adapter.requireCurrentProfileInventory(inventory, session: f.read.lease, deadline: f.deadline)
            }
        }
    }

    func testFailedClaimWriteNeverDispatches() async throws {
        try await withStore { f in
            let change = try await f.deletions()[0]
            await f.store.armFaultForTesting(.diskFullBeforeSave)
            await expect(.persistenceFailure) { _ = try await f.crud.apply(change, session: f.write.lease) }
            let record = try await f.store.readPortalMutation(change.effect, schema: f.schema)
            XCTAssertNil(record)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    private func withStore(count: Int = 1, _ run: (ProfileCRUDTestFixture) async throws -> Void) async throws {
        let f = try ProfileCRUDTestFixture(count: count)
        do {
            guard case .ready = try await f.store.open(f.schema) else { throw PortalTransportFailure.make(.unavailable) }
            try await run(f)
            try await f.store.close()
            try FileManager.default.removeItem(at: f.root)
        } catch {
            try? await f.store.close()
            try? FileManager.default.removeItem(at: f.root)
            throw error
        }
    }

    private func expect(_ code: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ run: () async throws -> Void) async {
        do {
            try await run()
            XCTFail("Expected a typed rejection", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type \(type(of: error))", file: file, line: line)
        }
    }
}

private struct ProfileCRUDTestFixture: Sendable {
    let team: AccountTeamKey
    let profiles: [PortalProfileDescriptor]
    let app: PortalAppIDDescriptor
    let certificate: PortalCertificateDescriptor
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let root: URL
    let schema: StoreSchema
    let store: PrivateStore
    let peer: ProfileCRUDPeer
    let adapter: SideSignPortalAdapter
    let crud: ManualProfilePortalCrud
    let digest: ByStoreDomain.SHA256Digest
    let clock: ProfileCRUDClock
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20))

    init(count: Int = 1) throws {
        let account = AccountID(rawValue: UUID())
        let teamID = AppleTeamID(rawValue: "PRIVATE-TEAM-283")
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        self.team = team
        let scope = try AccountTeamScope(installationID: InstallationID(rawValue: UUID()), accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            teamID: teamID, teamGeneration: TeamGeneration(rawValue: 3))
        let clock = ProfileCRUDClock()
        self.clock = clock
        let deadline = self.deadline
        let reference = SessionReference(sessionID: SessionID(rawValue: UUID()), accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                revision: ProviderConfigurationRevision(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: scope.scope.installationID, accountID: account),
            generations: ContextGenerations(account: scope.generations.account, session: scope.generations.session),
            protectionClass: .accountCredential)
        func authority(_ purpose: ApplePurpose) throws -> PortalReadAuthority {
            let lease = try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
            return PortalReadAuthority(lease: lease, configuration: ConfigurationRevision(rawValue: 0), program: .free)
        }
        let read = try authority(.portalRead)
        let write = try authority(.portalMutation)
        self.read = read
        self.write = write

        let bundleID = try PortalBundleIdentifier(rawValue: "example.private.profile")
        let app = try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: UUID()),
            key: PortalResourceKey(accountTeam: team, kind: .appID, resourceID: "PRIVATE-APP"),
            bundleIdentifier: bundleID, displayName: PortalDisplayName(rawValue: "PRIVATE-APP-NAME"),
            capabilities: [], appGroupKeys: [], version: .unversioned)
        self.app = app
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        self.digest = digest
        let certificate = try PortalCertificateDescriptor(
            key: PortalResourceKey(accountTeam: team, kind: .certificate, resourceID: "PRIVATE-CERT"),
            certificateID: CertificateID(digest: digest), publicKeyFingerprint: PublicKeyFingerprint(digest: digest),
            status: .active, version: .unversioned, expiresAt: nil)
        self.certificate = certificate
        let profiles = try (0..<count).map { index in
            try PortalProfileDescriptor(key: PortalResourceKey(accountTeam: team, kind: .profile,
                resourceID: "PRIVATE-PROFILE-\(index)"), profileID: nil, profileUUID: UUID(),
                bundleIdentifier: bundleID, certificateIDs: [], certificateKeys: [], deviceKeys: [], appGroupKeys: [],
                version: .unversioned, expiresAt: Date(timeIntervalSince1970: 20_000))
        }
        self.profiles = profiles
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-crud-" + UUID().uuidString)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: 27, minimumReadableVersion: 26)
        let store = PrivateStore(rootURL: root, installationID: scope.scope.installationID, clock: clock)
        self.root = root
        self.store = store
        self.schema = schema
        let peer = ProfileCRUDPeer(read: read, write: write, clock: clock, profiles: profiles, app: app,
                                   certificate: certificate, digest: digest)
        self.peer = peer
        let admission = ScopedPortalMutationAdmission(store: store, schema: schema,
            configurationScope: try SettingScope(installationID: scope.scope.installationID),
            exchange: peer, fence: peer, clock: clock, wallTime: { Date(timeIntervalSince1970: 100) })
        let adapter = SideSignPortalAdapter(transport: peer, readAuthority: { try peer.authority($0) },
            clock: clock, recordID: { _ in app.recordID }, mutationAdmission: admission)
        self.adapter = adapter
        crud = ManualProfilePortalCrud(portal: adapter, clock: clock)
    }

    func inventory() async throws -> ManualProfilePortalCrud.Inventory {
        try await crud.list(session: read.lease, deadline: deadline)
    }

    func specification() throws -> PortalProfileSpecification {
        try PortalProfileSpecification(appIDKey: app.key, certificateKeys: [certificate.key], deviceKeys: [],
            appGroupKeys: [], bundleIdentifier: app.bundleIdentifier,
            name: PortalDisplayName(rawValue: "PRIVATE-PROFILE-NAME"),
            approvedEntitlements: ProvisioningEntitlements(entries: []))
    }

    func deletions() async throws -> [ManualProfilePortalCrud.Change] {
        var result: [ManualProfilePortalCrud.Change] = []
        for profile in profiles { result.append(try await change(.removeProfile(key: profile.key), policy: .edit)) }
        return result
    }

    func change(_ mutation: PortalMutation, policy: PortalObservedPolicy) async throws -> ManualProfilePortalCrud.Change {
        let key: PortalResourceKey
        switch mutation {
        case .createProfile(let selected, _), .updateProfile(let selected, _), .removeProfile(let selected):
            key = selected
        default:
            throw PortalTransportFailure.make(.invalidInput)
        }
        let scope = write.lease.scope
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        func build(_ prior: ByStoreDomain.SHA256Digest) throws -> ManualProfilePortalCrud.Change {
            let command = try PortalCommand(scope: scope, operation: operation, effectID: effectID, mutation: mutation,
                preconditions: [PortalResourcePrecondition(key: key, expectedRevision: nil)],
                expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: policy)
            let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
                planVersion: OperationPlanVersion(revision: 1, digest: digest), kind: .portalMutation, scope: scope.scope,
                generations: scope.generations, subjectIDs: [.team(team), key.evidenceSubject], desiredDigest: digest,
                priorDigest: prior, deadline: deadline, requiresObservation: true)
            return ManualProfilePortalCrud.Change(command: command, effect: effect)
        }
        let draft = try build(digest)
        let observed = try await peer.inspect(draft.command, effect: draft.effect, authority: write)
        let request = try SideSignPortalMutations.request(for: draft.command, effect: draft.effect, authority: write,
                                                         facts: observed.facts, now: clock.now())
        return try build(observed.digest(submission: request, command: draft.command))
    }

    /// The parser fixture contains a CMS data attachment and an empty signer set.
    /// No test treats these bytes as verified or usable for signing.
    func container(team: String? = nil, uuid: String? = nil) throws -> Data {
        let uuid = try uuid ?? XCTUnwrap(profiles[0].profileUUID).uuidString
        let payload = try PropertyListSerialization.data(fromPropertyList: [
            "UUID": uuid, "TeamIdentifier": [team ?? self.team.appleTeamID.rawValue], "Name": "PRIVATE-PLIST"
        ], format: .binary, options: 0)
        func tlv(_ tag: UInt8, _ content: Data) -> Data {
            let length = content.count
            precondition(length < 65_536)
            let header: [UInt8]
            if length < 128 { header = [tag, UInt8(length)] }
            else if length < 256 { header = [tag, 0x81, UInt8(length)] }
            else { header = [tag, 0x82, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)] }
            return Data(header) + content
        }
        func oid(_ suffix: UInt8) -> Data {
            tlv(0x06, Data([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x07, suffix]))
        }
        let body = tlv(0x30, oid(1) + tlv(0xa0, tlv(0x04, payload)))
        let signedData = tlv(0x30, Data([0x02, 0x01, 0x01, 0x31, 0x00]) + body + Data([0x31, 0x00]))
        return tlv(0x30, oid(2) + tlv(0xa0, signedData))
    }
}

private final class ProfileCRUDClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 1

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: ticks) } }
    func expire() { lock.withLock { ticks = 21 } }
}

/// All reads, consent and effects are controlled fixtures. No credential lookup
/// or network request is part of the test plan.
private final class ProfileCRUDPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    enum ReadAction { case none, cancel, expire, changeAuthority }

    private let readAuthority: PortalReadAuthority
    private let writeAuthority: PortalReadAuthority
    private let clock: ProfileCRUDClock
    private let profiles: [PortalProfileDescriptor]
    private let app: PortalAppIDDescriptor
    private let certificate: PortalCertificateDescriptor
    private let digest: ByStoreDomain.SHA256Digest
    private let lock = NSLock()
    private var readRequests: [PortalWireRequest] = []
    private var submissions: [PortalWireRequest] = []
    private var decisions: [PortalMutationDisclosure] = []
    private var readFailure: FailureCode?
    private var download: Data = Data()
    private var downloadResource: String?
    private var downloadUUID: String?
    private var readAction: ReadAction = .none
    private var changedAuthority = false
    private var denied: PortalResourceKey?
    private var lost: PortalResourceKey?

    init(read: PortalReadAuthority, write: PortalReadAuthority, clock: ProfileCRUDClock, profiles: [PortalProfileDescriptor],
         app: PortalAppIDDescriptor, certificate: PortalCertificateDescriptor, digest: ByStoreDomain.SHA256Digest) {
        readAuthority = read
        writeAuthority = write
        self.clock = clock
        self.profiles = profiles
        self.app = app
        self.certificate = certificate
        self.digest = digest
    }

    var requests: [PortalWireRequest] { lock.withLock { readRequests } }
    var sent: [PortalWireRequest] { lock.withLock { submissions } }
    var disclosures: [PortalMutationDisclosure] { lock.withLock { decisions } }

    func setReadFailure(_ failure: FailureCode?) { lock.withLock { readFailure = failure } }
    func setDenied(_ key: PortalResourceKey) { lock.withLock { denied = key } }
    func setLost(_ key: PortalResourceKey) { lock.withLock { lost = key } }
    func actAfterRead(_ action: ReadAction) { lock.withLock { readAction = action } }
    func setDownload(_ bytes: Data, remoteID: String? = nil, uuid: String? = nil) {
        lock.withLock {
            download = bytes
            downloadResource = remoteID
            downloadUUID = uuid
        }
    }

    func authority(_ lease: SessionLease) throws -> PortalReadAuthority {
        if lease == writeAuthority.lease { return writeAuthority }
        guard lease == readAuthority.lease else { throw PortalTransportFailure.make(.staleGeneration) }
        if lock.withLock({ changedAuthority }) {
            return PortalReadAuthority(lease: lease, configuration: ConfigurationRevision(rawValue: 1), program: .free)
        }
        return readAuthority
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == readAuthority.lease else { throw PortalTransportFailure.make(.userRejected) }
        let route = request.url.lastPathComponent
        let response = try lock.withLock {
            readRequests.append(request)
            if let readFailure { throw PortalTransportFailure.make(readFailure) }
            switch route {
            case "listProvisioningProfiles.action":
                let rows = try profiles.map { profile in [
                    "provisioningProfileId": profile.key.resourceID.rawValue,
                    "UUID": try XCTUnwrap(profile.profileUUID).uuidString,
                    "dateExpire": "2029-01-02T03:04:05Z",
                    "appId": ["identifier": app.bundleIdentifier.rawValue],
                ] }
                return try JSONSerialization.data(withJSONObject: ["resultCode": 0, "provisioningProfiles": rows])
            case "downloadProvisioningProfile.action":
                var profile = ["encodedProfile": download.base64EncodedString()]
                profile["provisioningProfileId"] = downloadResource
                profile["UUID"] = downloadUUID
                return try JSONSerialization.data(withJSONObject: ["resultCode": 0, "provisioningProfile": profile])
            default:
                throw PortalTransportFailure.make(.invalidInput)
            }
        }
        switch lock.withLock({ readAction }) {
        case .none: break
        case .expire: clock.expire()
        case .cancel: withUnsafeCurrentTask { $0?.cancel() }
        case .changeAuthority: lock.withLock { changedAuthority = true }
        }
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: response, complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let key = try XCTUnwrap(command.resourceKeys.first)
        let route: SideSignPortalMutationRoute
        let state: PortalResourceRevisionObservation.State
        var facts = [app.key: PortalResource.appID(app), certificate.key: .certificate(certificate)]
        switch command.mutation {
        case .createProfile:
            state = .absent
            route = command.observedPolicy == .profileGeneration ? .generateTeamProfile : .createProfile
        case .updateProfile, .removeProfile:
            state = .present(.unversioned)
            if case .updateProfile = command.mutation { route = .updateProfile } else { route = .deleteProfile }
            facts[key] = .profile(try XCTUnwrap(profiles.first { $0.key == key }))
        default:
            throw PortalTransportFailure.make(.invalidInput)
        }
        let time = Date(timeIntervalSince1970: 100)
        let snapshot = try PortalRevisionSnapshot(scope: command.scope,
            resources: [PortalResourceRevisionObservation(key: key, state: state)], observedAt: time)
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "profile.fixture.quota"), observedValue: 0,
            limit: 1, evidenceLevel: .independentlyObserved, observedAt: time)
        return PortalMutationObservation(authority: authority, route: route, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: facts, appGroupMembership: []), quota: route.requiresQuota ? quota : nil,
            dependentKeys: [], naturalKeyAbsent: state == .absent, requestID: RequestID(rawValue: UUID()),
            started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let allowed = lock.withLock {
            decisions.append(disclosure)
            return !disclosure.command.resourceKeys.contains(where: { $0 == denied })
        }
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: allowed ? .approve : .reject)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        let body = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any]
        let resourceID = body?["provisioningProfileId"] as? String
        let losesReply = lock.withLock { lost.map { $0.resourceID.rawValue == resourceID } ?? false }
        return PortalMutationSubmission(requestID: request.id) {
            self.lock.withLock { self.submissions.append(request) }
            return PortalMutationResponse {
                if losesReply { throw PortalTransportFailure.make(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest,
                command: PortalCommand, prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        let key = try XCTUnwrap(command.resourceKeys.first)
        if case .removeProfile = command.mutation {
            return PortalMutationReadback(resources: [PortalResourceResult(key: key, state: .absent)])
        }
        let specification: PortalProfileSpecification
        let created: PortalResourceKey?
        switch command.mutation {
        case .createProfile(_, let spec):
            specification = spec
            created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .profile, resourceID: "PRIVATE-CREATED")
        case .updateProfile(_, let spec): specification = spec; created = nil
        default: throw PortalTransportFailure.make(.invalidInput)
        }
        let profileID = ProfileID(digest: digest)
        let profile = try ProvisioningProfile(profileID: profileID, profileUUID: UUID(), accountTeam: key.accountTeam,
            bundlePattern: .exact(specification.bundleIdentifier.value), createdAt: Date(timeIntervalSince1970: 0),
            expiresAt: Date(timeIntervalSince1970: 200), certificateIDs: [try XCTUnwrap(certificate.certificateID)],
            deviceIdentifiers: [], appGroups: [], capabilities: [], entitlements: XCTUnwrap(specification.approvedEntitlements),
            signatureTrust: .cryptographicallyVerified,
            trustEvidence: ProfileTrustEvidence(profileID: profileID, evidenceLevel: .cryptographicallyVerified,
                                                verifiedAt: Date(timeIntervalSince1970: 100)))
        return PortalMutationReadback(resources: [PortalResourceResult(key: key,
            state: .present(version: .unversioned, stateDigest: digest), createdResource: created)], verifiedProfile: profile)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == writeAuthority.lease else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }
}
