import Foundation
import XCTest
@_spi(PortalTransport) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0004Tests: XCTestCase {
    func testInventoryReportsFullCountAndOnlyObservedExpiry() async throws {
        let f = try AppIdFixture(appCount: 101)
        let inventory = try await f.inventory()
        XCTAssertEqual(inventory.registeredCount, 101)
        XCTAssertEqual(inventory.items.map(\.descriptor.key), f.apps.map(\.key))
        XCTAssertEqual(inventory.items.first?.expiresAt, f.expiration)
        XCTAssertNil(inventory.items.last?.expiresAt)
        XCTAssertEqual(inventory.scope, f.read.lease.scope)
        XCTAssertEqual(f.peer.reads, 1)
        XCTAssertFalse(String(reflecting: inventory).contains("PRIVATE-"))
        XCTAssertFalse(String(reflecting: inventory.items[0]).contains("PRIVATE-"))
    }

    func testBadExpiryPreservesLastGoodAndForeignSessionCannotReadIt() async throws {
        let f = try AppIdFixture(appCount: 101)
        let inventory = try await f.inventory()
        f.peer.setMalformedExpiry()
        await expect(.integrityFailure) { _ = try await f.inventory() }
        let query = try PortalQuery(scope: inventory.scope, kind: .appID,
                                    page: PortalPageRequest(offset: 50), deadline: f.deadline)
        let page = try await f.adapter.resources(query, session: f.read.lease)
        XCTAssertEqual(page.revision, inventory.revision)
        let foreign = try AppIdFixture()
        await expect(.staleGeneration) { _ = try await f.manager.list(session: foreign.read.lease, deadline: f.deadline) }
        XCTAssertEqual(f.peer.reads, 2)
        XCTAssertTrue(f.peer.sent.isEmpty)
    }

    func testCreationAndDeletionsAreExactJournaledEffectsWithProgramDisclosure() async throws {
        for program in [AppleDeveloperProgram.free, .paid] {
            try await withStore(program: program) { f in
                let inventory = try await f.inventory()
                let bundle = try PortalBundleIdentifier(rawValue: "example.private.new")
                let created = try await f.change(.registerAppID(key: f.key(.appID, bundle.rawValue), bundleID: bundle,
                    name: PortalDisplayName(rawValue: "PRIVATE-NAME-NEW"), capabilities: []), policy: .create)
                let receipt = try await f.apply(created)
                XCTAssertEqual(receipt.certainty, .confirmed)
                XCTAssertNotNil(receipt.resourceResults.first?.createdResource)
                XCTAssertEqual(f.peer.sent.last?.url.lastPathComponent, "addAppId.action")
                XCTAssertNil(f.peer.disclosures.last?.appIdDeletionImpact)

                let removed = try await f.change(.removeAppID(key: f.apps[0].key), policy: .edit)
                f.peer.setConsent(.reject)
                await expect(.userRejected) { _ = try await f.apply(removed) }
                XCTAssertEqual(f.peer.sent.count, 1)
                let decision = try XCTUnwrap(f.peer.disclosures.last)
                XCTAssertTrue(decision.requiresDestructiveConsent)
                XCTAssertEqual(decision.program, program)
                XCTAssertEqual(decision.decision.choices, [.approve, .reject])
                switch (program, decision.appIdDeletionImpact) {
                case (.free, .freeAccountReservation), (.paid, .paidAccountRemoval): break
                default: XCTFail("The authenticated membership determines the warning")
                }
                f.peer.setConsent(.approve)
                let deletion = try await f.apply(removed)
                XCTAssertEqual(deletion.resourceResults.first?.state, .absent)
                XCTAssertEqual(f.peer.sent.last?.url.lastPathComponent, "deleteAppId.action")
                let stored = try await f.store.readPortalMutation(removed.effect, schema: f.schema)
                XCTAssertEqual(stored?.status, .confirmed)
                XCTAssertEqual(stored?.claim.effectID, removed.effect.effectID)
                let refreshed = try await f.inventory()
                XCTAssertNotEqual(refreshed.revision, inventory.revision)
            }
        }
    }

    func testMissingCompleteGroupMembershipRefusesWriteAndDeltasPreserveOtherGroups() async throws {
        try await withStore { f in
            let app = f.apps[0].key
            let add = try await f.change(.associateAppGroup(appID: app, appGroup: f.otherGroup.key), policy: .relationship)
            f.peer.setMembership(nil)
            await expect(.unavailable) { _ = try await f.apply(add) }
            XCTAssertTrue(f.peer.sent.isEmpty)
            f.peer.setMembership([f.group.key])
            let associated = try await f.apply(add)
            XCTAssertEqual(associated.certainty, .confirmed)
            let additions = try f.groupIDs()
            XCTAssertEqual(additions, [f.group.key.resourceID.rawValue, f.otherGroup.key.resourceID.rawValue].sorted())
            let remove = try await f.change(.dissociateAppGroup(appID: app, appGroup: f.group.key), policy: .relationship)
            let dissociated = try await f.apply(remove)
            XCTAssertEqual(dissociated.certainty, .confirmed)
            let remaining = try f.groupIDs()
            XCTAssertEqual(remaining, [f.otherGroup.key.resourceID.rawValue])
            XCTAssertEqual(f.peer.sent.count, 2)
        }
    }

    func testUnknownDeletionSurvivesReopeningWithoutRedispatch() async throws {
        try await withStore { f in
            let change = try await f.change(.removeAppID(key: f.apps[0].key), policy: .edit)
            f.peer.loseReply()
            let uncertain = try await f.apply(change)
            XCTAssertTrue(uncertain.requiresReconciliation)
            XCTAssertEqual(uncertain.effectID, change.effect.effectID)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected to reopen the same ledger") }
            let replay = try await f.apply(change)
            XCTAssertEqual(replay, uncertain)
            let alternative = try await f.change(.removeAppID(key: f.apps[0].key), policy: .edit)
            await expect(.staleGeneration) { _ = try await f.apply(alternative) }
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    func testStorageRefusalAndCancellationBeforeHandoffHaveNoEffect() async throws {
        try await withStore { f in
            let target = try await f.change(.removeAppID(key: f.apps[0].key), policy: .edit)
            await f.store.armFaultForTesting(.diskFullBeforeSave)
            await expect(.persistenceFailure) { _ = try await f.apply(target) }
            XCTAssertTrue(f.peer.sent.isEmpty)
            f.peer.cancelOnPreparation()
            let cancelled = Task { try await f.apply(target) }
            await expect(.cancelled) { _ = try await cancelled.value }
            let record = try await f.store.readPortalMutation(target.effect, schema: f.schema)
            XCTAssertNil(record)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testLateCancellationAndExpiryPreventInventoryDelivery() async throws {
        for failure in [FailureCode.cancelled, .deadlineExceeded] {
            let f = try AppIdFixture()
            f.peer.interruptAfterRead(failure)
            let read = Task { try await f.inventory() }
            await expect(failure) { _ = try await read.value }
            XCTAssertEqual(f.peer.reads, 1)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    private func withStore(program: AppleDeveloperProgram = .free,
                           _ body: (AppIdFixture) async throws -> Void) async throws {
        let f = try AppIdFixture(program: program)
        do {
            guard case .ready = try await f.store.open(f.schema) else { throw PortalTransportFailure.make(.unavailable) }
            try await body(f)
            try await f.store.close()
            try FileManager.default.removeItem(at: f.root)
        } catch {
            try? await f.store.close()
            try? FileManager.default.removeItem(at: f.root)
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
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type \(type(of: error))", file: file, line: line)
        }
    }
}

private struct AppIdFixture: Sendable {
    struct Change: Sendable {
        let command: PortalCommand
        let effect: EffectIntent
    }

    let team: AccountTeamKey
    let apps: [PortalAppIDDescriptor]
    let group: PortalAppGroupDescriptor
    let otherGroup: PortalAppGroupDescriptor
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let root: URL
    let schema: StoreSchema
    let store: PrivateStore
    let peer: AppIdPeer
    let adapter: SideSignPortalAdapter
    let manager: ManualAppIdManagement
    let digest: ByStoreDomain.SHA256Digest
    let clock: AppIdClock
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20))
    let expiration = Date(timeIntervalSince1970: 1_892_000_000)

    init(program: AppleDeveloperProgram = .free, appCount: Int = 1) throws {
        let team = AccountTeamKey(accountID: AccountID(rawValue: UUID()), appleTeamID: AppleTeamID(rawValue: "PRIVATE-TEAM-284"))
        self.team = team
        let scope = try AccountTeamScope(installationID: InstallationID(rawValue: UUID()), accountID: team.accountID,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            teamID: team.appleTeamID, teamGeneration: TeamGeneration(rawValue: 3))
        let clock = AppIdClock()
        self.clock = clock
        let deadline = self.deadline
        let reference = SessionReference(sessionID: SessionID(rawValue: UUID()), accountID: team.accountID,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "fixture"),
                revision: ProviderConfigurationRevision(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: scope.scope.installationID, accountID: team.accountID),
            generations: ContextGenerations(account: scope.generations.account, session: scope.generations.session),
            protectionClass: .accountCredential)
        func authority(_ purpose: ApplePurpose) throws -> PortalReadAuthority {
            let lease = try SessionLease(leaseID: UUID(), reference: reference, scope: scope, purpose: purpose,
                credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
            return PortalReadAuthority(lease: lease, configuration: ConfigurationRevision(rawValue: 0), program: program)
        }
        let read = try authority(.portalRead)
        let write = try authority(.portalMutation)
        self.read = read
        self.write = write
        let apps = try (0..<appCount).map { offset in
            try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: UUID()),
                key: PortalResourceKey(accountTeam: team, kind: .appID, resourceID: "PRIVATE-APP-\(offset)"),
                bundleIdentifier: PortalBundleIdentifier(rawValue: "example.private.app\(offset)"),
                displayName: PortalDisplayName(rawValue: "PRIVATE-NAME-\(offset)"), capabilities: [], appGroupKeys: [],
                version: .unversioned)
        }
        self.apps = apps
        func makeGroup(_ suffix: String) throws -> PortalAppGroupDescriptor {
            try PortalAppGroupDescriptor(key: PortalResourceKey(accountTeam: team, kind: .appGroup, resourceID: "PRIVATE-\(suffix)"),
                identifier: PortalGroupIdentifier(rawValue: "group.example.private.\(suffix)"),
                displayName: PortalDisplayName(rawValue: "PRIVATE-GROUP-\(suffix)"), version: .unversioned)
        }
        let group = try makeGroup("first")
        let otherGroup = try makeGroup("second")
        self.group = group
        self.otherGroup = otherGroup
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 4, count: 32))
        self.digest = digest

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("manual-app-id-" + UUID().uuidString)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: 27, minimumReadableVersion: 26)
        let store = PrivateStore(rootURL: root, installationID: scope.scope.installationID, clock: clock)
        self.root = root
        self.store = store
        self.schema = schema
        let peer = AppIdPeer(read: read, write: write, clock: clock, apps: apps, group: group, second: otherGroup,
                             expiry: expiration, digest: digest)
        self.peer = peer
        let admission = ScopedPortalMutationAdmission(store: store, schema: schema,
            configurationScope: try SettingScope(installationID: scope.scope.installationID),
            exchange: peer, fence: peer, clock: clock)
        let adapter = SideSignPortalAdapter(transport: peer,
            readAuthority: { lease in
                if lease == read.lease { return read }
                if lease == write.lease { return write }
                throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
            }, clock: clock, recordID: { try peer.recordID($0) }, mutationAdmission: admission)
        self.adapter = adapter
        manager = ManualAppIdManagement(portal: adapter)
    }

    func key(_ kind: AccountTeamResourceKind, _ id: String) throws -> PortalResourceKey {
        try PortalResourceKey(accountTeam: team, kind: kind, resourceID: id)
    }

    func inventory() async throws -> ManualAppIdManagement.Inventory {
        try await manager.list(session: read.lease, deadline: deadline)
    }

    func apply(_ change: Change) async throws -> PortalReceipt {
        try await manager.apply(change.command, effect: change.effect, session: write.lease)
    }

    func change(_ mutation: PortalMutation, policy: PortalObservedPolicy) async throws -> Change {
        let keys: [PortalResourceKey]
        switch mutation {
        case .registerAppID(let key, _, _, _), .removeAppID(let key): keys = [key]
        case .associateAppGroup(let key, let group), .dissociateAppGroup(let key, let group): keys = [key, group]
        default: throw PortalTransportFailure.make(.invalidInput)
        }
        let scope = write.lease.scope
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        func build(_ prior: ByStoreDomain.SHA256Digest) throws -> Change {
            let command = try PortalCommand(scope: scope, operation: operation, effectID: effectID, mutation: mutation,
                preconditions: keys.map { PortalResourcePrecondition(key: $0, expectedRevision: nil) },
                expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: policy)
            let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
                planVersion: OperationPlanVersion(revision: 1, digest: digest), kind: .portalMutation, scope: scope.scope,
                generations: scope.generations, subjectIDs: [.team(team)] + keys.map(\.evidenceSubject), desiredDigest: digest,
                priorDigest: prior, deadline: deadline, requiresObservation: true)
            return Change(command: command, effect: effect)
        }
        let draft = try build(digest)
        let observed = try await peer.inspect(draft.command, effect: draft.effect, authority: write)
        let request = try SideSignPortalMutations.request(for: draft.command, effect: draft.effect, authority: write,
                                                         facts: observed.facts, now: clock.now())
        return try build(observed.digest(submission: request, command: draft.command))
    }

    func groupIDs() throws -> [String] {
        let request = try XCTUnwrap(peer.sent.last)
        let body = try PropertyListSerialization.propertyList(from: request.body, format: nil) as? [String: Any]
        return try XCTUnwrap(body?["applicationGroups"] as? [String])
    }
}

