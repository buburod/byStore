@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTJIT0001Tests: XCTestCase {
    func testProtectedImageAndSupportHoldsSurviveRestartAndConsumerAcknowledgement() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let first = try await fixture.open()
        let input = try await Fixture(fixture, store: first)
        let journal = OperationJournalStore(store: first, schema: fixture.schema)
        let lifecycle = input.lifecycle(journal)
        let admission = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        XCTAssertEqual(admission.receipt.outcome, .admitted(input.initial))
        let binding = try XCTUnwrap(admission.binding)
        XCTAssertEqual(binding.resources.map(\.reference), input.files.map(RecoveryResource.Reference.file))
        let (event, queued) = try input.queue()
        _ = try await lifecycle.transition(
            binding, before: input.initial, event: event, committed: queued, retainingFor: .notifications
        )
        try await first.close()

        let reopened = try await fixture.open()
        let recovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(input.recoveryRequest)
        let partition = try XCTUnwrap(binding.resources.first).key.partition
        let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .complete(let attestation) = page.end else { return XCTFail("Missing terminal coverage") }
        XCTAssertEqual(attestation.inventoryRevision, view.revision.value)
        XCTAssertEqual(attestation.scannedCount, 3)
        let holds = page.entries.compactMap { entry -> RecoveryJournalHold? in
            if case .operationHold(let hold) = entry { return hold }
            return nil
        }
        XCTAssertEqual(Set(holds.map(\.resource)), Set(binding.resources))
        for hold in holds {
            XCTAssertEqual(hold.owner, .developerTools)
            XCTAssertEqual(hold.operation.operationID, input.initial.operationID)
            XCTAssertEqual(hold.operation.attemptID, input.initial.attemptID)
            XCTAssertEqual(hold.generations, input.initial.generations)
            XCTAssertEqual(hold.scope, input.initial.scope)
            XCTAssertEqual(hold.state, .queued)
            XCTAssertEqual(hold.committedRevision, queued.revision)
            XCTAssertFalse(hold.debugDescription.contains(input.initial.operationID.rawValue.uuidString))
        }
        let readJournal = OperationJournalStore(store: reopened, schema: fixture.schema)
        let request = try input.replayRequest()
        let outbox = CommittedEventOutbox(journal: readJournal)
        guard case .events(let replay) = try await outbox.replay(request),
              let delivered = replay.events.first else { return XCTFail("Missing committed event") }
        guard case .acknowledged(let revision) = try await readJournal.acknowledgeConsumerEvent(
            delivered, request: request, consumer: .notifications
        ) else { return XCTFail("Missing durable acknowledgement") }
        XCTAssertEqual(revision, queued.revision)
        await recovery.endRecovery(view)
        let after = try await recovery.beginRecovery(input.recoveryRequest)
        let outboxQuery = try RecoveryInventoryQuery(view: after, target: .outbox(partition))
        let pageAfter = try await recovery.outboxEntries(RecoveryInventoryRequest(query: outboxQuery))
        guard case .complete(let result) = pageAfter.end else { return XCTFail("Missing outbox terminal coverage") }
        XCTAssertEqual(result.scannedCount, 3)
        XCTAssertEqual(Set(pageAfter.entries.compactMap { entry -> RecoveryResource? in
            guard case .hold(let hold) = entry, hold.consumer == .notifications,
                  hold.delivery == .eventAcknowledged else { return nil }
            return hold.resource
        }), Set(binding.resources))
        try await reopened.close()
    }

    func testVerifiedSharedFilesCannotBeRelabelledForAnotherDeviceOrAttempt() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let input = try await Fixture(fixture, store: store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let lifecycle = input.lifecycle(journal)
        let other = try input.makeAttempt(for: .init(UUID()))
        await assertFailure(.staleGeneration) {
            _ = try await lifecycle.admit(input.image, files: input.files, initial: other.initial)
        }
        await assertFailure(.invalidInput) {
            _ = try await lifecycle.admit(input.image, files: [input.files[0], input.files[0], input.files[2]],
                                         initial: input.initial)
        }
        let privateFile = try await fixture.place(
            Data("private wrong scope bytes".utf8), operation: fixture.newOperation(), kind: "developer-image",
            in: Scope(installationID: fixture.installation, deviceID: .init(UUID()))
        ).1
        await assertFailure(.staleGeneration) {
            _ = try await lifecycle.admit(input.image, files: [privateFile, input.files[1], input.files[2]],
                                         initial: input.initial)
        }
        let accepted = try await lifecycle.admit(input.image, files: Array(input.files.reversed()), initial: input.initial)
        XCTAssertNotNil(accepted.binding)
        let independent = try await lifecycle.admit(other.image, files: input.files, initial: other.initial)
        XCTAssertNotNil(independent.binding)
        XCTAssertNotEqual(independent.binding?.operation, accepted.binding?.operation)
        XCTAssertEqual(independent.binding?.resources, accepted.binding?.resources)
        let duplicate = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        XCTAssertEqual(duplicate.receipt.outcome, .duplicate(input.initial))
        XCTAssertNil(duplicate.binding)
        try await store.close()
    }

    func testGenerationChangeAtRetainedFileBoundaryStopsJournalAdmission() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let input = try await Fixture(fixture, store: store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let gate = TwoObservationTarget(expected: input.image.target)
        let lifecycle = input.lifecycle(journal) { try await gate.validate($0) }
        let before = try await fixture.revision(store)
        await assertFailure(.staleGeneration) {
            _ = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        }
        let after = try await fixture.revision(store)
        XCTAssertEqual(after, before)
        // The rejected borrower has released each protected file claim.
        let lease = try OriginalPayloadRequest(
            artifactID: input.image.image.reference.id, byteCount: input.image.image.reference.byteCount,
            operation: fixture.newOperation(), scope: fixture.scope, generations: fixture.generations,
            deadline: fixture.deadline
        )
        let retired = try await input.owner.retireOriginal(lease, expected: after, batchID: UUID())
        XCTAssertEqual(retired.disposition, .committed)
        try await store.close()
    }

    func testAuthorityChangeDuringCommitKeepsDurableHoldWithoutReturningBinding() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let input = try await Fixture(fixture, store: store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let gate = TwoObservationTarget(expected: input.image.target, permittedChecks: 2)
        let lifecycle = input.lifecycle(journal) { try await gate.validate($0) }
        let admission = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        XCTAssertEqual(admission.receipt.outcome, .admitted(input.initial))
        XCTAssertNil(admission.binding)
        let recovery = try ResourceRecoveryStore(store: store, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(input.recoveryRequest)
        let hold = try await input.firstHold(recovery, view: view, partition: input.partition())
        XCTAssertEqual(hold.operation.attemptID, input.initial.attemptID)
        try await store.close()
    }

    func testCancellationAndExpiryPreserveStoreRevision() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let input = try await Fixture(fixture, store: store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let lifecycle = input.lifecycle(journal)
        let before = try await fixture.revision(store)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        }
        await assertFailure(.cancelled) { _ = try await cancelled.value }
        let expired = input.lifecycle(journal, clock: ExpiredClock())
        await assertFailure(.deadlineExceeded) {
            _ = try await expired.admit(input.image, files: input.files, initial: input.initial)
        }
        let after = try await fixture.revision(store)
        XCTAssertEqual(after, before)
        try await store.close()
    }

    func testUnknownCommitRequiresReadbackAndCannotGrantLiveBinding() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let source = try await fixture.open()
        let input = try await Fixture(fixture, store: source)
        try await source.close()
        let store = try await fixture.open(fault: .unknownAfterSave)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let lifecycle = input.lifecycle(journal, originals: fixture.owner(store))
        let uncertain = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        guard case .unknown(let failure) = uncertain.receipt.outcome else { return XCTFail("Expected lost acknowledgement") }
        XCTAssertEqual(failure.effectCertainty, .unknown)
        XCTAssertNil(uncertain.binding)
        try await store.close()
        let reopened = try await fixture.open()
        let recovered = OperationJournalStore(store: reopened, schema: fixture.schema)
        let receipt = try await recovered.journal(
            .read(input.initial.operationID, scope: input.initial.scope, generations: input.initial.generations,
                  after: .init(rawValue: 0)), owner: .developerTools
        )
        XCTAssertEqual(receipt.outcome, .snapshot(input.initial))
        let partition = try input.partition()
        let recovery = try ResourceRecoveryStore(store: reopened, schema: fixture.schema, clock: fixture.clock)
        let view = try await recovery.beginRecovery(input.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(page.entries.count, 3)
        try await reopened.close()
    }

    func testLiveTerminalAndLegacyHoldsPreserveResourcesWithoutOriginalReleaseAuthority() async throws {
        let fixture = try ArtifactRepositoryFixture()
        defer { fixture.cleanup() }
        let store = try await fixture.open()
        let input = try await Fixture(fixture, store: store)
        let journal = OperationJournalStore(store: store, schema: fixture.schema)
        let lifecycle = input.lifecycle(journal)
        let admission = try await lifecycle.admit(input.image, files: input.files, initial: input.initial)
        let binding = try XCTUnwrap(admission.binding)
        let partition = try input.partition()
        let recovery = try ResourceRecoveryStore(
            store: store, schema: fixture.schema, clock: fixture.clock, protectedFiles: fixture.files
        )
        let liveView = try await recovery.beginRecovery(input.recoveryRequest)
        let live = try await input.firstHold(recovery, view: liveView, partition: partition)
        await assertFailure(.userRejected) {
            _ = try await lifecycle.resolve(live, in: liveView, attemptID: UUID(), originalOwner: input.owner, recovery: recovery)
        }
        await recovery.endRecovery(liveView)
        let cancel = OperationEvent(operationID: input.initial.operationID, attemptID: input.initial.attemptID,
            expectedRevision: input.initial.revision, payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart))
        let terminal = try OperationReducer().reduce(input.initial, cancel)
        _ = try await lifecycle.transition(binding, before: input.initial, event: cancel, committed: terminal)
        let terminalView = try await recovery.beginRecovery(input.recoveryRequest)
        let hold = try await input.firstHold(recovery, view: terminalView, partition: partition)
        XCTAssertTrue(hold.state.isTerminal)
        await assertFailure(.unavailable) {
            _ = try await lifecycle.resolve(hold, in: terminalView, attemptID: UUID(), originalOwner: input.owner,
                                            recovery: recovery)
        }
        let preserved = try await input.firstHold(recovery, view: terminalView, partition: partition)
        XCTAssertEqual(preserved, hold)
        await recovery.endRecovery(terminalView)
        let old = try input.makeAttempt(for: .init(UUID()))
        _ = try await journal.journal(.admit(plan: old.initial.plan, initialSnapshot: old.initial), owner: .developerTools)
        let legacyView = try await recovery.beginRecovery(input.recoveryRequest)
        let query = try RecoveryInventoryQuery(view: legacyView, target: .journal(partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(page.end, .incomplete(.partial))
        XCTAssertTrue(page.entries.contains {
            if case .unknownLegacy = $0 { return true }
            return false
        })
        try await store.close()
    }

    private func assertFailure(_ expected: FailureCode, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("Expected a typed failure")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected)
            if let id = failure.operationID?.rawValue.uuidString {
                XCTAssertFalse(String(describing: failure).contains(id))
                XCTAssertFalse(String(reflecting: failure).contains(id))
            }
        } catch {
            XCTFail("Unexpected error type: \(type(of: error))")
        }
    }
}

