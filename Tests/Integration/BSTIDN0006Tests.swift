import CryptoKit
import Foundation
import Security
import XCTest
@_spi(PrivateStore) @_spi(PortalTransport) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
@_spi(PrivateStore) import ByStoreWorkflows

final class BSTIDN0006Tests: XCTestCase {
    func testOwnedKeyAndObservedCertificatePublishTogetherAndReopen() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let record = try await f.prepare()
        XCTAssertEqual(record.state, .resourceOwned)
        XCTAssertNil(record.identityID)
        let binding = try XCTUnwrap(record.acquisitionBinding)
        XCTAssertEqual(binding.csr, try binding.request().bytes)
        XCTAssertFalse(String(reflecting: binding).contains(f.name.rawValue))
        let forbidden = try XCTUnwrap(record.keyReference)
        try await f.assertIdentityAbsent(record)
        try await f.assertKeyHeld(forbidden)
        let result = try await f.issue(record)
        guard case .created(let identity) = result else { return XCTFail("Expected verified publication") }
        let stored = try await f.binding(identity)
        XCTAssertEqual(stored.identity.lifecycleStatus, .active)
        XCTAssertEqual(stored.identity.keyCorrespondence, .verified)
        XCTAssertEqual(stored.identity.signingKey.publicKeyFingerprint, binding.fingerprint)
        XCTAssertEqual(stored.identity.certificate.remoteCertificateID?.rawValue, f.peer.issuedID)
        XCTAssertEqual(stored.keyReference, record.keyReference)
        XCTAssertEqual(stored.certificateMaterialReference, binding.certificateReference)
        XCTAssertEqual(stored.exportability, .unestablished)
        let reopened = try await f.reopen()
        let terminal = try await reopened.repository.acquisition(f.request, session: f.signing)
        XCTAssertEqual(terminal?.state, .terminalConfirmed)
        XCTAssertEqual(try terminal?.publishedAcquisition(), identity)
        let reopenedBinding = try await reopened.binding(identity)
        XCTAssertEqual(reopenedBinding, stored)
        let read = try await reopened.repository.readCertificateMaterial(
            IdentityCertificateMaterialRequest(identity: identity, operation: f.request.operation, deadline: f.request.deadline))
        XCTAssertEqual(read.certificateID, stored.identity.certificate.certificateID)
        XCTAssertEqual(read.leafDER, f.peer.leaf)
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testQuotaAndKnownKeyWriteFailureCauseNoPortalEffect() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        f.keychain.setFailWrites(true)
        do {
            _ = try await f.prepare()
            XCTFail("Expected protected write refusal")
        } catch let failure as Failure {
            XCTAssertEqual(failure.domain, .security)
        }
        let failed = try await f.repository.acquisition(f.request, session: f.signing)
        XCTAssertEqual(failed?.state, .refused)
        XCTAssertNil(failed?.acquisitionBinding?.dispatch)
        XCTAssertEqual(f.peer.sends, 0)
        f.keychain.setFailWrites(false)
        let next = try f.newRequest()
        let prepared = try await f.prepare(next)
        let dispatch = try await f.dispatch(prepared)
        f.peer.set(.quota)
        guard case .declined(.refused, let failure) = try await f.issue(prepared, request: next, dispatch: dispatch) else {
            return XCTFail("Expected known preflight refusal")
        }
        XCTAssertEqual(failure?.code, .unavailable)
        XCTAssertEqual(f.peer.sends, 0)
        try await f.assertIdentityAbsent(prepared)
    }

    func testOtherCertificatePreservesLastGoodIdentity() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        guard case .created(let original) = try await f.issue(f.prepare()) else {
            return XCTFail("Expected an existing valid identity")
        }
        let lastGood = try await f.binding(original)
        let next = try f.newRequest()
        let record = try await f.prepare(next)
        f.peer.set(.wrongCertificate)
        guard case .recoveryRequired(_, let issue) = try await f.issue(record, request: next) else {
            return XCTFail("Expected mismatched certificate to hold the acquisition")
        }
        XCTAssertEqual(issue?.code, .integrityFailure)
        try await f.assertIdentityAbsent(record)
        let unchanged = try await f.binding(original)
        XCTAssertEqual(unchanged, lastGood)
        let held = try XCTUnwrap(record.keyReference)
        try await f.assertKeyHeld(held)
        XCTAssertEqual(f.peer.sends, 2)
    }

    func testIndependentlyChecksTheProtectedPrivateKeyBeforeActivation() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let record = try await f.prepare()
        var otherKey = Data()
        _ = try CSRKeyAdapter.generate(name: f.name, usage: .development, privateKey: &otherKey)
        defer { otherKey.resetBytes(in: 0..<otherKey.count) }
        f.keychain.substituteOnlyItem(with: otherKey)
        guard case .recoveryRequired(_, let issue) = try await f.issue(record) else {
            return XCTFail("Expected the protected key check to fail despite matching CSR and certificate")
        }
        XCTAssertEqual(issue?.code, .userRejected)
        try await f.assertIdentityAbsent(record)
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testIncompleteAndSubstitutedMaterialReadsCannotPublish() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let record = try await f.prepare()
        f.peer.set(.incompleteList)
        guard case .recoveryRequired = try await f.issue(record) else {
            return XCTFail("Expected incomplete material read to leave the owned key pending")
        }
        try await f.assertIdentityAbsent(record)
        f.peer.set(.substitutedListing)
        guard case .recoveryRequired(_, let failure) = try await f.workflow.reconcile(
            f.request, signing: f.signing, reading: f.reading) else {
            return XCTFail("Expected mismatched issued resource to fail closed")
        }
        XCTAssertEqual(failure?.code, .integrityFailure)
        f.peer.set(.normal)
        guard case .created = try await f.workflow.reconcile(f.request, signing: f.signing, reading: f.reading) else {
            return XCTFail("Expected the exact previously confirmed result")
        }
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testLostReplySurvivesRestartAndFencesAnotherAcquisition() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let record = try await f.prepare()
        f.peer.set(.lostReply)
        guard case .recoveryRequired(let unsettled, _) = try await f.issue(record) else {
            return XCTFail("Expected uncertain issuance evidence")
        }
        XCTAssertEqual(unsettled.state, .outcomeUnknown)
        let reopened = try await f.reopen()
        let persisted = try await reopened.repository.acquisition(f.request, session: f.signing)
        XCTAssertEqual(persisted, unsettled)
        guard case .recoveryRequired(let recovered, _) = try await reopened.workflow.reconcile(
            f.request, signing: f.signing, reading: f.reading) else {
            return XCTFail("Unattributed readback cannot establish issuance")
        }
        XCTAssertEqual(recovered.acquisitionBinding?.csr, record.acquisitionBinding?.csr)
        XCTAssertEqual(recovered.keyReference, record.keyReference)
        do {
            _ = try await reopened.prepare(f.newRequest())
            XCTFail("Expected the unresolved team issuance to block another attempt")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await reopened.assertIdentityAbsent(record)
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testConcurrentDuplicateSubmissionAndRestartAfterFailedPublication() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let prepared = try await f.prepare()
        let dispatch = try await f.dispatch(prepared)
        f.peer.set(.publicationUnknownBeforeSave)
        async let first = try? f.issue(prepared, dispatch: dispatch)
        async let second = try? f.issue(prepared, dispatch: dispatch)
        let outcomes = await [first, second]
        XCTAssertEqual(outcomes.compactMap { $0 }.count, 1)
        XCTAssertEqual(f.peer.sends, 1)
        try await f.assertIdentityAbsent(prepared)
        let reopened = try await f.reopen()
        f.peer.set(.normal)
        guard case .created(let identity) = try await reopened.workflow.reconcile(f.request,
            signing: f.signing, reading: f.reading) else { return XCTFail("Expected local-only recovery of confirmed issuance") }
        XCTAssertEqual(identity.identityID.rawValue, prepared.subjectID)
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testUnknownAfterSaveUsesExactAtomicReadback() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let prepared = try await f.prepare()
        f.peer.set(.publicationUnknownAfterSave)
        guard case .created(let identity) = try await f.issue(prepared) else {
            return XCTFail("Expected committed identity and lifecycle readback")
        }
        let reopened = try await f.reopen()
        let outcome = try await reopened.workflow.reconcile(f.request, signing: f.signing, reading: f.reading)
        guard case .created(let verified) = outcome else { return XCTFail("Expected reopened completion") }
        XCTAssertEqual(verified, identity)
        XCTAssertEqual(f.peer.sends, 1)
    }

    func testCancellationAndStaleScopeDoNotAuthorizeHandoff() async throws {
        let f = try await AcquisitionFixture.open()
        defer { f.cleanup() }
        let prepared = try await f.prepare()
        let dispatch = try await f.dispatch(prepared)
        let different = try f.newRequest(sessionGeneration: 3)
        do {
            _ = try await f.issue(prepared, request: different, dispatch: dispatch)
            XCTFail("Expected exact generation refusal")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        f.peer.set(.cancelBeforeClaim)
        let task = Task { try await f.issue(prepared, dispatch: dispatch) }
        guard case .recoveryRequired(let held, let issue) = try await task.value else {
            return XCTFail("Expected the exact handoff held during cancellation")
        }
        XCTAssertEqual(issue?.code, .cancelled)
        XCTAssertEqual(held.state, .handoffAuthorized)
        XCTAssertEqual(f.peer.sends, 0)
        guard case .declined(.refused, _) = try await f.workflow.reconcile(f.request,
            signing: f.signing, reading: f.reading) else { return XCTFail("Expected a no-dispatch reconciliation") }
        try await f.assertIdentityAbsent(prepared)
    }

    func testPriorWriterCannotAdmitAcquisition() async throws {
        let f = try await AcquisitionFixture.open(version: PrivateStore.portalMutationWriterSchemaVersion)
        defer { f.cleanup() }
        do {
            _ = try await f.prepare()
            XCTFail("Expected acquisition writer version refusal")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        XCTAssertEqual(f.keychain.writes, 0)
        XCTAssertEqual(f.peer.sends, 0)
    }
}

private struct AcquisitionClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds) }
}

