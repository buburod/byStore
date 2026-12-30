import Foundation
import XCTest
@_spi(PortalTransport) @_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTPOR0002Tests: XCTestCase {
    func testRegistrationAdmissionRejectsCaseVariantOfAnExistingDevice() throws {
        let f = try RegistrationFixture()
        let existing = try f.descriptor("PRIVATE-DEVICE-123")
        let create = try f.create()
        let facts = SideSignPortalMutationFacts(resources: [existing.key: .device(existing)],
            appGroupMembership: nil, permittedCapabilities: [])
        let authority = PortalReadAuthority(lease: create.session, configuration: ConfigurationRevision(rawValue: 1),
                                            program: .free)
        XCTAssertThrowsError(try SideSignPortalMutations.request(for: create.command, effect: create.intent,
            authority: authority, facts: facts, now: f.clock.now())) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
    }

    func testFreshCaseInsensitiveMatchCommitsHintAndReopensWithoutGrantingAuthority() async throws {
        try await withFixture { f in
            let device = try f.descriptor("PRIVATE-DEVICE-123", status: .unknown)
            await f.portal.setDevices([device])
            let empty = try await f.registration.cachedState(f.request)
            XCTAssertFalse(empty.cachedRegistrationHint)
            guard case .reused(let observed) = try await f.registration.registerCurrentDevice(f.request) else {
                return XCTFail("Expected observation of the exact registered device")
            }
            XCTAssertEqual(observed, device)
            XCTAssertEqual(observed.status, .unknown)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected current store") }
            let reopened = try await f.registration.cachedState(f.request)
            XCTAssertTrue(reopened.cachedRegistrationHint)
            XCTAssertTrue(reopened.requiresCurrentRegistrationRevalidation)
            XCTAssertEqual(reopened.context, try f.request.context())
            for diagnostic in [String(describing: reopened), String(reflecting: reopened)] {
                XCTAssertFalse(diagnostic.contains("PRIVATE-DEVICE"))
                XCTAssertFalse(diagnostic.contains("PRIVATE-TEAM"))
            }
            await f.portal.setDevices([])
            guard case .registrationNeeded = try await f.registration.registerCurrentDevice(f.request) else {
                return XCTFail("The reopened hint must not supply registration proof")
            }
            let writes = await f.portal.writes
            XCTAssertEqual(writes, 0)
        }
    }

    func testConfirmedCreationRequiresExactCurrentReadback() async throws {
        try await withFixture { f in
            let device = try f.descriptor("private-device-123")
            let create = try f.create()
            await f.portal.setOutcome(.confirmed, returned: device)
            guard case .registered(let result, let receipt) = try await f.registration.registerCurrentDevice(f.request,
                                                                                                          create: create) else {
                return XCTFail("Expected the receipt and matching authenticated readback")
            }
            XCTAssertEqual(result, device)
            XCTAssertEqual(receipt.effectID, create.intent.effectID)
            let hint = try await f.registration.cachedState(f.request)
            XCTAssertTrue(hint.cachedRegistrationHint)
            let writes = await f.portal.writes
            XCTAssertEqual(writes, 1)
        }
    }

    func testUnknownAndMisattributedReadbackLeaveHintUnset() async throws {
        for certainty in [EffectCertainty.unknown, .confirmed] {
            try await withFixture { f in
                let foreign = try f.descriptor("different-private-identifier")
                let create = try f.create()
                await f.portal.setOutcome(certainty, returned: foreign)
                guard case .recoveryRequired(let receipt, let failure) = try await f.registration.registerCurrentDevice(
                    f.request, create: create) else { return XCTFail("Expected retained operation context") }
                XCTAssertEqual(receipt.operation, f.request.device.operation)
                XCTAssertEqual(receipt.effectID, create.intent.effectID)
                XCTAssertEqual(failure?.code, certainty == .unknown ? nil : .integrityFailure)
                let hint = try await f.registration.cachedState(f.request)
                XCTAssertFalse(hint.cachedRegistrationHint)
                let writes = await f.portal.writes
                XCTAssertEqual(writes, 1)
            }
        }
    }

    func testIncompleteAndAmbiguousInventoryCannotSupplyAbsenceOrPersistAFlag() async throws {
        try await withFixture { f in
            let first = try f.descriptor("PRIVATE-DEVICE-123", resourceID: "device-a")
            let second = try f.descriptor("private-device-123", resourceID: "device-b")
            await f.portal.setDevices([first, second])
            try await expectFailure(.integrityFailure) {
                _ = try await f.registration.registerCurrentDevice(f.request, create: f.create())
            }
            let count = PortalPageRequest.maximumPageSize
            await f.portal.setDevices(try (0...count).map { try f.descriptor("other-\($0)", resourceID: "row-\($0)") })
            await f.portal.changeRevisionAfterFirstPage()
            try await expectFailure(.staleGeneration) {
                _ = try await f.registration.registerCurrentDevice(f.request, create: f.create())
            }
            let hint = try await f.registration.cachedState(f.request)
            XCTAssertFalse(hint.cachedRegistrationHint)
            let writes = await f.portal.writes
            XCTAssertEqual(writes, 0)
        }
    }

    func testRecoverableObservationOffersExactRetrySkipAndCancelDecisions() async throws {
        try await withFixture { f in
            await f.portal.failNextRead()
            guard case .registrationNeeded = try await f.registration.registerCurrentDevice(f.request, decide: { ask, _ in
                XCTAssertEqual(ask.choices, [.retry, .skip, .cancelOperation])
                return f.answer(ask, .retry)
            }) else { return XCTFail("Expected a second bounded read") }
            await f.portal.failNextRead()
            guard case .skipped = try await f.registration.registerCurrentDevice(f.request, decide: { ask, _ in
                f.answer(ask, .skip)
            }) else { return XCTFail("Expected owner-selected skip") }
            await f.portal.failNextRead()
            try await expectFailure(.cancelled) {
                _ = try await f.registration.registerCurrentDevice(f.request, decide: { ask, _ in f.answer(ask, .cancelOperation) })
            }
            await f.portal.failNextRead()
            try await expectFailure(.staleGeneration) {
                _ = try await f.registration.registerCurrentDevice(f.request, decide: { ask, _ in
                    DecisionAnswer(requestID: DecisionID(rawValue: UUID()), operationID: ask.operationID,
                                   attemptID: ask.attemptID, generations: ask.generations, choice: .retry)
                })
            }
            let writes = await f.portal.writes
            XCTAssertEqual(writes, 0)
        }
    }

    func testStaleSelectedDeviceAndExpiredRequestDoNotSend() async throws {
        try await withFixture { f in
            let changed = DeviceRequestContext(operation: f.request.device.operation, scope: f.request.device.scope,
                generations: ContextGenerations(device: DeviceGeneration(rawValue: 99),
                                                pairing: f.request.device.generations.pairing),
                deadline: f.request.device.deadline)
            try await expectFailure(.staleGeneration) {
                _ = try await f.registration.registerCurrentDevice(
                    DeviceRegistration.Request(device: changed, session: f.request.session, name: f.request.name), create: f.create())
            }
            f.clock.advance(to: f.request.device.deadline.instant)
            try await expectFailure(.deadlineExceeded) {
                _ = try await f.registration.registerCurrentDevice(f.request)
            }
            let reads = await f.portal.reads
            let writes = await f.portal.writes
            XCTAssertEqual(reads, 0)
            XCTAssertEqual(writes, 0)
        }
    }

    func testWriterFencesExactSelectedPeerBeforeHandoffAndPersistsTheBinding() async throws {
        try await withFixture { f in
            let create = try f.create()
            let configuration = try SettingScope(installationID: create.session.scope.installationID)
            let counter = RegistrationSubmissions()
            let submission = PortalMutationSubmission(requestID: RequestID(rawValue: UUID()), submit: {
                counter.increment()
                return PortalMutationResponse(response: { throw PortalTransportFailure.make(.transportFailure) })
            })
            func submit(_ peer: PairingPeerBinding) async throws -> PortalMutationJournalRecord {
                let binding = try PrivateStore.registrationBinding(SelectedRegistrationDevice(context: f.request.device, peer: peer))
                let claim = PortalMutationClaim(operation: create.command.operation, effectID: create.intent.effectID,
                    scope: create.intent.scope, generations: create.intent.generations, consentID: DecisionID(rawValue: UUID()),
                    previousState: f.digest, desiredState: f.digest, commandDigest: f.digest,
                    planRevision: create.intent.planVersion.revision, planDigest: create.intent.planVersion.digest,
                    protectedTargets: [f.digest], route: .addDevice, registration: binding, normalizedDeviceTarget: f.digest)
                return try await f.store.handoffPortalMutation(claim, session: create.session,
                    configurationScope: configuration, configuration: ConfigurationRevision(rawValue: 0),
                    deadline: create.intent.deadline, submission: submission, schema: f.schema).0
            }
            let peer = f.device.peer
            let wrongPeer = try PairingPeerBinding(deviceID: peer.deviceID, protocolKind: peer.protocolKind,
                liveIdentifier: DevicePeerIdentifier("other-private-peer"), publicKeyFingerprint: peer.publicKeyFingerprint)
            try await expectFailure(.staleGeneration) { _ = try await submit(wrongPeer) }
            XCTAssertEqual(counter.count, 0)
            let record = try await submit(peer)
            XCTAssertEqual(record.claim.registration?.scope, f.request.device.scope)
            XCTAssertEqual(record.claim.registration?.generations, f.request.device.generations)
            XCTAssertEqual(counter.count, 1)
            try await f.store.close()
            guard case .ready = try await f.store.open(f.schema) else { return XCTFail("Expected journal reopen") }
            let stored = try await f.store.readPortalMutation(create.intent, schema: f.schema)
            XCTAssertEqual(stored?.claim, record.claim)
            let replay = try await submit(peer)
            XCTAssertEqual(replay.claim, record.claim)
            XCTAssertEqual(counter.count, 1)
        }
    }

    func testAnUncertainHintWriteRequiresReadbackBeforeReportingReuse() async throws {
        try await withFixture { f in
            await f.portal.setDevices([try f.descriptor("private-device-123")])
            await f.store.armFaultForTesting(.unknownAfterSave)
            try await expectFailure(.unknownOutcome) {
                _ = try await f.registration.registerCurrentDevice(f.request)
            }
            let state = try await f.registration.cachedState(f.request)
            XCTAssertTrue(state.cachedRegistrationHint)
            XCTAssertTrue(state.requiresCurrentRegistrationRevalidation)
            let writes = await f.portal.writes
            XCTAssertEqual(writes, 0)
        }
    }

    func testCancelledRequestAndDisabledDeviceDoNotSend() async throws {
        try await withFixture { f in
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await f.registration.registerCurrentDevice(f.request)
            }
            try await expectFailure(.cancelled) { _ = try await cancelled.value }
            let reads = await f.portal.reads
            XCTAssertEqual(reads, 0)
            await f.portal.setDevices([try f.descriptor("private-device-123", status: .disabled)])
            guard case .skipped = try await f.registration.registerCurrentDevice(f.request, create: f.create(),
                decide: { ask, failure in
                    XCTAssertEqual(failure.code, .unavailable)
                    return f.answer(ask, .skip)
                }) else {
                return XCTFail("Expected skipped registration")
            }
            let writes = await f.portal.writes
            let hint = try await f.registration.cachedState(f.request)
            XCTAssertFalse(hint.cachedRegistrationHint)
            XCTAssertEqual(writes, 0)
        }
    }

    func testOwnerStoreRejectsGenericWriteAndKeepsLastGoodOnSaveFailure() async throws {
        try await withFixture { f in
            let context = try f.request.context()
            let revision = try await f.store.revision(for: context.scope, generations: context.registrationGenerations)
            let flag = M05DeviceRegistrationState(context: context, cachedRegistrationHint: true)
            let forged = try OwnerMutationPlan(id: UUID(), owner: .portal, operation: f.request.device.operation,
                scope: context.scope, generations: context.registrationGenerations, deadline: f.request.device.deadline,
                mutations: [.upsert(.portalRegistration(flag))])
            try await expectFailure(.userRejected) {
                _ = try await f.store.commit(.ownerChanges(forged), expectedRevision: revision)
            }
            await f.portal.setDevices([try f.descriptor("private-device-123")])
            await f.store.armFaultForTesting(.saveFailedBeforeCommit)
            try await expectFailure(.persistenceFailure) {
                _ = try await f.registration.registerCurrentDevice(f.request)
            }
            let unchanged = try await f.registration.cachedState(f.request)
            XCTAssertFalse(unchanged.cachedRegistrationHint)
            let latest = try await f.store.revision(for: context.scope, generations: context.registrationGenerations)
            XCTAssertEqual(latest, revision)
        }
    }

    private func withFixture(_ body: (RegistrationFixture) async throws -> Void) async throws {
        let fixture = try RegistrationFixture()
        do {
            try await fixture.open()
            try await body(fixture)
            try await fixture.store.close()
            try FileManager.default.removeItem(at: fixture.root)
        } catch {
            try? await fixture.store.close()
            try? FileManager.default.removeItem(at: fixture.root)
            throw error
        }
    }

    private func expectFailure(_ code: FailureCode, _ body: () async throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await body()
            XCTFail("Expected a typed failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, code, file: file, line: line)
            XCTAssertFalse(String(describing: failure).contains("private-device"), file: file, line: line)
            XCTAssertFalse(String(reflecting: failure).contains("PRIVATE-TEAM"), file: file, line: line)
        }
    }
}