private struct Fixture {
    let storeFixture: ArtifactRepositoryFixture
    let owner: ArtifactsRepository
    let assets: [DeveloperImageArtifact]
    let files: [ProtectedFileReference]
    let image: DeveloperImagePlan
    let initial: OperationSnapshot

    init(_ fixture: ArtifactRepositoryFixture, store: PrivateStore) async throws {
        storeFixture = fixture
        owner = fixture.owner(store)
        var verified: [DeveloperImageArtifact] = []
        var references: [ProtectedFileReference] = []
        for kind in ["developer-image", "developer-trustcache", "developer-manifest"] {
            let operation = fixture.newOperation()
            let (artifact, file) = try await fixture.place(Data("verified synthetic \(kind)".utf8), operation: operation, kind: kind)
            let record = try ArtifactOwnershipRecord(subject: .acquired(artifact), file: file)
            _ = try await owner.publish(record, operation: operation, expected: fixture.revision(store),
                                        batchID: UUID(), deadline: fixture.deadline)
            let evidence = RedactedEvidence(level: .cryptographicallyVerified)
            let dimensions = VerificationDimension.mandatoryLocal.union([.externalTrust])
            let policy = try VerificationPolicy(revision: 1, requiredDimensions: dimensions)
            let findings = try dimensions.map { try VerificationFinding(dimension: $0, status: .passed, evidence: evidence) }
            let report = try VerificationReport(artifact: artifact, policy: policy, findings: findings)
            verified.append(try DeveloperImageArtifact(reference: artifact, verification: report))
            references.append(file)
        }
        assets = verified
        files = references
        (image, initial) = try Self.makeAttempt(fixture, assets: verified, device: .init(UUID()))
    }

