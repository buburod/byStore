import CryptoKit
import Foundation
import Security
import XCTest
@testable import ByStore
@_spi(PrivateStore) import ByStoreDomain
@_spi(PrivateStore) @testable import ByStoreInfrastructure

@MainActor
final class BSTVAL0045Tests: XCTestCase {
    func testOriginalAcquisitionResolvesOnlyItsHoldAndTheReservationSurvivesReopening() async throws {
        let fixture = try PreservationFixture()
        defer { fixture.remove() }
        let first = try await fixture.open()
        let input = try fixture.input(0, binding: first.binding)
        let other = try fixture.input(1, binding: first.binding)
        let running = try await fixture.admit(input, in: first)
        let receipt = try await fixture.publish(input, in: first)
        XCTAssertEqual(receipt.disposition, .committed)
        let waiting = try await fixture.admit(other, in: first)
        _ = try await fixture.publish(other, in: first)
        let context = try await fixture.startRecovery(in: first)

        let before = try await fixture.holds(for: input.resource, in: context)
        XCTAssertEqual(before.map(\.operation), [input.subject])
        XCTAssertEqual(before.map(\.committedRevision), [running.revision])
        let storage = try await fixture.storage(for: input.resource, in: context)
        XCTAssertEqual(storage.state, .promoted)
        XCTAssertEqual(storage.generation, .current)
        XCTAssertEqual(storage.lease, .unleased)
        let query = try fixture.query(.owner(input.resource.key.partition), view: context.view)
        let firstPage = try await first.owners.artifacts.inventory(query)
        XCTAssertEqual(firstPage.entries.first(where: { $0.resource == input.resource })?.committedRevision, receipt.resultingRevision)
        guard case .complete(let attestation) = firstPage.end else {
            return XCTFail("The actual M08 owner must attest the exact retained input.")
        }
        let replayedPage = try await first.owners.artifacts.inventory(query)
        XCTAssertEqual(replayedPage.end, .complete(attestation))

        let unfinished = try fixture.request(for: input, revision: context.view.revision)
        await expect(.userRejected) { _ = try await first.owners.artifacts.authorizeHoldResolution(unfinished) }
        await context.recovery.endRecovery(context.view)
        _ = try await fixture.cancel(running, obligation: nil, in: first)

        let live = try await fixture.startRecovery(in: first)
        let exact = try fixture.request(for: input, revision: live.view.revision)
        let approval = try await first.owners.artifacts.authorizeHoldResolution(exact)
        XCTAssertEqual(approval.request, exact)
        let resolved = try await live.recovery.resolveHold(approval)
        XCTAssertFalse(resolved.alreadyResolved)
        XCTAssertEqual(resolved.committedRevision.value, live.view.revision.value + 1)
        let replay = try await live.recovery.resolveHold(approval)
        XCTAssertTrue(replay.alreadyResolved)
        XCTAssertEqual(replay.approval, approval)

        let retained = try await fixture.startRecovery(in: first)
        let resolvedHolds = try await fixture.holds(for: input.resource, in: retained)
        let otherHolds = try await fixture.holds(for: other.resource, in: retained)
        XCTAssertTrue(resolvedHolds.isEmpty)
        XCTAssertEqual(otherHolds.map(\.operation), [other.subject])
        XCTAssertEqual(otherHolds.map(\.committedRevision), [waiting.revision])
        await expect(.userRejected) { _ = try await fixture.reserve(input, in: retained) }
        await expect(.userRejected) { _ = try await fixture.reserve(other, in: retained) }
        await expect(.userRejected) { _ = try await fixture.retire(other, in: first) }
        await retained.recovery.endRecovery(retained.view)

        let retired = try await fixture.retire(input, in: first)
        XCTAssertEqual(retired.disposition, .committed)
        let latest = try await fixture.ownerRow(input, in: first)
        let purged = try await first.owners.artifacts.purgeRetired(input.record.key, operation: input.file.operation,
            expected: fixture.revision(first), expectedRecordRevision: XCTUnwrap(latest).recordRevision,
            batchID: UUID(), deadline: fixture.deadline)
        XCTAssertEqual(purged.disposition, .committed)
        let reservable = try await fixture.startRecovery(in: first)
        let unchangedFile = try await fixture.requireUnreferencedStorage(input, process: first, in: reservable)
        XCTAssertEqual(unchangedFile.resource.reference, .file(input.file))
        let reserved = try await fixture.reserve(input, in: reservable)
        XCTAssertEqual(reserved.value, reservable.view.revision.value + 1)
        try await first.binding.store.close()

        let onDisk = try fixture.protectedPaths()
        let reopened = try await fixture.open()
        XCTAssertEqual(reopened.binding.installationID, first.binding.installationID)
        XCTAssertEqual(reopened.lifecycle.configurationSnapshotID, first.lifecycle.configurationSnapshotID)
        let final = try await fixture.startRecovery(in: reopened)
        XCTAssertEqual(final.view.revision, reserved)
        XCTAssertNotEqual(final.registration.instanceID, live.registration.instanceID)
        let reopenedHolds = try await fixture.holds(for: input.resource, in: final)
        let remainingHolds = try await fixture.holds(for: other.resource, in: final)
        let remainingOwner = try await fixture.ownerRow(other, in: reopened)
        XCTAssertTrue(reopenedHolds.isEmpty)
        XCTAssertEqual(remainingHolds, otherHolds)
        XCTAssertEqual(remainingOwner?.historicalRecord, .artifactOwnership(other.record))
        await expect(.userRejected) { _ = try await fixture.reserve(input, in: final) }
        await expect(.userRejected) { _ = try await final.recovery.resolveHold(approval) }
        XCTAssertEqual(try fixture.protectedPaths(), onDisk)
        await final.recovery.endRecovery(final.view)
        try await reopened.binding.store.close()
    }