private struct AcquisitionFixture: Sendable {
    let root: URL
    let schema: StoreSchema
    let clock: AcquisitionClock
    let store: PrivateStore
    let keychain: AcquisitionKeychain
    let vault: ScopedVault
    let repository: IdentitiesRepository
    let workflow: CertificateCreation
    let peer: AcquisitionPeer
    let signing: SessionLease
    let mutation: SessionLease
    let reading: SessionLease
    let request: IdentityAcquisition
    let settings: SettingScope
    let name: PortalDisplayName

    static func open(version: UInt32 = PrivateStore.certificateAcquisitionWriterSchemaVersion) async throws -> Self {
        let installation = InstallationID(UUID())
        let owner = try AccountTeamScope(installationID: installation, accountID: AccountID(UUID()),
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
            teamID: AppleTeamID(rawValue: "FIXTURE289"), teamGeneration: .init(rawValue: 3))
        let clock = AcquisitionClock()
        let now = clock.now()
        let deadline = MonotonicDeadline(instant: try now.advanced(byNanoseconds: 120_000_000_000))
        let reference = SessionReference(sessionID: SessionID(UUID()), accountID: owner.accountID,
            accountGeneration: .init(rawValue: 1), sessionGeneration: .init(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "controlled"), revision: .init(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: installation, accountID: owner.accountID),
            generations: ContextGenerations(account: owner.generations.account, session: owner.generations.session),
            protectionClass: .accountCredential)
        func lease(_ purpose: ApplePurpose) throws -> SessionLease {
            try SessionLease(leaseID: UUID(), reference: reference, scope: owner, purpose: purpose,
                credentialReference: credentials, deadline: deadline, issuedAt: now)
        }
        let schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: version, minimumReadableVersion: 1)
        let configured = ProcessInfo.processInfo.environment["BYSTORE_ROUTE_OVERRIDE_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = configured.appendingPathComponent("idn6-" + UUID().uuidString)
        let keychain = AcquisitionKeychain()
        let vault = try ScopedVault(keychain: keychain, clock: clock)
        let request = try IdentityAcquisition(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: owner, keyOwner: .team(AccountTeamKey(accountID: owner.accountID, appleTeamID: XCTUnwrap(owner.teamID))),
            deadline: deadline)
        let signing = try lease(.signingIdentity)
        let mutation = try lease(.portalMutation)
        let reading = try lease(.portalRead)
        let peer = try AcquisitionPeer(mutation: mutation, clock: clock)
        return try await compose(root: root, schema: schema, clock: clock, keychain: keychain, vault: vault, peer: peer,
            signing: signing, mutation: mutation, reading: reading, request: request)
    }

