import Foundation
import XCTest
import ByStoreDomain
@testable import ByStoreWorkflows

final class BSTPST0017Tests: XCTestCase {
    func testCompleteRevisionMatchedSlicesProduceLiveFindingWithoutEffects() async throws {
        let fixture = try RecoveryFixture()
        let ownerReference = try fixture.ownerReference()
        let storageEntry = try fixture.storageEntry()
        let system = try fixture.system(
            ownerPages: [[ownerReference]],
            storagePages: [[storageEntry]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertFalse(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.resource(ownerReference.resource.key, .live)))
        await assertCount(1, "begin", in: system.probe)
        await assertCount(1, "end", in: system.probe)
        await assertCount(1, "owner.inventory", in: system.probe)
        await assertCount(1, "journal.inventory", in: system.probe)
        await assertCount(1, "outbox.entries", in: system.probe)
        await assertCount(1, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testOwnerScopedRevisionIsAcceptedWithinInstallationSchemaAndViewBound() async throws {
        let fixture = try RecoveryFixture()
        let scopedRevision = try StoreRevision(
            schemaID: fixture.schemaID,
            schemaVersion: 1,
            scope: fixture.scope,
            generations: fixture.generations,
            value: fixture.revision.value - 1
        )
        let reference = try fixture.ownerReference(committedRevision: scopedRevision)
        let system = try fixture.system(ownerPages: [[reference]], storagePages: [[try fixture.storageEntry()]])

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertTrue(report.findings.contains(.resource(reference.resource.key, .live)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testOwnerRevisionFromAnotherSameInstallationScopeIsRejected() throws {
        let fixture = try RecoveryFixture()
        let unrelatedScope = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(Self.id(42))
        )
        let revision = try StoreRevision(
            schemaID: fixture.schemaID,
            schemaVersion: 1,
            scope: unrelatedScope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            value: 1
        )

        XCTAssertThrowsError(try fixture.ownerReference(committedRevision: revision)) { error in
            XCTAssertEqual((error as? Failure)?.code, .invalidInput)
        }
    }

    func testNarrowerHolderRevisionCanProtectAnInstallationPartition() throws {
        let fixture = try RecoveryFixture()
        let installationPartition = try RecoveryPartition(
            family: .artifactFiles,
            scope: fixture.installationScope,
            storage: .files(rootID: Self.id(43))
        )
        let operation = OperationIdentity(operationID: OperationID(Self.id(44)), attemptID: AttemptID(Self.id(45)))
        let file = try ProtectedFileReference(
            id: Self.id(46), rootID: Self.id(43), owner: .artifacts, operation: operation,
            scope: fixture.installationScope, generations: ContextGenerations(),
            digest: try SHA256Digest(bytes: Data(repeating: 0x46, count: 32)), byteCount: 1, revision: 1
        )
        let resource = try RecoveryResource(partition: installationPartition, reference: .file(file))
        let holderScope = try Scope(installationID: fixture.installationID, accountID: fixture.accountID)
        let holderRevision = try StoreRevision(
            schemaID: fixture.schemaID,
            schemaVersion: 1,
            scope: holderScope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            value: fixture.revision.value + 10
        )

        let reference = try RecoveryOwnerReference(
            resource: resource,
            holder: .artifacts,
            source: .staged(operation),
            committedRevision: holderRevision
        )

        XCTAssertEqual(reference.committedRevision, holderRevision)
        XCTAssertEqual(reference.resource.key.partition, installationPartition)
    }

    func testOwnerScopedRevisionBeyondRecoveryViewIsAccepted() async throws {
        let fixture = try RecoveryFixture()
        let ownerRevision = try StoreRevision(
            schemaID: fixture.schemaID,
            schemaVersion: 1,
            scope: fixture.scope,
            generations: fixture.generations,
            value: fixture.revision.value + 1
        )
        let reference = try fixture.ownerReference(committedRevision: ownerRevision)
        let system = try fixture.system(ownerPages: [[reference]], storagePages: [[try fixture.storageEntry()]])

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertTrue(report.findings.contains(.resource(reference.resource.key, .live)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testRecoveryReportOrderingDoesNotDependOnProducerEntryOrder() async throws {
        let fixture = try RecoveryFixture()
        let a = try fixture.ownerReference(resourceID: Self.id(61))
        let b = try fixture.ownerReference(resourceID: Self.id(62))
        let c = try fixture.ownerReference(resourceID: Self.id(63))
        let storage = try [a, b, c].map { try fixture.storageEntry(for: $0.resource) }
        let original = try fixture.system(ownerPages: [[a, b, c]], storagePages: [storage])
        let reversed = try fixture.system(ownerPages: [[c, b, a]], storagePages: [Array(storage.reversed())])
        let shuffled = try fixture.system(ownerPages: [[b, c, a]], storagePages: [[storage[1], storage[2], storage[0]]])

        let originalReport = try await original.coordinator.recover(fixture.request)
        let reversedReport = try await reversed.coordinator.recover(fixture.request)
        let shuffledReport = try await shuffled.coordinator.recover(fixture.request)

        XCTAssertEqual(originalReport, reversedReport)
        XCTAssertEqual(originalReport, shuffledReport)
        await assertNoRecoveryMutations(original.probe)
        await assertNoRecoveryMutations(reversed.probe)
        await assertNoRecoveryMutations(shuffled.probe)
    }

    func testOverlappingRecoveryThroughOneCoordinatorCannotReplaceActiveView() async throws {
        let fixture = try RecoveryFixture()
        let gate = RecoveryGate()
        let system = try fixture.system(ownerPages: [[]], ownerGate: gate, storagePages: [[]])
        let first = Task { try await system.coordinator.recover(fixture.request) }
        await gate.waitUntilEntered()

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("A second recovery must not replace the first active recovery view.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }

        await assertCount(1, "begin", in: system.probe)
        await gate.release()
        let report = try await first.value
        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testOwnerPendingRecoveryReferenceRemainsPendingAndIsNotReplayed() async throws {
        let fixture = try RecoveryFixture()
        let pending = try fixture.ownerReference(source: .pendingRecovery(fixture.operation))
        let system = try fixture.system(
            ownerPages: [[pending]], storagePages: [[try fixture.storageEntry()]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.resource(pending.resource.key, .pendingRecovery)))
        await assertCount(0, "owner.restorePending", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testOwnerInventoryUsesBoundedPagesAndStableCursorRevision() async throws {
        let fixture = try RecoveryFixture()
        let first = try fixture.ownerReference(resourceID: Self.id(21))
        let second = try fixture.ownerReference(resourceID: Self.id(22))
        let system = try fixture.system(
            ownerPages: [[first], [second]],
            ownerInventoryRevision: 17,
            storagePages: [[try fixture.storageEntry(for: first.resource)], [try fixture.storageEntry(for: second.resource)]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertTrue(report.findings.contains(.resource(first.resource.key, .live)))
        XCTAssertTrue(report.findings.contains(.resource(second.resource.key, .live)))
        await assertCount(2, "owner.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testStorageInventoryUsesItsOwnStableRevisionAcrossPages() async throws {
        let fixture = try RecoveryFixture()
        let first = try fixture.ownerReference(resourceID: Self.id(23))
        let second = try fixture.ownerReference(resourceID: Self.id(24))
        let system = try fixture.system(
            ownerPages: [[first, second]],
            storagePages: [[try fixture.storageEntry(for: first.resource)], [try fixture.storageEntry(for: second.resource)]],
            storageInventoryRevision: 57
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertTrue(report.findings.contains(.resource(first.resource.key, .live)))
        XCTAssertTrue(report.findings.contains(.resource(second.resource.key, .live)))
        await assertCount(2, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testStorageContinuationRevisionChangeCannotBeCompletedByLaterAttestation() async throws {
        let fixture = try RecoveryFixture()
        let references = try [Self.id(25), Self.id(26), Self.id(27)].map { try fixture.ownerReference(resourceID: $0) }
        let system = try fixture.system(
            ownerPages: [references],
            storagePages: try references.map { [try fixture.storageEntry(for: $0.resource)] },
            storageInventoryRevision: fixture.revision.value,
            storageCursorRevisions: [fixture.revision.value, fixture.revision.value + 1],
            storageTerminalRevision: fixture.revision.value
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .incomplete(.stale))
        XCTAssertTrue(report.isPendingRecovery)
        await assertCount(2, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testPartialStorageInventoryCannotProduceLiveOrUnreferencedDisposition() async throws {
        let fixture = try RecoveryFixture()
        let resource = try fixture.ownerReference().resource
        let candidateReference = try fixture.ownerReference()
        let partialSystems = try [
            fixture.system(
                partitions: [fixture.partition], ownerPages: [[]], storagePages: [[try fixture.storageEntry(for: resource)]],
                partitionIssue: .stale
            ),
            fixture.system(
                ownerPages: [[candidateReference]], ownerIssue: .stale,
                storagePages: [[try fixture.storageEntry(for: resource)]]
            ),
            fixture.system(
                ownerPages: [[]], journalIssue: .stale,
                storagePages: [[try fixture.storageEntry(for: resource)]]
            ),
            fixture.system(
                ownerPages: [[]], outboxIssue: .stale,
                storagePages: [[try fixture.storageEntry(for: resource)]]
            ),
            fixture.system(
                ownerPages: [[]], storagePages: [[try fixture.storageEntry(for: resource)]], storageIssue: .stale
            )
        ]

        for system in partialSystems {
            let report = try await system.coordinator.recover(fixture.request)

            XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.stale))
            XCTAssertTrue(report.isPendingRecovery)
            XCTAssertTrue(report.findings.contains(.resource(resource.key, .unknownOwnership)))
            XCTAssertFalse(report.findings.contains(.resource(resource.key, .live)))
            XCTAssertFalse(report.findings.contains(.resource(resource.key, .unreferencedCandidate)))
            await assertNoRecoveryMutations(system.probe)
        }
    }

    func testPartitionJournalAndOutboxContinuationsStayInTheViewRevisionLane() async throws {
        let fixture = try RecoveryFixture()
        let laterRevision = fixture.revision.value + 1

        let secondAccount = try Scope(installationID: fixture.installationID, accountID: AccountID(Self.id(28)))
        let thirdAccount = try Scope(installationID: fixture.installationID, accountID: AccountID(Self.id(29)))
        let secondPartition = try RecoveryPartition(family: .accountCredentials, scope: secondAccount, storage: .vault)
        let thirdPartition = try RecoveryPartition(family: .accountCredentials, scope: thirdAccount, storage: .vault)
        let partitionSystem = try fixture.system(
            partitions: [fixture.partition, secondPartition, thirdPartition],
            ownerPages: [[]],
            storagePages: [[]],
            partitionPageSize: 1,
            partitionCursorRevisions: [fixture.revision.value, laterRevision]
        )
        let partitionReport = try await partitionSystem.coordinator.recover(fixture.request)
        XCTAssertEqual(partitionReport.coverage, .incomplete(.stale))
        await assertCount(2, "partitions", in: partitionSystem.probe)

        let firstResource = try fixture.ownerReference(resourceID: Self.id(30)).resource
        let secondResource = try fixture.ownerReference(resourceID: Self.id(31)).resource
        let thirdResource = try fixture.ownerReference(resourceID: Self.id(32)).resource
        let journalSystem = try fixture.system(
            ownerPages: [[try fixture.ownerReference(resourceID: Self.id(30))]],
            journalEntries: [
                [.operationHold(try fixture.journalHold(resource: firstResource))],
                [.operationHold(try fixture.journalHold(resource: secondResource))],
                [.operationHold(try fixture.journalHold(resource: thirdResource))]
            ],
            journalCursorRevisions: [fixture.revision.value, laterRevision],
            storagePages: [[]]
        )
        let journalReport = try await journalSystem.coordinator.recover(fixture.request)
        XCTAssertEqual(journalReport.coverage, ResourceRecoveryReport.Coverage.incomplete(.stale))
        XCTAssertTrue(journalReport.isPendingRecovery)
        await assertCount(2, "journal.inventory", in: journalSystem.probe)

        let outboxSystem = try fixture.system(
            ownerPages: [[try fixture.ownerReference(resourceID: Self.id(33))]],
            outboxEntries: try [Self.id(33), Self.id(34), Self.id(35)].map { id in
                [.hold(try fixture.outboxHold(resource: fixture.ownerReference(resourceID: id).resource))]
            },
            outboxCursorRevisions: [fixture.revision.value, laterRevision],
            storagePages: [[]]
        )
        let outboxReport = try await outboxSystem.coordinator.recover(fixture.request)
        XCTAssertEqual(outboxReport.coverage, ResourceRecoveryReport.Coverage.incomplete(.stale))
        XCTAssertTrue(outboxReport.isPendingRecovery)
        await assertCount(2, "outbox.entries", in: outboxSystem.probe)

        await assertNoRecoveryMutations(partitionSystem.probe)
        await assertNoRecoveryMutations(journalSystem.probe)
        await assertNoRecoveryMutations(outboxSystem.probe)
    }

    func testViewBoundCursorAcceptsTerminalAttestationOnViewRevision() throws {
        let fixture = try RecoveryFixture()
        let query = try RecoveryInventoryQuery(view: fixture.view, target: .partitions)
        let firstRequest = try RecoveryInventoryRequest(query: query)
        let cursor = try RecoveryInventoryCursor(id: Self.id(36), query: query, scannedCount: 1)
        _ = try RecoveryInventoryPage(request: firstRequest, entries: [fixture.partition], end: .next(cursor))

        let continuation = try RecoveryInventoryRequest(query: query, after: cursor)
        let attestation = RecoveryInventoryAttestation(
            id: Self.id(37), query: query, inventoryRevision: fixture.revision.value, scannedCount: 1
        )
        let terminal: RecoveryInventoryPage<RecoveryPartition> = try RecoveryInventoryPage(
            request: continuation, entries: [RecoveryPartition](), end: .complete(attestation)
        )

        guard case .complete(let accepted) = terminal.end else {
            return XCTFail("A view-bound cursor accepts the terminal attestation for the pinned recovery view.")
        }
        XCTAssertEqual(accepted, attestation)
    }

    func testMissingOwnerAndUnavailableStorageRemainTypedPartialAndProtectKnownResources() async throws {
        let fixture = try RecoveryFixture()
        let ownerReference = try fixture.ownerReference()
        let ownerUnavailable = try fixture.system(ownerPages: nil, storagePages: [[try fixture.storageEntry()]])
        let ownerReport = try await ownerUnavailable.coordinator.recover(fixture.request)
        XCTAssertEqual(ownerReport.coverage, ResourceRecoveryReport.Coverage.incomplete(.unknownOwner))
        XCTAssertTrue(ownerReport.isPendingRecovery)
        XCTAssertFalse(ownerReport.findings.contains(.resource(ownerReference.resource.key, .live)))
        XCTAssertFalse(ownerReport.findings.contains(.resource(ownerReference.resource.key, .missing)))

        let storageUnavailable = try fixture.system(
            ownerPages: [[ownerReference]],
            storagePages: [[]],
            storageIssue: .unavailable
        )
        let storageReport = try await storageUnavailable.coordinator.recover(fixture.request)
        XCTAssertEqual(storageReport.coverage, ResourceRecoveryReport.Coverage.incomplete(.unavailable))
        XCTAssertTrue(storageReport.isPendingRecovery)
        XCTAssertTrue(storageReport.findings.contains(.resource(ownerReference.resource.key, .unknownOwnership)))
        XCTAssertFalse(storageReport.findings.contains(.resource(ownerReference.resource.key, .missing)))
        await assertNoRecoveryMutations(ownerUnavailable.probe)
        await assertNoRecoveryMutations(storageUnavailable.probe)
    }

    func testLockedProtectedDataRemainsDistinctAndProtective() async throws {
        let fixture = try RecoveryFixture()
        let ownerReference = try fixture.ownerReference()
        let system = try fixture.system(
            ownerPages: [[ownerReference]],
            storagePages: [[try fixture.storageEntry(for: ownerReference.resource)]],
            storageIssue: .locked
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .incomplete(.locked))
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.inventory(.storage(fixture.partition), .locked)))
        XCTAssertTrue(report.findings.contains(.resource(ownerReference.resource.key, .unknownOwnership)))
        XCTAssertFalse(report.findings.contains(.resource(ownerReference.resource.key, .unreferencedCandidate)))
        XCTAssertFalse(report.findings.contains(.resource(ownerReference.resource.key, .live)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testStorageTerminalRevisionMustMatchPinnedStorageCursor() async throws {
        let fixture = try RecoveryFixture()
        let first = try fixture.ownerReference(resourceID: Self.id(35))
        let second = try fixture.ownerReference(resourceID: Self.id(36))
        let system = try fixture.system(
            ownerPages: [[]],
            storagePages: [[try fixture.storageEntry(for: first.resource)], [try fixture.storageEntry(for: second.resource)]],
            storageInventoryRevision: 57,
            storageCursorRevisions: [57],
            storageTerminalRevision: 58
        )

        let report = try await system.coordinator.recover(fixture.request)
        XCTAssertEqual(report.coverage, .incomplete(.stale))
        XCTAssertTrue(report.isPendingRecovery)
        await assertCount(2, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testInvalidOwnerRevisionContinuationCannotBecomeCompleteEvidence() async throws {
        let fixture = try RecoveryFixture()
        let first = try fixture.ownerReference(resourceID: Self.id(31))
        let second = try fixture.ownerReference(resourceID: Self.id(32))
        let system = try fixture.system(
            ownerPages: [[first], [second]],
            ownerInventoryRevision: 17,
            ownerTerminalRevision: 18,
            storagePages: [[try fixture.storageEntry(for: first.resource), try fixture.storageEntry(for: second.resource)]]
        )

        let report = try await system.coordinator.recover(fixture.request)
        XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.stale))
        XCTAssertTrue(report.isPendingRecovery)
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCrossPartitionOwnerEvidenceCannotBeAppliedToAnotherPartition() async throws {
        let fixture = try RecoveryFixture()
        let first = try fixture.ownerReference()
        let secondScope = try Scope(installationID: fixture.installationID, accountID: AccountID(Self.id(41)))
        let secondPartition = try RecoveryPartition(family: .accountCredentials, scope: secondScope, storage: .vault)
        let system = try fixture.system(
            partitions: [fixture.partition, secondPartition],
            ownerPages: [[first]],
            storagePages: [[]]
        )

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("Evidence registered to one account partition must not cross into another.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
        }
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testPendingJournalAndOutboxObligationsRemainProtectiveAndUnknownLegacyStaysPartial() async throws {
        let fixture = try RecoveryFixture()
        let reference = try fixture.ownerReference()
        let journalHold = try fixture.journalHold(resource: reference.resource)
        let outboxHold = try fixture.outboxHold(resource: reference.resource)
        let unknown = try fixture.unknownOutbox()
        let system = try fixture.system(
            ownerPages: [[reference]],
            journalEntries: [[.operationHold(journalHold)]],
            outboxEntries: [[.hold(outboxHold), .unknownLegacy(unknown)]],
            storagePages: [[try fixture.storageEntry()]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.unknownOwner))
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.resource(reference.resource.key, .pendingRecovery)))
        XCTAssertTrue(report.findings.contains(.inventory(.outbox(fixture.partition), .unknownOwner)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testUnknownLegacyJournalReferenceProtectsOtherwiseUnreferencedResource() async throws {
        let fixture = try RecoveryFixture()
        let unknown = try fixture.unknownJournal()
        let resource = try fixture.storageEntry().resource
        let system = try fixture.system(
            ownerPages: [[]],
            journalEntries: [[.unknownLegacy(unknown)]],
            storagePages: [[try fixture.storageEntry(for: resource)]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .incomplete(.unknownOwner))
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.inventory(.journal(fixture.partition), .unknownOwner)))
        XCTAssertTrue(report.findings.contains(.resource(resource.key, .unknownOwnership)))
        XCTAssertFalse(report.findings.contains(.resource(resource.key, .unreferencedCandidate)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testUnknownLegacyOutboxReferenceProtectsOtherwiseUnreferencedResource() async throws {
        let fixture = try RecoveryFixture()
        let unknown = try fixture.unknownOutbox()
        let resource = try fixture.storageEntry().resource
        let system = try fixture.system(
            ownerPages: [[]],
            outboxEntries: [[.unknownLegacy(unknown)]],
            storagePages: [[try fixture.storageEntry(for: resource)]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .incomplete(.unknownOwner))
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.inventory(.outbox(fixture.partition), .unknownOwner)))
        XCTAssertTrue(report.findings.contains(.resource(resource.key, .unknownOwnership)))
        XCTAssertFalse(report.findings.contains(.resource(resource.key, .unreferencedCandidate)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testUnknownLegacyReferenceDoesNotInvalidateIndependentlyCompletePartition() async throws {
        let fixture = try RecoveryFixture()
        let otherAccountID = AccountID(Self.id(84))
        let otherScope = try Scope(installationID: fixture.installationID, accountID: otherAccountID)
        let otherPartition = try RecoveryPartition(family: .accountCredentials, scope: otherScope, storage: .vault)
        let otherGenerations = ContextGenerations(account: AccountGeneration(rawValue: 2))
        let otherSecret = SecretRef(
            id: Self.id(85), owner: .accounts, purpose: .accountCredential,
            scope: otherScope, generations: otherGenerations, protectionClass: .accountCredential
        )
        let otherResource = try RecoveryResource(
            partition: otherPartition,
            reference: .vault(otherSecret, namespaceDigest: SHA256Digest(bytes: Data(repeating: 0x52, count: 32)))
        )
        let unknown = try fixture.unknownJournal()
        let system = try fixture.system(
            partitions: [fixture.partition, otherPartition],
            ownerPages: [[]],
            journalEntriesByPartition: [fixture.partition: [[.unknownLegacy(unknown)]]],
            outboxEntriesByPartition: [fixture.partition: [[]], otherPartition: [[]]],
            storagePages: [[]],
            storagePagesByPartition: [
                fixture.partition: [[try fixture.storageEntry()]],
                otherPartition: [[try fixture.storageEntry(for: otherResource)]]
            ]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .incomplete(.unknownOwner))
        XCTAssertTrue(report.findings.contains(.resource(fixture.resource.key, .unknownOwnership)))
        XCTAssertFalse(report.findings.contains(.resource(fixture.resource.key, .unreferencedCandidate)))
        XCTAssertTrue(report.findings.contains(.resource(otherResource.key, .unreferencedCandidate)))
        XCTAssertFalse(report.findings.contains(.inventory(.journal(otherPartition), .unknownOwner)))
        await assertNoRecoveryMutations(system.probe)
    }

    func testUnknownCleanupOutcomeIsPreservedForIndependentReconciliation() async throws {
        let fixture = try RecoveryFixture()
        let receipt = try fixture.unknownCleanupReceipt()
        let system = try fixture.system(
            ownerPages: [[]],
            journalEntries: [[.incompleteCleanup(receipt)]],
            storagePages: [[try fixture.storageEntry()]]
        )

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, .allRegisteredPartitions)
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.cleanup(receipt)))
        XCTAssertTrue(report.findings.contains(.resource(receipt.identity.resource.key, .pendingRecovery)))
        await assertCount(0, "persistence.readCleanup", in: system.probe)
        await assertCount(0, "persistence.reconcileCleanup", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testActiveLeaseAndUnreferencedCandidateRemainNonAdmissible() async throws {
        let fixture = try RecoveryFixture()
        let active = try fixture.storageEntry(lease: .activeOrDraining)
        let leasedSystem = try fixture.system(ownerPages: [[]], storagePages: [[active]])
        let leasedReport = try await leasedSystem.coordinator.recover(fixture.request)
        XCTAssertTrue(leasedReport.isPendingRecovery)
        XCTAssertTrue(leasedReport.findings.contains(.resource(fixture.resource.key, .pendingRecovery)))

        let candidateSystem = try fixture.system(ownerPages: [[]], storagePages: [[try fixture.storageEntry()]])
        let candidateReport = try await candidateSystem.coordinator.recover(fixture.request)
        XCTAssertTrue(candidateReport.isPendingRecovery)
        XCTAssertTrue(candidateReport.findings.contains(.resource(fixture.resource.key, .unreferencedCandidate)))
        XCTAssertFalse(candidateReport.findings.contains(.resource(fixture.resource.key, .confirmedOrphan)))
        await assertNoRecoveryMutations(leasedSystem.probe)
        await assertNoRecoveryMutations(candidateSystem.probe)
    }

    func testUnregisteredOwnerCannotTurnUnavailableInventoryIntoAnEmptyPartition() async throws {
        let fixture = try RecoveryFixture()
        let system = try fixture.system(owners: [], ownerPages: nil, storagePages: [[]])

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.unknownOwner))
        XCTAssertTrue(report.isPendingRecovery)
        XCTAssertTrue(report.findings.contains(.inventory(.owner(fixture.partition), .unknownOwner)))
        await assertCount(0, "owner.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testUnavailableRecoveryViewProducesPartialWithoutTreatingItAsEmpty() async throws {
        let fixture = try RecoveryFixture()
        let unavailable = Failure(classification: FailureClassification(
            domain: .persistence, code: .unavailable, phase: .acquiring, retry: .safeRead,
            effectCertainty: .unavailable, recoveryAction: .retrySafeRead
        ))
        let system = try fixture.system(storagePages: [[]], beginFailure: unavailable)

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.unavailable))
        XCTAssertTrue(report.isPendingRecovery)
        await assertCount(1, "begin", in: system.probe)
        await assertCount(0, "partitions", in: system.probe)
        await assertCount(0, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCancellationErrorFromViewAcquisitionIsNormalizedToTypedCancellation() async throws {
        let fixture = try RecoveryFixture()
        let system = try fixture.system(storagePages: [[]], beginFailure: CancellationError())

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("A cancellation result from view acquisition must remain cancellation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await assertCount(1, "begin", in: system.probe)
        await assertCount(0, "partitions", in: system.probe)
        await assertCount(0, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testOwnerReferenceFromDifferentSchemaLaneIsRejected() async throws {
        let fixture = try RecoveryFixture()
        let otherSchema = StoreSchemaID(rawValue: Self.id(91))
        let foreignRevision = try StoreRevision(
            schemaID: otherSchema, schemaVersion: 1, scope: fixture.scope,
            generations: fixture.generations, value: fixture.revision.value
        )
        let reference = try fixture.ownerReference(committedRevision: foreignRevision)
        let system = try fixture.system(ownerPages: [[reference]], storagePages: [[]])

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("Owner evidence from another schema lane must not be accepted.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testExpiredDeadlineStopsBeforeOpeningRecoveryView() async throws {
        let fixture = try RecoveryFixture(now: 200, deadline: 100)
        let system = try fixture.system(storagePages: [[]])

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("Expired recovery must not open a view.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        await assertCount(0, "begin", in: system.probe)
        await assertCount(0, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCancellationBeforeRecoveryEffectsStopsBeforeOpeningView() async throws {
        let fixture = try RecoveryFixture()
        let system = try fixture.system(storagePages: [[]])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await system.coordinator.recover(fixture.request)
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled recovery must stop before opening a view.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await assertCount(0, "begin", in: system.probe)
        await assertCount(0, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCancellationDuringRecoveryGateAcquisitionStopsBeforeOpeningView() async throws {
        let fixture = try RecoveryFixture()
        let clock = CancellingRecoveryClock(instant: fixture.now)
        let system = try fixture.system(storagePages: [[]], clock: clock)
        let task = Task { try await system.coordinator.recover(fixture.request) }

        do {
            _ = try await task.value
            XCTFail("Cancellation during gate acquisition must stop before opening a view.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await assertCount(0, "begin", in: system.probe)
        await assertCount(0, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCancellationDuringOwnerReadClosesViewWithoutPublishingReportOrEffects() async throws {
        let fixture = try RecoveryFixture()
        let gate = RecoveryGate()
        let system = try fixture.system(ownerPages: [[]], ownerGate: gate, storagePages: [[]])
        let task = Task { try await system.coordinator.recover(fixture.request) }
        await gate.waitUntilEntered()
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("Cancelled discovery must not publish a recovery report.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await assertCount(1, "end", in: system.probe)
        await assertCount(0, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testDeadlineDuringOwnerReadClosesViewWithoutPublishingReportOrEffects() async throws {
        let fixture = try RecoveryFixture()
        let clock = MutableRecoveryClock(instant: fixture.now)
        let gate = RecoveryGate()
        let system = try fixture.system(ownerPages: [[]], ownerGate: gate, storagePages: [[]], clock: clock)
        let task = Task { try await system.coordinator.recover(fixture.request) }
        await gate.waitUntilEntered()
        clock.advance(to: fixture.deadline.instant)
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("An expired deadline must not publish a recovery report.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        await assertCount(1, "end", in: system.probe)
        await assertCount(0, "storage.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testCancellationAtFinalPublicationBoundaryReleasesTheGateExactlyOnce() async throws {
        let fixture = try RecoveryFixture()
        let marker = RecoveryEndMarker()
        let clock = FinalBoundaryRecoveryClock(
            instant: fixture.now,
            deadlineInstant: fixture.deadline.instant,
            endMarker: marker,
            behavior: .cancelOnSecondReadAfterClose
        )
        let system = try fixture.system(storagePages: [[]], clock: clock, endMarker: marker)

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("Cancellation during final gate release must prevent report publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)

        let retry = try await Task.detached {
            try await system.coordinator.recover(fixture.request)
        }.value
        XCTAssertEqual(retry.coverage, .allRegisteredPartitions)
        await assertCount(2, "begin", in: system.probe)
        await assertCount(2, "end", in: system.probe)
    }

    func testDeadlineAtFinalPublicationBoundaryReleasesTheGateExactlyOnce() async throws {
        let fixture = try RecoveryFixture()
        let marker = RecoveryEndMarker()
        let clock = FinalBoundaryRecoveryClock(
            instant: fixture.now,
            deadlineInstant: fixture.deadline.instant,
            endMarker: marker,
            behavior: .expireOnSecondReadAfterClose
        )
        let system = try fixture.system(storagePages: [[]], clock: clock, endMarker: marker)

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("An expired final publication deadline must prevent report publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)

        let retry = try await Task.detached {
            try await system.coordinator.recover(fixture.request)
        }.value
        XCTAssertEqual(retry.coverage, .allRegisteredPartitions)
        await assertCount(2, "begin", in: system.probe)
        await assertCount(2, "end", in: system.probe)
    }

    func testDeterministicCursorCycleIsRejectedAndWorkRemainsBounded() async throws {
        let fixture = try RecoveryFixture()
        let a = try fixture.ownerReference(resourceID: Self.id(51))
        let b = try fixture.ownerReference(resourceID: Self.id(52))
        let c = try fixture.ownerReference(resourceID: Self.id(53))
        let d = try fixture.ownerReference(resourceID: Self.id(54))
        let system = try fixture.system(
            ownerPages: [[a], [b], [c], [d]],
            ownerCursorIDs: [Self.id(70), Self.id(71), Self.id(70)],
            storagePages: [[]]
        )

        do {
            _ = try await system.coordinator.recover(fixture.request)
            XCTFail("A cursor reused within one query must be rejected.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        await assertCount(3, "owner.inventory", in: system.probe)
        await assertCount(1, "end", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testGlobalPageReadBudgetReturnsPartialReport() async throws {
        let fixture = try RecoveryFixture()
        let partitions = try (1...ResourceRecoveryCoordinator.maximumPageReads).map { index in
            let scope = try Scope(
                installationID: fixture.installationID,
                accountID: AccountID(Self.ordinalID(index))
            )
            return try RecoveryPartition(family: .accountCredentials, scope: scope, storage: .vault)
        }
        let system = try fixture.system(partitions: partitions, storagePages: [[]], partitionPageSize: 1)

        let report = try await system.coordinator.recover(fixture.request)

        XCTAssertEqual(report.coverage, ResourceRecoveryReport.Coverage.incomplete(.partial))
        XCTAssertTrue(report.isPendingRecovery)
        await assertCount(ResourceRecoveryCoordinator.maximumPageReads, "partitions", in: system.probe)
        await assertCount(0, "owner.inventory", in: system.probe)
        await assertNoRecoveryMutations(system.probe)
    }

    func testReportAndFailuresUseRedactedDiagnostics() async throws {
        let fixture = try RecoveryFixture()
        let privateOwnerPage = try fixture.system(ownerPages: nil, storagePages: [[]])
        let report = try await privateOwnerPage.coordinator.recover(fixture.request)
        XCTAssertFalse(String(describing: report).contains(fixture.privateSentinel))
        XCTAssertFalse(String(reflecting: report).contains(fixture.privateSentinel))
        XCTAssertEqual(String(reflecting: report), "ResourceRecoveryReport(<redacted>)")

        let otherAccount = AccountID(Self.id(90))
        let otherScope = try Scope(installationID: fixture.installationID, accountID: otherAccount)
        let otherPartition = try RecoveryPartition(family: .accountCredentials, scope: otherScope, storage: .vault)
        let otherSecret = SecretRef(
            id: Self.id(91), owner: .accounts, purpose: .accountCredential,
            scope: otherScope, generations: fixture.generations, protectionClass: .accountCredential
        )
        let otherResource = try RecoveryResource(
            partition: otherPartition,
            reference: .vault(otherSecret, namespaceDigest: SHA256Digest(bytes: Data(repeating: 0x31, count: 32)))
        )
        let otherOwnerReference = try RecoveryOwnerReference(
            resource: otherResource, holder: .accounts, source: .committed(.account(otherAccount)),
            committedRevision: StoreRevision(
                schemaID: fixture.schemaID, schemaVersion: 1, scope: otherScope,
                generations: fixture.generations, value: 1
            )
        )
        let bad = try fixture.system(ownerPages: [[otherOwnerReference]], storagePages: [[]])
        do {
            _ = try await bad.coordinator.recover(fixture.request)
            XCTFail("Bad attestation should fail closed.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .integrityFailure)
            XCTAssertFalse(String(describing: failure).contains(fixture.privateSentinel))
            XCTAssertFalse(String(reflecting: failure).contains(fixture.privateSentinel))
        }
    }

    private func assertNoRecoveryMutations(_ probe: RecoveryProbe, file: StaticString = #filePath, line: UInt = #line) async {
        for operation in [
            "persistence.proposeCleanup", "persistence.executeCleanup", "persistence.readCleanup",
            "persistence.reconcileCleanup", "persistence.resolveHold", "owner.authorizeCleanup",
            "owner.revokeCleanup", "owner.authorizeHoldResolution"
        ] {
            await assertCount(0, operation, in: probe, file: file, line: line)
        }
    }

    private func assertCount(
        _ expected: Int,
        _ operation: String,
        in probe: RecoveryProbe,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let actual = await probe.count(operation)
        XCTAssertEqual(actual, expected, "Unexpected call count for \(operation)", file: file, line: line)
    }

    fileprivate static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    private static func ordinalID(_ value: Int) -> UUID {
        let ordinal = UInt32(value)
        return UUID(uuid: (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            UInt8((ordinal >> 24) & 0xff), UInt8((ordinal >> 16) & 0xff),
            UInt8((ordinal >> 8) & 0xff), UInt8(ordinal & 0xff)
        ))
    }
}

private struct RecoveryFixture {
    let installationID = InstallationID(BSTPST0017Tests.id(1))
    let schemaID = StoreSchemaID(rawValue: BSTPST0017Tests.id(2))
    let accountID = AccountID(BSTPST0017Tests.id(3))
    let now: MonotonicInstant
    let deadline: MonotonicDeadline
    let installationScope: Scope
    let scope: Scope
    let partition: RecoveryPartition
    let generations: ContextGenerations
    let operation: OperationIdentity
    let resource: RecoveryResource
    let revision: StoreRevision
    let view: ResourceRecoveryView
    let request: ResourceRecoveryRequest
    let privateSentinel = "secret-sentinel-m17-31A6"

    init(now: UInt64 = 10, deadline: UInt64 = 100) throws {
        self.now = MonotonicInstant(uptimeNanoseconds: now)
        self.deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: deadline))
        installationScope = try Scope(installationID: installationID)
        scope = try Scope(installationID: installationID, accountID: accountID)
        partition = try RecoveryPartition(family: .accountCredentials, scope: scope, storage: .vault)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 1))
        operation = OperationIdentity(operationID: OperationID(BSTPST0017Tests.id(4)), attemptID: AttemptID(BSTPST0017Tests.id(5)))
        let secret = SecretRef(
            id: BSTPST0017Tests.id(6), owner: .accounts, purpose: .accountCredential,
            scope: scope, generations: generations, protectionClass: .accountCredential
        )
        resource = try RecoveryResource(partition: partition, reference: .vault(secret, namespaceDigest: SHA256Digest(bytes: Data(repeating: 0x31, count: 32))))
        revision = try StoreRevision(schemaID: schemaID, schemaVersion: 1, scope: installationScope, generations: .init(), value: 20)
        view = try ResourceRecoveryView(id: BSTPST0017Tests.id(7), revision: revision, deadline: self.deadline)
        request = ResourceRecoveryRequest(installationID: installationID, deadline: self.deadline)
    }

    func ownerReference(
        resourceID: UUID? = nil,
        committedRevision: StoreRevision? = nil,
        source: RecoveryOwnerReference.Source? = nil
    ) throws -> RecoveryOwnerReference {
        let reference: RecoveryResource
        if let resourceID {
            let secret = SecretRef(
                id: resourceID, owner: .accounts, purpose: .accountCredential,
                scope: scope, generations: generations, protectionClass: .accountCredential
            )
            reference = try RecoveryResource(partition: partition, reference: .vault(secret, namespaceDigest: SHA256Digest(bytes: Data(repeating: 0x31, count: 32))))
        } else {
            reference = resource
        }
        let record = StoreRecordKey.account(accountID)
        let defaultOwnerRevision = try StoreRevision(
            schemaID: schemaID, schemaVersion: 1, scope: scope, generations: generations, value: 1
        )
        return try RecoveryOwnerReference(
            resource: reference, holder: .accounts, source: source ?? .committed(record),
            committedRevision: committedRevision ?? defaultOwnerRevision
        )
    }

    func storageEntry(
        for resource: RecoveryResource? = nil,
        generation: RecoveryStorageEntry.Generation = .current,
        lease: RecoveryStorageEntry.Lease = .unleased
    ) throws -> RecoveryStorageEntry {
        try RecoveryStorageEntry(resource: resource ?? self.resource, state: .stored, generation: generation, lease: lease)
    }

    func journalHold(resource: RecoveryResource) throws -> RecoveryJournalHold {
        try RecoveryJournalHold(
            resource: resource, owner: .appManagement, operation: operation, scope: scope, generations: generations,
            committedRevision: EventSequence(rawValue: 1), state: .queued, reason: .pendingOperation
        )
    }

    func outboxHold(resource: RecoveryResource) throws -> RecoveryOutboxHold {
        try RecoveryOutboxHold(
            resource: resource, owner: .appManagement, operation: operation, scope: scope, generations: generations,
            eventRevision: EventSequence(rawValue: 1), consumer: .notifications, delivery: .awaitingAcknowledgement
        )
    }

    func unknownOutbox() throws -> RecoveryOutboxUnknown {
        try RecoveryOutboxUnknown(
            operation: operation, owner: .appManagement, scope: scope, generations: generations,
            eventRevision: EventSequence(rawValue: 2)
        )
    }

    func unknownJournal() throws -> RecoveryJournalUnknown {
        try RecoveryJournalUnknown(
            operation: operation, owner: .appManagement, scope: scope, generations: generations,
            committedRevision: EventSequence(rawValue: 3)
        )
    }

    func unknownCleanupReceipt() throws -> ResourceCleanupReceipt {
        let cleanupOperation = OperationIdentity(
            operationID: OperationID(BSTPST0017Tests.id(81)),
            attemptID: AttemptID(BSTPST0017Tests.id(82)),
            requestID: RequestID(BSTPST0017Tests.id(83))
        )
        let identity = try ResourceCleanupIdentity(resource: resource, operation: cleanupOperation)
        let failure = Failure(classification: FailureClassification(
            domain: .persistence, code: .unknownOutcome, phase: .cleaning, retry: .afterReconciliation,
            effectCertainty: .unknown, recoveryAction: .reconcileEffect
        ), operationID: cleanupOperation.operationID, attemptID: cleanupOperation.attemptID, scope: scope)
        let cleanupRevision = try StoreRevision(
            schemaID: schemaID, schemaVersion: 1, scope: installationScope, generations: .init(), value: 19
        )
        return try ResourceCleanupReceipt(
            identity: identity, journalRevision: 5, storeRevision: cleanupRevision,
            state: .outcomeUnknown(failure)
        )
    }

    func system(
        partitions: [RecoveryPartition]? = nil,
        owners: [any ResourceOwnerRecoveryPort]? = nil,
        ownerPages: [[RecoveryOwnerReference]]? = [[]],
        ownerIssue: RecoveryInventoryIssue? = nil,
        ownerInventoryRevision: UInt64 = 9,
        ownerTerminalRevision: UInt64? = nil,
        ownerCursorIDs: [UUID]? = nil,
        ownerCursorRevisions: [UInt64?]? = nil,
        ownerGate: RecoveryGate? = nil,
        journalEntries: [[RecoveryJournalEntry]] = [[]],
        journalEntriesByPartition: [RecoveryPartition: [[RecoveryJournalEntry]]] = [:],
        journalIssue: RecoveryInventoryIssue? = nil,
        journalCursorRevisions: [UInt64?]? = nil,
        outboxEntries: [[RecoveryOutboxEntry]] = [[]],
        outboxEntriesByPartition: [RecoveryPartition: [[RecoveryOutboxEntry]]] = [:],
        outboxIssue: RecoveryInventoryIssue? = nil,
        outboxCursorRevisions: [UInt64?]? = nil,
        storagePages: [[RecoveryStorageEntry]],
        storagePagesByPartition: [RecoveryPartition: [[RecoveryStorageEntry]]] = [:],
        storageIssue: RecoveryInventoryIssue? = nil,
        storageInventoryRevision: UInt64? = nil,
        storageCursorRevisions: [UInt64?]? = nil,
        storageTerminalRevision: UInt64? = nil,
        partitionPageSize: Int = 128,
        partitionIssue: RecoveryInventoryIssue? = nil,
        partitionCursorRevisions: [UInt64?]? = nil,
        beginFailure: (any Error)? = nil,
        clock: (any MonotonicClock)? = nil,
        endMarker: RecoveryEndMarker? = nil
    ) throws -> RecoverySystem {
        let probe = RecoveryProbe()
        let selectedPartitions = partitions ?? [partition]
        let partitionPages = partitionPageSize == 128 ? [selectedPartitions] : selectedPartitions.chunked(size: partitionPageSize)
        let partitionScript = PageScript(
            pages: partitionPages,
            continuationInventoryRevisions: partitionCursorRevisions,
            incompleteIssue: partitionIssue
        )
        let ownerScript = ownerPages.map {
            PageScript(
                pages: $0,
                ownerInventoryRevision: ownerInventoryRevision,
                terminalRevision: ownerTerminalRevision,
                cursorIDs: ownerCursorIDs,
                continuationInventoryRevisions: ownerCursorRevisions,
                incompleteIssue: ownerIssue
            )
        }
        let journalScript = PageScript(
            pages: journalEntries,
            continuationInventoryRevisions: journalCursorRevisions,
            incompleteIssue: journalIssue
        )
        let outboxScript = PageScript(
            pages: outboxEntries,
            continuationInventoryRevisions: outboxCursorRevisions,
            incompleteIssue: outboxIssue
        )
        let storageScript = PageScript(
            pages: storagePages,
            ownerInventoryRevision: storageInventoryRevision,
            terminalRevision: storageTerminalRevision,
            continuationInventoryRevisions: storageCursorRevisions,
            incompleteIssue: storageIssue
        )
        let journalScripts = journalEntriesByPartition.mapValues { PageScript(pages: $0) }
        let outboxScripts = outboxEntriesByPartition.mapValues { PageScript(pages: $0) }
        let storageScripts = storagePagesByPartition.mapValues { PageScript(pages: $0) }
        let persistence = PersistencePortStub(
            view: view, partitions: partitionScript, storage: storageScript, storageByPartition: storageScripts, probe: probe,
            beginFailure: beginFailure, endMarker: endMarker
        )
        let owner = ownerScript.map { OwnerPortStub(script: $0, probe: probe, gate: ownerGate) }
        let journal = JournalPortStub(script: journalScript, scriptsByPartition: journalScripts, probe: probe)
        let outbox = OutboxPortStub(script: outboxScript, scriptsByPartition: outboxScripts, probe: probe)
        let actualOwnerPorts = owners ?? (owner.map { [$0 as any ResourceOwnerRecoveryPort] } ?? [])
        let coordinator = try ResourceRecoveryCoordinator(
            persistence: persistence,
            owners: actualOwnerPorts,
            journal: journal,
            outbox: outbox,
            clock: clock ?? FixedRecoveryClock(instant: now)
        )
        return RecoverySystem(coordinator: coordinator, probe: probe)
    }
}

private struct RecoverySystem {
    let coordinator: ResourceRecoveryCoordinator
    let probe: RecoveryProbe
}

private struct FixedRecoveryClock: MonotonicClock {
    let instant: MonotonicInstant
    func now() -> MonotonicInstant { instant }
}

private struct CancellingRecoveryClock: MonotonicClock {
    let instant: MonotonicInstant

    func now() -> MonotonicInstant {
        withUnsafeCurrentTask { $0?.cancel() }
        return instant
    }
}

private final class MutableRecoveryClock: MonotonicClock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant: MonotonicInstant

    init(instant: MonotonicInstant) {
        self.instant = instant
    }

    func now() -> MonotonicInstant {
        lock.lock()
        defer { lock.unlock() }
        return instant
    }

    func advance(to instant: MonotonicInstant) {
        lock.lock()
        defer { lock.unlock() }
        self.instant = instant
    }
}

private final class RecoveryEndMarker: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false

    func markClosed() {
        lock.lock()
        closed = true
        lock.unlock()
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }
}

private final class FinalBoundaryRecoveryClock: MonotonicClock, @unchecked Sendable {
    enum Behavior: Sendable {
        case cancelOnSecondReadAfterClose
        case expireOnSecondReadAfterClose
    }

    private let lock = NSLock()
    private let instant: MonotonicInstant
    private let deadlineInstant: MonotonicInstant
    private let endMarker: RecoveryEndMarker
    private let behavior: Behavior
    private var readsAfterClose = 0
    private var tripped = false

    init(
        instant: MonotonicInstant,
        deadlineInstant: MonotonicInstant,
        endMarker: RecoveryEndMarker,
        behavior: Behavior
    ) {
        self.instant = instant
        self.deadlineInstant = deadlineInstant
        self.endMarker = endMarker
        self.behavior = behavior
    }

    func now() -> MonotonicInstant {
        var cancelCurrentTask = false
        var result = instant
        if endMarker.isClosed {
            lock.lock()
            readsAfterClose += 1
            if readsAfterClose == 2, !tripped {
                tripped = true
                switch behavior {
                case .cancelOnSecondReadAfterClose:
                    cancelCurrentTask = true
                case .expireOnSecondReadAfterClose:
                    result = deadlineInstant
                }
            }
            lock.unlock()
        }
        if cancelCurrentTask {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return result
    }
}

private struct PageScript<Entry: Hashable & Sendable>: Sendable {
    let pages: [[Entry]]
    var ownerInventoryRevision: UInt64?
    var terminalRevision: UInt64?
    var cursorIDs: [UUID]?
    var continuationInventoryRevisions: [UInt64?]?
    var incompleteIssue: RecoveryInventoryIssue?

    init(
        pages: [[Entry]],
        ownerInventoryRevision: UInt64? = nil,
        terminalRevision: UInt64? = nil,
        cursorIDs: [UUID]? = nil,
        continuationInventoryRevisions: [UInt64?]? = nil,
        incompleteIssue: RecoveryInventoryIssue? = nil
    ) {
        self.pages = pages.isEmpty ? [[]] : pages
        self.ownerInventoryRevision = ownerInventoryRevision
        self.terminalRevision = terminalRevision
        self.cursorIDs = cursorIDs
        self.continuationInventoryRevisions = continuationInventoryRevisions
        self.incompleteIssue = incompleteIssue
    }

    func page(for request: RecoveryInventoryRequest) throws -> RecoveryInventoryPage<Entry> {
        let scanned = Int(request.after?.scannedCount ?? 0)
        var prefixCount = 0
        for index in pages.indices {
            let entries = pages[index]
            if prefixCount == scanned {
                let total = scanned + entries.count
                if let incompleteIssue, index == pages.index(before: pages.endIndex) {
                    return try RecoveryInventoryPage(request: request, entries: entries, end: .incomplete(incompleteIssue))
                }
                if index + 1 < pages.count {
                    let id = cursorIDs.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? Self.id(index + 1)
                    let defaultRevision: UInt64?
                    switch request.query.target {
                    case .owner, .storage:
                        defaultRevision = ownerInventoryRevision ?? request.query.view.revision.value
                    case .partitions, .journal, .outbox:
                        defaultRevision = request.query.view.revision.value
                    }
                    let continuationRevision: UInt64?
                    if let revisions = continuationInventoryRevisions, revisions.indices.contains(index) {
                        continuationRevision = revisions[index]
                    } else {
                        continuationRevision = defaultRevision
                    }
                    let cursor = try RecoveryInventoryCursor(
                        id: id, query: request.query, scannedCount: UInt64(total),
                        inventoryRevision: continuationRevision
                    )
                    return try RecoveryInventoryPage(request: request, entries: entries, end: .next(cursor))
                }
                let defaultRevision: UInt64
                switch request.query.target {
                case .owner, .storage:
                    defaultRevision = ownerInventoryRevision ?? request.query.view.revision.value
                case .partitions, .journal, .outbox:
                    defaultRevision = request.query.view.revision.value
                }
                let revision = terminalRevision ?? defaultRevision
                let attestation = RecoveryInventoryAttestation(
                    id: Self.id(pages.count + 40), query: request.query,
                    inventoryRevision: revision, scannedCount: UInt64(total)
                )
                return try RecoveryInventoryPage(request: request, entries: entries, end: .complete(attestation))
            }
            prefixCount += entries.count
        }
        throw Failure(classification: FailureClassification(
            domain: .persistence, code: .staleGeneration, phase: .inspected, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none
        ))
    }

    private static func id(_ value: Int) -> UUID {
        let ordinal = UInt32(truncatingIfNeeded: max(value, 1))
        return UUID(uuid: (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            UInt8((ordinal >> 24) & 0xff), UInt8((ordinal >> 16) & 0xff),
            UInt8((ordinal >> 8) & 0xff), UInt8(ordinal & 0xff)
        ))
    }
}

private struct PersistencePortStub: PersistenceResourceRecoveryPort {
    let view: ResourceRecoveryView
    let partitions: PageScript<RecoveryPartition>
    let storage: PageScript<RecoveryStorageEntry>
    let storageByPartition: [RecoveryPartition: PageScript<RecoveryStorageEntry>]
    let probe: RecoveryProbe
    let beginFailure: (any Error)?
    let endMarker: RecoveryEndMarker?

    func beginRecovery(_ request: ResourceRecoveryRequest) async throws -> ResourceRecoveryView {
        await probe.record("begin")
        if let beginFailure { throw beginFailure }
        return view
    }

    func partitions(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryPartition> {
        await probe.record("partitions")
        return try partitions.page(for: request)
    }

    func storageInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryStorageEntry> {
        await probe.record("storage.inventory")
        let script = request.query.target.partition.flatMap { storageByPartition[$0] } ?? storage
        return try script.page(for: request)
    }

    func proposeCleanup(_ proposal: ResourceCleanupProposal) async throws -> ResourceCleanupReceipt {
        await probe.record("persistence.proposeCleanup"); throw failure
    }
    func authorizeCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupAuthorization {
        await probe.record("persistence.authorizeCleanup"); throw failure
    }
    func executeCleanup(_ authorization: ResourceCleanupAuthorization) async throws -> ResourceCleanupReceipt {
        await probe.record("persistence.executeCleanup"); throw failure
    }
    func readCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt? {
        await probe.record("persistence.readCleanup"); throw failure
    }
    func reconcileCleanup(_ identity: ResourceCleanupIdentity, in view: ResourceRecoveryView) async throws -> ResourceCleanupReceipt {
        await probe.record("persistence.reconcileCleanup"); throw failure
    }
    func resolveHold(_ approval: RecoveryHoldResolutionApproval) async throws -> RecoveryHoldResolutionReceipt {
        await probe.record("persistence.resolveHold"); throw failure
    }
    func endRecovery(_ view: ResourceRecoveryView) async {
        endMarker?.markClosed()
        await probe.record("end")
    }

    private var failure: Failure {
        Failure(classification: FailureClassification(
            domain: .authorization, code: .userRejected, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none
        ))
    }
}

private struct OwnerPortStub: ResourceOwnerRecoveryPort {
    let owner: ProtectedValueOwner = .accounts
    let script: PageScript<RecoveryOwnerReference>
    let probe: RecoveryProbe
    let gate: RecoveryGate?

    func inventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOwnerReference> {
        await probe.record("owner.inventory")
        if let gate { await gate.park() }
        return try script.page(for: request)
    }

    func approveCleanup(
        _ proposal: ResourceCleanupProposal,
        proposed: ResourceCleanupReceipt,
        deadline: MonotonicDeadline
    ) async throws -> ResourceCleanupOwnerApprovalResult {
        await probe.record("owner.authorizeCleanup"); throw failure
    }

    func revokeCleanup(_ expected: ResourceCleanupReceipt) async throws -> ResourceCleanupReceipt {
        await probe.record("owner.revokeCleanup"); throw failure
    }

    func authorizeHoldResolution(_ request: RecoveryHoldResolutionRequest) async throws -> RecoveryHoldResolutionApproval {
        await probe.record("owner.authorizeHoldResolution"); throw failure
    }

    private var failure: Failure {
        Failure(classification: FailureClassification(
            domain: .authorization, code: .userRejected, phase: .validating, retry: .never,
            effectCertainty: .unavailable, recoveryAction: .none
        ))
    }
}

private struct JournalPortStub: RecoveryJournalDiscoveryPort {
    let script: PageScript<RecoveryJournalEntry>
    let scriptsByPartition: [RecoveryPartition: PageScript<RecoveryJournalEntry>]
    let probe: RecoveryProbe

    func journalInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryJournalEntry> {
        await probe.record("journal.inventory")
        let script = request.query.target.partition.flatMap { scriptsByPartition[$0] } ?? script
        return try script.page(for: request)
    }
}

private struct OutboxPortStub: RecoveryOutboxDiscoveryPort {
    let script: PageScript<RecoveryOutboxEntry>
    let scriptsByPartition: [RecoveryPartition: PageScript<RecoveryOutboxEntry>]
    let probe: RecoveryProbe

    func outboxInventory(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxHold> {
        await probe.record("outbox.inventory")
        return try RecoveryInventoryPage(
            request: request, entries: [],
            end: .complete(RecoveryInventoryAttestation(
                id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 90)),
                query: request.query, inventoryRevision: request.query.view.revision.value,
                scannedCount: request.after?.scannedCount ?? 0
            ))
        )
    }

    func outboxEntries(_ request: RecoveryInventoryRequest) async throws -> RecoveryInventoryPage<RecoveryOutboxEntry> {
        await probe.record("outbox.entries")
        let script = request.query.target.partition.flatMap { scriptsByPartition[$0] } ?? script
        return try script.page(for: request)
    }
}

private actor RecoveryProbe {
    private var calls: [String: Int] = [:]
    func record(_ call: String) { calls[call, default: 0] += 1 }
    func count(_ call: String) -> Int { calls[call, default: 0] }
}

private actor RecoveryGate {
    private var arrived = false
    private var released = false
    private var parked: CheckedContinuation<Void, Never>?
    private var arrival: CheckedContinuation<Void, Never>?

    func park() async {
        arrived = true
        arrival?.resume()
        arrival = nil
        if released { return }
        await withCheckedContinuation { parked = $0 }
    }

    func waitUntilEntered() async {
        if arrived { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func release() {
        released = true
        parked?.resume()
        parked = nil
    }
}

private extension Array {
    func chunked(size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { start in
            Array(self[start..<Swift.min(start + size, count)])
        }
    }
}