    var recoveryRequest: ResourceRecoveryRequest {
        ResourceRecoveryRequest(installationID: storeFixture.installation, deadline: storeFixture.deadline)
    }

    func partition() throws -> RecoveryPartition {
        try RecoveryPartition(family: .artifactFiles, scope: storeFixture.scope, storage: .files(rootID: storeFixture.rootID))
    }

    func lifecycle(
        _ journal: OperationJournalStore, originals: (any OriginalPayloadOwnerPort)? = nil,
        clock: (any MonotonicClock)? = nil,
        revalidate: @escaping @Sendable (DeveloperTarget) async throws -> Void = { _ in }
    ) -> DeveloperResourceLifecycle {
        DeveloperResourceLifecycle(originals: originals ?? owner, journal: journal.journal,
                                   revalidateTarget: revalidate, clock: clock ?? storeFixture.clock)
    }

    func firstHold(
        _ recovery: ResourceRecoveryStore, view: ResourceRecoveryView, partition: RecoveryPartition
    ) async throws -> RecoveryJournalHold {
        let query = try RecoveryInventoryQuery(view: view, target: .journal(partition))
        let page = try await recovery.journalInventory(RecoveryInventoryRequest(query: query))
        guard case .complete = page.end, case .operationHold(let hold) = try XCTUnwrap(page.entries.first) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return hold
    }