    private static func compose(root: URL, schema: StoreSchema, clock: AcquisitionClock, keychain: AcquisitionKeychain,
        vault: ScopedVault, peer: AcquisitionPeer, signing: SessionLease, mutation: SessionLease,
        reading: SessionLease, request: IdentityAcquisition) async throws -> Self {
        let scope = request.scope.scope
        let store = PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock)
        guard case .ready = try await store.open(schema) else { throw IdentitiesRepositoryFailure.unavailable(scope: scope) }
        peer.connect(store)
        let repository = IdentitiesRepository(store: store, schema: schema, certificateVault: vault)
        await repository.setAcquisitionTestAnchors([peer.rootDER])
        let settings = try SettingScope(installationID: scope.installationID)
        let admission = ScopedPortalMutationAdmission(store: store, schema: schema, configurationScope: settings,
            exchange: peer, fence: peer, clock: clock)
        let adapter = SideSignPortalAdapter(transport: peer, readAuthority: { lease in
            guard lease == mutation || lease == reading else { throw PortalTransportFailure.make(.staleGeneration, scope: scope) }
            return PortalReadAuthority(lease: lease, configuration: .init(rawValue: 0), program: .free)
        }, clock: clock, recordID: { _ in throw PortalTransportFailure.make(.invalidInput) }, mutationAdmission: admission)
        return Self(root: root, schema: schema, clock: clock, store: store, keychain: keychain, vault: vault, repository: repository,
            workflow: CertificateCreation(custody: repository, portal: adapter, clock: clock), peer: peer, signing: signing,
            mutation: mutation, reading: reading, request: request, settings: settings,
            name: try PortalDisplayName(rawValue: "Fixture-private-name"))
    }

    func reopen() async throws -> Self {
        try await store.close()
        return try await Self.compose(root: root, schema: schema, clock: clock, keychain: keychain, vault: vault,
            peer: peer, signing: signing, mutation: mutation, reading: reading, request: request)
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    func newRequest(sessionGeneration: UInt64 = 2) throws -> IdentityAcquisition {
        let scope = request.scope
        let other = try AccountTeamScope(scope: scope.scope, generations: ContextGenerations(account: scope.generations.account,
            session: .init(rawValue: sessionGeneration), team: scope.generations.team))
        return try IdentityAcquisition(operation: .init(operationID: .init(UUID()), attemptID: .init(UUID())),
            scope: other, keyOwner: request.keyOwner, deadline: request.deadline)
    }

    func prepare(_ candidate: IdentityAcquisition? = nil) async throws -> IdentityLifecycleRecord {
        try await workflow.prepare(candidate ?? request, signing: signing, name: name, usage: .development,
            configurationScope: settings, configurationRevision: .init(rawValue: 0))
    }

    func dispatch(_ record: IdentityLifecycleRecord) async throws -> CertificateAcquisitionDispatch {
        let bound = try XCTUnwrap(record.acquisitionBinding)
        let prepared = try bound.request()
        let scope = request.scope
        let key = try PortalResourceKey(accountTeam: AccountTeamKey(accountID: scope.accountID, appleTeamID: XCTUnwrap(scope.teamID)),
            kind: .certificate, resourceID: bound.fingerprint.digest.hex)
        let id = EffectID(UUID())
        let authority = PortalReadAuthority(lease: mutation, configuration: .init(rawValue: 0), program: .free)
        let command = try PortalCommand(scope: scope, operation: record.operation, effectID: id,
            mutation: .submitCertificateCSR(key: key, request: prepared), preconditions: [.init(key: key, expectedRevision: nil)],
            expectedPriorStateDigest: bound.csrDigest, desiredStateDigest: bound.csrDigest, observedPolicy: .create)
        let version = OperationPlanVersion(revision: 1, digest: bound.csrDigest)
        let effect = EffectIntent(operationID: record.operation.operationID, effectID: id, attemptID: record.operation.attemptID,
            planVersion: version, kind: .portalMutation, scope: scope.scope, generations: scope.generations,
            subjectIDs: [.team(key.accountTeam), key.evidenceSubject], desiredDigest: bound.csrDigest,
            priorDigest: bound.csrDigest, deadline: request.deadline, requiresObservation: true)
        let observed = try await peer.inspect(command, effect: effect, authority: authority)
        let submission = try SideSignPortalMutations.request(for: command, effect: effect, authority: authority,
                                                            facts: observed.facts, now: clock.now())
        return try CertificateAcquisitionDispatch(effectID: id, priorDigest: observed.digest(submission: submission, command: command),
                                                   version: version)
    }

    func issue(_ prepared: IdentityLifecycleRecord, request candidate: IdentityAcquisition? = nil,
               dispatch: CertificateAcquisitionDispatch? = nil) async throws -> CertificateCreation.Result {
        let authorized: CertificateAcquisitionDispatch
        if let dispatch { authorized = dispatch } else { authorized = try await self.dispatch(prepared) }
        return try await workflow.issue(prepared, dispatch: authorized, request: candidate ?? request,
            signing: signing, mutation: mutation, reading: reading)
    }

    func binding(_ reference: IdentityReference) async throws -> IdentityKeyBindingRecord {
        let result = try await store.readHistorical(owner: .identities, key: .identity(reference.identityID),
            scope: reference.scope, generations: reference.generations)
        guard case .identityKeyBinding(let binding) = try result?.valueForCurrentWork() else {
            throw IdentitiesRepositoryFailure.unavailable(scope: reference.scope)
        }
        return binding
    }

    func assertIdentityAbsent(_ record: IdentityLifecycleRecord) async throws {
        let value = try await repository.read(identityID: IdentityID(record.subjectID), scope: record.scope,
                                               generations: record.generations)
        XCTAssertNil(value)
    }

    func assertKeyHeld(_ key: SecretRef) async throws {
        let authorization = try VaultScope(owner: .identities, operation: request.operation, scope: key.scope,
            generations: key.generations, allowedActions: [.borrow, .remove], allowedPurposes: [.signingKey],
            deadline: request.deadline)
        for command in [VaultCommand.borrow(key, operation: request.operation, leaseDeadline: request.deadline),
                        .remove(key, operation: request.operation)] {
            do {
                _ = try await vault.vault(command, authorization: authorization)
                XCTFail("A pending key must remain held")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .userRejected)
            }
        }
    }
}