    func testUnavailablePhysicalInventoryPreservesTheCurrentHoldAndRevision() async throws {
        let fixture = try PreservationFixture()
        defer { fixture.remove() }
        let process = try await fixture.open()
        let input = try fixture.input(0, binding: process.binding)
        let admitted = try await fixture.admit(input, in: process)
        _ = try await fixture.publish(input, in: process)
        _ = try await fixture.cancel(admitted, obligation: nil, in: process)
        let context = try await fixture.startRecovery(in: process, physicalInventoryAvailable: false)
        let request = try fixture.request(for: input, revision: context.view.revision)
        let approval = try await process.owners.artifacts.authorizeHoldResolution(request)
        await expect(.unavailable) { _ = try await context.recovery.resolveHold(approval) }
        let revision = try await process.binding.store.recoveryStoreRevision(schema: process.binding.schema)
        let holds = try await fixture.holds(for: input.resource, in: context)
        XCTAssertEqual(revision, context.view.revision)
        XCTAssertEqual(holds.map(\.operation), [input.subject])
        await context.recovery.endRecovery(context.view)
        try await process.binding.store.close()
    }

    #if DEBUG
    func testFailedBindingLeavesTheCommittedConsumerObligationAndPhysicalFileProtected() async throws {
        let fixture = try PreservationFixture()
        defer { fixture.remove() }
        let process = try await fixture.open()
        let input = try fixture.input(0, binding: process.binding)
        let admitted = try await fixture.admit(input, in: process)
        let before = try await process.binding.store.recoveryStoreRevision(schema: process.binding.schema)
        await process.binding.store.armFaultForTesting(.failAfterFirstMutation)
        await expect(.persistenceFailure) { _ = try await fixture.publish(input, in: process) }
        let after = try await process.binding.store.recoveryStoreRevision(schema: process.binding.schema)
        let row = try await fixture.ownerRow(input, in: process)
        XCTAssertEqual(after, before)
        XCTAssertNil(row)

        let committed = try await fixture.cancel(admitted, obligation: input.resource, in: process)
        let context = try await fixture.startRecovery(in: process)
        let query = try fixture.query(.outbox(input.resource.key.partition), view: context.view)
        let page = try await context.recovery.outboxInventory(query)
        XCTAssertEqual(page.entries.map(\.resource), [input.resource])
        XCTAssertEqual(page.entries.map(\.eventRevision), [committed.revision])
        XCTAssertEqual(page.entries.map(\.delivery), [.awaitingAcknowledgement])
        let unsuitable = try fixture.request(for: input, revision: context.view.revision)
        await expect(.unavailable) { _ = try await process.owners.artifacts.authorizeHoldResolution(unsuitable) }
        let beforeReserve = try await process.binding.store.recoveryStoreRevision(schema: process.binding.schema)
        await expect(.userRejected) { _ = try await fixture.reserve(input, in: context) }
        let afterReserve = try await process.binding.store.recoveryStoreRevision(schema: process.binding.schema)
        XCTAssertEqual(beforeReserve, afterReserve)
        let protectedPaths = try fixture.protectedPaths()
        await context.recovery.endRecovery(context.view)
        try await process.binding.store.close()

        let reopened = try await fixture.open()
        let restored = try await fixture.startRecovery(in: reopened)
        let restoredPage = try await restored.recovery.outboxInventory(
            fixture.query(.outbox(input.resource.key.partition), view: restored.view))
        XCTAssertEqual(restoredPage.entries, page.entries)
        XCTAssertEqual(try fixture.protectedPaths(), protectedPaths)
        await restored.recovery.endRecovery(restored.view)
        try await reopened.binding.store.close()
    }
    #endif