private struct RegistrationFixture: Sendable {
    let root: URL
    let store: PrivateStore
    let schema: StoreSchema
    let clock = RegistrationClock()
    let portal: RegistrationPeer
    let request: DeviceRegistration.Request
    let registration: DeviceRegistration
    let device: DeviceIdentitySnapshot
    let digest: ByStoreDomain.SHA256Digest
    let team: AccountTeamKey

    init() throws {
        let installation = InstallationID(rawValue: UUID())
        let account = AccountID(rawValue: UUID())
        let accountScope = try AccountTeamScope(installationID: installation, accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            teamID: AppleTeamID(rawValue: "PRIVATE-TEAM"), teamGeneration: TeamGeneration(rawValue: 3))
        team = AccountTeamKey(accountID: account, appleTeamID: accountScope.teamID!)
        let deviceID = DeviceID(rawValue: UUID())
        digest = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 3, count: 32))
        let peer = try PairingPeerBinding(deviceID: deviceID, protocolKind: .lockdown,
            liveIdentifier: DevicePeerIdentifier("private-device-123"), publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
        device = try DeviceIdentitySnapshot(peer: peer, model: nil, productType: "iPhoneX,1",
            operatingSystemBuild: "fixture-build", evidence: RedactedEvidence(level: .cryptographicallyVerified,
                                                                             expectedDigest: digest, actualDigest: digest))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 20_000))
        let deviceScope = try Scope(installationID: installation, deviceID: deviceID)
        let context = DeviceRequestContext(operation: Self.operation(), scope: deviceScope,
            generations: ContextGenerations(device: DeviceGeneration(rawValue: 4), pairing: PairingGeneration(rawValue: 5)),
            deadline: deadline)
        let reference = SessionReference(sessionID: SessionID(rawValue: UUID()), accountID: account,
            accountGeneration: AccountGeneration(rawValue: 1), sessionGeneration: SessionGeneration(rawValue: 2),
            providerPolicy: try ProviderPolicyReference(providerID: ProviderID(rawValue: "synthetic"),
                revision: ProviderConfigurationRevision(rawValue: 1)))
        let credentials = SecretRef(id: UUID(), owner: .accounts, purpose: .accountCredential,
            scope: try Scope(installationID: installation, accountID: account),
            generations: ContextGenerations(account: accountScope.generations.account, session: accountScope.generations.session),
            protectionClass: .accountCredential)
        let session = try SessionLease(leaseID: UUID(), reference: reference, scope: accountScope, purpose: .portalRead,
            credentialReference: credentials, deadline: deadline, issuedAt: clock.now())
        request = try DeviceRegistration.Request(device: context, session: session, name: PortalDisplayName(rawValue: "Private Test Device"))
        root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTPOR0002-\(UUID())", isDirectory: true)
        schema = try StoreSchema(id: StoreSchemaID(rawValue: UUID()), version: PrivateStore.configurationWriterSchemaVersion,
                                 minimumReadableVersion: 1)
        store = PrivateStore(rootURL: root, installationID: installation, clock: clock, writerAuthorized: true)
        portal = RegistrationPeer()
        registration = DeviceRegistration(portal: portal, store: store, clock: clock,
            verifiedDevice: { [device] _ in device },
            requireCurrent: { current, candidate in
                guard current == context, candidate.scope == accountScope, candidate.reference == session.reference else {
                    throw PortalTransportFailure.make(.staleGeneration, scope: candidate.scope.scope)
                }
            })
    }

    func open() async throws {
        guard case .ready = try await store.open(schema) else { throw PortalTransportFailure.make(.unavailable) }
        let owner = request.session.scope
        let reference = AccountReference(accountID: owner.accountID, revision: AccountRecordRevision(rawValue: 1),
                                         generation: owner.generations.account!)
        let proof = try AppleAccountIdentityClaim(realmID: AppleRealmID(rawValue: "synthetic"),
                                                   dsid: AppleDSID(rawValue: "123456789"))
        let account = try AccountRecord(reference: reference, installationID: owner.installationID,
            emailLocator: AccountEmailLocator(rawValue: "fixture@example.invalid"), displayName: "Synthetic",
            verifiedIdentity: VerifiedAppleAccountIdentity(claim: proof), status: .verified,
            selectedMembership: nil, credentialReference: nil)
        try await activate(owner: .accounts, scope: owner.scope, generations: owner.generations, record: .account(account))
        let scope = request.device.scope
        let generations = request.device.generations
        let credential = SecretRef(id: UUID(), owner: .pairing, purpose: .pairingCredential, scope: scope,
                                   generations: generations, protectionClass: .pairingCredential)
        let identity = PairingRecordIdentity(recordID: PairingRecordID(rawValue: UUID()),
                                             contentDigest: PairingRecordContentDigest(digest: digest))
        let candidate = try PairingRecordRef(identity: identity, peer: device.peer, revision: 1, formatVersion: 1,
                                             credential: credential, scope: scope, generations: generations, status: .unverified)
        let space = try RecoveryPartition(family: .pairingState, scope: scope, storage: .vault)
        let namespace = try ScopedVault.recoveryNamespaceDigest(for: .pairing(identity: identity,
                                                                               protocolKind: device.peer.protocolKind))
        let material = try RecoveryResource(partition: space, reference: .vault(credential, namespaceDigest: namespace))
        let repository = DeviceConnectivityRepository(store: store, schema: schema, installation: owner.installationID,
            vault: RegistrationPairingMetadata(resource: material), authority: RegistrationPairingAuthority(device: device),
            authorityID: UUID(), clock: clock)
        let revision = try await store.revision(for: scope, generations: generations)
        _ = try await repository.commit(.select(candidate), context: DeviceRequestContext(operation: Self.operation(),
            scope: scope, generations: generations, deadline: request.device.deadline), expected: revision, expectedSelectionRevision: 0)
    }

    private func activate(owner: ConfigurationGenerationOwner, scope: Scope, generations: ContextGenerations,
                          record: OwnerStoreRecord) async throws {
        let authority = RegistrationGenerationAuthority(store: store,
            registration: ConfigurationGenerationRegistration(owner: owner, authorityID: UUID(), instanceID: UUID()))
        let token = try await store.registerConfigurationGenerationAuthority(authority)
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let previous = ConfigurationGenerationOwnerState(scope: try Scope(installationID: scope.installationID),
            generations: ContextGenerations(), ownerRevision: 0)
        let intent = ConfigurationGenerationIntent(schemaID: schema.id.rawValue, writerVersion: schema.version,
            registration: authority.registration, operation: Self.operation(), previous: previous,
            proposed: ConfigurationGenerationOwnerState(scope: scope, generations: generations, ownerRevision: 1),
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
        let prepared = try await store.beginConfigurationGenerationTransition(intent, registrationToken: token,
                                                                                deadline: request.device.deadline)
        let dispatch = try await store.dispatchConfigurationGenerationTransition(prepared)
        let revision = try await store.revision(for: scope, generations: generations)
        let plan = try OwnerMutationPlan(id: intent.operation.attemptID.rawValue, owner: record.owner,
            operation: intent.operation, scope: scope, generations: generations, deadline: request.device.deadline,
            mutations: [.upsert(record)])
        let result = try await store.commitConfigurationGenerationOwner(.ownerChanges(plan),
                                                                        expectedRevision: revision, dispatch: dispatch)
        guard result.certainty == .confirmed else { throw PortalTransportFailure.make(.unknownOutcome) }
        _ = try await store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
    }

    func descriptor(_ identifier: String, resourceID: String = "fixture-device-row",
                    status: PortalDeviceStatus = .enabled) throws -> PortalDeviceDescriptor {
        try PortalDeviceDescriptor(key: PortalResourceKey(accountTeam: team, kind: .device, resourceID: resourceID),
            identifier: PortalDeviceIdentifier(rawValue: identifier), displayName: request.name,
            status: status, version: .unversioned)
    }

    func create() throws -> DeviceRegistration.Create {
        let read = request.session
        let session = try SessionLease(leaseID: UUID(), reference: read.reference, scope: read.scope,
            purpose: .portalMutation, credentialReference: read.credentialReference, deadline: read.deadline, issuedAt: clock.now())
        let id = try PortalDeviceIdentifier(rawValue: device.peer.liveIdentifier.rawValue)
        let key = try PortalResourceKey(accountTeam: team, kind: .device, resourceID: id.rawValue)
        let op = request.device.operation
        let effectID = EffectID(rawValue: UUID())
        let command = try PortalCommand(scope: read.scope, operation: op, effectID: effectID,
            mutation: .registerDevice(key: key, identifier: id, name: request.name),
            preconditions: [PortalResourcePrecondition(key: key, expectedRevision: nil)],
            expectedPriorStateDigest: digest, desiredStateDigest: digest, observedPolicy: .create)
        let intent = EffectIntent(operationID: op.operationID, effectID: effectID, attemptID: op.attemptID,
            planVersion: OperationPlanVersion(revision: 1, digest: digest), kind: .portalMutation,
            scope: read.scope.scope, generations: read.scope.generations, subjectIDs: [.team(team), key.evidenceSubject],
            desiredDigest: digest, priorDigest: digest, deadline: request.device.deadline, requiresObservation: true)
        return DeviceRegistration.Create(command: command, intent: intent, session: session)
    }

    func answer(_ ask: DecisionRequest, _ choice: DecisionChoice) -> DecisionAnswer {
        DecisionAnswer(requestID: ask.id, operationID: ask.operationID, attemptID: ask.attemptID,
                       generations: ask.generations, choice: choice)
    }

    private static func operation() -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
    }
}