private final class AcquisitionKeychain: ScopedVaultKeychainClient, @unchecked Sendable {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "byStore.IDN0006.fixture")
    private let lock = NSLock()
    private var records: [String: ScopedVaultKeychainRecord] = [:]
    private var failWrites = false
    private var writeCount = 0

    var writes: Int { lock.withLock { writeCount } }
    func setFailWrites(_ fail: Bool) { lock.withLock { failWrites = fail } }

    func substituteOnlyItem(with bytes: Data) {
        lock.withLock {
            guard records.count == 1, let account = records.keys.first else {
                return XCTFail("Fixture expects the single staged key")
            }
            records[account]?.secret = bytes
        }
    }

    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        lock.withLock {
            writeCount += 1
            if failWrites { return .status(errSecInteractionNotAllowed) }
            guard records[account] == nil else { return .status(errSecDuplicateItem) }
            let attributes = ScopedVaultKeychainAttributes(itemClass: kSecClassGenericPassword as String,
                serviceIdentifier: policy.serviceIdentifier, account: account,
                accessibility: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String, synchronizable: false, accessGroup: nil)
            records[account] = ScopedVaultKeychainRecord(metadata: metadata, secret: Data(secret), attributes: attributes)
            return .status(errSecSuccess)
        }
    }

    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        lock.withLock {
            guard var item = records[account] else { return .failure(errSecItemNotFound) }
            if !includeSecret { item.secret = nil }
            return .success(item)
        }
    }

    func delete(account: String) -> OSStatus {
        lock.withLock { records.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess }
    }
}

