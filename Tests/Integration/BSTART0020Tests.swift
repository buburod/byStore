@_spi(PrivateStore) import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

@MainActor
final class BSTART0020Tests: XCTestCase {
    func testReadOnlyUsageAndExplicitSelectionKeepReferencedAndActiveItems() throws {
        let rig = try CacheMaintenanceFixture()
        let original = try rig.entry(.originals, bytes: 11, retention: .preserved)
        let resigned = try rig.entry(.resigned, bytes: 13, retention: .individual)
        let temporary = try rig.entry(.cache, bytes: 17)
        let active = try rig.entry(.cache, bytes: 19, lease: .activeOrDraining)
        let backup = try rig.entry(.backups, bytes: 23, retention: .preserved)
        let stale = try rig.entry(.cache, bytes: 29, generation: .stale)
        let snapshot = try rig.snapshot([original, resigned, temporary, active, backup, stale])
        XCTAssertEqual(snapshot.usage, [.originals: 11, .resigned: 13, .cache: 65, .backups: 23])
        XCTAssertEqual(snapshot.totalBytes, 112)
        let workflow = rig.workflow()
        let bulk = try workflow.prepare(.clearNonessential, from: snapshot)
        XCTAssertEqual(bulk.targets.map(\.resource), [temporary.storage.resource])
        let selected = try workflow.prepare(.deleteItem(resigned.storage.resource.key), from: snapshot)
        XCTAssertEqual(selected.targets.map(\.resource), [resigned.storage.resource])
        for denied in [original, active, backup, stale] {
            XCTAssertThrowsError(try workflow.prepare(.deleteItem(denied.storage.resource.key), from: snapshot)) {
                XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
            }
        }
        for value in [String(reflecting: snapshot), String(describing: bulk), String(reflecting: original)] {
            XCTAssertFalse(value.contains(rig.scope.installationID.rawValue.uuidString))
            XCTAssertFalse(value.contains(temporary.storage.resource.key.id.uuidString))
        }
    }

