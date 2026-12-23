import Foundation
@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import XCTest

private final class PortalTestClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 100)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func set(_ value: UInt64) { lock.withLock { instant = MonotonicInstant(uptimeNanoseconds: value) } }
}

private func portalID(_ value: UInt8) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, value))
}

private func portalOperation(_ value: UInt8) -> OperationIdentity {
    OperationIdentity(operationID: OperationID(rawValue: portalID(value)),
                      attemptID: AttemptID(rawValue: portalID(value)))
}

private func portalFailure(_ code: FailureCode) -> Failure {
    Failure(classification: FailureClassification(domain: .security, code: code, phase: .validating,
        retry: .newAttempt, effectCertainty: .unavailable, recoveryAction: .startNewAttempt))
}

private actor PortalSessionAuthority {
    private var current: SessionLease?
    private var checked: [SessionLease] = []

    init(_ session: SessionLease) { current = session }
    func set(_ session: SessionLease?) { current = session }
    func validatedLeases() -> [SessionLease] { checked }
    func validate(_ session: SessionLease) throws {
        checked.append(session)
        guard current == session else { throw portalFailure(.staleGeneration) }
    }
}

private actor PortalTestPort: PortalPort {
    private var snapshot: PortalSnapshot
    private var reads = 0
    init(_ snapshot: PortalSnapshot) { self.snapshot = snapshot }
    func set(_ snapshot: PortalSnapshot) { self.snapshot = snapshot }
    func readCount() -> Int { reads }
    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        reads += 1
        try query.validate(session: session, at: PortalTestClock().now())
        return snapshot
    }
    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw portalFailure(.userRejected) }
    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw portalFailure(.userRejected)
    }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw portalFailure(.userRejected)
    }
}

/// A deterministic suspension point for an authority read, with no sleeps or clock races.
private actor PortalReadGate {
    private var parked = false
    private var observer: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func park() async {
        await withCheckedContinuation { continuation in
            parked = true
            release = continuation
            observer?.resume()
            observer = nil
        }
    }
    func waitUntilParked() async {
        guard !parked else { return }
        await withCheckedContinuation { observer = $0 }
    }
    func resume() { release?.resume(); release = nil }
}

/// Blocks only the private Core Data queue at the pre-save boundary.
private final class PortalSaveGate: @unchecked Sendable {
    private let reached = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)
    func park() { reached.signal(); release.wait() }
    func waitUntilReached() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                self.reached.wait()
                continuation.resume()
            }
        }
    }
    func resume() { release.signal() }
}

private actor PortalGenerationAuthority: ConfigurationGenerationOwnerAuthority {
    nonisolated let registration: ConfigurationGenerationRegistration
    private var evidence: ConfigurationGenerationReadback = .unavailable
    private var gate: PortalReadGate?
    init() {
        registration = ConfigurationGenerationRegistration(owner: .accounts, authorityID: portalID(80), instanceID: portalID(81))
    }
    func set(_ evidence: ConfigurationGenerationReadback) { self.evidence = evidence }
    func pauseNextRead(_ gate: PortalReadGate) { self.gate = gate }
    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        let captured = evidence
        if let gate {
            self.gate = nil
            await gate.park()
        }
        return captured
    }
}

private struct PortalFixture: Sendable {
    let root: URL
    let scope: AccountTeamScope
    let schema: StoreSchema
    let store: PrivateStore
    let session: SessionLease
    let sessions: PortalSessionAuthority
    let portal: PortalTestPort
    let authority: PortalGenerationAuthority
    let clock: PortalTestClock
    let key: PortalResourceKey
    let descriptor: PortalAppIDDescriptor
    let query: PortalQuery
    let deadline: MonotonicDeadline
    let repository: PortalRepository