/// Only controlled local replies enter the authenticated M05 seam. Security.framework
/// signs the synthetic fixture leaf for the actual CSR, including in the iOS test host.
private final class AcquisitionPeer: PortalMutationExchange, PortalMutationAuthorityFence, PortalScopedTransport, @unchecked Sendable {
    enum Mode: Sendable { case normal, quota, wrongCertificate, lostReply, cancelBeforeClaim,
        publicationUnknownBeforeSave, publicationUnknownAfterSave, incompleteList, substitutedListing }

    let issuedID = "fixture-issued-289"
    let rootDER: Data
    private let signer: AcqFixtureIssuer
    private let mutation: SessionLease
    private let clock: AcquisitionClock
    private let lock = NSLock()
    private var mode: Mode = .normal
    private var sendCount = 0
    private var issuedDER: Data?
    private var store: PrivateStore?

    var sends: Int { lock.withLock { sendCount } }
    var leaf: Data? { lock.withLock { issuedDER } }
    func connect(_ store: PrivateStore) { lock.withLock { self.store = store } }
    func set(_ mode: Mode) { lock.withLock { self.mode = mode } }

    init(mutation: SessionLease, clock: AcquisitionClock) throws {
        self.mutation = mutation
        self.clock = clock
        let signer = try AcqFixtureIssuer(team: XCTUnwrap(mutation.scope.teamID).rawValue)
        self.signer = signer
        rootDER = signer.rootDER
    }

