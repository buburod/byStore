import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTDEV0001Tests: XCTestCase {
    func testCandidateRequiresFreshPeerAndRestoresOnlyMetadata() async throws {
        let f = DeviceFixture()
        let first = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        let stage = try await f.commit(.stage(pair), pair: pair, on: first, attempt: 1, selected: 0)
        XCTAssertNotNil(stage.ownerCommit)
        let before = try await first.repository.restoredSelection()
        XCTAssertNil(before)
        let staged = try await first.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertEqual(staged.rows.compactMap(\.pairing), [pair])
        XCTAssertNil(staged.device)

        let select = try await f.commit(.select(pair), pair: pair, on: first, attempt: 2, selected: 0)
        XCTAssertEqual(select.intent.proposed.scope, pair.scope)
        XCTAssertEqual(select.intent.proposed.ownerRevision, 1)
        let replay = try await first.repository.reconcile(f.operation(2))
        XCTAssertEqual(replay, select)
        let after = try await first.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertEqual(after.rows.compactMap(\.pairing).first?.status, .authenticated)
        XCTAssertEqual(after.bindings.first?.identity, try pair.recoveryIdentity())
        XCTAssertFalse(String(reflecting: after).contains(DeviceFixture.privateName))
        try await first.store.close()

        let reopened = try await f.open()
        let restored = try await reopened.repository.restoredSelection()
        XCTAssertEqual(restored, select.intent.proposed)
        let calls = await f.authority.verifications
        XCTAssertEqual(calls, 1, "Reading durable metadata did not verify or authorize a new live peer")
        let page = try await f.inventory(pair.scope, on: reopened)
        XCTAssertEqual(page.entries.count, 1)
        XCTAssertEqual(page.entries.first?.source, .committed(.pairing(pair.identity)))
        guard case .complete = page.end else { return XCTFail("Terminal exact vault ownership expected") }
        try await reopened.store.close()
    }

    func testSwitchAndReentryCompareTheDestinationLineage() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let a = try await f.pair(device: 1, generation: 3)
        _ = try await f.commit(.select(a), pair: a, on: stack, attempt: 1, selected: 0)
        let b = try await f.pair(device: 2, generation: 1)
        let firstB = try await f.commit(.select(b), pair: b, on: stack, attempt: 2, selected: 1)
        XCTAssertEqual(firstB.intent.previous.scope, a.scope)
        XCTAssertEqual(firstB.intent.proposed.scope, b.scope)
        let verifiedBeforeStaleReentry = await f.authority.verifications
        let drainsBeforeStaleReentry = await f.authority.drains

        try await expectFailure(.staleGeneration) {
            _ = try await f.commit(.select(a), pair: a, on: stack, attempt: 3, selected: 2)
        }
        let regressedA = try await f.pair(device: 1, generation: 2, revision: 2)
        try await expectFailure(.staleGeneration) {
            _ = try await f.commit(.select(regressedA), pair: regressedA, on: stack, attempt: 4, selected: 2)
        }
        let verifiedAfterStaleReentry = await f.authority.verifications
        let drainsAfterStaleReentry = await f.authority.drains
        XCTAssertEqual(verifiedBeforeStaleReentry, verifiedAfterStaleReentry)
        XCTAssertEqual(drainsBeforeStaleReentry, drainsAfterStaleReentry)
        let replacement = try await f.pair(device: 1, generation: 4, revision: 2)
        let secondA = try await f.commit(.select(replacement), pair: replacement, on: stack, attempt: 5, selected: 2)
        XCTAssertEqual(secondA.intent.proposed.generations, replacement.generations)
        let retainedB = try await stack.repository.read(scope: b.scope, generations: b.generations)
        XCTAssertEqual(retainedB.rows.compactMap(\.pairing).first?.identity, b.identity)
        let retainedA = try await stack.repository.read(scope: a.scope, generations: a.generations)
        XCTAssertEqual(Set(retainedA.rows.compactMap(\.pairing).map(\.identity)), [a.identity, replacement.identity])
        XCTAssertEqual(retainedA.device?.scopeRevision.generations, replacement.generations)
        try await stack.store.close()
    }

    func testWrongPeerDuplicateIdentityAndAlternateWriterFailClosed() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0)
        let other = try await f.pair(device: 2, generation: 1, peerNumber: 1)
        try await expectFailure(.conflictingIdentity) {
            _ = try await f.commit(.select(other), pair: other, on: stack, attempt: 2, selected: 1)
        }

        let wrongNamespace = try await f.pair(device: 3, generation: 1, wrongNamespace: true)
        try await expectFailure(.unavailable) {
            _ = try await f.commit(.stage(wrongNamespace), pair: wrongNamespace, on: stack, attempt: 3, selected: 1)
        }
        let context = f.context(other, attempt: 4)
        let revision = try await stack.store.revision(for: other.scope, generations: other.generations)
        let raw = try OwnerMutationPlan(id: UUID(), owner: .devices, operation: context.operation,
            scope: context.scope, generations: context.generations, deadline: context.deadline, mutations: [.upsert(.pairing(other))])
        try await expectFailure(.userRejected) {
            _ = try await stack.store.commit(.ownerChanges(raw), expectedRevision: revision)
        }
        let selected = try await stack.repository.restoredSelection()
        XCTAssertEqual(selected?.scope, pair.scope)
        let rejected = try await stack.repository.read(scope: other.scope, generations: other.generations)
        XCTAssertTrue(rejected.rows.isEmpty)
        try await stack.store.close()
    }

    func testPinnedPairingIsRetainedAndTerminalRetirementResolvesOnlyItsExactHold() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0)
        let firstDelete = try f.authorization(pair, attempt: 2)
        let original = try await f.vault.resource(pair)
        let prior = try await stack.store.recoveryStoreRevision(schema: stack.schema)
        let early = try RecoveryHoldResolutionRequest(owner: .pairing, resource: original, subject: .operation(f.operation(1)),
            expectedStoreRevision: prior, resolutionAttemptID: UUID())
        try await expectFailure(.userRejected) { _ = try await stack.repository.authorizeHoldResolution(early) }

        await f.vault.setBorrowed(pair.credential.id, true)
        try await expectFailure(.conflictingIdentity) {
            _ = try await f.commit(.retire(pair.identity, firstDelete), pair: pair, on: stack, attempt: 2, selected: 1)
        }
        await f.vault.setBorrowed(pair.credential.id, false)
        let secondDelete = try f.authorization(pair, attempt: 3)
        let receipt = try await f.commit(.retire(pair.identity, secondDelete), pair: pair, on: stack, attempt: 3, selected: 1)
        XCTAssertNil(receipt.intent.proposed.scope.deviceID)
        try await stack.store.close()

        let reopened = try await f.open()
        let view = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        let hold = try RecoveryHoldResolutionRequest(owner: .pairing, resource: original, subject: .operation(f.operation(1)),
            expectedStoreRevision: view, resolutionAttemptID: UUID())
        let approved = try await reopened.repository.authorizeHoldResolution(hold)
        XCTAssertEqual(approved.request, hold)
        let afterRead = try await reopened.store.recoveryStoreRevision(schema: reopened.schema)
        XCTAssertEqual(afterRead, view)
        let wrong = try RecoveryHoldResolutionRequest(owner: .pairing, resource: original, subject: .operation(f.operation(6)),
            expectedStoreRevision: view, resolutionAttemptID: UUID())
        try await expectFailure(.userRejected) { _ = try await reopened.repository.authorizeHoldResolution(wrong) }
        let preserved = try await f.vault.resource(pair)
        XCTAssertEqual(preserved, original)
        _ = try await f.commit(.forget, pair: pair, on: reopened, attempt: 4, selected: 2)
        let tombstone = try await reopened.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertTrue(tombstone.rows.isEmpty)
        XCTAssertTrue(tombstone.history.forgotten)
        try await expectFailure(.staleGeneration) {
            _ = try await f.commit(.stage(pair), pair: pair, on: reopened, attempt: 5, selected: 2)
        }
        try await reopened.store.close()
    }

