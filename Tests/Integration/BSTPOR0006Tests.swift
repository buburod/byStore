import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0006Tests: XCTestCase {
    func testDisableInvalidatesAQueuedDevicePageAndReadsBackTheExactTarget() async throws {
        try await withFixture { f in
            let first = try await f.list(page: PortalPageRequest(limit: 1))
            let queuedPage = try XCTUnwrap(first.nextPage)
            let change = try await f.edit(.disableDevice(key: f.device.key))
            let receipt = try await f.apply(change)
            XCTAssertEqual(receipt.certainty, .confirmed)
            XCTAssertEqual(receipt.resourceResults.map(\.key), [f.device.key])
            await expect(.staleGeneration) { _ = try await f.list(page: queuedPage) }
            let fresh = try await f.list()
            XCTAssertNotEqual(fresh.revision, first.revision)
            let devices = fresh.resources.compactMap { resource -> PortalDeviceDescriptor? in
                guard case .device(let device) = resource else { return nil }
                return device
            }
            XCTAssertEqual(devices.first { $0.key == f.device.key }?.status, .disabled)
            XCTAssertEqual(devices.first { $0.key == f.other.key }?.status, .unknown)
            XCTAssertEqual(f.peer.sent.map(\.url.lastPathComponent), ["disableDevice.action"])
        }
    }

    func testRenamePreservesPortalAndPhysicalIdentityAndRequiresCurrentLease() async throws {
        try await withFixture { f in
            let name = try PortalDisplayName(rawValue: "PRIVATE-RENAMED")
            let change = try await f.edit(.updateDevice(key: f.device.key, identifier: nil, name: name))
            await expect(.staleGeneration) { _ = try await f.manager.apply(change.0, effect: change.1, session: f.read.lease) }
            XCTAssertTrue(f.peer.sent.isEmpty)
            let receipt = try await f.apply(change)
            XCTAssertEqual(receipt.certainty, .confirmed)
            let latest = try await f.list()
            guard case .device(let refreshed)? = latest.resources.first(where: { $0.key == f.device.key }) else {
                return XCTFail("Expected the same registered device")
            }
            XCTAssertEqual(refreshed.identifier, f.device.identifier)
            XCTAssertEqual(refreshed.displayName, name)
            XCTAssertEqual(f.peer.sent.map(\.url.lastPathComponent), ["updateDevice.action"])
            XCTAssertFalse(String(reflecting: latest).contains("PRIVATE-"))
        }
    }

    func testUnsupportedRemovalAndChangingTheDeviceNumberNeverSend() async throws {
        try await withFixture { f in
            let deletion = try f.command(.removeDevice(key: f.device.key), prior: f.digest)
            await expect(.unavailable) { _ = try await f.apply(deletion) }
            let replacement = try f.command(.updateDevice(key: f.device.key,
                identifier: PortalDeviceIdentifier(rawValue: "PRIVATE-DIFFERENT-DEVICE"), name: nil), prior: f.digest)
            await expect(.invalidInput) { _ = try await f.apply(replacement) }
            let record = try await f.store.readPortalMutation(deletion.1, schema: f.schema)
            XCTAssertNil(record)
            XCTAssertTrue(f.peer.sent.isEmpty)
            let lastGood = try await f.list()
            XCTAssertTrue(lastGood.resources.contains { $0.key == f.device.key })
        }
    }

    func testLostDisableReplyReopensTheExactReceiptAndNeverDispatchesTwice() async throws {
        try await withFixture { f in
            let snapshot = try await f.list(page: PortalPageRequest(limit: 1))
            let next = try XCTUnwrap(snapshot.nextPage)
            let change = try await f.edit(.disableDevice(key: f.device.key))
            f.peer.loseReply()
            let uncertain = try await f.apply(change)
            XCTAssertTrue(uncertain.requiresReconciliation)
            XCTAssertEqual(uncertain.operation, change.0.operation)
            await expect(.staleGeneration) { _ = try await f.list(page: next) }
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected durable recovery state") }
            let journal = try await f.store.readPortalMutation(change.1, schema: f.schema)
            XCTAssertEqual(journal?.claim.operation, change.0.operation)
            XCTAssertEqual(journal?.claim.effectID, change.1.effectID)
            let retry = try await f.apply(change)
            XCTAssertEqual(retry, uncertain)
            XCTAssertEqual(f.peer.sent.count, 1)
            XCTAssertFalse(String(reflecting: uncertain).contains("PRIVATE-"))
        }
    }

    func testCancellationAndExpiredReadDoNotPublishInventory() async throws {
        try await withFixture { f in
            let expired = MonotonicDeadline(instant: f.fixture.clock.now())
            await expect(.deadlineExceeded) { _ = try await f.list(deadline: expired) }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.list()
            }
            await expect(.cancelled) { _ = try await cancelled.value }
            XCTAssertEqual(f.peer.reads, 0)
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    func testReceiptFromAnotherAttemptCannotBeReboundToThisEdit() async throws {
        try await withFixture { f in
            let mutation = PortalMutation.disableDevice(key: f.device.key)
            let current = try f.command(mutation, prior: f.digest)
            let predecessor = OperationIdentity(operationID: current.0.operation.operationID,
                attemptID: .init(rawValue: UUID()), requestID: .init(rawValue: UUID()))
            let stale = try f.command(mutation, prior: f.digest, operation: predecessor, effectID: current.1.effectID)
            let metadata = EffectReceipt(operationID: stale.1.operationID, effectID: stale.1.effectID,
                scope: stale.1.scope, generations: stale.1.generations, subjectIDs: stale.1.subjectIDs,
                recordedAt: Date(timeIntervalSince1970: 100), certainty: .unknown,
                evidence: RedactedEvidence(level: .claim, expectedDigest: stale.1.desiredDigest))
            let receipt = try PortalReceipt(command: stale.0, effect: stale.1, effectReceipt: metadata, resourceResults: [])
            let original = f.manager.registration
            let manager = ManualDeveloperDeviceCrud(registration: DeviceRegistration(portal: StaleDeviceReceiptPort(receipt: receipt),
                store: original.store, clock: original.clock,
                verifiedDevice: original.verifiedDevice, requireCurrent: original.requireCurrent))
            await expect(.staleGeneration) {
                _ = try await manager.apply(current.0, effect: current.1, session: f.write.lease)
            }
            XCTAssertTrue(f.peer.sent.isEmpty)
        }
    }

    private func withFixture(_ body: (DeviceCrudFixture) async throws -> Void) async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let f = try await DeviceCrudFixture(fixture)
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

private struct StaleDeviceReceiptPort: DeviceRegistrationPortal {
    let receipt: PortalReceipt

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        receipt
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw PortalTransportFailure.make(.unavailable) }
    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        throw PortalTransportFailure.make(.unavailable)
    }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw PortalTransportFailure.make(.unavailable)
    }
    func registerDevice(_ command: PortalCommand, session: SessionLease, effect: EffectIntent,
                        device: SelectedRegistrationDevice) async throws -> PortalReceipt {
        throw PortalTransportFailure.make(.unavailable)
    }
}