    func testInventoryRejectsDuplicateForeignAndOverflowedUsage() throws {
        let rig = try CacheMaintenanceFixture()
        let first = try rig.entry(.cache, bytes: 1)
        XCTAssertThrowsError(try rig.snapshot([first, first])) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }
        let foreign = try CacheMaintenanceFixture()
        let outside = try foreign.entry(.cache, bytes: 3)
        XCTAssertThrowsError(try rig.snapshot([outside])) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }
        let large = try rig.entry(.originals, bytes: UInt64.max)
        XCTAssertThrowsError(try rig.snapshot([large, first])) {
            XCTAssertEqual(($0 as? Failure)?.code, .integrityFailure)
        }
    }

    func testBulkPreservesExactTargetSetAndReadsCompletedOperationsWithoutRedispatch() async throws {
        let rig = try CacheMaintenanceFixture()
        let first = try rig.entry(.cache, bytes: 7)
        let orphan = try rig.entry(.originals, bytes: 11)
        let retained = try rig.entry(.resigned, bytes: 13, retention: .preserved)
        let workflow = rig.workflow()
        let plan = try workflow.prepare(.clearNonessential, from: rig.snapshot([first, orphan, retained]))
        let result = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertTrue(result.completed)
        XCTAssertEqual(result.receipts.map(\.identity), plan.targets)
        let repeated = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertTrue(repeated.completed)
        XCTAssertEqual(repeated.receipts, result.receipts)
        let dispatches = await rig.probe.dispatches
        let closed = await rig.probe.closedViews
        XCTAssertEqual(dispatches, plan.targets)
        XCTAssertEqual(closed, 4)
    }

    func testNewHoldInvalidatesDestructiveAdmissionAndPreservesCandidate() async throws {
        let rig = try CacheMaintenanceFixture()
        let first = try rig.entry(.cache, bytes: 21)
        let workflow = rig.workflow()
        let plan = try workflow.prepare(.deleteItem(first.storage.resource.key), from: rig.snapshot([first]))
        await rig.probe.block(first.storage.resource)
        let result = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertFalse(result.completed)
        XCTAssertEqual(result.failure?.code, .userRejected)
        XCTAssertEqual(result.unresolved, plan.targets)
        XCTAssertTrue(result.receipts.isEmpty)
        let dispatches = await rig.probe.dispatches
        XCTAssertTrue(dispatches.isEmpty)
        let current = await rig.probe.revision
        XCTAssertEqual(current, plan.revision)
    }

    func testUnknownOutcomeStopsBulkAndKeepsOriginalIdentityForExplicitReconciliation() async throws {
        let rig = try CacheMaintenanceFixture()
        let first = try rig.entry(.cache, bytes: 8)
        let second = try rig.entry(.cache, bytes: 9)
        let third = try rig.entry(.cache, bytes: 10)
        let workflow = rig.workflow()
        let plan = try workflow.prepare(.clearNonessential, from: rig.snapshot([first, second, third]))
        await rig.probe.loseOutcome(for: second.storage.resource)
        let result = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertFalse(result.completed)
        XCTAssertEqual(result.unresolved, Array(plan.targets.dropFirst()))
        XCTAssertEqual(result.receipts.count, 2)
        guard case .outcomeUnknown(let failure) = try XCTUnwrap(result.receipts.last).state else {
            return XCTFail("Expected uncertain effect")
        }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertFalse(String(reflecting: failure).contains(second.storage.resource.key.id.uuidString))
        let reread = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertEqual(reread.receipts, result.receipts)
        let reconciled = try await workflow.reconcile(plan.targets[1], in: plan, deadline: rig.deadline)
        XCTAssertEqual(reconciled.identity, plan.targets[1])
        guard case .reconciliationRequired = reconciled.state else { return XCTFail("Expected unresolved readback") }
        let dispatches = await rig.probe.dispatches
        XCTAssertEqual(dispatches, Array(plan.targets.prefix(2)))
    }

    func testWrongProposalAndStaleInventoryNeverStartDeletion() async throws {
        let rig = try CacheMaintenanceFixture()
        let initial = try rig.entry(.cache, bytes: 12)
        let unrelated = try rig.entry(.cache, bytes: 13)
        let wrong = try ResourceCleanupIdentity(resource: unrelated.storage.resource, operation: rig.operation())
        let workflow = rig.workflow { _, view in try rig.proposal(wrong, in: view) }
        let plan = try workflow.prepare(.clearNonessential, from: rig.snapshot([initial]))
        let mismatched = try await workflow.execute(plan, deadline: rig.deadline)
        XCTAssertEqual(mismatched.failure?.code, .integrityFailure)
        try await rig.probe.advanceRevision()
        let stale = try await rig.workflow().execute(plan, deadline: rig.deadline)
        XCTAssertEqual(stale.failure?.code, .staleGeneration)
        let dispatches = await rig.probe.dispatches
        XCTAssertTrue(dispatches.isEmpty)
    }

    func testExpiryAndCancellationDuringDiscoveryNeverPublishCleanup() async throws {
        let rig = try CacheMaintenanceFixture()
        let entry = try rig.entry(.cache, bytes: 18)
        let gate = CacheDiscoveryGate()
        let workflow = rig.workflow { identity, view in
            await gate.pause()
            return try rig.proposal(identity, in: view)
        }
        let plan = try workflow.prepare(.clearNonessential, from: rig.snapshot([entry]))
        let expired = try await workflow.execute(plan, deadline: .init(instant: rig.clock.now()))
        XCTAssertEqual(expired.failure?.code, .deadlineExceeded)
        let pending = Task { try await workflow.execute(plan, deadline: rig.deadline) }
        await gate.waitUntilPaused()
        pending.cancel()
        await gate.resume()
        let cancelled = try await pending.value
        XCTAssertEqual(cancelled.failure?.code, .cancelled)
        XCTAssertEqual(cancelled.unresolved, plan.targets)
        let dispatches = await rig.probe.dispatches
        let current = await rig.probe.revision
        let closed = await rig.probe.closedViews
        XCTAssertTrue(dispatches.isEmpty)
        XCTAssertEqual(current, plan.revision)
        XCTAssertEqual(closed, 1)
    }
}