#if DEBUG
    func testOwnerSaveFailureRollsBackAndUnknownReplyReconcilesAfterReopen() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        await stack.store.armDevicePublicationFaultForTesting(.failAfterFirstMutation)
        try await expectFailure(.persistenceFailure) {
            _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0)
        }
        let rolledBack = try await stack.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertTrue(rolledBack.rows.isEmpty)
        XCTAssertTrue(rolledBack.bindings.isEmpty)
        await stack.store.armDevicePublicationFaultForTesting(.unknownAfterSave)
        try await expectFailure(.unknownOutcome) {
            _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 2, selected: 0)
        }
        try await expectFailure(.unavailable) { _ = try await stack.repository.restoredSelection() }
        try await stack.store.close()

        let reopened = try await f.open()
        let committed = try await reopened.repository.reconcile(f.operation(2))
        XCTAssertEqual(committed.intent.proposed.scope, pair.scope)
        XCTAssertNotNil(committed.ownerCommit)
        let read = try await reopened.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertEqual(read.rows.count, 2)
        let repeated = try await reopened.repository.reconcile(f.operation(2))
        XCTAssertEqual(repeated, committed)
        try await reopened.store.close()
    }
#endif

    func testCancellationAndExpiryWhileVerifyingDoNotPublish() async throws {
        for cancel in [true, false] {
            let f = DeviceFixture()
            let stack = try await f.open()
            let pair = try await f.pair(device: 1, generation: 1)
            let barrier = DeviceFixtureBarrier()
            await f.authority.pause(at: barrier)
            let command = Task { try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0) }
            await barrier.waitUntilReached()
            if cancel { command.cancel() } else { f.clock.expire() }
            await barrier.resume()
            try await expectFailure(cancel ? .cancelled : .deadlineExceeded) { _ = try await command.value }
            let saved = try await stack.repository.read(scope: pair.scope, generations: pair.generations)
            XCTAssertTrue(saved.rows.isEmpty)
            let restored = try await stack.repository.restoredSelection()
            XCTAssertNil(restored)
            try await stack.store.close()
        }
    }

    func testReopenedSelectionRejectsAnUnregisteredAuthority() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0)
        try await stack.store.close()
        let otherAuthority = try await f.open(authorityID: UUID())
        try await expectFailure(.userRejected) { _ = try await otherAuthority.repository.restoredSelection() }
        try await otherAuthority.store.close()
    }

    func testPeerVerificationRechecksTheExactProtectedCredentialBeforePublication() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        let barrier = DeviceFixtureBarrier()
        await f.authority.pause(at: barrier)
        let selection = Task { try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0) }
        await barrier.waitUntilReached()
        await f.vault.remove(pair.credential.id)
        await barrier.resume()
        try await expectFailure(.unavailable) { _ = try await selection.value }
        let saved = try await stack.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertTrue(saved.rows.isEmpty)
        XCTAssertTrue(saved.bindings.isEmpty)
        try await stack.store.close()
    }

    func testPrivateAdapterFailureIsNormalizedBeforeItLeavesM10() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let pair = try await f.pair(device: 1, generation: 1)
        await f.authority.failNextVerification()
        try await expectFailure(.unavailable) {
            _ = try await f.commit(.select(pair), pair: pair, on: stack, attempt: 1, selected: 0)
        }
        let saved = try await stack.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertTrue(saved.rows.isEmpty)
        try await stack.store.close()
    }

    func testSwitchPreservesIndependentInstalledSlotsForTheSameBundle() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let a = try await f.pair(device: 1, generation: 1)
        let b = try await f.pair(device: 2, generation: 1)
        var records: [InstalledApplicationRecord] = []
        for (index, candidate) in [a, b].enumerated() {
            let key = InstalledApplicationKey(deviceID: candidate.peer.deviceID,
                                               effectiveBundleID: EffectiveBundleID(rawValue: "example.synthetic.app"))
            let scope = try Scope(installationID: f.installation, deviceID: key.deviceID, appID: .installed(key))
            let record = try InstalledApplicationRecord(installedApplicationID: InstalledAppID(rawValue: DeviceFixture.uuid(90 + index)),
                key: key, revision: InstalledApplicationRevision(rawValue: 1), scope: scope,
                mainBundlePath: BundleRelativePath(rawValue: "Payload/Synthetic.app"),
                originalMainBundleID: OriginalBundleID(rawValue: "example.synthetic.app"), extensions: [],
                profileBindings: [], version: "1.0", installedAt: Date(timeIntervalSince1970: 1_800_000_000),
                activity: .active, evidence: RedactedEvidence(level: .independentlyObserved))
            let context = f.context(candidate, attempt: 9 + index)
            let revision = try await stack.store.revision(for: scope, generations: context.generations)
            let plan = try OwnerMutationPlan(id: UUID(), owner: .appManagement, operation: context.operation,
                scope: scope, generations: context.generations, deadline: context.deadline, mutations: [.upsert(.installedApplication(record))])
            let saved = try await stack.store.commit(.ownerChanges(plan), expectedRevision: revision)
            XCTAssertEqual(saved.certainty, .confirmed)
            records.append(record)
        }
        _ = try await f.commit(.select(a), pair: a, on: stack, attempt: 1, selected: 0)
        _ = try await f.commit(.select(b), pair: b, on: stack, attempt: 2, selected: 1)
        for (record, pair) in zip(records, [a, b]) {
            let observed = try await stack.store.read(owner: .appManagement, key: .installedApplication(record.installedApplicationID),
                                                      scope: record.scope, generations: pair.generations)
            XCTAssertEqual(observed, .installedApplication(record))
            let revision = try await stack.store.revision(for: record.scope, generations: pair.generations)
            XCTAssertEqual(revision.value, 1)
        }
        try await stack.store.close()
    }

    func testInventoryPagesHaveTerminalCoverageAndRejectAnExpiredPhysicalObservation() async throws {
        let f = DeviceFixture()
        let stack = try await f.open()
        let count = RecoveryInventoryPage<RecoveryOwnerReference>.capacity + 1
        let first = try await f.pair(device: 1, generation: 1)
        _ = try await f.commit(.stage(first), pair: first, on: stack, attempt: 1, selected: 0)
        for revision in 2...count {
            let record = try await f.pair(device: 1, generation: 1, revision: UInt64(revision))
            _ = try await f.commit(.stage(record), pair: record, on: stack, attempt: revision, selected: 0)
        }
        let start = try await f.inventory(first.scope, on: stack)
        guard case .next(let cursor) = start.end else { return XCTFail("Expected a second page") }
        let next = try RecoveryInventoryRequest(query: start.request.query, after: cursor)
        let terminal = try await stack.repository.inventory(next)
        guard case .complete(let attestation) = terminal.end else { return XCTFail("Expected terminal coverage") }
        XCTAssertEqual(attestation.scannedCount, UInt64(count))
        let entries = start.entries + terminal.entries
        XCTAssertEqual(Set(entries.map(\.resource)).count, count)
        let order = try entries.map { try RecoveryOwnerInventoryOrdering.fingerprint($0) }
        XCTAssertEqual(order, order.sorted())
        await f.vault.setBorrowed(first.credential.id, true)
        try await expectFailure(.staleGeneration) { _ = try await stack.repository.inventory(next) }
        try await stack.store.close()
    }

    func testV16InventoryPreservesUnqualifiedOwnershipAndV17RejectsThePriorWriter() async throws {
        let f = DeviceFixture()
        let old = try await f.open(version: PrivateStore.providerResetWriterSchemaVersion)
        let pair = try await f.pair(device: 1, generation: 1)
        try await expectFailure(.unavailable) {
            _ = try await f.commit(.select(pair), pair: pair, on: old, attempt: 8, selected: 0)
        }
        let legacyVerifications = await f.authority.verifications
        XCTAssertEqual(legacyVerifications, 0)
        let context = f.context(pair, attempt: 1)
        let checkpoint = try await old.store.configurationGenerationCheckpoint()
        let previous = try ConfigurationGenerationOwnerState(scope: Scope(installationID: f.installation),
                                                               generations: ContextGenerations(), ownerRevision: 0)
        let proposed = ConfigurationGenerationOwnerState(scope: pair.scope, generations: pair.generations, ownerRevision: 1)
        let registration = ConfigurationGenerationRegistration(owner: .devices, authorityID: f.authorityID, instanceID: UUID())
        let intent = ConfigurationGenerationIntent(schemaID: old.schema.id.rawValue, writerVersion: old.schema.version,
            registration: registration, operation: context.operation, previous: previous, proposed: proposed,
            expectedStoreRevision: checkpoint.storeRevision.value, expectedAdmissionRevision: checkpoint.state.admissionRevision)
        let token = try await old.store.registerConfigurationGenerationAuthority(
            DeviceFixtureLegacyAuthority(store: old.store, registration: registration)
        )
        let preparation = try await old.store.beginConfigurationGenerationTransition(intent, registrationToken: token,
                                                                                      deadline: context.deadline)
        let dispatch = try await old.store.dispatchConfigurationGenerationTransition(preparation)
        let revision = try await old.store.revision(for: pair.scope, generations: pair.generations)
        let plan = try OwnerMutationPlan(id: UUID(), owner: .devices, operation: context.operation, scope: pair.scope,
            generations: pair.generations, deadline: context.deadline, mutations: [.upsert(.pairing(pair))])
        _ = try await old.store.commitConfigurationGenerationOwner(.ownerChanges(plan), expectedRevision: revision, dispatch: dispatch)
        _ = try await old.store.reconcileConfigurationGenerationTransition(intent, registrationToken: token)
        try await old.store.close()

        let upgraded = try await f.open()
        let preserved = try await upgraded.repository.read(scope: pair.scope, generations: pair.generations)
        XCTAssertEqual(preserved.rows.compactMap(\.pairing), [pair])
        let page = try await f.inventory(pair.scope, on: upgraded)
        XCTAssertEqual(page.end, .incomplete(.unknownOwner))
        let unsafe = ConfigurationGenerationIntent(schemaID: upgraded.schema.id.rawValue, writerVersion: upgraded.schema.version,
            registration: registration, operation: f.operation(2), previous: previous, proposed: proposed,
            expectedStoreRevision: preserved.storeRevision.value, expectedAdmissionRevision: 0)
        let newToken = try await upgraded.store.registerConfigurationGenerationAuthority(
            DeviceFixtureLegacyAuthority(store: upgraded.store, registration: registration)
        )
        try await expectFailure(.invalidInput) {
            _ = try await upgraded.store.beginConfigurationGenerationTransition(unsafe, registrationToken: newToken,
                                                                                deadline: context.deadline)
        }
        try await upgraded.store.close()
        let priorCompatibility = PrivateStore(rootURL: f.root, installationID: f.installation, clock: f.clock, writerAuthorized: true)
        let status = try await priorCompatibility.open(old.schema)
        guard case .unsupportedSchema(actualVersion: PrivateStore.deviceLifecycleWriterSchemaVersion) = status else {
            return XCTFail("The V16 writer must refuse the V17 marker")
        }
    }

    private func expectFailure(_ code: FailureCode, _ work: () async throws -> Void) async throws {
        do {
            try await work()
            XCTFail("Expected \(code)")
        } catch let error as Failure {
            XCTAssertEqual(error.code, code)
            for log in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(log.contains(DeviceFixture.privateName))
            }
        }
    }
}