    func inspect(_ command: PortalCommand, effect: EffectIntent,
                 authority: PortalReadAuthority) async throws -> PortalMutationObservation {
        let now = clock.now()
        let date = Date()
        let quota = try TeamQuotaEvidence(code: TeamQuotaCode(rawValue: "certificate.limit"),
            observedValue: lock.withLock { mode == .quota ? 1 : 0 }, limit: 1,
            evidenceLevel: .independentlyObserved, observedAt: date)
        return PortalMutationObservation(authority: authority, route: .issueDevelopmentCertificate,
            snapshot: try PortalRevisionSnapshot(scope: command.scope,
                resources: command.resourceKeys.map { .init(key: $0, state: .absent) }, observedAt: date),
            facts: SideSignPortalMutationFacts(resources: [:], appGroupMembership: nil), quota: quota,
            dependentKeys: [], naturalKeyAbsent: true, requestID: RequestID(UUID()), started: now, completed: now)
    }

    func consent(_ disclosure: PortalMutationDisclosure) async throws -> DecisionAnswer {
        XCTAssertEqual(disclosure.route, .issueDevelopmentCertificate)
        XCTAssertFalse(disclosure.requiresDestructiveConsent)
        let request = disclosure.decision
        return DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
            generations: request.generations, choice: .approve)
    }

    func prepare(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalMutationSubmission {
        XCTAssertEqual(session, mutation)
        if lock.withLock({ mode == .cancelBeforeClaim }) { withUnsafeCurrentTask { $0?.cancel() } }
        return PortalMutationSubmission(requestID: request.id) {
            let mode = self.lock.withLock {
                self.sendCount += 1
                return self.mode
            }
            return PortalMutationResponse {
                if mode == .lostReply { throw PortalTransportFailure.make(.transportFailure) }
                return PortalWireReply(requestID: request.id, url: request.url, status: 200,
                    body: Data(#"{"resultCode":0}"#.utf8), complete: true)
            }
        }
    }

    func verify(_ response: PortalWireReply, submission: SideSignPortalMutationRequest, command: PortalCommand,
                prior: PortalMutationObservation) async throws -> PortalMutationReadback {
        guard case .submitCertificateCSR(let key, let csr) = command.mutation else {
            throw PortalTransportFailure.make(.integrityFailure)
        }
        let (mode, number) = lock.withLock { (mode, sendCount) }
        let certificate = try signer.issue(csr: csr.bytes, substitute: mode == .wrongCertificate, serial: number + 1)
        lock.withLock { issuedDER = certificate }
        let resource = try PortalResourceKey(accountTeam: key.accountTeam, kind: .certificate, resourceID: issuedID)
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: certificate)))
        return PortalMutationReadback(resources: [PortalResourceResult(key: key,
            state: .present(version: .unversioned, stateDigest: digest), createdResource: resource)],
            issuedPublicKey: csr.expectedPublicKey)
    }

    func withCurrentPortalAuthority<Result: Sendable>(_ session: SessionLease, _ body: @Sendable () async throws -> Result)
    async throws -> Result {
        guard session == mutation else { throw PortalTransportFailure.make(.staleGeneration) }
        return try await body()
    }

    func read(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalWireReply {
        guard session.purpose == .portalRead else { throw PortalTransportFailure.make(.userRejected) }
        let (mode, store) = lock.withLock { (mode, store) }
        if mode == .publicationUnknownBeforeSave { await store?.armFaultForTesting(.unknownBeforeSave) }
        if mode == .publicationUnknownAfterSave { await store?.armFaultForTesting(.unknownAfterSave) }
        let leaf = try XCTUnwrap(leaf)
        let resource = mode == .substitutedListing ? "fixture-unrelated-289" : issuedID
        let reply = #"{"data":[{"id":"\#(resource)","type":"certificates","attributes":{"certificateContent":"\#(leaf.base64EncodedString())"}}]}"#
        return PortalWireReply(requestID: request.id, url: request.url, status: 200, body: Data(reply.utf8),
                               complete: mode != .incompleteList)
    }

    func prepareRevocation(_ request: PortalWireRequest, session: SessionLease) async throws -> PortalPreparedRevocation {
        XCTFail("Acquisition never requests revocation")
        throw PortalTransportFailure.make(.userRejected)
    }
}