private final class AppIdClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: time) } }
    func expire() { lock.withLock { time = 20 } }
}

private final class AppIdPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    private let readAuthority: PortalReadAuthority
    private let writeAuthority: PortalReadAuthority
    private let clock: AppIdClock
    private let group: PortalAppGroupDescriptor
    private let second: PortalAppGroupDescriptor
    private let expiry: Date
    private let digest: ByStoreDomain.SHA256Digest
    private let lock = NSLock()
    private var apps: [PortalAppIDDescriptor]
    private var membership: Set<PortalResourceKey>?
    private var listCount = 0
    private var sends: [PortalWireRequest] = []
    private var consentRequests: [PortalMutationDisclosure] = []
    private var consentChoice = DecisionChoice.approve
    private var malformedExpiry = false
    private var interruptRead: FailureCode?
    private var lose = false
    private var cancel = false

    init(read: PortalReadAuthority, write: PortalReadAuthority, clock: AppIdClock, apps: [PortalAppIDDescriptor],
         group: PortalAppGroupDescriptor, second: PortalAppGroupDescriptor, expiry: Date, digest: ByStoreDomain.SHA256Digest) {
        readAuthority = read
        writeAuthority = write
        self.clock = clock
        self.apps = apps
        self.group = group
        self.second = second
        self.expiry = expiry
        self.digest = digest
        membership = [group.key]
    }

    var reads: Int { lock.withLock { listCount } }
    var sent: [PortalWireRequest] { lock.withLock { sends } }
    var disclosures: [PortalMutationDisclosure] { lock.withLock { consentRequests } }

    func setConsent(_ choice: DecisionChoice) { lock.withLock { consentChoice = choice } }
    func setMalformedExpiry() { lock.withLock { malformedExpiry = true } }
    func setMembership(_ value: Set<PortalResourceKey>?) { lock.withLock { membership = value } }
    func loseReply() { lock.withLock { lose = true } }
    func cancelOnPreparation() { lock.withLock { cancel = true } }
    func interruptAfterRead(_ code: FailureCode) { lock.withLock { interruptRead = code } }
    func recordID(_ key: PortalResourceKey) throws -> PortalAppIDRecordID {
        try lock.withLock { try XCTUnwrap(apps.first { $0.key == key }).recordID }
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == readAuthority.lease, request.url.lastPathComponent == "listAppIds.action" else {
            throw PortalTransportFailure.make(.userRejected)
        }
        let (body, interrupt) = try lock.withLock {
            listCount += 1
            let rows = apps.enumerated().map { index, app in
                var row = [
                    "appIdId": app.key.resourceID.rawValue, "identifier": app.bundleIdentifier.rawValue,
                    "name": app.displayName.rawValue,
                ]
                if index == 0 { row["expirationDate"] = malformedExpiry ? "PRIVATE-INVALID-EXPIRY" : ISO8601DateFormatter().string(from: expiry) }
                return row
            }
            return (try JSONSerialization.data(withJSONObject: ["resultCode": 0, "appIds": rows]), interruptRead)
        }
        if interrupt == .cancelled { withUnsafeCurrentTask { $0?.cancel() } }
        if interrupt == .deadlineExceeded { clock.expire() }
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: body, complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let route: SideSignPortalMutationRoute
        switch command.mutation {
        case .registerAppID: route = .addAppID
        case .removeAppID: route = .deleteAppID
        case .associateAppGroup, .dissociateAppGroup: route = .replaceAppGroups
        default: throw PortalTransportFailure.make(.invalidInput)
        }
        let account = lock.withLock { (apps, membership) }
        var resources = [group.key: PortalResource.appGroup(group), second.key: .appGroup(second)]
        for app in account.0 { resources[app.key] = .appID(app) }
        let observations = command.resourceKeys.map {
            PortalResourceRevisionObservation(key: $0, state: resources[$0] == nil ? .absent : .present(.unversioned))
        }
        let time = Date(timeIntervalSince1970: 100)
        let snapshot = try PortalRevisionSnapshot(scope: command.scope, resources: observations, observedAt: time)
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "fixture.app.id.quota"),
            observedValue: 1, limit: 10, evidenceLevel: .independentlyObserved, observedAt: time)
        return PortalMutationObservation(authority: authority, route: route, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: resources, appGroupMembership: account.1),
            quota: route.requiresQuota ? quota : nil, dependentKeys: [], naturalKeyAbsent: route == .addAppID,
            requestID: RequestID(rawValue: UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let choice = lock.withLock {
            consentRequests.append(disclosure)
            return consentChoice
        }
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: choice)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        let flags = lock.withLock { (lose, cancel) }
        if flags.1 { withUnsafeCurrentTask { $0?.cancel() } }
        return PortalMutationSubmission(requestID: request.id) {
            self.lock.withLock { self.sends.append(request) }
            return PortalMutationResponse {
                if flags.0 { throw PortalTransportFailure.make(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        switch command.mutation {
        case .registerAppID(let key, let bundle, let name, let capabilities):
            let created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .appID, resourceID: "PRIVATE-SERVER-APP")
            let row = try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: UUID()), key: created,
                bundleIdentifier: bundle, displayName: name, capabilities: capabilities, appGroupKeys: [], version: .unversioned)
            lock.withLock { apps.append(row) }
            return PortalMutationReadback(resources: [PortalResourceResult(key: key,
                state: .present(version: .unversioned, stateDigest: digest), createdResource: created)])
        case .removeAppID(let key):
            lock.withLock { apps.removeAll { $0.key == key } }
            return PortalMutationReadback(resources: [PortalResourceResult(key: key, state: .absent)])
        case .associateAppGroup, .dissociateAppGroup:
            lock.withLock { membership = submission.appGroupMembership }
            let results = command.resourceKeys.map {
                PortalResourceResult(key: $0, state: .present(version: .unversioned, stateDigest: digest))
            }
            return PortalMutationReadback(resources: results, membership: submission.appGroupMembership)
        default:
            throw PortalTransportFailure.make(.invalidInput)
        }
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == writeAuthority.lease else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }
}