private struct DeviceFixture: Sendable {
    static let privateName = "synthetic-private-device-name"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("BSTDEV0001-" + UUID().uuidString)
    let installation = InstallationID(rawValue: UUID())
    let schemaID = StoreSchemaID(rawValue: UUID())
    let authorityID = UUID()
    let clock = DeviceFixtureClock()
    let authority = DeviceFixtureAuthority()
    let vault = DeviceFixtureVault()

    struct Stack: Sendable {
        let store: PrivateStore
        let schema: StoreSchema
        let repository: DeviceConnectivityRepository
    }

    static func uuid(_ n: Int) -> UUID {
        UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,UInt8(n >> 8),UInt8(truncatingIfNeeded: n)))
    }

    func operation(_ n: Int) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: Self.uuid(200 + n)),
                          attemptID: AttemptID(rawValue: Self.uuid(400 + n)))
    }

    func open(version: UInt32 = PrivateStore.deviceLifecycleWriterSchemaVersion, authorityID: UUID? = nil) async throws -> Stack {
        let schema = try StoreSchema(id: schemaID, version: version, minimumReadableVersion: 1)
        let store = PrivateStore(rootURL: root, installationID: installation, clock: clock, writerAuthorized: true)
        guard case .ready = try await store.open(schema) else { throw DeviceFixtureError.store }
        return Stack(store: store, schema: schema, repository: DeviceConnectivityRepository(
            store: store, schema: schema, installation: installation, vault: vault, authority: authority,
            authorityID: authorityID ?? self.authorityID, clock: clock
        ))
    }

    func pair(device: Int, generation: UInt64, revision: UInt64 = 1, peerNumber: Int? = nil,
              wrongNamespace: Bool = false) async throws -> PairingRecordRef {
        let id = DeviceID(rawValue: Self.uuid(device))
        let scope = try Scope(installationID: installation, deviceID: id)
        let generations = ContextGenerations(device: DeviceGeneration(rawValue: generation), pairing: PairingGeneration(rawValue: 1))
        let seed = 1_000 + device * 300 + Int(generation) * 10 + Int(revision)
        let digest = try SHA256Digest(bytes: Data(repeating: UInt8(truncatingIfNeeded: seed), count: 32))
        let identity = PairingRecordIdentity(recordID: PairingRecordID(rawValue: Self.uuid(seed)),
                                            contentDigest: PairingRecordContentDigest(digest: digest))
        let peer = try PairingPeerBinding(deviceID: id, protocolKind: .remotePairing,
            liveIdentifier: DevicePeerIdentifier("synthetic-peer-\(peerNumber ?? device)"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest))
        let credential = SecretRef(id: Self.uuid(seed + 5000), owner: .pairing, purpose: .pairingCredential,
            scope: scope, generations: generations, protectionClass: .pairingCredential)
        let record = try PairingRecordRef(identity: identity, peer: peer, revision: revision, formatVersion: 1,
            credential: credential, scope: scope, generations: generations, status: .unverified)
        try await vault.stage(record, wrongNamespace: wrongNamespace)
        return record
    }

    func context(_ pair: PairingRecordRef, attempt: Int) -> DeviceRequestContext {
        DeviceRequestContext(operation: operation(attempt), scope: pair.scope, generations: pair.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1000)))
    }

    func authorization(_ pair: PairingRecordRef, attempt: Int) throws -> DeleteAuthorization {
        let request = context(pair, attempt: attempt)
        return try DeleteAuthorization(id: Self.uuid(600 + attempt),
            target: .pairing(pair.identity, expectedRevision: pair.revision), owner: .pairing,
            operation: request.operation, scope: request.scope, generations: request.generations, deadline: request.deadline)
    }

    func commit(_ change: DeviceConnectivityRepository.Change, pair: PairingRecordRef, on stack: Stack,
                attempt: Int, selected: UInt64) async throws -> ConfigurationGenerationReceipt {
        let revision = try await stack.store.revision(for: pair.scope, generations: pair.generations)
        return try await stack.repository.commit(change, context: context(pair, attempt: attempt),
            expected: revision, expectedSelectionRevision: selected)
    }

    func inventory(_ scope: Scope, on stack: Stack) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        let revision = try await stack.store.recoveryStoreRevision(schema: stack.schema)
        let view = try ResourceRecoveryView(id: UUID(), revision: revision,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1000)))
        let partition = try RecoveryPartition(family: .pairingState, scope: scope, storage: .vault)
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        return try await stack.repository.inventory(RecoveryInventoryRequest(query: query))
    }
}