private struct DeviceCrudFixture: Sendable {
    typealias Edit = (PortalCommand, EffectIntent)
    let fixture: ArtifactRepositoryFixture
    let store: PrivateStore
    let schema: StoreSchema
    let read: PortalReadAuthority
    let write: PortalReadAuthority
    let manager: ManualDeveloperDeviceCrud
    let device: PortalDeviceDescriptor
    let other: PortalDeviceDescriptor
    let peer: DeveloperDevicePeer
    let digest: ByStoreDomain.SHA256Digest

    init(_ fixture: ArtifactRepositoryFixture) async throws {
        self.fixture = fixture
        let accountID = AccountID(rawValue: UUID())
        let teamID = AppleTeamID(rawValue: "PRIVATE-TEAM")
        let team = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let scope = try AccountTeamScope(installationID: fixture.installation, accountID: accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
            teamID: teamID, teamGeneration: .init(rawValue: 3))
        let reference = SessionReference(sessionID: .init(rawValue: UUID()), accountID: accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: .init(rawValue: "fixture"), revision: .init(rawValue: 1)))
        let secret = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: fixture.installation, accountID: accountID),
            generations: ContextGenerations(account: scope.generations.account, session: scope.generations.session),
            protectionClass: .accountCredential)
        func authority(_ purpose: ApplePurpose) throws -> PortalReadAuthority {
            try PortalReadAuthority(lease: SessionLease(leaseID: UUID(), reference: reference, scope: scope,
                purpose: purpose, credentialReference: secret, deadline: fixture.deadline, issuedAt: fixture.clock.now()),
                configuration: .init(rawValue: 0), program: .free)
        }
        func descriptor(_ suffix: String) throws -> PortalDeviceDescriptor {
            try PortalDeviceDescriptor(key: PortalResourceKey(accountTeam: team, kind: .device, resourceID: "PRIVATE-ROW-\(suffix)"),
                identifier: PortalDeviceIdentifier(rawValue: "PRIVATE-DEVICE-\(suffix)"),
                displayName: PortalDisplayName(rawValue: "PRIVATE-NAME-\(suffix)"), status: .unknown, version: .unversioned)
        }
        let read = try authority(.portalRead)
        let write = try authority(.portalMutation)
        self.read = read
        self.write = write
        device = try descriptor("target")
        other = try descriptor("other")
        digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 4, count: 32))
        schema = try StoreSchema(id: fixture.schemaID, version: PrivateStore.portalMutationWriterSchemaVersion, minimumReadableVersion: 1)
        store = try await fixture.open(version: schema.version)
        let peer = DeveloperDevicePeer(read: read.lease, write: write.lease, clock: fixture.clock, devices: [device, other])
        self.peer = peer
        let admission = ScopedPortalMutationAdmission(store: store, schema: schema,
            configurationScope: try SettingScope(installationID: fixture.installation), exchange: peer, fence: peer, clock: fixture.clock)
        let adapter = SideSignPortalAdapter(transport: peer,
            readAuthority: { lease in
                if lease == read.lease { return read }
                if lease == write.lease { return write }
                throw PortalTransportFailure.make(.staleGeneration, scope: lease.scope.scope)
            }, clock: fixture.clock, recordID: { _ in throw PortalTransportFailure.make(.invalidInput) },
            mutationAdmission: admission)
        manager = ManualDeveloperDeviceCrud(registration: DeviceRegistration(portal: adapter, store: store, clock: fixture.clock,
            verifiedDevice: { _ in throw PortalTransportFailure.make(.unavailable) },
            requireCurrent: { _, _ in throw PortalTransportFailure.make(.unavailable) }))
    }

    func list(page: PortalPageRequest? = nil, deadline: MonotonicDeadline? = nil) async throws -> PortalSnapshot {
        try await manager.list(page: page ?? PortalPageRequest(), session: read.lease, deadline: deadline ?? fixture.deadline)
    }

    func apply(_ edit: Edit) async throws -> PortalReceipt {
        try await manager.apply(edit.0, effect: edit.1, session: write.lease)
    }

    func command(_ mutation: PortalMutation, prior: ByStoreDomain.SHA256Digest,
                 operation: OperationIdentity? = nil, effectID: EffectID = .init(rawValue: UUID())) throws -> Edit {
        let scope = write.lease.scope
        let operation = operation ?? fixture.newOperation()
        let command = try PortalCommand(scope: scope, operation: operation, effectID: effectID, mutation: mutation,
            preconditions: [PortalResourcePrecondition(key: device.key, expectedRevision: nil)],
            expectedPriorStateDigest: prior, desiredStateDigest: digest, observedPolicy: .edit)
        let effect = EffectIntent(operationID: operation.operationID, effectID: effectID, attemptID: operation.attemptID,
            planVersion: .init(revision: 1, digest: digest), kind: .portalMutation, scope: scope.scope,
            generations: scope.generations, subjectIDs: [.team(device.key.accountTeam), device.key.evidenceSubject],
            desiredDigest: digest, priorDigest: prior, deadline: fixture.deadline, requiresObservation: true)
        return (command, effect)
    }

    func edit(_ mutation: PortalMutation) async throws -> Edit {
        let (draft, effect) = try command(mutation, prior: digest)
        let observed = try await peer.inspect(draft, effect: effect, authority: write)
        let request = try SideSignPortalMutations.request(for: draft, effect: effect, authority: write,
            facts: observed.facts, now: fixture.clock.now())
        return try command(mutation, prior: observed.digest(submission: request, command: draft),
            operation: draft.operation, effectID: effect.effectID)
    }
}

