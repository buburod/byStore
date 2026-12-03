import Foundation
import XCTest
@_spi(PrivateStore) import ByStoreDomain

final class BSTPST0006ContractTests: XCTestCase {
    func testFamilyOwnsExactScopeRootAndStorageKind() throws {
        let fixture = try RecoveryFixture()
        XCTAssertEqual(fixture.partition.owner, .artifacts)
        XCTAssertEqual(fixture.resource.key.partition, fixture.partition)
        XCTAssertEqual(fixture.resource.generations, fixture.generations)

        let wrongOwner = try RecoveryPartition(
            family: .backupState, scope: fixture.scope, storage: fixture.partition.storage
        )
        let wrongRoot = try RecoveryPartition(
            family: .artifactFiles, scope: fixture.scope, storage: .files(rootID: fixture.id(7))
        )
        let wrongScope = try RecoveryPartition(
            family: .artifactFiles, scope: fixture.installationScope, storage: fixture.partition.storage
        )
        for partition in [wrongOwner, wrongRoot, wrongScope] {
            XCTAssertThrowsError(try RecoveryResource(partition: partition, reference: fixture.resource.reference))
        }
        XCTAssertThrowsError(try RecoveryPartition(family: .artifactFiles, scope: fixture.scope, storage: .vault))
    }

