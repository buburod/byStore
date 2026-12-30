import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

final class BSTPOR0005Tests: XCTestCase {
    func testInstalledMainOrExtensionReferenceRefusesDeletionBeforeDispatch() async throws {
        for extensionOnly in [false, true] {
            try await withFixture { f in
                let installed = try await f.installUsing(f.group.key, extensionOnly: extensionOnly)
                let removal = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
                await expect(.userRejected) { _ = try await f.apply(removal) }
                let cached = try await f.installedOwner.record(installed.installedApplicationID, scope: installed.scope,
                    generations: f.local.generations, deadline: f.deadline)
                XCTAssertEqual(cached, installed)
                let dispatch = try await f.store.readPortalMutation(removal.effect, schema: f.schema)
                XCTAssertNil(dispatch)
                XCTAssertTrue(f.peer.sent.isEmpty)
            }
        }
    }

    func testInstalledReferenceCommittedAfterConsentStillRefusesDeletion() async throws {
        try await withFixture { f in
            let removal = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
            f.peer.beforeNextHandoff { _ = try await f.installUsing(f.group.key, extensionOnly: true) }
            await expect(.userRejected) { _ = try await f.apply(removal) }
            let installed = try await f.local.read(f.installedOwner)
            XCTAssertEqual(installed?.extensions.first?.appGroups, [f.group.key.identity])
            let dispatch = try await f.store.readPortalMutation(removal.effect, schema: f.schema)
            XCTAssertNil(dispatch)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testUnrelatedInstalledReferenceDoesNotBlockExactGroupRemoval() async throws {
        try await withFixture { f in
            let installed = try await f.installUsing(f.group.key)
            let removal = try await f.change(.removeAppGroup(key: f.other.key), policy: .edit)
            let receipt = try await f.apply(removal)
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(receipt.resourceResults.map(\.key), [f.other.key])
            XCTAssertEqual(receipt.resourceResults.first?.state, .absent)
            let cached = try await f.installedOwner.record(installed.installedApplicationID, scope: installed.scope,
                generations: f.local.generations, deadline: f.deadline)
            XCTAssertEqual(cached, installed)
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    func testForgottenGroupReferenceRequiresProofOfDeviceRemoval() async throws {
        for removedFromDevice in [false, true] {
            try await withFixture { f in
                let installed = try await f.installUsing(f.group.key, extensionOnly: true)
                if removedFromDevice {
                    let event = try await f.local.completion(.remove, owner: f.installedOwner)
                    _ = try await f.installedOwner.commitOutcome(event,
                        installedState: f.local.observation(event, current: nil, prior: installed),
                        holds: [], recovery: f.local.eventResources)
                } else {
                    let selection = try SelectionContext(scope: installed.scope, selectedApplications: [
                        .installed(id: installed.installedApplicationID, key: installed.key, revision: installed.revision)
                    ], configurationRevision: .init(rawValue: 1), generations: f.local.generations,
                       interactionPolicy: .foreground, deadline: f.deadline)
                    let forget = try ForgetRecordIntent(selection: selection, operation: f.local.persistence.newOperation(),
                                                        wallDeadline: .init(instant: .distantFuture))
                    let request = forget.decision
                    let approval = try AppDecisionApproval(request: request,
                        answer: .init(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                                      generations: request.generations, choice: .approve))
                    _ = try await f.installedOwner.commitForgetRecord(forget, approval: approval)
                }
                let removal = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
                if removedFromDevice {
                    let receipt = try await f.apply(removal)
                    XCTAssertEqual(receipt.certainty, .confirmed)
                    XCTAssertEqual(receipt.resourceResults.map(\.state), [.absent])
                    XCTAssertEqual(f.peer.sent.count, 1)
                } else {
                    await expect(.unavailable) { _ = try await f.apply(removal) }
                    let dispatch = try await f.store.readPortalMutation(removal.effect, schema: f.schema)
                    XCTAssertNil(dispatch)
                    XCTAssertTrue(f.peer.sent.isEmpty)
                }
            }
        }
    }

    func testListCreateAndRenamePreserveExactKeyWithoutGrantingContainerAccess() async throws {
        try await withFixture { f in
            let snapshot = try await f.list()
            XCTAssertEqual(snapshot.scope, f.read.lease.scope)
            XCTAssertEqual(snapshot.resources.map(\.key), [f.group.key, f.other.key])
            XCTAssertFalse(String(reflecting: snapshot).contains("PRIVATE-"))
            XCTAssertTrue(f.peer.sent.isEmpty)

            let id = try PortalGroupIdentifier(rawValue: "group.example.private.new")
            let key = try PortalResourceKey(accountTeam: f.group.key.accountTeam, kind: .appGroup, resourceID: id.rawValue)
            let create = try await f.change(.createAppGroup(key: key, identifier: id,
                name: PortalDisplayName(rawValue: "PRIVATE-NEW")), policy: .create)
            let created = try await f.apply(create)
            XCTAssertEqual(created.certainty, .confirmed)
            XCTAssertEqual(f.peer.sent.last?.url.lastPathComponent, "addApplicationGroup.action")
            XCTAssertEqual(created.resourceResults.first?.createdResource?.kind, .appGroup)

            let name = try PortalDisplayName(rawValue: "PRIVATE-RENAME")
            let rename = try await f.change(.updateAppGroup(key: f.group.key, identifier: nil, name: name), policy: .edit)
            let receipt = try await f.apply(rename)
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(f.peer.sent.last?.url.lastPathComponent, "updateApplicationGroup.action")
            let wire = try XCTUnwrap(f.peer.sent.last)
            let fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: wire.body, format: nil) as? [String: Any])
            XCTAssertEqual(fields["applicationGroup"] as? String, f.group.key.resourceID.rawValue)
            XCTAssertEqual(fields["identifier"] as? String, f.group.identifier.rawValue)
            XCTAssertEqual(fields["name"] as? String, name.rawValue)
            let replacement = try await f.change(.updateAppGroup(key: f.group.key, identifier: id, name: name), policy: .edit)
            await expect(.invalidInput) { _ = try await f.apply(replacement) }
            XCTAssertEqual(f.peer.sent.count, 2)
        }
    }

    func testMalformedListAndStaleRemovalPreserveCurrentGroup() async throws {
        try await withFixture { f in
            let initial = try await f.list()
            f.peer.malformedNextList()
            await expect(.integrityFailure) { _ = try await f.list() }
            let unchanged = try await f.list()
            XCTAssertEqual(unchanged.resources, initial.resources)

            let stale = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
            let name = try PortalDisplayName(rawValue: "PRIVATE-CURRENT-NAME")
            let rename = try await f.change(.updateAppGroup(key: f.group.key, identifier: nil, name: name), policy: .edit)
            let renamed = try await f.apply(rename)
            XCTAssertEqual(renamed.certainty, .confirmed)
            await expect(.staleGeneration) { _ = try await f.apply(stale) }
            let current = try await f.list()
            guard case .appGroup(let group)? = current.resources.first(where: { $0.key == f.group.key }) else {
                return XCTFail("Expected the current group")
            }
            XCTAssertEqual(group.displayName, name)
            XCTAssertEqual(f.peer.sent.count, 1)
            let dispatch = try await f.store.readPortalMutation(stale.effect, schema: f.schema)
            XCTAssertNil(dispatch)
        }
    }

    func testUncertainRemoteDeletionKeepsExactReceiptAndRequiresReconciliationAfterRestart() async throws {
        try await withFixture { f in
            f.peer.loseReply()
            let removal = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
            let unknown = try await f.apply(removal)
            XCTAssertTrue(unknown.requiresReconciliation)
            XCTAssertEqual(unknown.effectID, removal.effect.effectID)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected to reopen the same ledger") }
            let replay = try await f.apply(removal)
            XCTAssertEqual(replay, unknown)
            XCTAssertEqual(f.peer.sent.count, 1)
        }
    }

    func testCancellationExpiredAndFailedWriterCannotRemoveGroup() async throws {
        try await withFixture { f in
            let removal = try await f.change(.removeAppGroup(key: f.group.key), policy: .edit)
            await f.store.armFaultForTesting(.diskFullBeforeSave)
            await expect(.persistenceFailure) { _ = try await f.apply(removal) }
            f.peer.cancelOnPreparation()
            let child = Task { try await f.apply(removal) }
            await expect(.cancelled) { _ = try await child.value }
            let expired = MonotonicDeadline(instant: f.local.clock.now())
            await expect(.deadlineExceeded) { _ = try await f.list(deadline: expired) }
            let receipt = try await f.store.readPortalMutation(removal.effect, schema: f.schema)
            XCTAssertNil(receipt)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    private func withFixture(_ body: (ManualGroupFixture) async throws -> Void) async throws {
        let f = try await ManualGroupFixture.open()
        defer { f.local.persistence.cleanup() }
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
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error type \(type(of: error))", file: file, line: line)
        }
    }
}

private struct ManualGroupFixture: Sendable {
    struct Change {
        let command: PortalCommand
        let effect: EffectIntent
    }

    let local: InstalledRepositoryFixture
    let store: PrivateStore
    let schema: StoreSchema
    let installedOwner: AppManagementRepository
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let group: PortalAppGroupDescriptor
    let other: PortalAppGroupDescriptor
    let peer: ManualGroupPeer
    let manager: ManualAppGroupManagement
    let digest: ByStoreDomain.SHA256Digest
    var deadline: MonotonicDeadline { local.deadline }

    static func open() async throws -> Self {
        let local = try InstalledRepositoryFixture()
        do {
            let installation = local.persistence.installation
            let team = AccountTeamKey(accountID: try XCTUnwrap(local.scope.accountID),
                                      appleTeamID: try XCTUnwrap(local.scope.teamID))
            let scope = try AccountTeamScope(installationID: installation, accountID: team.accountID,
                accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
                teamID: team.appleTeamID, teamGeneration: .init(rawValue: 1))
            let reference = SessionReference(sessionID: .init(rawValue: UUID()), accountID: team.accountID,
                accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
                providerPolicy: try ProviderPolicyReference(providerID: .init(rawValue: "fixture"), revision: .init(rawValue: 1)))
            let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
                scope: try Scope(installationID: installation, accountID: team.accountID),
                generations: ContextGenerations(account: scope.generations.account, session: scope.generations.session),
                protectionClass: .accountCredential)
            func authority(_ purpose: ApplePurpose) throws -> PortalReadAuthority {
                try PortalReadAuthority(lease: SessionLease(leaseID: UUID(), reference: reference, scope: scope,
                    purpose: purpose, credentialReference: credentials, deadline: local.deadline, issuedAt: local.clock.now()),
                    configuration: .init(rawValue: 0), program: .free)
            }
            func makeGroup(_ suffix: String) throws -> PortalAppGroupDescriptor {
                try PortalAppGroupDescriptor(key: PortalResourceKey(accountTeam: team, kind: .appGroup, resourceID: "PRIVATE-\(suffix)"),
                    identifier: PortalGroupIdentifier(rawValue: "group.example.private.\(suffix)"),
                    displayName: PortalDisplayName(rawValue: "PRIVATE-GROUP-\(suffix)"), version: .unversioned)
            }
            let group = try makeGroup("first")
            let other = try makeGroup("second")
            let read = try authority(.portalRead)
            let write = try authority(.portalMutation)
            let schema = try StoreSchema(id: local.persistence.schemaID, version: PrivateStore.portalMutationWriterSchemaVersion,
                                         minimumReadableVersion: 1)
            let digest = try local.digest(7)
            let store = try await local.open(version: schema.version)
            let installedOwner = try AppManagementRepository(store: store, schema: schema, installationID: installation,
                generations: local.fence, clock: local.clock)
            let peer = ManualGroupPeer(read: read.lease, write: write.lease, clock: local.clock,
                                       groups: [group, other], digest: digest)
            let admission = ScopedPortalMutationAdmission(store: store, schema: schema,
                configurationScope: try SettingScope(installationID: installation), exchange: peer, fence: peer, clock: local.clock)
            let adapter = SideSignPortalAdapter(transport: peer,
                readAuthority: { lease in
                    if lease == read.lease { return read }
                    if lease == write.lease { return write }
                    throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
                }, clock: local.clock, recordID: { _ in throw PortalTransportFailure.make(.invalidInput) },
                mutationAdmission: admission)
            return Self(local: local, store: store, schema: schema, installedOwner: installedOwner,
                        read: read, write: write, group: group, other: other, peer: peer,
                        manager: ManualAppGroupManagement(portal: adapter), digest: digest)
        } catch {
            local.persistence.cleanup()
            throw error
        }
    }

    func installUsing(_ group: PortalResourceKey, extensionOnly: Bool = false) async throws -> InstalledApplicationRecord {
        let path = try BundleRelativePath(rawValue: "Payload/Private.app")
        let extensions = extensionOnly ? [try InstalledExtensionRecord(
            path: BundleRelativePath(rawValue: "Payload/Private.app/PlugIns/Private.appex"),
            parentPath: path, originalBundleID: .init(rawValue: "example.private.original.extension"),
            effectiveBundleID: .init(rawValue: "example.private.slot.extension"), appGroups: [group.identity])] : []
        let record = try InstalledApplicationRecord(installedApplicationID: local.installedID, key: local.key,
            revision: .init(rawValue: 1), scope: local.scope, mainBundlePath: path,
            originalMainBundleID: .init(rawValue: "example.private.original"), extensions: extensions,
            appGroups: extensionOnly ? [] : [group.identity], profileBindings: [], version: "PrivatePackageVersion",
            installedAt: local.date, activity: .active, evidence: .init(level: .independentlyObserved))
        let event = try await local.completion(.install, owner: installedOwner)
        _ = try await installedOwner.commitOutcome(event, installedState: local.observation(event, current: record),
            holds: [], recovery: local.eventResources)
        return record
    }

    func list(deadline: MonotonicDeadline? = nil) async throws -> PortalSnapshot {
        try await manager.list(page: PortalPageRequest(), session: read.lease, deadline: deadline ?? self.deadline)
    }

    func apply(_ change: Change) async throws -> PortalReceipt {
        try await manager.apply(change.command, effect: change.effect, session: write.lease)
    }

    func change(_ mutation: PortalMutation, policy: PortalObservedPolicy) async throws -> Change {
        let key: PortalResourceKey
        switch mutation {
        case .createAppGroup(let target, _, _), .updateAppGroup(let target, _, _), .removeAppGroup(let target):
            key = target
        default:
            throw PortalTransportFailure.make(.invalidInput)
        }
        let scope = write.lease.scope
        let operation = OperationIdentity(operationID: .init(rawValue: UUID()), attemptID: .init(rawValue: UUID()))
        let effectID = EffectID(rawValue: UUID())
        func build(_ prior: ByStoreDomain.SHA256Digest) throws -> Change {
            let command = try PortalCommand(scope: scope, operation: operation, effectID: effectID, mutation: mutation,
                preconditions: [PortalResourcePrecondition(key: key, expectedRevision: nil)],
                expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: policy)
            let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
                planVersion: .init(revision: 1, digest: digest), kind: .portalMutation, scope: scope.scope,
                generations: scope.generations, subjectIDs: [.team(key.accountTeam), key.evidenceSubject],
                desiredDigest: digest, priorDigest: prior, deadline: deadline, requiresObservation: true)
            return Change(command: command, effect: effect)
        }
        let draft = try build(digest)
        let observed = try await peer.inspect(draft.command, effect: draft.effect, authority: write)
        let request = try SideSignPortalMutations.request(for: draft.command, effect: draft.effect, authority: write,
                                                         facts: observed.facts, now: local.clock.now())
        return try build(observed.digest(submission: request, command: draft.command))
    }
}

private final class ManualGroupPeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    private let read: SessionLease
    private let write: SessionLease
    private let clock: ArtifactRepositoryClock
    private let digest: ByStoreDomain.SHA256Digest
    private let lock = NSLock()
    private var groups: [PortalAppGroupDescriptor]
    private var sends: [PortalWireRequest] = []
    private var lose = false
    private var cancel = false
    private var malformedList = false
    private var beforeHandoff: (@Sendable () async throws -> Void)?