private final class DeveloperDevicePeer: PortalScopedTransport, PortalMutationExchange, PortalMutationAuthorityFence, @unchecked Sendable {
    private let read: SessionLease
    private let write: SessionLease
    private let clock: ArtifactRepositoryClock
    private let lock = NSLock()
    private var devices: [PortalDeviceDescriptor]
    private var sendLog: [PortalWireRequest] = []
    private var readCount = 0
    private var lost = false

    init(read: SessionLease, write: SessionLease, clock: ArtifactRepositoryClock, devices: [PortalDeviceDescriptor]) {
        self.read = read
        self.write = write
        self.clock = clock
        self.devices = devices
    }

    var sent: [PortalWireRequest] { lock.withLock { sendLog } }
    var reads: Int { lock.withLock { readCount } }
    func loseReply() { lock.withLock { lost = true } }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session == read, request.url.lastPathComponent == "listDevices.action" else {
            throw PortalTransportFailure.make(.userRejected)
        }
        let rows = lock.withLock {
            readCount += 1
            return devices.map { device in
                ["deviceId": device.key.resourceID.rawValue, "deviceNumber": device.identifier.rawValue,
                 "name": device.displayName.rawValue, "status": device.status == .disabled ? "d" : "fixture"]
            }
        }
        return try PortalWireReply(requestID: request.id, url: request.url, status: 200,
            body: JSONSerialization.data(withJSONObject: ["resultCode": 0, "devices": rows]), complete: true)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        throw PortalTransportFailure.make(.unavailable)
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let devices = lock.withLock { self.devices }
        let date = Date(timeIntervalSince1970: 100)
        let facts = SideSignPortalMutationFacts(
            resources: Dictionary(uniqueKeysWithValues: devices.map { ($0.key, .device($0)) }), appGroupMembership: nil)
        let request = try SideSignPortalMutations.request(for: command, effect: effect, authority: authority,
            facts: facts, now: clock.now())
        let snapshot = try PortalRevisionSnapshot(scope: command.scope, resources: command.resourceKeys.map {
            PortalResourceRevisionObservation(key: $0, state: .present(.unversioned))
        }, observedAt: date)
        return PortalMutationObservation(authority: authority, route: request.route, snapshot: snapshot, facts: facts,
            quota: nil, dependentKeys: [], naturalKeyAbsent: false, requestID: .init(rawValue: UUID()),
            started: clock.now(), completed: clock.now())
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        guard session == write else { throw PortalTransportFailure.make(.staleGeneration) }
        return PortalMutationSubmission(requestID: request.id) {
            let lost = self.lock.withLock {
                self.sendLog.append(request)
                return self.lost
            }
            return PortalMutationResponse {
                if lost { throw PortalTransportFailure.make(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        let key = try XCTUnwrap(command.resourceKeys.first)
        try lock.withLock {
            let index = try XCTUnwrap(devices.firstIndex { $0.key == key })
            let old = devices[index]
            switch command.mutation {
            case .disableDevice:
                devices[index] = try PortalDeviceDescriptor(key: key, identifier: old.identifier,
                    displayName: old.displayName, status: .disabled, version: .unversioned)
            case .updateDevice(_, nil, let name?):
                devices[index] = try PortalDeviceDescriptor(key: key, identifier: old.identifier,
                    displayName: name, status: old.status, version: .unversioned)
            default:
                throw PortalTransportFailure.make(.invalidInput)
            }
        }
        return PortalMutationReadback(resources: [PortalResourceResult(key: key,
            state: .present(version: .unversioned, stateDigest: command.desiredStateDigest))])
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease, _ body: @Sendable () async throws -> Result)
    async throws -> Result {
        guard session == write else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }
}