    private func expect(_ expected: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                        _ attempt: () async throws -> Void) async {
        do {
            try await attempt()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, String(describing: failure), file: file, line: line)
        } catch {
            XCTFail("Expected a typed recovery failure", file: file, line: line)
        }
    }
}

private struct PreservationFixture {
    struct Process {
        let binding: PrivateStore.ApplicationBinding
        let files: ProtectedFileStore
        let owners: StartupArtifactOwners
        let lifecycle: AppShellLifecycleSnapshot
    }

    struct Evidence {
        let recovery: ResourceRecoveryStore
        let registration: RecoveryOwnerAuthorityRegistration
        let view: ResourceRecoveryView
    }

    struct Input {
        let record: ArtifactOwnershipRecord
        let artifact: ArtifactRef
        let resource: RecoveryResource
        var file: ProtectedFileReference { record.file }
        var subject: OperationIdentity {
            OperationIdentity(operationID: file.operation.operationID, attemptID: file.operation.attemptID)
        }
    }

    private let root: URL
    private let clock = PreservationClock()
    private let source = PreservationSource()
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 20_000_000_000))
    private var fileRoot: URL { root.appendingPathComponent("files") }

    init() throws {
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        root = support.resolvingSymlinksInPath().appendingPathComponent("BSTVAL0045-" + UUID().uuidString)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func protectedPaths() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: fileRoot.path).sorted()
    }

    func open() async throws -> Process {
        let binding = try PrivateStore.applicationStartup(rootURL: root.appendingPathComponent("store"), clock: clock)
        let files = ProtectedFileStore(rootURL: fileRoot, installationID: binding.installationID,
            sourceAccess: source, clock: clock)
        let app = try RecoveryStartupComposition(clock: clock, makeStore: { binding },
            makeVault: { try ScopedVault(keychain: PreservationKeychain(), clock: $0) },
            makeFiles: { _, _ in files }, checkProtection: { true })
        let boot = try await app.observe(LaunchInput(sceneReason: .processStart, pendingAction: nil))
        guard case .admissionBlocked(_, let lifecycle) = boot else { throw PreservationFixtureError.unexpectedBoot }
        XCTAssertTrue(lifecycle.recoveryReport.isPendingRecovery)
        XCTAssertFalse(lifecycle.recoveryReport.findings.contains { if case .cleanup = $0 { return true }; return false })
        return try await Process(binding: binding, files: files, owners: app.artifactOwners(), lifecycle: lifecycle)
    }

    func input(_ index: Int, binding: PrivateStore.ApplicationBinding) throws -> Input {
        let bytes = PreservationSource.payloads[index]
        let digest = try ByStoreDomain.SHA256Digest(bytes: Data(SHA256.hash(data: bytes)))
        let scope = try Scope(installationID: binding.installationID)
        let artifact = try ArtifactRef(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
            byteCount: UInt64(bytes.count), manifestID: nil, storageReferenceID: UUID())
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let file = try ProtectedFileReference(id: artifact.storageReferenceID, rootID: binding.installationID.rawValue,
            owner: .artifacts, operation: operation, scope: scope, generations: ContextGenerations(),
            digest: digest, byteCount: artifact.byteCount, revision: 2)
        let partition = try RecoveryPartition(family: .artifactFiles, scope: scope, storage: .files(rootID: file.rootID))
        return try Input(record: ArtifactOwnershipRecord(subject: .acquired(artifact), file: file),
            artifact: artifact, resource: RecoveryResource(partition: partition, reference: .file(file)))
    }

    func admit(_ input: Input, in process: Process) async throws -> OperationSnapshot {
        let file = input.file
        let frozen = try FrozenContext(operationID: file.operation.operationID, scope: file.scope,
            configurationRevision: process.lifecycle.configurationSnapshotID.revision, generations: file.generations,
            deadline: .init(instant: Date().addingTimeInterval(60)), interactionPolicy: .foreground)
        let plan = try OperationPlan(kind: .signExport, context: frozen, requestID: XCTUnwrap(file.operation.requestID),
            version: .init(revision: 1, digest: file.digest), deadline: deadline)
        let snapshot = try OperationSnapshot(plan: plan, attemptID: file.operation.attemptID)
        let journal = OperationJournalStore(store: process.binding.store, schema: process.binding.schema)
        _ = try await journal.journal(.admit(plan: plan, initialSnapshot: snapshot), owner: .artifacts,
            recovery: JournalRecoveryMetadata(operationResources: .replace([input.resource])))
        let scope = try FileScope(rootID: file.rootID, owner: .artifacts, operation: file.operation, scope: file.scope,
            generations: file.generations, allowedActions: [.write, .rename], deadline: deadline)
        let stage = try ProtectedFileStage(id: file.id, source: .artifact(input.artifact), operation: file.operation,
            scope: file.scope, generations: file.generations, digest: file.digest, byteCount: file.byteCount, deadline: deadline)
        let staged = try await process.files.files(.stage(stage), authorization: scope)
        guard case .staged(let temporary) = staged.outcome else { throw PreservationFixtureError.unexpectedFile }
        let promotion = try await process.files.files(.promote(temporary, expectedRevision: temporary.revision), authorization: scope)
        guard case .promoted(let exact) = promotion.outcome, exact == file else { throw PreservationFixtureError.unexpectedFile }
        return snapshot
    }

    func publish(_ input: Input, in process: Process) async throws -> CommitReceipt {
        try await process.owners.artifacts.publish(input.record, operation: input.file.operation, expected: revision(process),
            batchID: UUID(), deadline: deadline)
    }

    func cancel(_ before: OperationSnapshot, obligation: RecoveryResource?, in process: Process) async throws -> OperationSnapshot {
        let event = OperationEvent(operationID: before.operationID, attemptID: before.attemptID, expectedRevision: before.revision,
            payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart))
        let after = try OperationReducer().reduce(before, event)
        let eventResources: JournalEventResourceUpdate
        if let obligation {
            eventResources = .holds([try RecoveryOutboxHold(resource: obligation, owner: .artifacts,
                operation: OperationIdentity(operationID: before.operationID, attemptID: before.attemptID),
                scope: before.scope, generations: before.generations, eventRevision: after.revision,
                consumer: .widgetProjection, delivery: .awaitingAcknowledgement)])
        } else {
            eventResources = .resourceFree
        }
        let journal = OperationJournalStore(store: process.binding.store, schema: process.binding.schema)
        let committed = try CommittedOperationEvent(before: before, event: event, committedSnapshot: after)
        _ = try await journal.journal(.commitOutcome(event: committed, installedState: nil), owner: .artifacts,
            recovery: JournalRecoveryMetadata(operationResources: obligation == nil ? .unchanged : .resourceFree,
                                              eventResources: eventResources))
        return after
    }

    func startRecovery(in process: Process, physicalInventoryAvailable: Bool = true) async throws -> Evidence {
        let binding = process.binding
        let registered = try await process.owners.catalog.startupRecoveryRegistration(before: deadline)
        // The isolated fixture has exactly one owner partition. Use the original
        // startup registration and the same writer. Never enable cleanup dispatch.
        let recovery = try ResourceRecoveryStore(store: binding.store, schema: binding.schema,
            clock: clock, protectedFiles: physicalInventoryAvailable ? process.files : nil)
        try await recovery.registerOwnerAuthority(registered.registration)
        try await recovery.sealOwnerAuthorityCatalog(expectedRegistrationIDs: [registered.registration.id])
        let view = try await recovery.beginRecovery(ResourceRecoveryRequest(installationID: binding.installationID, deadline: deadline))
        XCTAssertEqual(view.revision, registered.revision)
        let registry = try await recovery.partitions(query(.partitions, view: view))
        guard case .complete = registry.end else { throw PreservationFixtureError.incomplete }
        XCTAssertEqual(Set(registry.entries), registered.registration.partitions)
        return Evidence(recovery: recovery, registration: registered.registration, view: view)
    }

    func query(_ target: RecoveryInventoryTarget, view: ResourceRecoveryView) throws -> RecoveryInventoryRequest {
        try RecoveryInventoryRequest(query: .init(view: view, target: target))
    }

    func holds(for resource: RecoveryResource, in evidence: Evidence) async throws -> [RecoveryJournalHold] {
        let page = try await evidence.recovery.journalInventory(query(.journal(resource.key.partition), view: evidence.view))
        guard case .complete = page.end else { throw PreservationFixtureError.incomplete }
        return page.entries.compactMap {
            guard case .operationHold(let hold) = $0, hold.resource == resource else { return nil }
            return hold
        }
    }

    func storage(for resource: RecoveryResource, in evidence: Evidence) async throws -> RecoveryStorageEntry {
        let page = try await evidence.recovery.storageInventory(query(.storage(resource.key.partition), view: evidence.view))
        guard case .complete = page.end else { throw PreservationFixtureError.incomplete }
        return try XCTUnwrap(page.entries.first { $0.resource == resource })
    }

    func requireUnreferencedStorage(_ input: Input, process: Process, in evidence: Evidence)
        async throws -> RecoveryStorageEntry {
        let view = evidence.view
        let recovery = evidence.recovery
        let partition = input.resource.key.partition
        let registry = try await recovery.partitions(query(.partitions, view: view))
        let owners = try await process.owners.artifacts.inventory(query(.owner(partition), view: view))
        let journal = try await recovery.journalInventory(query(.journal(partition), view: view))
        let outbox = try await recovery.outboxEntries(query(.outbox(partition), view: view))
        let physical = try await recovery.storageInventory(query(.storage(partition), view: view))
        guard case .complete(let registryProof) = registry.end,
              case .complete(let ownerProof) = owners.end,
              case .complete(let journalProof) = journal.end,
              case .complete = outbox.end,
              case .complete(let storageProof) = physical.end else { throw PreservationFixtureError.incomplete }
        XCTAssertFalse(owners.entries.contains { $0.resource == input.resource })
        XCTAssertFalse(journal.entries.contains { if case .operationHold(let hold) = $0 { return hold.resource == input.resource }; return false })
        XCTAssertFalse(outbox.entries.contains { if case .hold(let hold) = $0 { return hold.resource == input.resource }; return false })
        let candidate = try XCTUnwrap(physical.entries.first { $0.resource == input.resource })
        XCTAssertEqual(candidate.generation, .current)
        XCTAssertEqual(candidate.lease, .unleased)

        // A replay of the owner attestation supplies no outbox coverage.
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        let target = try ResourceCleanupIdentity(resource: input.resource, operation: operation)
        XCTAssertThrowsError(try ResourceCleanupProposal(identity: target, view: view, candidate: candidate,
            attestations: Set([registryProof, ownerProof, journalProof, ownerProof, storageProof]))) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        return candidate
    }

    func request(for input: Input, revision: StoreRevision) throws -> RecoveryHoldResolutionRequest {
        try RecoveryHoldResolutionRequest(owner: .artifacts, resource: input.resource, subject: .operation(input.subject),
            expectedStoreRevision: revision, resolutionAttemptID: UUID())
    }

    func ownerRow(_ input: Input, in process: Process) async throws -> PrivateOwnerRecordRead? {
        try await process.binding.store.readHistorical(owner: .artifacts, key: input.record.key,
            scope: input.file.scope, generations: input.file.generations)
    }

    func revision(_ process: Process) async throws -> StoreRevision {
        try await process.binding.store.revision(for: Scope(installationID: process.binding.installationID),
                                                generations: ContextGenerations())
    }

    func retire(_ input: Input, in process: Process) async throws -> CommitReceipt {
        let row = try await ownerRow(input, in: process)
        return try await process.owners.artifacts.retire(input.record.key, operation: input.file.operation,
            expected: revision(process), expectedRecordRevision: XCTUnwrap(row).recordRevision,
            batchID: UUID(), deadline: deadline)
    }

    func reserve(_ input: Input, in evidence: Evidence) async throws -> StoreRevision {
        try await evidence.recovery.reserveRecoveryResource(RecoveryPhysicalResourceIdentity.from(input.resource),
            id: UUID(), operation: input.subject, in: evidence.view)
    }
}