private enum DeviceFixtureError: Error { case store, absent }

private struct DeviceFixtureLegacyAuthority: ConfigurationGenerationOwnerAuthority {
    let store: PrivateStore
    let registration: ConfigurationGenerationRegistration

    func readback(of intent: ConfigurationGenerationIntent) async throws -> ConfigurationGenerationReadback {
        let checkpoint = try await store.configurationGenerationCheckpoint()
        let digest = try intent.digest()
        let observation = String(repeating: "a", count: 64)
        if let pending = checkpoint.state.pending, pending.intent == intent, let witness = pending.ownerCommit {
            return .committed(intentDigest: digest, state: intent.proposed, witness: witness, observationDigest: observation)
        }
        return .notStarted(intentDigest: digest, state: intent.previous, observationDigest: observation)
    }
}

private final class DeviceFixtureClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 100

    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(uptimeNanoseconds: time) } }
    func expire() { lock.withLock { time = 1000 } }
}

private actor DeviceFixtureAuthority: DeviceRepositoryAuthority {
    private(set) var verifications = 0
    private(set) var drains = 0
    private var barrier: DeviceFixtureBarrier?
    private var failing = false

    func pause(at barrier: DeviceFixtureBarrier) { self.barrier = barrier }
    func failNextVerification() { failing = true }

    func verifiedPeer(for record: PairingRecordRef, storedIdentity: DeviceIdentitySnapshot?,
                      context: DeviceRequestContext) async throws -> DeviceIdentitySnapshot {
        verifications += 1
        if failing {
            failing = false
            throw NSError(domain: DeviceFixture.privateName, code: 4)
        }
        if let barrier {
            self.barrier = nil
            await barrier.arrive()
        }
        return try DeviceIdentitySnapshot(peer: record.peer, model: DeviceFixture.privateName,
            productType: "SyntheticPhone1,1", operatingSystemBuild: "24C64",
            evidence: RedactedEvidence(level: .cryptographicallyVerified))
    }

    func drain(scope: Scope, generations: ContextGenerations, context: DeviceRequestContext) async throws {
        drains += 1
    }
    func authorizeRetirement(_ record: PairingRecordRef, authorization: DeleteAuthorization) async throws {}
    func authorizeForget(_ revision: StoreRevision, context: DeviceRequestContext) async throws {}
}