    init(read: SessionLease, write: SessionLease, clock: ArtifactRepositoryClock,
         groups: [PortalAppGroupDescriptor], digest: ByStoreDomain.SHA256Digest) {
        self.read = read
        self.write = write
        self.clock = clock
        self.groups = groups
        self.digest = digest
    }

    var sent: [PortalWireRequest] { lock.withLock { sends } }
    func loseReply() { lock.withLock { lose = true } }
    func cancelOnPreparation() { lock.withLock { cancel = true } }
    func malformedNextList() { lock.withLock { malformedList = true } }
    func beforeNextHandoff(_ body: @escaping @Sendable () async throws -> Void) { lock.withLock { beforeHandoff = body } }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == read, request.url.lastPathComponent == "listApplicationGroups.action" else {
            throw PortalTransportFailure.make(.userRejected)
        }
        let body = try lock.withLock {
            if malformedList {
                malformedList = false
                return Data(#"{"resultCode":0,"applicationGroupList":"PRIVATE-INVALID-ROWS"}"#.utf8)
            }
            let rows = groups.map { [
                "applicationGroup": $0.key.resourceID.rawValue, "identifier": $0.identifier.rawValue,
                "name": $0.displayName.rawValue,
            ] }
            return try JSONSerialization.data(withJSONObject: ["resultCode": 0, "applicationGroupList": rows])
        }
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: body, complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let route: SideSignPortalMutationRoute
        switch command.mutation {
        case .createAppGroup: route = .addAppGroup
        case .updateAppGroup: route = .updateAppGroup
        case .removeAppGroup: route = .deleteAppGroup
        default: throw PortalTransportFailure.make(.invalidInput)
        }
        let resources = lock.withLock { Dictionary(uniqueKeysWithValues: groups.map { ($0.key, PortalResource.appGroup($0)) }) }
        let observations = command.resourceKeys.map {
            PortalResourceRevisionObservation(key: $0, state: resources[$0] == nil ? .absent : .present(.unversioned))
        }
        let time = Date(timeIntervalSince1970: 100)
        let snapshot = try PortalRevisionSnapshot(scope: command.scope, resources: observations, observedAt: time)
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "fixture.group.quota"),
            observedValue: 2, limit: 10, evidenceLevel: .independentlyObserved, observedAt: time)
        return PortalMutationObservation(authority: authority, route: route, snapshot: snapshot,
            facts: SideSignPortalMutationFacts(resources: resources, appGroupMembership: nil), quota: route.requiresQuota ? quota : nil,
            dependentKeys: [], naturalKeyAbsent: route == .addAppGroup,
            requestID: .init(rawValue: UUID()), started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                              generations: request.generations, choice: .approve)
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
        case .createAppGroup(let key, let identifier, let name):
            let created = try PortalResourceKey(accountTeam: key.accountTeam, kind: .appGroup, resourceID: "PRIVATE-SERVER-GROUP")
            let row = try PortalAppGroupDescriptor(key: created, identifier: identifier, displayName: name, version: .unversioned)
            lock.withLock { groups.append(row) }
            return PortalMutationReadback(resources: [PortalResourceResult(key: key,
                state: .present(version: .unversioned, stateDigest: digest), createdResource: created)])
        case .updateAppGroup(let key, nil, let name?):
            try lock.withLock {
                let index = try XCTUnwrap(groups.firstIndex { $0.key == key })
                groups[index] = try PortalAppGroupDescriptor(key: key, identifier: groups[index].identifier,
                                                             displayName: name, version: .unversioned)
            }
            return PortalMutationReadback(resources: [PortalResourceResult(key: key,
                state: .present(version: .unversioned, stateDigest: digest))])
        case .removeAppGroup(let key):
            lock.withLock { groups.removeAll { $0.key == key } }
            return PortalMutationReadback(resources: [PortalResourceResult(key: key, state: .absent)])
        default:
            throw PortalTransportFailure.make(.invalidInput)
        }
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease,
        _ body: @Sendable () async throws -> Result) async throws -> Result {
        guard session == write else { throw PortalTransportFailure.make(.staleGeneration) }
        let hook = lock.withLock {
            let hook = beforeHandoff
            beforeHandoff = nil
            return hook
        }
        try await hook?()
        return try await body()
    }
}