/// Minimal DER assembly for generated test certificates. Only Security.framework performs
/// key generation or signing. This fixture has no trust or issuance role outside this test suite.
private struct AcqFixtureIssuer {
    let rootDER: Data
    private let key: SecKey
    private let issuer: [UInt8]
    private let subjectKey: [UInt8]
    private let team: String

    init(team: String) throws {
        let parameters = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048] as CFDictionary
        let key = try XCTUnwrap(SecKeyCreateRandomKey(parameters, nil))
        self.key = key
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let pkcs1 = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        subjectKey = Self.der(0x30, [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
            0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00] + Self.der(0x03, [0] + pkcs1))
        issuer = Self.name("byStore synthetic issuer", team: nil)
        self.team = team
        rootDER = try Self.certificate(key: key, issuer: issuer, subject: issuer, spki: subjectKey, serial: 1, ca: true)
    }

    func issue(csr: Data, substitute: Bool, serial: Int) throws -> Data {
        let pem = try XCTUnwrap(String(data: csr, encoding: .utf8))
        let parts = pem.split(separator: "\n")
        let bytes = try XCTUnwrap(Data(base64Encoded: parts.dropFirst().dropLast().joined()))
        let outer = try Self.fields(Array(bytes))
        let root = try XCTUnwrap(outer.first)
        let request = try XCTUnwrap(Self.fields(root.body).first)
        let fields = try Self.fields(request.body)
        guard fields.count >= 3, fields[2].tag == 0x30 else { throw IdentitiesRepositoryFailure.invalid() }
        return try Self.certificate(key: key, issuer: issuer, subject: Self.name("byStore synthetic leaf", team: team),
            spki: substitute ? subjectKey : Self.der(0x30, fields[2].body), serial: UInt8(serial), ca: false)
    }

    private static func certificate(key: SecKey, issuer: [UInt8], subject: [UInt8],
        spki: [UInt8], serial: UInt8, ca: Bool) throws -> Data {
        let signatureAlgorithm: [UInt8] = [0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
            0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00]
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = TimeZone(secondsFromGMT: 0)
        time.dateFormat = "yyMMddHHmmss'Z'"
        let now = Date()
        let validity = der(0x30, der(0x17, Array(time.string(from: now.addingTimeInterval(-3600)).utf8))
            + der(0x17, Array(time.string(from: now.addingTimeInterval(86_400)).utf8)))
        func ext(_ oid: [UInt8], _ value: [UInt8], critical: Bool = false) -> [UInt8] {
            der(0x30, der(0x06, oid) + (critical ? [0x01, 0x01, 0xff] : []) + der(0x04, value))
        }
        let basic = ext([0x55, 0x1d, 0x13], ca ? [0x30, 0x03, 0x01, 0x01, 0xff] : [0x30, 0x00], critical: true)
        let usage = ext([0x55, 0x1d, 0x0f], ca ? [0x03, 0x02, 0x01, 0x06] : [0x03, 0x02, 0x07, 0x80], critical: true)
        let eku = ca ? [] : ext([0x55, 0x1d, 0x25], [0x30, 0x0a, 0x06, 0x08, 0x2b, 0x06, 0x01, 0x05,
                                                         0x05, 0x07, 0x03, 0x03])
        var fields: [UInt8] = [0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01, serial]
        fields += signatureAlgorithm
        fields += issuer
        fields += validity
        fields += subject
        fields += spki
        fields += der(0xa3, der(0x30, basic + usage + eku))
        let body = der(0x30, fields)
        let signature = try XCTUnwrap(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(body) as CFData, nil)) as Data
        return Data(der(0x30, body + signatureAlgorithm + der(0x03, [0] + signature)))
    }

    private static func name(_ commonName: String, team: String?) -> [UInt8] {
        func attribute(_ code: UInt8, _ text: String) -> [UInt8] {
            der(0x31, der(0x30, [0x06, 0x03, 0x55, 0x04, code] + der(0x0c, Array(text.utf8))))
        }
        return der(0x30, attribute(3, commonName) + (team.map { attribute(11, $0) } ?? []))
    }

    private static func der(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        if body.count < 128 { return [tag, UInt8(body.count)] + body }
        if body.count <= 255 { return [tag, 0x81, UInt8(body.count)] + body }
        return [tag, 0x82, UInt8(body.count >> 8), UInt8(body.count & 255)] + body
    }

    private static func fields(_ bytes: [UInt8]) throws -> [(tag: UInt8, body: [UInt8])] {
        var offset = 0
        var fields: [(UInt8, [UInt8])] = []
        while offset < bytes.count {
            guard offset + 2 <= bytes.count else { throw IdentitiesRepositoryFailure.invalid() }
            let tag = bytes[offset]
            var length = Int(bytes[offset + 1])
            offset += 2
            if length >= 128 {
                let digits = length - 128
                guard (1...2).contains(digits), offset + digits <= bytes.count else { throw IdentitiesRepositoryFailure.invalid() }
                length = 0
                for index in offset..<(offset + digits) { length = length * 256 + Int(bytes[index]) }
                offset += digits
            }
            guard length <= bytes.count - offset else { throw IdentitiesRepositoryFailure.invalid() }
            fields.append((tag, Array(bytes[offset..<(offset + length)])))
            offset += length
        }
        return fields
    }
}