    func testVaultUsesOriginalOwnerPurposeAndNamespaceAsPartOfIdentity() throws {
        let fixture = try RecoveryFixture()
        let partition = try RecoveryPartition(family: .accountCredentials, scope: fixture.scope, storage: .vault)
        let reference = SecretRef(
            id: fixture.id(15), owner: .accounts, purpose: .accountCredential, scope: fixture.scope,
            generations: fixture.generations, protectionClass: .accountCredential
        )
        let resource = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: fixture.digest))
        let changedDigest = try SHA256Digest(bytes: Data(repeating: 0x42, count: 32))
        let changedNamespace = try RecoveryResource(partition: partition, reference: .vault(reference, namespaceDigest: changedDigest))
        XCTAssertEqual(resource.key, changedNamespace.key)
        XCTAssertNotEqual(resource, changedNamespace)

        let wrongPurpose = SecretRef(
            id: reference.id, owner: .accounts, purpose: .accountChallenge, scope: fixture.scope,
            generations: fixture.generations, protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try RecoveryResource(partition: partition, reference: .vault(wrongPurpose, namespaceDigest: fixture.digest)))
    }

    func testPromotionChangesTheIncarnationButKeepsTheStableResourceKey() throws {
        let fixture = try RecoveryFixture()
        let promoted = try fixture.fileResource(revision: 2)
        XCTAssertEqual(fixture.resource.key, promoted.key)
        XCTAssertNotEqual(fixture.resource, promoted)
        XCTAssertThrowsError(try RecoveryStorageEntry(resource: promoted, state: .staged, generation: .current, lease: .unleased))
        XCTAssertThrowsError(try RecoveryStorageEntry(
            resource: fixture.resource, state: .promoted, generation: .current, lease: .unleased
        ))
    }

    func testViewUsesOnlyTheInstallationRevisionAndExpiresInclusively() throws {
        let fixture = try RecoveryFixture()
        XCTAssertThrowsError(try ResourceRecoveryView(
            id: fixture.id(1), revision: fixture.revision(10, scope: fixture.scope), deadline: fixture.deadline
        ))
        try fixture.view.validate(at: MonotonicInstant(uptimeNanoseconds: 99))
        XCTAssertThrowsError(try fixture.view.validate(at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testPaginationBindsCursorToProducerPartitionViewAndPosition() throws {
        let fixture = try RecoveryFixture()
        let query = try RecoveryInventoryQuery(view: fixture.view, target: .owner(fixture.partition))
        let first = try RecoveryInventoryRequest(query: query)
        let cursor = try RecoveryInventoryCursor(
            id: fixture.id(22), query: query, scannedCount: 2, inventoryRevision: 8
        )
        _ = try RecoveryInventoryPage(request: first, entries: [1, 2], end: .next(cursor))
        let second = try RecoveryInventoryRequest(query: query, after: cursor)
        let complete = RecoveryInventoryAttestation(id: fixture.id(23), query: query, inventoryRevision: 8, scannedCount: 3)
        let page = try RecoveryInventoryPage(request: second, entries: [3], end: .complete(complete))
        XCTAssertEqual(page.end, .complete(complete))
        let changedRevision = RecoveryInventoryAttestation(
            id: fixture.id(24), query: query, inventoryRevision: 9, scannedCount: 3
        )
        XCTAssertThrowsError(try RecoveryInventoryPage(request: second, entries: [3], end: .complete(changedRevision)))
        let changedCursor = try RecoveryInventoryCursor(
            id: fixture.id(25), query: query, scannedCount: 3, inventoryRevision: 9
        )
        XCTAssertThrowsError(try RecoveryInventoryPage(request: second, entries: [3], end: .next(changedCursor)))
        XCTAssertThrowsError(try RecoveryInventoryPage(request: first, entries: [1], end: .next(cursor)))
        XCTAssertThrowsError(try RecoveryInventoryPage(request: first, entries: [1, 1], end: .next(cursor)))
        XCTAssertThrowsError(try RecoveryInventoryPage(request: first, entries: Array(0...128), end: .incomplete(.partial)))
        XCTAssertThrowsError(try RecoveryInventoryPage(request: second, entries: [], end: .next(cursor)) as RecoveryInventoryPage<Int>)
        XCTAssertThrowsError(try RecoveryInventoryPage(request: first, entries: [3], end: .complete(complete)))

        let outbox = try RecoveryInventoryQuery(view: fixture.view, target: .outbox(fixture.partition))
        XCTAssertThrowsError(try RecoveryInventoryRequest(query: outbox, after: cursor))
        let newView = try ResourceRecoveryView(id: fixture.id(67), revision: fixture.view.revision, deadline: fixture.deadline)
        let newQuery = try RecoveryInventoryQuery(view: newView, target: .owner(fixture.partition))
        XCTAssertThrowsError(try RecoveryInventoryRequest(query: newQuery, after: cursor))
    }

    func testEmptyAndPartialPagesPreserveDistinctInventoryDispositions() throws {
        let fixture = try RecoveryFixture()
        let query = try RecoveryInventoryQuery(view: fixture.view, target: .owner(fixture.partition))
        let request = try RecoveryInventoryRequest(query: query)
        let attestation = RecoveryInventoryAttestation(id: fixture.id(4), query: query, inventoryRevision: 10, scannedCount: 0)
        let terminal = try RecoveryInventoryPage<Int>(request: request, entries: [], end: .complete(attestation))
        XCTAssertEqual(terminal.end, .complete(attestation))
        for issue: RecoveryInventoryIssue in [.partial, .unavailable, .stale, .conflicting, .unknownOwner, .unsupportedFamily,
                                               .locked, .accessDenied, .corrupt] {
            let incomplete = try RecoveryInventoryPage<Int>(request: request, entries: [], end: .incomplete(issue))
            XCTAssertEqual(incomplete.end, .incomplete(issue))
            XCTAssertNotEqual(incomplete, terminal)
        }
    }

    func testOwnerLinkPreservesHolderCASAndRejectsWrongOwnerAndInstallation() throws {
        let fixture = try RecoveryFixture()
        let artifact = ArtifactID(digest: ArtifactContentDigest(digest: fixture.digest), kind: ArtifactKindID("fixture"))
        let revision = try fixture.revision(12, scope: fixture.scope)
        let entry = try RecoveryOwnerReference(resource: fixture.resource, holder: .artifacts,
                                               source: .committed(.artifact(artifact)), committedRevision: revision)
        XCTAssertEqual(entry.committedRevision, revision)
        XCTAssertThrowsError(try RecoveryOwnerReference(resource: fixture.resource, holder: .accounts,
                                                        source: .committed(.artifact(artifact)), committedRevision: revision))
        let foreign = try Scope(installationID: InstallationID(fixture.id(29)))
        XCTAssertThrowsError(try RecoveryOwnerReference(resource: fixture.resource, holder: .artifacts,
                                                        source: .committed(.artifact(artifact)),
                                                        committedRevision: fixture.revision(12, scope: foreign)))
    }

    func testJournalProjectsPendingAndStaleProposalHoldsAcrossScopes() throws {
        let fixture = try RecoveryFixture()
        let narrowerScope = try Scope(installationID: fixture.installationScope.installationID, accountID: fixture.scope.accountID,
                                      deviceID: DeviceID(fixture.id(17)))
        let originalAttempt = AttemptID(fixture.id(19))

        func hold(_ reason: RecoveryJournalHold.Reason, state: OperationState) throws -> RecoveryJournalHold {
            try RecoveryJournalHold(resource: fixture.resource, owner: .appManagement, operation: fixture.creator,
                                    scope: narrowerScope, generations: fixture.generations,
                                    committedRevision: EventSequence(rawValue: 12), state: state, reason: reason)
        }

        XCTAssertEqual(try hold(.pendingOperation, state: .recoveryRequired).resource, fixture.resource)
        XCTAssertThrowsError(try hold(.pendingOperation, state: .succeeded))
        let proposal = RecoveryJournalHold.Reason.proposal(
            id: fixture.id(22), attemptID: originalAttempt, basedOn: EventSequence(rawValue: 10)
        )
        XCTAssertEqual(try hold(proposal, state: .succeeded).reason, proposal)
        XCTAssertThrowsError(try hold(.proposal(id: fixture.id(22), attemptID: originalAttempt, basedOn: EventSequence(rawValue: 13)),
                                      state: .running))
    }

    func testOutboxRetainsExplicitHoldsAfterAcknowledgementAndRejectsReplaySnapshot() throws {
        let fixture = try RecoveryFixture()
        let acknowledgement = RecoveryOutboxHold.Delivery.snapshotAcknowledged(through: EventSequence(rawValue: 3))

        func hold(_ consumer: CommittedEventConsumerID, _ delivery: RecoveryOutboxHold.Delivery) throws -> RecoveryOutboxHold {
            try RecoveryOutboxHold(resource: fixture.resource, owner: .appManagement, operation: fixture.creator,
                                   scope: fixture.scope, generations: fixture.generations, eventRevision: EventSequence(rawValue: 3),
                                   consumer: consumer, delivery: delivery)
        }

        XCTAssertEqual(try hold(.notifications, .eventAcknowledged).resource, fixture.resource)
        XCTAssertEqual(try hold(.widgetProjection, acknowledgement).resource, fixture.resource)
        XCTAssertThrowsError(try hold(.notifications, acknowledgement))
        XCTAssertThrowsError(try hold(.diagnostics, acknowledgement))
        XCTAssertThrowsError(try hold(.widgetProjection, .snapshotAcknowledged(through: EventSequence(rawValue: 2))))
    }

    func testProposalRequiresAllFiveAttestationsFromOneViewAndExactCandidate() throws {
        let fixture = try RecoveryFixture()
        let proposal = try fixture.proposal()
        XCTAssertEqual(proposal.ownerAttestation.query.target, .owner(fixture.partition))
        var missing = proposal.attestations
        missing.remove(proposal.ownerAttestation)
        XCTAssertThrowsError(try fixture.proposal(attestations: missing))

        let otherView = try ResourceRecoveryView(id: fixture.id(31), revision: fixture.view.revision, deadline: fixture.deadline)
        let wrongQuery = try RecoveryInventoryQuery(view: otherView, target: .owner(fixture.partition))
        missing.insert(RecoveryInventoryAttestation(id: fixture.id(32), query: wrongQuery, inventoryRevision: 1, scannedCount: 0))
        XCTAssertThrowsError(try fixture.proposal(attestations: missing))

        let duplicateProducer = RecoveryInventoryAttestation(id: fixture.id(33), query: proposal.ownerAttestation.query,
                                                             inventoryRevision: 5, scannedCount: 0)
        XCTAssertThrowsError(try fixture.proposal(attestations: proposal.attestations.union([duplicateProducer])))
        XCTAssertThrowsError(try fixture.proposal(generation: .stale))
        XCTAssertThrowsError(try fixture.proposal(lease: .activeOrDraining))
        XCTAssertThrowsError(try fixture.proposal(lease: .unavailable))
    }

    func testApprovalBindsProposedReceiptCurrentRevisionAndDeadline() throws {
        let fixture = try RecoveryFixture()
        let proposal = try fixture.proposal()
        let proposed = try fixture.receipt(.proposed, journal: 1, store: 11)
        try proposal.validate(proposed: proposed, authorizationDeadline: fixture.deadline, at: fixture.now)
        XCTAssertThrowsError(try proposal.validate(proposed: fixture.receipt(.proposed, journal: 1, store: 12),
                                                   authorizationDeadline: fixture.deadline, at: fixture.now))
        let authorized = try fixture.receipt(.authorized, journal: 2, store: 12)
        let grant = try fixture.authorization(proposal: proposal, receipt: authorized)
        try grant.validate(current: authorized, at: fixture.now)
        XCTAssertThrowsError(try grant.validate(current: authorized, at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
        XCTAssertThrowsError(try grant.validate(current: fixture.receipt(.pending, journal: 3, store: 13), at: fixture.now))
        XCTAssertThrowsError(try fixture.authorization(proposal: proposal, receipt: authorized, proofSize: 31))
        XCTAssertThrowsError(try fixture.authorization(proposal: proposal, receipt: fixture.receipt(.authorized, journal: 2, store: 13)))
    }

    func testJournalCASRequiresWriteAheadAndCannotRedispatchAnUnknownOutcome() throws {
        let fixture = try RecoveryFixture()
        let proposed = try fixture.receipt(.proposed, journal: 1, store: 11)
        let authorized = try fixture.receipt(.authorized, journal: 2, store: 12)
        let pending = try fixture.receipt(.pending, journal: 3, store: 13)
        let executing = try fixture.receipt(.executing, journal: 4, store: 14)
        let unknown = try fixture.receipt(.outcomeUnknown(fixture.failure(.unknown)), journal: 5, store: 15)
        let reconciling = try fixture.receipt(.reconciliationRequired(fixture.failure(.unknown)), journal: 6, store: 20)
        let evidence = try ResourceCleanupCompletion(identity: fixture.identity, executingJournalRevision: 4,
                                                     evidence: .fileDeletion(receiptID: fixture.id(41)))
        let completed = try fixture.receipt(.completed(evidence), journal: 7, store: 21)
        let sequence = [proposed, authorized, pending, executing, unknown, reconciling, completed]
        for (before, after) in zip(sequence, sequence.dropFirst()) { try after.validateSuccessor(of: before) }
        XCTAssertThrowsError(try executing.validateSuccessor(of: authorized))
        XCTAssertThrowsError(try executing.validateSuccessor(of: unknown))
        XCTAssertThrowsError(try pending.validateSuccessor(of: pending))
        XCTAssertThrowsError(try fixture.receipt(.authorized, journal: 2, store: 13).validateSuccessor(of: proposed))
        let preDispatchFailure = try fixture.receipt(
            .failed(fixture.failure(.unavailable), evidence: .beforeDispatch), journal: 4, store: 14
        )
        try preDispatchFailure.validateSuccessor(of: pending)
        XCTAssertThrowsError(try unknown.validateSuccessor(of: preDispatchFailure))
    }

    func testRejectsUnrelatedCompletionAndMismatchedEffectCertainty() throws {
        let fixture = try RecoveryFixture()
        XCTAssertThrowsError(try ResourceCleanupCompletion(identity: fixture.identity, executingJournalRevision: 4,
                                                           evidence: .vaultDeletion(receiptID: fixture.id(24))))
        XCTAssertThrowsError(try fixture.receipt(.failed(fixture.failure(.unknown), evidence: .targetIntact(receiptID: fixture.id(26))),
                                                  journal: 5, store: 15))
        // A live dispatcher can durably report a known failure after the write-ahead
        // executing receipt commits but before the backend call is entered. A process
        // interruption at that boundary is instead reconciled conservatively as unknown.
        let failedBeforeBackendCall = try fixture.receipt(
            .failed(fixture.failure(.unavailable), evidence: .beforeDispatch), journal: 5, store: 15
        )
        XCTAssertEqual(failedBeforeBackendCall.journalRevision, 5)
        XCTAssertEqual(failedBeforeBackendCall.state, .failed(fixture.failure(.unavailable), evidence: .beforeDispatch))
        XCTAssertThrowsError(try fixture.receipt(.outcomeUnknown(fixture.failure(.unavailable)), journal: 5, store: 15))
        let other = try ResourceCleanupIdentity(resource: fixture.resource,
            operation: OperationIdentity(operationID: OperationID(fixture.id(41)), attemptID: AttemptID(fixture.id(42)),
                                         requestID: RequestID(fixture.id(43))))
        let completion = try ResourceCleanupCompletion(identity: other, executingJournalRevision: 4,
                                                       evidence: .fileDeletion(receiptID: fixture.id(25)))
        XCTAssertThrowsError(try fixture.receipt(.completed(completion), journal: 5, store: 15))
        XCTAssertThrowsError(try ResourceCleanupIdentity(resource: fixture.resource, operation: fixture.creator))
    }

    func testIncompleteCoverageAndMissingResourceRemainPendingInRedactedReport() throws {
        let fixture = try RecoveryFixture()
        let installation = fixture.installationScope.installationID
        let empty = try ResourceRecoveryReport(installationID: installation, coverage: .incomplete(.unavailable),
                                              findings: [], omittedFindingCount: 0)
        let missing = try ResourceRecoveryReport(installationID: installation, coverage: .allRegisteredPartitions,
                                                findings: [.resource(fixture.resource.key, .missing)], omittedFindingCount: 0)
        let omitted = try ResourceRecoveryReport(installationID: installation, coverage: .allRegisteredPartitions,
                                                findings: [], omittedFindingCount: 1)
        XCTAssertTrue(empty.isPendingRecovery)
        XCTAssertTrue(missing.isPendingRecovery)
        XCTAssertTrue(omitted.isPendingRecovery)
        XCTAssertEqual(String(reflecting: missing), "ResourceRecoveryReport(<redacted>)")

        let grant = try fixture.authorization(proposal: fixture.proposal(), receipt: fixture.receipt(.authorized, journal: 2, store: 12))
        XCTAssertEqual(String(reflecting: grant), "ResourceCleanupAuthorization(<redacted>)")
        let protected: [Any] = [grant, fixture.resource, fixture.identity, fixture.view, missing]
        for value in protected {
            XCTAssertFalse(value is any Encodable)
            XCTAssertFalse(value is any Decodable)
        }
    }

    func testCancelledViewValidationReturnsTypedFailure() async throws {
        let fixture = try RecoveryFixture()
        let view = fixture.view
        let now = fixture.now
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try view.validate(at: now)
        }
        do {
            try await task.value
            XCTFail("Cancelled work must not start recovery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
    }

    func testExternalConformersAreSendableAndCanFailClosed() async throws {
        let fixture = try RecoveryFixture()
        let fake = UnavailableRecoveryPorts()
        let owner: any ResourceOwnerRecoveryPort = fake
        let journal: any RecoveryJournalDiscoveryPort = fake
        let outbox: any RecoveryOutboxDiscoveryPort = fake
        let persistence: any PersistenceResourceRecoveryPort = fake
        let coordinator: any ResourceRecoveryCoordinatorPort = fake
        func requireSendable<T: Sendable>(_ value: T) {}
        requireSendable(owner)
        requireSendable(journal)
        requireSendable(outbox)
        requireSendable(persistence)
        requireSendable(coordinator)
        requireSendable(try fixture.proposal())
        XCTAssertEqual(owner.owner, .artifacts)
        let request = ResourceRecoveryRequest(installationID: fixture.installationScope.installationID, deadline: fixture.deadline)
        let report = try await coordinator.recover(request)
        XCTAssertTrue(report.isPendingRecovery)
        do {
            _ = try await persistence.beginRecovery(request)
            XCTFail("Unavailable fixtures must not open a production view.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
    }
}

private struct RecoveryFixture {
    private static func id(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }

    let now = MonotonicInstant(uptimeNanoseconds: 10)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 100))
    let installationScope: Scope
    let scope: Scope
    let schemaID: StoreSchemaID
    let partition: RecoveryPartition
    let digest: SHA256Digest
    let creator: OperationIdentity
    let generations = ContextGenerations(account: AccountGeneration(rawValue: 3))
    let resource: RecoveryResource
    let identity: ResourceCleanupIdentity
    let view: ResourceRecoveryView

    init() throws {
        let installation = InstallationID(Self.id(1))
        schemaID = StoreSchemaID(rawValue: Self.id(2))
        creator = OperationIdentity(operationID: OperationID(Self.id(3)), attemptID: AttemptID(Self.id(4)))
        installationScope = try Scope(installationID: installation)
        scope = try Scope(installationID: installation, accountID: AccountID(Self.id(6)))
        partition = try RecoveryPartition(family: .artifactFiles, scope: scope, storage: .files(rootID: Self.id(8)))
        digest = try SHA256Digest(bytes: Data(repeating: 0x55, count: 32))
        resource = try RecoveryResource(
            partition: partition,
            reference: .file(ProtectedFileReference(id: Self.id(9), rootID: Self.id(8), owner: .artifacts,
                                                    operation: creator, scope: scope, generations: generations,
                                                    digest: digest, byteCount: 4, revision: 1))
        )
        identity = try ResourceCleanupIdentity(
            resource: resource, operation: OperationIdentity(operationID: OperationID(Self.id(10)), attemptID: AttemptID(Self.id(11)),
                                                            requestID: RequestID(Self.id(12)))
        )
        view = try ResourceRecoveryView(
            id: Self.id(13),
            revision: StoreRevision(schemaID: schemaID, schemaVersion: 1, scope: installationScope, generations: .init(), value: 10),
            deadline: deadline
        )
    }

    func id(_ byte: UInt8) -> UUID { Self.id(byte) }

    func fileResource(revision: UInt64) throws -> RecoveryResource {
        try RecoveryResource(partition: partition, reference: .file(ProtectedFileReference(
            id: id(9), rootID: id(8), owner: .artifacts, operation: creator, scope: scope, generations: generations,
            digest: digest, byteCount: 4, revision: revision
        )))
    }

    func revision(_ value: UInt64, scope: Scope? = nil) throws -> StoreRevision {
        try StoreRevision(schemaID: schemaID, schemaVersion: 1, scope: scope ?? installationScope, generations: .init(), value: value)
    }

    func proposal(
        attestations: Set<RecoveryInventoryAttestation>? = nil,
        generation: RecoveryStorageEntry.Generation = .current,
        lease: RecoveryStorageEntry.Lease = .unleased
    ) throws -> ResourceCleanupProposal {
        let targets: [RecoveryInventoryTarget] = [.partitions, .owner(partition), .journal(partition), .outbox(partition), .storage(partition)]
        let proofs = try attestations ?? Set(targets.enumerated().map { index, target in
            let includesCandidate = target == .partitions || target == .storage(partition)
            return RecoveryInventoryAttestation(id: id(UInt8(50 + index)), query: try RecoveryInventoryQuery(view: view, target: target),
                                                inventoryRevision: 8, scannedCount: includesCandidate ? 1 : 0)
        })
        return try ResourceCleanupProposal(identity: identity, view: view,
                                          candidate: RecoveryStorageEntry(resource: resource, state: .staged, generation: generation, lease: lease),
                                          attestations: proofs)
    }

    func receipt(_ state: ResourceCleanupState, journal: UInt64, store: UInt64) throws -> ResourceCleanupReceipt {
        try ResourceCleanupReceipt(identity: identity, journalRevision: journal, storeRevision: revision(store), state: state)
    }

    func authorization(proposal: ResourceCleanupProposal, receipt: ResourceCleanupReceipt, proofSize: Int = 32) throws -> ResourceCleanupAuthorization {
        try ResourceCleanupAuthorization(proof: Data(repeating: 0x5a, count: proofSize), proposal: proposal,
                                        receipt: receipt, ownerApprovalDigest: String(repeating: "a", count: 64),
                                        deadline: deadline, issuedAt: now)
    }

    func failure(_ certainty: EffectCertainty) -> Failure {
        Failure(classification: FailureClassification(domain: .persistence,
            code: certainty == .unknown ? .unknownOutcome : .unavailable, phase: .cleaning,
            retry: .never, effectCertainty: certainty, recoveryAction: .none),
                operationID: identity.operation.operationID, attemptID: identity.operation.attemptID, scope: scope)
    }
}

private struct UnavailableRecoveryPorts: ResourceOwnerRecoveryPort, RecoveryJournalDiscoveryPort,
    RecoveryOutboxDiscoveryPort, PersistenceResourceRecoveryPort, ResourceRecoveryCoordinatorPort
{
    let owner: ProtectedValueOwner = .artifacts

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> { throw unavailable }
    func approveCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline)
        async throws -> ResourceCleanupOwnerApprovalResult { throw unavailable }
    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt { throw unavailable }
    func journalInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryJournalEntry> { throw unavailable }
    func outboxInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxHold> { throw unavailable }
    func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView { throw unavailable }
    func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> { throw unavailable }
    func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> { throw unavailable }
    func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt { throw unavailable }
    func authorizeCleanup(_ proposal: ResourceCleanupProposal, proposed: ResourceCleanupReceipt, deadline: MonotonicDeadline)
        async throws -> ResourceCleanupAuthorization { throw unavailable }
    func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt { throw unavailable }
    func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt? { throw unavailable }
    func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt { throw unavailable }
    func endRecovery(_ view: ResourceRecoveryView) async {}
    func recover(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryReport {
        try ResourceRecoveryReport(installationID: request.installationID, coverage: .incomplete(.unavailable),
                                   findings: [], omittedFindingCount: 0)
    }

    private var unavailable: Failure {
        Failure(classification: FailureClassification(
            domain: .persistence, code: .unavailable, phase: .acquiring, retry: .safeRead,
            effectCertainty: .unavailable, recoveryAction: .retrySafeRead
        ))
    }
}