private struct CacheMaintenanceFixture: Sendable {
    let scope: Scope
    let revision: StoreRevision
    let probe: CacheRecoveryProbe
    let rootID = UUID()
    let clock = CacheMaintenanceClock()
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))

    init() throws {
        scope = try Scope(installationID: InstallationID(UUID()))
        revision = try StoreRevision(schemaID: StoreSchemaID(rawValue: UUID()), schemaVersion: 1, scope: scope,
                                     generations: ContextGenerations(), value: 1)
        probe = CacheRecoveryProbe(revision)
    }

    func operation() -> OperationIdentity {
        OperationIdentity(operationID: OperationID(UUID()), attemptID: AttemptID(UUID()), requestID: RequestID(UUID()))
    }

    func entry(_ category: CacheUsageCategory, bytes: UInt64, retention: CacheMaintenanceEntry.Retention = .nonessential,
               generation: RecoveryStorageEntry.Generation = .current, lease: RecoveryStorageEntry.Lease = .unleased) throws
        -> CacheMaintenanceEntry {
        let family: RecoveryResourceFamily = category == .backups ? .backupState : .artifactFiles
        let partition = try RecoveryPartition(family: family, scope: scope, storage: .files(rootID: rootID))
        let file = try ProtectedFileReference(id: UUID(), rootID: rootID, owner: family.owner, operation: operation(),
            scope: scope, generations: ContextGenerations(), digest: SHA256Digest(bytes: Data(repeating: 81, count: 32)),
            byteCount: bytes, revision: 2)
        let resource = try RecoveryResource(partition: partition, reference: .file(file))
        let storage = try RecoveryStorageEntry(resource: resource, state: .promoted, generation: generation, lease: lease)
        return try CacheMaintenanceEntry(storage: storage, category: category, retention: retention)
    }

    func snapshot(_ entries: [CacheMaintenanceEntry]) throws -> CacheMaintenanceSnapshot {
        try CacheMaintenanceSnapshot(revision: revision, coveredScopes: [scope], entries: entries)
    }

    func workflow(discover: CacheMaintenance.Proposal? = nil) -> CacheMaintenance {
        CacheMaintenance(persistence: probe, clock: clock, discover: discover ?? { identity, view in
            try proposal(identity, in: view)
        })
    }

    func proposal(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) throws -> ResourceCleanupProposal {
        let partition = identity.resource.key.partition
        let targets: [RecoveryInventoryTarget] = [
            .partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition),
        ]
        let attestations = try targets.map { target in
            let query = try RecoveryInventoryQuery(view: view, target: target)
            return RecoveryInventoryAttestation(id: UUID(), query: query, inventoryRevision: view.revision.value,
                scannedCount: target == .partitions || target == .storage(partition) ? 1 : 0)
        }
        let candidate = try RecoveryStorageEntry(resource: identity.resource, state: .promoted,
                                                 generation: .current, lease: .unleased)
        return try ResourceCleanupProposal(identity: identity, view: view, candidate: candidate, attestations: Set(attestations))
    }
}

private struct CacheMaintenanceClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor CacheRecoveryProbe: PersistenceResourceRecoveryPort {
    private(set) var revision: StoreRevision
    private(set) var dispatches: [ResourceCleanupIdentity] = []
    private(set) var closedViews = 0
    private var active: ResourceRecoveryView?
    private var receipts: [ResourceCleanupIdentity: ResourceCleanupReceipt] = [:]
    private var held: Set<RecoveryResource> = []
    private var uncertain: Set<RecoveryResource> = []

    init(_ revision: StoreRevision) { self.revision = revision }
    func block(_ resource: RecoveryResource) { held.insert(resource) }
    func loseOutcome(for resource: RecoveryResource) { uncertain.insert(resource) }
    func advanceRevision() throws { revision = try revision.successor() }