private final class RegistrationClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant = MonotonicInstant(uptimeNanoseconds: 1)
    func now() -> MonotonicInstant { lock.withLock { instant } }
    func advance(to next: MonotonicInstant) { lock.withLock { instant = next } }
}

private struct RegistrationGenerationAuthority: ConfigurationGenerationOwnerAuthority {
    let store: PrivateStore
    let registration: ConfigurationGenerationRegistration

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let digest = try intent.digest()
        let evidence = String(repeating: "a", count: 64)
        if let witness = checkpoint.committedReceipts.first(where: { $0.intent == intent })?.ownerCommit
            ?? (checkpoint.state.pending?.intent == intent ? checkpoint.state.pending?.ownerCommit : nil) {
            return .committed(intentDigest: digest, state: intent.proposed, witness: witness, observationDigest: evidence)
        }
        return try .notStarted(intentDigest: digest, state: intent.previous, observationDigest: evidence)
    }
}

private actor RegistrationPeer: DeviceRegistrationPortal {
    private var devices: [PortalDeviceDescriptor] = []
    private var revisionShift = false
    private var readFails = false
    private var certainty: EffectCertainty = .unknown
    private var returned: PortalDeviceDescriptor?
    private(set) var reads = 0
    private(set) var writes = 0

    func setDevices(_ devices: [PortalDeviceDescriptor]) { self.devices = devices }
    func failNextRead() { readFails = true }
    func changeRevisionAfterFirstPage() { revisionShift = true }
    func setOutcome(_ certainty: EffectCertainty, returned: PortalDeviceDescriptor) {
        self.certainty = certainty
        self.returned = returned
    }

    func resources(_ query: PortalQuery, session: SessionLease) async throws -> PortalSnapshot {
        reads += 1
        if readFails {
            readFails = false
            throw PortalTransportFailure.make(.transportFailure, retry: .safeRead)
        }
        let offset = Int(query.page.offset)
        let end = min(offset + Int(query.page.limit), devices.count)
        let items = devices[offset..<end].map(PortalResource.device)
        let next = try end < devices.count ? PortalPageRequest(offset: UInt32(end), limit: query.page.limit) : nil
        return try PortalSnapshot(scope: query.scope, kind: .device,
            revision: PortalSnapshotRevision(rawValue: revisionShift && offset > 0 ? 2 : 1), page: query.page,
            resources: items, nextPage: next, fetchedAt: Date(timeIntervalSince1970: 1))
    }

    func registerDevice(_ command: PortalCommand, session: SessionLease, effect: EffectIntent,
                        device: SelectedRegistrationDevice) async throws -> PortalReceipt {
        guard case .registerDevice(_, let identifier, _) = command.mutation,
              identifier.rawValue == device.peer.liveIdentifier.rawValue,
              command.operation == device.context.operation else {
            throw PortalTransportFailure.make(.invalidInput)
        }
        writes += 1
        let reply = EffectReceipt(operationID: effect.operationID, effectID: effect.effectID, scope: effect.scope,
            generations: effect.generations, subjectIDs: effect.subjectIDs, recordedAt: Date(timeIntervalSince1970: 1),
            certainty: certainty, evidence: RedactedEvidence(level: .serviceAcknowledged, expectedDigest: effect.desiredDigest,
                                                            actualDigest: certainty == .confirmed ? effect.desiredDigest : nil))
        var results: [PortalResourceResult] = []
        if certainty == .confirmed, let returned {
            devices = [returned]
            results = [PortalResourceResult(key: command.resourceKeys[0],
                state: .present(version: returned.version, stateDigest: command.desiredStateDigest), createdResource: returned.key)]
        }
        return try PortalReceipt(command: command, effect: effect, effectReceipt: reply, resourceResults: results)
    }

    func mutate(_ command: PortalCommand, session: SessionLease, effect: EffectIntent) async throws -> PortalReceipt {
        throw PortalTransportFailure.make(.unavailable)
    }

    func teams(_ session: SessionLease) async throws -> [TeamDescriptor] { throw PortalTransportFailure.make(.unavailable) }
    func reconcile(_ intent: EffectIntent, session: SessionLease) async throws -> PortalObservation {
        throw PortalTransportFailure.make(.unavailable)
    }
}

private struct RegistrationPairingAuthority: DeviceRepositoryAuthority {
    let device: DeviceIdentitySnapshot
    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot { device }
    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {}
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {
        throw PortalTransportFailure.make(.unavailable)
    }
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {
        throw PortalTransportFailure.make(.unavailable)
    }
}

private struct RegistrationPairingMetadata: DevicePairingMetadataReading {
    let resource: RecoveryResource
    func recoveryMetadataInventoryPage(partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
                                       afterAccount: String?, limit: Int) async throws -> ScopedVaultRecoveryMetadataPage {
        let entries = partition == resource.key.partition && afterAccount == nil
            ? [try RecoveryStorageEntry(resource: resource, state: .stored, generation: .current, lease: .unleased)] : []
        return ScopedVaultRecoveryMetadataPage(entries: entries, revision: 1, nextAccount: nil,
            scannedCount: UInt64(entries.count), leaseEpoch: 1, protectionEpoch: 1, metadataEpoch: 1, issue: nil)
    }
}

private final class RegistrationSubmissions: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}