    func queue() throws -> (OperationEvent, OperationSnapshot) {
        let admission = OperationPlanAdmissionEvidence(requestID: initial.plan.requestID, version: initial.plan.version,
            disposition: .accepted, at: storeFixture.clock.now())
        let event = OperationEvent(operationID: initial.operationID, attemptID: initial.attemptID,
            expectedRevision: initial.revision, payload: .transition(to: .queued, evidence: .planAdmitted(admission)))
        return (event, try OperationReducer().reduce(initial, event))
    }

    func replayRequest() throws -> CommittedEventReplayRequest {
        CommittedEventReplayRequest(operationID: initial.operationID, owner: .developerTools, scope: initial.scope,
            generations: initial.generations, after: .init(rawValue: 0))
    }

    func makeAttempt(for device: DeviceID) throws -> (image: DeveloperImagePlan, initial: OperationSnapshot) {
        try Self.makeAttempt(storeFixture, assets: assets, device: device)
    }

    private static func makeAttempt(
        _ fixture: ArtifactRepositoryFixture, assets: [DeveloperImageArtifact], device: DeviceID
    ) throws -> (DeveloperImagePlan, OperationSnapshot) {
        let operation = fixture.newOperation()
        let requestID = try XCTUnwrap(operation.requestID)
        let scope = try Scope(installationID: fixture.installation, deviceID: device)
        let generations = ContextGenerations(device: .init(rawValue: 8), pairing: .init(rawValue: 9))
        let context = DeviceRequestContext(operation: operation, scope: scope, generations: generations, deadline: fixture.deadline)
        let peer = PairingPeerBinding(deviceID: device, protocolKind: .remotePairing,
            liveIdentifier: try DevicePeerIdentifier("SYNTHETIC-DEVELOPER-PII"),
            publicKeyFingerprint: PublicKeyFingerprint(digest: assets[0].digest.digest))
        let identity = try DeviceIdentitySnapshot(peer: peer, model: "Fixture", productType: "Fixture1,1",
            operatingSystemBuild: "23A100", evidence: RedactedEvidence(level: .cryptographicallyVerified))
        let key = try CapabilityKey(backend: DeviceBackendRevision(identifier: "fixture", revision: "1"),
            artifactDigest: assets[0].digest.digest, osBuild: identity.operatingSystemBuild, deviceFamily: "Fixture",
            protocolKind: peer.protocolKind, route: .usb, service: .init("image-query"), featureVariant: "image")
        let capability = try CapabilityRequest(target: device, capability: .developerImageQuery, key: key, context: context)
        let arch = try DeveloperArchitecture("arm64e")
        let target = try DeveloperTarget(identity: identity, architecture: arch, personalization: .required,
            capabilityRequest: capability)
        let digest = assets[0].digest
        let route = AcquisitionSource.remote(URL(string: "https://developer.example.test/fixture")!)
        let origin = try DeveloperImageOrigin(source: route,
            evidence: RedactedEvidence(level: .cryptographicallyVerified, expectedDigest: digest.digest, actualDigest: digest.digest),
            expectedDigest: digest)
        let spec = try AcquisitionSpec(download: DownloadIdentity(downloadID: .init(UUID()),
            requestFingerprint: .init(digest: digest.digest)), operation: operation, scope: scope, generations: generations,
            source: route, expectedDigest: digest, expectedByteCount: assets[0].reference.byteCount, deadline: fixture.deadline)
        let image = try DeveloperImagePlan(target: target, acquisition: spec, origin: origin, image: assets[0],
            trustcache: assets[1], manifest: assets[2], operatingSystemBuild: identity.operatingSystemBuild,
            architecture: arch, personalization: .required)
        let frozen = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: generations,
            deadline: .init(instant: Date(timeIntervalSince1970: 1_900_000_000)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .jit, context: frozen, requestID: requestID,
            version: .init(revision: 1, digest: digest.digest), deadline: fixture.deadline)
        return (image, try OperationSnapshot(plan: plan, attemptID: operation.attemptID))
    }
}

private actor TwoObservationTarget {
    let expected: DeveloperTarget
    let permittedChecks: Int
    var checks = 0

    init(expected: DeveloperTarget, permittedChecks: Int = 1) {
        self.expected = expected
        self.permittedChecks = permittedChecks
    }

    func validate(_ target: DeveloperTarget) throws {
        checks += 1
        let context = target.capabilityRequest.context
        try context.validate(currentScope: expected.capabilityRequest.context.scope,
            currentGenerations: checks <= permittedChecks ? context.generations : .init(device: .init(rawValue: 99)),
            at: .init(uptimeNanoseconds: 10), expectedDevice: target.deviceID)
    }
}

private struct ExpiredClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10_000_000_000) }
}