    func beginRecovery(_ request: ResourceRecoveryRequest) throws -> ResourceRecoveryView {
        guard active == nil else { throw CacheProbeError.invalidSequence }
        let view = try ResourceRecoveryView(id: UUID(), revision: revision, deadline: request.deadline)
        active = view
        return view
    }

    func endRecovery(_ view: ResourceRecoveryView) {
        if active == view { active = nil; closedViews += 1 }
    }

    func partitions(_ request: RecoveryInventoryRequest) throws -> RecoveryInventoryPage<RecoveryPartition> {
        throw CacheProbeError.invalidSequence
    }

    func storageInventory(_ request: RecoveryInventoryRequest) throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        throw CacheProbeError.invalidSequence
    }

    func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) throws -> ResourceCleanupReceipt? {
        guard view == active else { throw CacheProbeError.invalidSequence }
        return receipts[identity]
    }

    func proposeCleanup(_ proposal: ResourceCleanupProposal) throws -> ResourceCleanupReceipt {
        let identity = proposal.identity
        guard active == proposal.view, revision == proposal.view.revision, receipts[identity] == nil else {
            throw CacheProbeError.invalidSequence
        }
        if held.contains(identity.resource) { throw typed(.userRejected, identity) }
        return try record(identity, phase: .proposed, journalRevision: 1)
    }

    func authorizeCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt,
                          deadline: MonotonicDeadline) throws -> ResourceCleanupAuthorization {
        let identity = proposal.identity
        guard receipts[identity] == proposed, revision == proposed.storeRevision else { throw CacheProbeError.invalidSequence }
        let authorized = try record(identity, phase: .authorized, journalRevision: 2)
        return try ResourceCleanupAuthorization(proof: Data(repeating: 30, count: 32), proposal: proposal, receipt: authorized,
            ownerApprovalDigest: String(repeating: "e", count: 64), deadline: deadline, issuedAt: CacheMaintenanceClock().now())
    }

    func executeCleanup(_ authorization: ResourceCleanupAuthorization) throws -> ResourceCleanupReceipt {
        let identity = authorization.receipt.identity
        guard receipts[identity] == authorization.receipt else { throw CacheProbeError.invalidSequence }
        dispatches.append(identity)
        _ = try record(identity, phase: .pending, journalRevision: 3)
        _ = try record(identity, phase: .executing, journalRevision: 4)
        if uncertain.contains(identity.resource) {
            return try record(identity, phase: .outcomeUnknown(typed(.unknownOutcome, identity)), journalRevision: 5)
        }
        let completion = try ResourceCleanupCompletion(identity: identity, executingJournalRevision: 4,
                                                       evidence: .fileDeletion(receiptID: UUID()))
        return try record(identity, phase: .completed(completion), journalRevision: 5)
    }

    func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) throws -> ResourceCleanupReceipt {
        guard active == view, let receipt = receipts[identity], case .outcomeUnknown(let failure) = receipt.state else {
            throw CacheProbeError.invalidSequence
        }
        return try record(identity, phase: .reconciliationRequired(failure), journalRevision: 6)
    }

    private func record(_ identity: ResourceCleanupIdentity, phase: ResourceCleanupState,
                        journalRevision: UInt64) throws -> ResourceCleanupReceipt {
        revision = try revision.successor()
        let receipt = try ResourceCleanupReceipt(identity: identity, journalRevision: journalRevision, storeRevision: revision, state: phase)
        receipts[identity] = receipt
        return receipt
    }

    private func typed(_ code: FailureCode, _ identity: ResourceCleanupIdentity) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .committing, retry: .never,
            effectCertainty: code == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none),
            operationID: identity.operation.operationID, attemptID: identity.operation.attemptID,
            scope: identity.resource.key.partition.scope)
    }
}

private enum CacheProbeError: Error { case invalidSequence }

private actor CacheDiscoveryGate {
    private var pauseContinuation: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            pauseContinuation = $0
            observer?.resume()
            observer = nil
        }
    }

    func waitUntilPaused() async {
        if pauseContinuation == nil { await withCheckedContinuation { observer = $0 } }
    }

    func resume() {
        pauseContinuation?.resume()
        pauseContinuation = nil
    }
}