private actor DeviceFixtureBarrier {
    private var arrived = false
    private var reader: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    func arrive() async {
        arrived = true
        reader?.resume()
        reader = nil
        await withCheckedContinuation { waiter = $0 }
    }

    func waitUntilReached() async {
        if arrived { return }
        await withCheckedContinuation { reader = $0 }
    }

    func resume() {
        waiter?.resume()
        waiter = nil
    }
}

private actor DeviceFixtureVault: DevicePairingMetadataReading {
    private var entries: [UUID: RecoveryResource] = [:]
    private var borrowed = Set<UUID>()
    private var epoch: UInt64 = 1

    func stage(_ record: PairingRecordRef, wrongNamespace: Bool) throws {
        let partition = try RecoveryPartition(family: .pairingState, scope: record.scope, storage: .vault)
        let kind: PairingProtocol = wrongNamespace ? .lockdown : record.peer.protocolKind
        let digest = try ScopedVault.recoveryNamespaceDigest(for: .pairing(identity: record.identity, protocolKind: kind))
        entries[record.credential.id] = try RecoveryResource(partition: partition,
            reference: .vault(record.credential, namespaceDigest: digest))
        epoch += 1
    }

    func setBorrowed(_ id: UUID, _ value: Bool) {
        if value { borrowed.insert(id) } else { borrowed.remove(id) }
        epoch += 1
    }

    func remove(_ id: UUID) {
        entries[id] = nil
        epoch += 1
    }

    func resource(_ record: PairingRecordRef) throws -> RecoveryResource {
        guard let resource = entries[record.credential.id] else { throw DeviceFixtureError.absent }
        return resource
    }

    func recoveryMetadataInventoryPage(
        partition: RecoveryPartition, registeredBindings: [RecoveryPhysicalResourceIdentity],
        afterAccount: String?, limit: Int
    ) async throws -> ScopedVaultRecoveryMetadataPage {
        let matching = entries.values.filter { $0.key.partition == partition && $0.key.id.uuidString > (afterAccount ?? "") }
            .sorted { $0.key.id.uuidString < $1.key.id.uuidString }
        let current = matching.prefix(limit)
        let known = Set(registeredBindings.map(\.resourceID))
        let result = try current.map { resource in
            try RecoveryStorageEntry(resource: resource, state: .stored, generation: .current,
                lease: borrowed.contains(resource.key.id) ? .activeOrDraining : .unleased)
        }
        return ScopedVaultRecoveryMetadataPage(entries: result, revision: epoch,
            nextAccount: current.count < matching.count ? current.last?.key.id.uuidString : nil,
            scannedCount: UInt64(current.count), leaseEpoch: epoch, protectionEpoch: 1, metadataEpoch: epoch,
            issue: current.allSatisfy { known.contains($0.key.id) } ? nil : .unknownOwner)
    }
}