private enum PreservationFixtureError: Error { case unexpectedBoot, unexpectedFile, incomplete }

private struct PreservationClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 100) }
}

private struct PreservationSource: ProtectedFileSourceAccess {
    static let payloads = [Data("protected M08 fixture".utf8), Data("separate retained fixture".utf8)]

    func withProtectedFileSource(_ source: ProtectedFileSource, authorization: FileScope,
                                 using body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard case .artifact(let artifact) = source,
              let data = Self.payloads.first(where: { Data(SHA256.hash(data: $0)) == artifact.id.digest.digest.bytes }) else {
            throw PreservationFixtureError.unexpectedFile
        }
        try data.withUnsafeBytes(body)
    }
}

private struct PreservationKeychain: ScopedVaultKeychainClient {
    let policy = ScopedVaultKeychainPolicy(serviceIdentifier: "com.bystore.bstval0045.isolated")
    func launchPresenceStatus() -> OSStatus { errSecSuccess }
    func inventoryMetadata(afterAccount: String?, limit: Int) -> ScopedVaultKeychainInventoryResult {
        .failure(errSecInteractionNotAllowed)
    }
    func add(account: String, metadata: Data, secret: UnsafeRawBufferPointer) -> ScopedVaultKeychainAddResult {
        XCTFail("Preservation startup must never store a secret.")
        return .status(errSecUnimplemented)
    }
    func copy(account: String, includeSecret: Bool) -> ScopedVaultKeychainResult {
        XCTFail("Preservation startup must never read a secret.")
        return .failure(errSecUnimplemented)
    }
    func delete(account: String) -> OSStatus {
        XCTFail("Preservation startup must never delete a secret.")
        return errSecUnimplemented
    }
}