    init(schemaVersion: UInt32 = PrivateStore.configurationWriterSchemaVersion) throws {
        let installation = InstallationID(rawValue: portalID(1))
        let account = AccountID(rawValue: portalID(2))
        let team = AppleTeamID(rawValue: "ABCDE12345")
        let scope = try AccountTeamScope(installationID: installation, accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 1),
            teamID: team, teamGeneration: TeamGeneration(rawValue: 1))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))
        let reference = SessionReference(sessionID: SessionID(rawValue: portalID(3)), accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 1),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "synthetic"),
                revision: ProviderConfigurationRevision(rawValue: 1)))
        let credential = SecretRef(id: portalID(4), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: installation, accountID: account),
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1), session: SessionGeneration(rawValue: 1)),
            protectionClass: .accountCredential)
        let session = try SessionLease(leaseID: portalID(5), reference: reference, scope: scope, purpose: .portalRead,
            credentialReference: credential, deadline: deadline, issuedAt: PortalTestClock().now())
        let key = try PortalResourceKey(accountTeam: AccountTeamKey(accountID: account, appleTeamID: team),
            kind: .appID, resourceID: "private-resource-sentinel")
        let descriptor = try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: portalID(6)), key: key,
            bundleIdentifier: PortalBundleIdentifier(rawValue: "org.example.private-sentinel"),
            displayName: PortalDisplayName(rawValue: "private-name-sentinel"), capabilities: [], appGroupKeys: [],
            version: .server(PortalResourceRevision(rawValue: "r1")))
        let query = try PortalQuery(scope: scope, kind: .appID, page: PortalPageRequest(), deadline: deadline)
        let snapshot = try PortalSnapshot(scope: scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 1),
            page: query.page, resources: [.appID(descriptor)], fetchedAt: Date(timeIntervalSince1970: 1))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPOR0001-\(UUID())", isDirectory: true)
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: portalID(7)),
            version: schemaVersion, minimumReadableVersion: 1)
        let clock = PortalTestClock()
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock)
        let sessions = PortalSessionAuthority(session)
        let portal = PortalTestPort(snapshot)
        self.root = root
        self.scope = scope
        self.schema = schema
        self.store = store
        self.session = session
        self.sessions = sessions
        self.portal = portal
        self.authority = PortalGenerationAuthority()
        self.clock = clock
        self.key = key
        self.descriptor = descriptor
        self.query = query
        self.deadline = deadline
        self.repository = PortalRepository(store: store, schema: schema, validateCurrentSession: { try await sessions.validate($0) }, portal: portal, clock: clock)
    }

    func open() async throws {
        guard case .ready = try await store.open(schema) else { throw portalFailure(.unavailable) }
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let previous = ConfigurationGenerationOwnerState(scope: try Scope(installationID: scope.installationID),
            generations: ContextGenerations(), ownerRevision: 0)
        let intent = ConfigurationGenerationIntent(schemaID: schema.id.rawValue, writerVersion: schema.version,
            registration: authority.registration, operation: portalOperation(82), previous: previous,
            proposed: ConfigurationGenerationOwnerState(scope: scope.scope, generations: scope.generations, ownerRevision: 1),
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        try await activate(intent, token: token)
    }

    func activate(_ intent: ConfigurationGenerationIntent, token: UUID) async throws {
        let digest = String(repeating: "a", count: 64)
        await authority.set(try .notStarted(intentDigest: intent.digest(), state: intent.previous, observationDigest: digest))
        let preparation = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: deadline)
        let dispatch = try await store.dispatchConfigurationGenerationTransition(preparation)
        try await finish(intent, dispatch: dispatch, token: token)
    }

    func finish(_ intent: ConfigurationGenerationIntent, dispatch: ConfigurationGenerationDispatch, token: UUID) async throws {
        let digest = String(repeating: "a", count: 64)
        let state = intent.proposed
        guard let account = state.scope.accountID, let generation = state.generations.account else { throw portalFailure(.invalidInput) }
        let record: OwnerStoreRecord
        if intent.previous.scope.accountID == account, intent.previous.generations.account == generation,
           intent.previous.scope.teamID != state.scope.teamID, let team = state.scope.teamID {
            let reference = TeamMembershipReference(membershipID: TeamMembershipID(rawValue: portalID(75)),
                accountTeam: AccountTeamKey(accountID: account, appleTeamID: team),
                revision: TeamMembershipRevision(rawValue: state.ownerRevision))
            record = .teamMembership(try TeamMembershipSnapshot(reference: reference, displayName: "Synthetic",
                kind: .organization, program: .paid, fetchedAt: Date(timeIntervalSince1970: 1)))
        } else {
            let reference = AccountReference(accountID: account, revision: AccountRecordRevision(rawValue: state.ownerRevision),
                                             generation: generation)
            let proof = try AppleAccountIdentityClaim(
                realmID: AppleRealmID(rawValue: "synthetic-portal-tests"),
                dsid: AppleDSID(rawValue: account.rawValue.uuidString)
            )
            record = .account(try AccountRecord(reference: reference, installationID: state.scope.installationID,
                emailLocator: AccountEmailLocator(rawValue: "fixture@example.invalid"), displayName: "Synthetic",
                verifiedIdentity: VerifiedAppleAccountIdentity(claim: proof), status: .verified,
                selectedMembership: nil, credentialReference: nil))
        }
        let plan = try OwnerMutationPlan(id: intent.operation.attemptID.rawValue, owner: .accounts, operation: intent.operation,
            scope: state.scope, generations: state.generations, deadline: deadline, mutations: [.upsert(record)])
        let revision = try await store.revision(for: state.scope, generations: state.generations)
        let receipt = try await store.commitConfigurationGenerationOwner(.ownerChanges(plan), expectedRevision: revision, dispatch: dispatch)
        guard receipt.certainty == .confirmed,
              let witness = try await store.configurationGenerationCheckpoint().state.pending?.ownerCommit else {
            throw portalFailure(.unknownOutcome)
        }
        await authority.set(try .committed(intentDigest: intent.digest(), state: state, witness: witness, observationDigest: digest))
        _ = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
    }

    func revision() async throws -> StoreRevision { try await store.revision(for: scope.scope, generations: scope.generations) }
    func refresh(_ revision: StoreRevision, row: UInt64? = nil, operation: UInt8 = 10) async throws -> CommitReceipt {
        try await repository.refresh(key, query: query, session: session, expectedRecordRevision: row,
            expectedStoreRevision: revision, operation: portalOperation(operation))
    }
    func retire(_ revision: StoreRevision, row: UInt64, operation: UInt8 = 11) async throws -> CommitReceipt {
        try await repository.tombstone(key, scope: scope, session: session, expectedRecordRevision: row,
            expectedStoreRevision: revision, operation: portalOperation(operation), deadline: deadline)
    }
    func restore(_ revision: StoreRevision, row: UInt64, operation: UInt8 = 12) async throws -> CommitReceipt {
        try await repository.restore(key, query: query, session: session, expectedRecordRevision: row,
            expectedStoreRevision: revision, operation: portalOperation(operation))
    }
    func read() async throws -> PortalAppIDRecord? { try await repository.read(key, scope: scope, session: session, deadline: deadline) }
    func cleanup() async {
        try? await store.close()
        try? FileManager.default.removeItem(at: root)
    }
}

final class BSTPOR0001Tests: XCTestCase {
    private func expect(_ code: FailureCode, _ body: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected typed rejection", file: file, line: line) }
        catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            for value in ["private-resource-sentinel", "private-name-sentinel", "org.example.private-sentinel"] {
                XCTAssertFalse(String(describing: failure).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: failure).contains(value), file: file, line: line)
            }
        } catch { XCTFail("Unexpected error type", file: file, line: line) }
    }

    func testPortalRejectsOtherPurposesAndReplacementLease() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            let base = try await f.revision()
            for purpose in [ApplePurpose.signingIdentity, .portalMutation] {
                let wrongPurpose = try SessionLease(leaseID: f.session.leaseID, reference: f.session.reference,
                    scope: f.scope, purpose: purpose, credentialReference: f.session.credentialReference,
                    deadline: f.deadline, issuedAt: f.clock.now())
                await expect(.staleGeneration) {
                    _ = try await f.repository.refresh(f.key, query: f.query, session: wrongPurpose,
                        expectedRecordRevision: nil, expectedStoreRevision: base, operation: portalOperation(96))
                }
            }
            let substituted = try SessionLease(leaseID: portalID(97), reference: f.session.reference,
                scope: f.scope, purpose: .portalRead, credentialReference: f.session.credentialReference,
                deadline: f.deadline, issuedAt: f.clock.now())
            await f.sessions.set(substituted)
            await expect(.staleGeneration) { _ = try await f.refresh(base, operation: 98) }
            let rejectedReads = await f.portal.readCount()
            XCTAssertEqual(rejectedReads, 0)
            let unchanged = try await f.revision()
            XCTAssertEqual(unchanged, base)

            let receipt = try await f.repository.refresh(f.key, query: f.query, session: substituted,
                expectedRecordRevision: nil, expectedStoreRevision: base, operation: portalOperation(99))
            XCTAssertEqual(receipt.certainty, .confirmed)
            let checks = await f.sessions.validatedLeases()
            XCTAssertEqual(checks, [f.session, substituted, substituted, substituted])
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testLifecycleRequiresFreshAuthorityAndReopens() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            let initial = try await f.revision()
            let inserted = try await f.refresh(initial)
            XCTAssertEqual(inserted.certainty, .confirmed)
            let first = try await f.read()
            XCTAssertEqual(first?.descriptor, f.descriptor)
            await expect(.staleGeneration) { _ = try await f.refresh(initial) }
            let updated = try PortalAppIDDescriptor(recordID: f.descriptor.recordID, key: f.key,
                bundleIdentifier: f.descriptor.bundleIdentifier, displayName: PortalDisplayName(rawValue: "changed"),
                capabilities: [], appGroupKeys: [], version: .server(PortalResourceRevision(rawValue: "r2")))
            await f.portal.set(try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 2),
                page: f.query.page, resources: [.appID(updated)], fetchedAt: Date(timeIntervalSince1970: 2)))
            _ = try await f.refresh(f.revision(), row: 1, operation: 13)
            await expect(.staleGeneration) { _ = try await f.retire(f.revision(), row: 1) }
            _ = try await f.retire(f.revision(), row: 2)
            let retired = try await f.read()
            XCTAssertEqual(retired?.tombstoned, true)
            await expect(.staleGeneration) { _ = try await f.refresh(f.revision(), row: 3, operation: 14) }
            await f.portal.set(try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 3),
                page: f.query.page, resources: [], fetchedAt: Date(timeIntervalSince1970: 3)))
            await expect(.unavailable) { _ = try await f.restore(f.revision(), row: 3) }
            let stillRetired = try await f.read()
            XCTAssertEqual(stillRetired, retired)
            await f.portal.set(try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 4),
                page: f.query.page, resources: [.appID(updated)], fetchedAt: Date(timeIntervalSince1970: 4)))
            _ = try await f.restore(f.revision(), row: 3)
            let restored = try await f.read()
            XCTAssertEqual(restored?.descriptor, updated)
            XCTAssertEqual(restored?.tombstoned, false)
            try await f.store.close()
            let reopened = PrivateStore(rootURL: f.root, installationID: f.scope.installationID, clock: PortalTestClock())
            guard case .ready = try await reopened.open(f.schema) else { throw portalFailure(.unavailable) }
            let repository = PortalRepository(store: reopened, schema: f.schema, validateCurrentSession: { try await f.sessions.validate($0) }, portal: f.portal, clock: PortalTestClock())
            let persisted = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertEqual(persisted, restored)
            try await reopened.close()
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testUnversionedObservationSurvivesAuthorizedRefreshAndReopening() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let observed = try PortalAppIDDescriptor(
                recordID: f.descriptor.recordID, key: f.key,
                bundleIdentifier: f.descriptor.bundleIdentifier, displayName: f.descriptor.displayName,
                capabilities: f.descriptor.capabilities, appGroupKeys: f.descriptor.appGroupKeys, version: .unversioned
            )
            let snapshot = try PortalSnapshot(
                scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 2), page: f.query.page,
                resources: [.appID(observed)], fetchedAt: Date(timeIntervalSince1970: 2)
            )
            await f.portal.set(snapshot)
            let before = try await f.revision()
            _ = try await f.refresh(before, row: 1, operation: 13)
            await expect(.staleGeneration) { _ = try await f.refresh(before, row: 1, operation: 14) }
            try await f.store.close()
            let reopened = PrivateStore(rootURL: f.root, installationID: f.scope.installationID, clock: f.clock)
            guard case .ready = try await reopened.open(f.schema) else { throw portalFailure(.unavailable) }
            let repository = PortalRepository(store: reopened, schema: f.schema, validateCurrentSession: { try await f.sessions.validate($0) },
                                              portal: f.portal, clock: f.clock)
            let record = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertEqual(record?.descriptor, observed)
            XCTAssertEqual(record?.descriptor.version, .unversioned)
            try await reopened.close()
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testV9CacheReopensAndRefreshesThroughScopedTransportOnV10() async throws {
        let f = try PortalFixture(schemaVersion: 9)
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let initial = try await f.read()
            XCTAssertEqual(initial?.descriptor.version, f.descriptor.version)
            try await f.store.close()
            let schema = try StoreSchema(id: f.schema.id, version: 10, minimumReadableVersion: 9)
            let store = PrivateStore(rootURL: f.root, installationID: f.scope.installationID, clock: f.clock)
            guard case .ready = try await store.open(schema) else { throw portalFailure(.unavailable) }
            let wire = PortalFixtureWire()
            let body = try JSONSerialization.data(withJSONObject: [
                "appIds": [[
                    "appIdId": f.descriptor.key.resourceID.rawValue,
                    "identifier": f.descriptor.bundleIdentifier.rawValue,
                    "name": f.descriptor.displayName.rawValue,
                ]],
            ])
            let json = String(decoding: body, as: UTF8.self)
            wire.respond { _ in .json(json) }
            let adapter = SideSignPortalAdapter(transport: wire,
                readAuthority: { lease in
                    PortalReadAuthority(lease: lease, configuration: ConfigurationRevision(rawValue: 0), program: .paid)
                },
                clock: f.clock, recordID: { candidate in
                    guard candidate == f.key else { throw portalFailure(.userRejected) }
                    return f.descriptor.recordID
                })
            _ = try await store.registerConfigurationGenerationAuthority(f.authority)
            let repository = PortalRepository(store: store, schema: schema, validateCurrentSession: { try await f.sessions.validate($0) }, portal: adapter, clock: f.clock)
            let legacy = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertEqual(legacy, initial)
            let revision = try await store.revision(for: f.scope.scope, generations: f.scope.generations)
            _ = try await repository.refresh(f.key, query: f.query, session: f.session, expectedRecordRevision: 1,
                                             expectedStoreRevision: revision, operation: portalOperation(93))
            let persisted = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertEqual(persisted?.descriptor.version, .unversioned)
            XCTAssertEqual(persisted?.descriptor.recordID, f.descriptor.recordID)
            try await store.close()
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testGenericWritesAndConflictingIdentityAreRejected() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            let record = try PortalAppIDRecord(scope: f.scope, descriptor: f.descriptor,
                observedAt: Date(timeIntervalSince1970: 1), tombstoned: false)
            let plan = try OwnerMutationPlan(id: portalID(20), owner: .portal, operation: portalOperation(20),
                scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline, mutations: [.upsert(.portalAppID(record))])
            await expect(.userRejected) { _ = try await f.store.commit(.ownerChanges(plan), expectedRevision: f.revision()) }
            let page = try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 1),
                page: f.query.page, resources: [.appID(f.descriptor)], fetchedAt: Date(timeIntervalSince1970: 1))
            let alternate = try OwnerMutationPlan(id: portalID(21), owner: .portal, operation: portalOperation(21),
                scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline,
                mutations: [.upsert(.portalSnapshot(page))])
            await expect(.userRejected) { _ = try await f.store.commit(.ownerChanges(alternate), expectedRevision: f.revision()) }
            _ = try await f.refresh(f.revision())
            let otherKey = try PortalResourceKey(accountTeam: f.key.accountTeam, kind: .appID, resourceID: "different-resource")
            let duplicateID = try PortalAppIDDescriptor(recordID: f.descriptor.recordID, key: otherKey,
                bundleIdentifier: f.descriptor.bundleIdentifier, displayName: f.descriptor.displayName,
                capabilities: [], appGroupKeys: [], version: f.descriptor.version)
            await f.portal.set(try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 2),
                page: f.query.page, resources: [.appID(duplicateID)], fetchedAt: Date(timeIntervalSince1970: 2)))
            await expect(.conflictingIdentity) {
                _ = try await f.repository.refresh(otherKey, query: f.query, session: f.session, expectedRecordRevision: nil,
                    expectedStoreRevision: f.revision(), operation: portalOperation(22))
            }
            let original = try await f.read()
            XCTAssertEqual(original?.descriptor, f.descriptor)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testConcurrentInsertAndUpdateVersusRetirementUseOneCAS() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            let base = try await f.revision()
            let a = Task { try? await f.refresh(base, operation: 30) }
            let b = Task { try? await f.refresh(base, operation: 31) }
            let inserted = await [a.value, b.value].compactMap { $0 }
            XCTAssertEqual(inserted.count, 1)
            let next = try await f.revision()
            let update = Task { try? await f.refresh(next, row: 1, operation: 32) }
            let retirement = Task { try? await f.retire(next, row: 1, operation: 33) }
            let changed = await [update.value, retirement.value].compactMap { $0 }
            XCTAssertEqual(changed.count, 1)
            let record = try await f.read()
            XCTAssertEqual(record?.descriptor.recordID, f.descriptor.recordID)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testDurableGenerationTransitionFencesSuspendedAdmission() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            let checkpoint = try await f.store.configurationGenerationCheckpoint()
            let account = try XCTUnwrap(checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts })
            let token = try await f.store.registerConfigurationGenerationAuthority(f.authority)
            let gate = PortalReadGate()
            await f.authority.pauseNextRead(gate)
            let base = try await f.revision()
            let writing = Task { try await f.refresh(base, operation: 40) }
            await gate.waitUntilParked()
            let nextGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2),
                session: SessionGeneration(rawValue: 1), team: TeamGeneration(rawValue: 1))
            let intent = ConfigurationGenerationIntent(schemaID: f.schema.id.rawValue, writerVersion: f.schema.version,
                registration: f.authority.registration, operation: portalOperation(41), previous: account.intent.proposed,
                proposed: ConfigurationGenerationOwnerState(scope: f.scope.scope, generations: nextGenerations, ownerRevision: 2),
                expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
            await f.authority.set(try .notStarted(intentDigest: intent.digest(), state: intent.previous,
                                                  observationDigest: String(repeating: "a", count: 64)))
            let preparation = try await f.store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: f.deadline)
            await gate.resume()
            await expect(.staleGeneration) { _ = try await writing.value }
            let missing = try await f.read()
            XCTAssertNil(missing)
            let dispatch = try await f.store.dispatchConfigurationGenerationTransition(preparation)
            try await f.finish(intent, dispatch: dispatch, token: token)
            await f.sessions.set(nil)
            await expect(.staleGeneration) { _ = try await f.refresh(base, operation: 42) }
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testLegacyAppIDPageSurvivesUpgradeAndRequiresFreshObservation() async throws {
        let f = try PortalFixture(schemaVersion: 8)
        do {
            try await f.open()
            let legacy = try PortalSnapshot(scope: f.scope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 1),
                page: f.query.page, resources: [.appID(f.descriptor)], fetchedAt: Date(timeIntervalSince1970: 1))
            let plan = try OwnerMutationPlan(id: portalID(90), owner: .portal, operation: portalOperation(90),
                scope: f.scope.scope, generations: f.scope.generations, deadline: f.deadline,
                mutations: [.upsert(.portalSnapshot(legacy))])
            _ = try await f.store.commit(.ownerChanges(plan), expectedRevision: f.revision())
            try await f.store.close()
            let schema = try StoreSchema(id: f.schema.id, version: 9, minimumReadableVersion: 1)
            let reopened = PrivateStore(rootURL: f.root, installationID: f.scope.installationID, clock: f.clock)
            guard case .ready = try await reopened.open(schema) else { throw portalFailure(.unavailable) }
            _ = try await reopened.registerConfigurationGenerationAuthority(f.authority)
            let repository = PortalRepository(store: reopened, schema: schema, validateCurrentSession: { try await f.sessions.validate($0) }, portal: f.portal, clock: f.clock)
            let cached = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertNil(cached)
            let old = try await reopened.readHistorical(owner: .portal,
                key: .portalSnapshot(scope: f.scope.scope, kind: .appID, revision: legacy.revision),
                scope: f.scope.scope, generations: f.scope.generations)
            guard case .some(.portalSnapshot(let oldPage)) = try old?.valueForCurrentWork() else { throw portalFailure(.integrityFailure) }
            XCTAssertEqual(oldPage, legacy)
            let revision = try await reopened.revision(for: f.scope.scope, generations: f.scope.generations)
            _ = try await repository.refresh(f.key, query: f.query, session: f.session, expectedRecordRevision: nil,
                expectedStoreRevision: revision, operation: portalOperation(91))
            let restored = try await repository.read(f.key, scope: f.scope, session: f.session, deadline: f.deadline)
            XCTAssertEqual(restored?.descriptor, f.descriptor)
            try await reopened.close()
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testFreshPortalObservationRebindsOnlyTheSameLogicalIdentity() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let checkpoint = try await f.store.configurationGenerationCheckpoint()
            let account = try XCTUnwrap(checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts })
            let token = try await f.store.registerConfigurationGenerationAuthority(f.authority)
            let nextScope = try AccountTeamScope(installationID: f.scope.installationID, accountID: f.scope.accountID,
                accountGeneration: AccountGeneration(rawValue: 2), sessionGeneration: SessionGeneration(rawValue: 1),
                teamID: f.scope.teamID, teamGeneration: TeamGeneration(rawValue: 1))
            let intent = ConfigurationGenerationIntent(schemaID: f.schema.id.rawValue, writerVersion: f.schema.version,
                registration: f.authority.registration, operation: portalOperation(43), previous: account.intent.proposed,
                proposed: ConfigurationGenerationOwnerState(scope: nextScope.scope, generations: nextScope.generations, ownerRevision: 2),
                expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
            await f.authority.set(try .notStarted(intentDigest: intent.digest(), state: intent.previous,
                                                  observationDigest: String(repeating: "a", count: 64)))
            let preparation = try await f.store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: f.deadline)
            let dispatch = try await f.store.dispatchConfigurationGenerationTransition(preparation)
            try await f.finish(intent, dispatch: dispatch, token: token)
            let reference = SessionReference(sessionID: f.session.reference.sessionID, accountID: nextScope.accountID,
                accountGeneration: AccountGeneration(rawValue: 2), sessionGeneration: SessionGeneration(rawValue: 1),
                providerPolicy: f.session.reference.providerPolicy)
            let credential = SecretRef(id: portalID(4), owner: .accounts, purpose: .accountCredential,
                scope: try Scope(installationID: nextScope.installationID, accountID: nextScope.accountID),
                generations: ContextGenerations(account: AccountGeneration(rawValue: 2), session: SessionGeneration(rawValue: 1)),
                protectionClass: .accountCredential)
            let session = try SessionLease(leaseID: portalID(5), reference: reference, scope: nextScope, purpose: .portalRead,
                credentialReference: credential, deadline: f.deadline, issuedAt: f.clock.now())
            await f.sessions.set(session)
            await expect(.staleGeneration) { _ = try await f.refresh(f.revision(), row: 1, operation: 44) }
            let query = try PortalQuery(scope: nextScope, kind: .appID, page: f.query.page, deadline: f.deadline)
            await f.portal.set(try PortalSnapshot(scope: nextScope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 2),
                page: query.page, resources: [.appID(f.descriptor)], fetchedAt: Date(timeIntervalSince1970: 2)))
            let revision = try await f.store.revision(for: nextScope.scope, generations: nextScope.generations)
            await expect(.staleGeneration) {
                _ = try await f.repository.refresh(f.key, query: query, session: session, expectedRecordRevision: nil,
                    expectedStoreRevision: revision, operation: portalOperation(45))
            }
            _ = try await f.repository.refresh(f.key, query: query, session: session, expectedRecordRevision: 1,
                expectedStoreRevision: revision, operation: portalOperation(46))
            let rebound = try await f.repository.read(f.key, scope: nextScope, session: session, deadline: f.deadline)
            XCTAssertEqual(rebound?.scope, nextScope)
            XCTAssertEqual(rebound?.descriptor.recordID, f.descriptor.recordID)
            await expect(.staleGeneration) { _ = try await f.store.readHistorical(owner: .portal, key: .portalAppID(f.key),
                scope: f.scope.scope, generations: f.scope.generations) }
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testAccountAndTeamSwitchesKeepEqualBundleMetadataIsolated() async throws {
        for switchAccount in [false, true] {
            let f = try PortalFixture()
            do {
                try await f.open()
                _ = try await f.refresh(f.revision())
                let checkpoint = try await f.store.configurationGenerationCheckpoint()
                let account = try XCTUnwrap(checkpoint.committedReceipts.first { $0.intent.registration.owner == .accounts })
                let token = try await f.store.registerConfigurationGenerationAuthority(f.authority)
                let nextScope = try AccountTeamScope(installationID: f.scope.installationID,
                    accountID: switchAccount ? AccountID(rawValue: portalID(70)) : f.scope.accountID,
                    accountGeneration: AccountGeneration(rawValue: switchAccount ? 2 : 1),
                    sessionGeneration: SessionGeneration(rawValue: 1),
                    teamID: switchAccount ? f.scope.teamID : AppleTeamID(rawValue: "OTHER12345"),
                    teamGeneration: TeamGeneration(rawValue: switchAccount ? 1 : 2))
                let intent = ConfigurationGenerationIntent(schemaID: f.schema.id.rawValue, writerVersion: f.schema.version,
                    registration: f.authority.registration, operation: portalOperation(72), previous: account.intent.proposed,
                    proposed: ConfigurationGenerationOwnerState(scope: nextScope.scope, generations: nextScope.generations, ownerRevision: 2),
                    expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
                await f.authority.set(try .notStarted(intentDigest: intent.digest(), state: intent.previous,
                                                      observationDigest: String(repeating: "a", count: 64)))
                let preparation = try await f.store.beginConfigurationGenerationTransition(intent, registrationToken: token, deadline: f.deadline)
                let dispatch = try await f.store.dispatchConfigurationGenerationTransition(preparation)
                try await f.finish(intent, dispatch: dispatch, token: token)
                let reference = SessionReference(sessionID: SessionID(rawValue: portalID(71)), accountID: nextScope.accountID,
                    accountGeneration: AccountGeneration(rawValue: switchAccount ? 2 : 1),
                    sessionGeneration: SessionGeneration(rawValue: 1), providerPolicy: f.session.reference.providerPolicy)
                let credential = SecretRef(id: portalID(4), owner: .accounts, purpose: .accountCredential,
                    scope: try Scope(installationID: nextScope.installationID, accountID: nextScope.accountID),
                    generations: ContextGenerations(account: nextScope.generations.account, session: nextScope.generations.session),
                    protectionClass: .accountCredential)
                let session = try SessionLease(leaseID: portalID(5), reference: reference, scope: nextScope, purpose: .portalRead,
                    credentialReference: credential, deadline: f.deadline, issuedAt: f.clock.now())
                await f.sessions.set(session)
                let key = try PortalResourceKey(accountTeam: AccountTeamKey(accountID: nextScope.accountID,
                    appleTeamID: XCTUnwrap(nextScope.teamID)), kind: .appID, resourceID: f.key.resourceID.rawValue)
                let descriptor = try PortalAppIDDescriptor(recordID: PortalAppIDRecordID(rawValue: portalID(73)), key: key,
                    bundleIdentifier: f.descriptor.bundleIdentifier, displayName: f.descriptor.displayName,
                    capabilities: [], appGroupKeys: [], version: f.descriptor.version)
                let query = try PortalQuery(scope: nextScope, kind: .appID, page: f.query.page, deadline: f.deadline)
                await f.portal.set(try PortalSnapshot(scope: nextScope, kind: .appID, revision: PortalSnapshotRevision(rawValue: 1),
                    page: query.page, resources: [.appID(descriptor)], fetchedAt: Date(timeIntervalSince1970: 2)))
                let revision = try await f.store.revision(for: nextScope.scope, generations: nextScope.generations)
                _ = try await f.repository.refresh(key, query: query, session: session, expectedRecordRevision: nil,
                    expectedStoreRevision: revision, operation: portalOperation(74))
                let current = try await f.repository.read(key, scope: nextScope, session: session, deadline: f.deadline)
                XCTAssertEqual(current?.descriptor, descriptor)
                await expect(.staleGeneration) { _ = try await f.read() }
                let historical = try await f.store.readHistorical(owner: .portal, key: .portalAppID(f.key),
                    scope: f.scope.scope, generations: f.scope.generations)
                guard case .some(.portalAppID(let prior)) = try historical?.valueForCurrentWork() else {
                    throw portalFailure(.integrityFailure)
                }
                XCTAssertEqual(prior.descriptor, f.descriptor)
                XCTAssertNotEqual(prior.descriptor.recordID, current?.descriptor.recordID)
            } catch { await f.cleanup(); throw error }
            await f.cleanup()
        }
    }

    func testRestoreVersusConcurrentRestoreUsesOneCAS() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            _ = try await f.retire(f.revision(), row: 1)
            let revision = try await f.revision()
            let a = Task { try? await f.restore(revision, row: 2, operation: 47) }
            let b = Task { try? await f.restore(revision, row: 2, operation: 48) }
            let receipts = await [a.value, b.value].compactMap { $0 }
            XCTAssertEqual(receipts.count, 1)
            let restored = try await f.read()
            XCTAssertEqual(restored?.descriptor, f.descriptor)
            XCTAssertEqual(restored?.tombstoned, false)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testCancellationDeadlineAndStorageFailuresPreserveLastGood() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let good = try await f.read()
            let base = try await f.revision()
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.refresh(base, row: 1, operation: 50)
            }
            await expect(.cancelled) { _ = try await cancelled.value }
            let expired = try PortalQuery(scope: f.scope, kind: .appID, page: f.query.page,
                deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 99)))
            await expect(.deadlineExceeded) {
                _ = try await f.repository.refresh(f.key, query: expired, session: f.session, expectedRecordRevision: 1,
                    expectedStoreRevision: base, operation: portalOperation(51))
            }
            await f.store.armFaultForTesting(.failAfterFirstMutation)
            await expect(.persistenceFailure) { _ = try await f.refresh(base, row: 1, operation: 52) }
            let afterFailure = try await f.read()
            XCTAssertEqual(afterFailure, good)
            await f.store.armFaultForTesting(.unknownAfterSave)
            let unknown = try await f.refresh(base, row: 1, operation: 53)
            XCTAssertEqual(unknown.certainty, .unknown)
            let afterUnknown = try await f.read()
            XCTAssertEqual(afterUnknown?.descriptor, f.descriptor)
            await f.sessions.set(nil)
            await expect(.staleGeneration) { _ = try await f.refresh(f.revision(), row: 2, operation: 54) }
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testCancellationAtSaveRollsBackBeforeCommit() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let original = try await f.read()
            let base = try await f.revision()
            let gate = PortalSaveGate()
            await f.store.setPortalAppIDTestHooks(beforeSave: { gate.park() })
            let writing = Task { try await f.refresh(base, row: 1, operation: 57) }
            await gate.waitUntilReached()
            writing.cancel()
            gate.resume()
            await expect(.cancelled) { _ = try await writing.value }
            let after = try await f.read()
            let revision = try await f.revision()
            XCTAssertEqual(after, original)
            XCTAssertEqual(revision, base)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testDeadlineAtSaveAndCancellationAfterConfirmedCommit() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let original = try await f.read()
            let base = try await f.revision()
            await f.store.setPortalAppIDTestHooks(beforeSave: { f.clock.set(10_001) })
            await expect(.deadlineExceeded) { _ = try await f.refresh(base, row: 1, operation: 55) }
            f.clock.set(100)
            let afterExpiry = try await f.read()
            XCTAssertEqual(afterExpiry, original)
            let afterExpiryRevision = try await f.revision()
            XCTAssertEqual(afterExpiryRevision, base)

            await f.store.setPortalAppIDTestHooks(afterCommit: { withUnsafeCurrentTask { $0?.cancel() } })
            let committed = Task {
                let receipt = try await f.refresh(base, row: 1, operation: 56)
                return (receipt, Task.isCancelled)
            }
            let (receipt, wasCancelled) = try await committed.value
            XCTAssertTrue(wasCancelled)
            XCTAssertEqual(receipt.certainty, .confirmed)
            let next = try await f.revision()
            XCTAssertEqual(next.value, base.value + 1)
            let persisted = try await f.read()
            XCTAssertEqual(persisted, original)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testPinnedJournalReferencePreventsRetirement() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let journal = OperationJournalStore(store: f.store, schema: f.schema)
            let operation = portalOperation(60)
            let frozen = try FrozenContext(operationID: operation.operationID, scope: f.scope.scope,
                configurationRevision: ConfigurationRevision(rawValue: 1), generations: f.scope.generations,
                deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 10_000)), interactionPolicy: .foreground)
            let version = OperationPlanVersion(revision: 1, digest: try SHA256Digest(bytes: Data(repeating: 1, count: 32)))
            let plan = try OperationPlan(kind: .install, context: frozen, requestID: RequestID(rawValue: portalID(61)),
                version: version, deadline: f.deadline)
            let initial = try OperationSnapshot(plan: plan, attemptID: operation.attemptID)
            _ = try await journal.journal(.admit(plan: plan, initialSnapshot: initial), owner: .appManagement)
            func advance(_ before: OperationSnapshot, _ payload: OperationEventPayload) async throws -> OperationSnapshot {
                let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID,
                    expectedRevision: before.revision, payload: payload)
                let after = try OperationReducer().reduce(before, event)
                _ = try await journal.journal(.transition(before: before, event: event, committedSnapshot: after), owner: .appManagement)
                return after
            }
            let queued = try await advance(initial, .transition(to: .queued, evidence: .planAdmitted(
                OperationPlanAdmissionEvidence(requestID: plan.requestID, version: version, disposition: .accepted, at: PortalTestClock().now()))))
            let running = try await advance(queued, .transition(to: .running, evidence: .readiness(
                OperationReadinessEvidence(dependencies: .satisfied, conflictLock: .satisfied, preconditions: .satisfied,
                    currentGenerations: f.scope.generations, at: PortalTestClock().now()))))
            let effect = OperationEffectIntent(operationID: running.operationID, effectID: EffectID(rawValue: portalID(62)),
                attemptID: running.attemptID, planVersion: version, kind: .portalMutation, scope: f.scope.scope,
                generations: f.scope.generations, subjectIDs: [f.key.evidenceSubject], deadline: f.deadline, requiresObservation: true)
            _ = try await advance(running, .effectIntended(effect, at: PortalTestClock().now()))
            await expect(.conflictingIdentity) { _ = try await f.retire(f.revision(), row: 1) }
            let retained = try await f.read()
            XCTAssertEqual(retained?.tombstoned, false)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testUnregisteredAuthorityAndForeignPortalPageFailClosed() async throws {
        let f = try PortalFixture()
        do {
            guard case .ready = try await f.store.open(f.schema) else { throw portalFailure(.unavailable) }
            let base = try await f.revision()
            await expect(.staleGeneration) { _ = try await f.refresh(base) }
            try await f.store.close()
            try await f.open()
            let foreign = try AccountTeamScope(installationID: f.scope.installationID,
                accountID: AccountID(rawValue: portalID(70)), accountGeneration: AccountGeneration(rawValue: 1),
                sessionGeneration: SessionGeneration(rawValue: 1), teamID: f.scope.teamID,
                teamGeneration: TeamGeneration(rawValue: 1))
            await f.portal.set(try PortalSnapshot(scope: foreign, kind: .appID, revision: PortalSnapshotRevision(rawValue: 1),
                page: f.query.page, resources: [], fetchedAt: Date(timeIntervalSince1970: 1)))
            await expect(.staleGeneration) { _ = try await f.refresh(f.revision()) }
            let missing = try await f.read()
            XCTAssertNil(missing)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }

    func testScopeAndDiagnosticRedaction() async throws {
        let f = try PortalFixture()
        do {
            try await f.open()
            _ = try await f.refresh(f.revision())
            let read = try await f.read()
            let record = try XCTUnwrap(read)
            let foreign = try AccountTeamScope(installationID: f.scope.installationID, accountID: f.scope.accountID,
                accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 1),
                teamID: AppleTeamID(rawValue: "OTHER12345"), teamGeneration: TeamGeneration(rawValue: 1))
            await expect(.staleGeneration) { _ = try await f.repository.read(f.key, scope: foreign, session: f.session, deadline: f.deadline) }
            for value in [String(describing: record), String(reflecting: record),
                          String(describing: f.descriptor), String(reflecting: f.query)] {
                XCTAssertFalse(value.contains("private-resource-sentinel"))
                XCTAssertFalse(value.contains("private-name-sentinel"))
                XCTAssertFalse(value.contains("org.example.private-sentinel"))
            }
            let reads = await f.portal.readCount()
            XCTAssertEqual(reads, 1)
        } catch { await f.cleanup(); throw error }
        await f.cleanup()
    }
}
