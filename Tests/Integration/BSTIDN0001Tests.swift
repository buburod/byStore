@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTIDN0001Tests: XCTestCase {
    func testSigningKeyRecoveryPartitionsMatchM06InstallationAccountAndTeamScopes() throws {
        func id(_ value: UInt8) -> UUID {
            UUID(uuid: (0xA1, 0xB2, 0xC3, 0xD4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
        }
        let installation = id(101)
        let account = id(102)
        let installationScope = try Scope(installationID: InstallationID(rawValue: installation))
        let accountScope = try Scope(
            installationID: InstallationID(rawValue: installation), accountID: AccountID(rawValue: account)
        )
        let teamScope = try Scope(
            installationID: InstallationID(rawValue: installation), accountID: AccountID(rawValue: account),
            teamID: AppleTeamID("TEAM103")
        )
        let cases: [(Scope, ContextGenerations)] = [
            (installationScope, ContextGenerations()),
            (accountScope, ContextGenerations(account: AccountGeneration(rawValue: 1))),
            (teamScope, ContextGenerations(account: AccountGeneration(rawValue: 1), team: TeamGeneration(rawValue: 1)))
        ]

        for (scope, generations) in cases {
            let reference = SecretRef(
                id: id(104), owner: .identities, purpose: .signingKey,
                scope: scope, generations: generations, protectionClass: .signingKey
            )
            let identity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reference))
            XCTAssertEqual(identity.family, .signingKeys)
            XCTAssertEqual(identity.scope, scope)
            XCTAssertEqual(identity.generations, generations)
        }

        XCTAssertThrowsError(try Scope(
            installationID: InstallationID(rawValue: installation), teamID: AppleTeamID("TEAM105")
        ))

        let deviceScope = try Scope(
            installationID: InstallationID(rawValue: installation), accountID: AccountID(rawValue: account),
            deviceID: DeviceID(rawValue: id(106))
        )
        let deviceScopedReference = SecretRef(
            id: id(107), owner: .identities, purpose: .signingKey, scope: deviceScope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 1)),
            protectionClass: .signingKey
        )
        XCTAssertNil(RecoveryPhysicalResourceIdentity.from(deviceScopedReference))
    }

    func testExactKeyBindingPersistsAcrossReopenAndAppearsInRecoveryInventory() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let binding = try fixture.binding(revision: 1)
        let receipt = try await repository.save(
            binding,
            batchID: fixture.id(20),
            operation: fixture.operation(21),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        XCTAssertEqual(receipt.disposition, .committed)

        let read = try await repository.read(
            identityID: binding.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(read?.report.identityID, binding.identity.identityID)
        XCTAssertEqual(read?.report.lifecycleStatus, .unknown)
        XCTAssertEqual(read?.report.keyAvailability, .unknown)
        XCTAssertEqual(read?.report.keyCorrespondence, .unknown)
        XCTAssertEqual(read?.keyBindingState, .exactReferenceRecorded)

        let installationRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let recovery = try await store.recoveryBindingSnapshot(schema: fixture.schema, expectedRevision: installationRevision)
        XCTAssertTrue(recovery.exactMappedIdentities.contains(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(binding.keyReference))))

        try await store.close()
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let reopenedValue = try await reopenedRepository.read(
            identityID: binding.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(reopenedValue?.report.identityID, binding.identity.identityID)
        XCTAssertEqual(reopenedValue?.report.keyAvailability, .unknown)
        XCTAssertEqual(reopenedValue?.keyBindingState, .exactReferenceRecorded)
        let page = try await reopenedRepository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(page.entries.map(\.identityID), [binding.identity.identityID])
        guard case .complete(let attestation) = page.end else {
            return XCTFail("A wholly bound identity partition must have exact terminal coverage.")
        }
        XCTAssertEqual(attestation.scannedCount, 1)
        let inspected = try await reopenedRepository.inspect(page.entries[0])
        XCTAssertEqual(inspected.identityID, binding.identity.identityID)
        XCTAssertEqual(inspected.keyAvailability, .unknown)
        let policy = try IdentityPolicy(
            use: .localSigning, requiresTrustedIssuer: false,
            requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil
        )
        XCTAssertThrowsError(try policy.validate(inspected, at: Date(timeIntervalSince1970: 1_800_000_200)))
        try await reopened.close()
    }

    func testM06RecoveryInventoryBindsExactRevisionAndOnlyTerminalOwnerStateApproves() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let active = try fixture.binding(revision: 1)
        _ = try await repository.save(
            active,
            batchID: fixture.id(50),
            operation: fixture.operation(51),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let revisionAfterFirst = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let second = try fixture.binding(
            revision: 1,
            keyID: fixture.id(61),
            keyReferenceID: fixture.id(62),
            identityID: IdentityID(rawValue: fixture.id(60))
        )
        _ = try await repository.save(
            second,
            batchID: fixture.id(63),
            operation: fixture.operation(64),
            expectedStoreRevision: revisionAfterFirst,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )

        let initialInstallationRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let partition = try RecoveryPartition(family: .signingKeys, scope: fixture.scope, storage: .vault)
        let view = try ResourceRecoveryView(
            id: fixture.id(52), revision: initialInstallationRevision, deadline: fixture.deadline
        )
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let request = try RecoveryInventoryRequest(query: query)
        let page = try await repository.inventory(request)
        XCTAssertEqual(page.entries.count, 2)
        let ownerFingerprints = try page.entries.map(RecoveryOwnerInventoryOrdering.fingerprint)
        XCTAssertEqual(ownerFingerprints, ownerFingerprints.sorted(),
                       "M06 pages must use the same canonical ordering that M17 verifies.")
        let activeEntry = try XCTUnwrap(page.entries.first(where: { $0.resource.key.id == active.keyReference.id }))
        let expectedNamespace = try ScopedVault.recoveryNamespaceDigest(
            for: .signingKeyFingerprint(active.identity.signingKey.publicKeyFingerprint)
        )
        XCTAssertEqual(activeEntry.resource.reference, .vault(active.keyReference, namespaceDigest: expectedNamespace))
        let activeOwnerRevision = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(activeEntry.committedRevision, activeOwnerRevision)
        guard case .complete(let attestation) = page.end else {
            return XCTFail("Exact identity key binding must produce terminal owner coverage.")
        }
        XCTAssertEqual(attestation.query, query)
        XCTAssertEqual(attestation.inventoryRevision, initialInstallationRevision.value)
        XCTAssertEqual(attestation.scannedCount, 2)

        let activeResource = activeEntry.resource
        let operation = fixture.operation(53)
        let activeRequest = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: activeResource,
            subject: .operation(operation),
            expectedStoreRevision: initialInstallationRevision,
            resolutionAttemptID: fixture.id(54)
        )
        do {
            _ = try await repository.authorizeHoldResolution(activeRequest)
            XCTFail("An active identity cannot release a protected key hold.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let persistedActive = try await repository.read(
            identityID: active.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        let beforeTombstone = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.tombstone(
            identityID: active.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations,
            expectedStoreRevision: beforeTombstone,
            expectedRecordRevision: try XCTUnwrap(persistedActive).recordRevision,
            batchID: fixture.id(55),
            operation: fixture.operation(56),
            deadline: fixture.deadline,
            observedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let terminalInstallationRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let terminalRequest = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: activeResource,
            subject: .operation(fixture.operation(56)),
            expectedStoreRevision: terminalInstallationRevision,
            resolutionAttemptID: fixture.id(57)
        )
        let approval = try await repository.authorizeHoldResolution(terminalRequest)
        XCTAssertEqual(approval.request, terminalRequest)
        XCTAssertEqual(approval.approvingOwner, .identities)

        let wrongNamespaceDigest = try SHA256Digest(bytes: Data(repeating: 0xA7, count: 32))
        let wrongNamespaceResource = try RecoveryResource(
            partition: partition,
            reference: .vault(active.keyReference, namespaceDigest: wrongNamespaceDigest)
        )
        let wrongNamespaceRequest = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: wrongNamespaceResource,
            subject: .operation(fixture.operation(56)),
            expectedStoreRevision: terminalInstallationRevision,
            resolutionAttemptID: fixture.id(58)
        )
        do {
            _ = try await repository.authorizeHoldResolution(wrongNamespaceRequest)
            XCTFail("A mismatched vault namespace cannot inherit owner approval.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let staleRequest = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: activeResource,
            subject: .operation(fixture.operation(56)),
            expectedStoreRevision: initialInstallationRevision,
            resolutionAttemptID: fixture.id(59)
        )
        do {
            _ = try await repository.authorizeHoldResolution(staleRequest)
            XCTFail("A prior inventory revision cannot authorize a changed owner state.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await store.close()
    }

    func testM06RecoveryInventoryAttestsBoundedPagesAtOneRevision() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)

        for index in 1...129 {
            let value = UInt8(index)
            let binding = try fixture.binding(
                revision: 1,
                keyID: fixture.id(value &+ 130),
                keyReferenceID: fixture.id(value &+ 100),
                identityID: IdentityID(rawValue: fixture.id(value))
            )
            let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
            let receipt = try await repository.save(
                binding,
                batchID: fixture.id(value &+ 150),
                operation: fixture.operation(value),
                expectedStoreRevision: revision,
                expectedIdentityRevision: nil,
                deadline: fixture.deadline
            )
            XCTAssertEqual(receipt.disposition, .committed)
        }

        let inventoryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let partition = try RecoveryPartition(family: .signingKeys, scope: fixture.scope, storage: .vault)
        let view = try ResourceRecoveryView(
            id: fixture.id(200), revision: inventoryRevision, deadline: fixture.deadline
        )
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let first = try await repository.inventory(RecoveryInventoryRequest(query: query))
        XCTAssertEqual(first.entries.count, RecoveryInventoryPage<RecoveryOwnerReference>.capacity)
        let cursor: RecoveryInventoryCursor
        guard case .next(let next) = first.end else {
            return XCTFail("A 129-reference inventory must continue after its bounded first page.")
        }
        cursor = next
        XCTAssertEqual(cursor.scannedCount, 128)
        XCTAssertEqual(cursor.inventoryRevision, inventoryRevision.value)

        let second = try await repository.inventory(RecoveryInventoryRequest(query: query, after: cursor))
        XCTAssertEqual(second.entries.count, 1)
        guard case .complete(let attestation) = second.end else {
            return XCTFail("Only the final revision-bound page can attest complete coverage.")
        }
        XCTAssertEqual(attestation.query, query)
        XCTAssertEqual(attestation.inventoryRevision, inventoryRevision.value)
        XCTAssertEqual(attestation.scannedCount, 129)
        let allEntries = first.entries + second.entries
        XCTAssertEqual(allEntries.count, 129)
        XCTAssertEqual(Set(allEntries.map(\.resource.key.id)).count, 129)
        let fingerprints = try allEntries.map(RecoveryOwnerInventoryOrdering.fingerprint)
        XCTAssertEqual(fingerprints, fingerprints.sorted())
        try await store.close()
    }

    func testProtectedKeyCopyLifecyclePersistsExactBindingsAcrossRestart() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            binding,
            batchID: fixture.id(210),
            operation: fixture.operation(211),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )

        let operation = fixture.operation(212)
        let recipientID = fixture.id(216)
        let consentRequestID = fixture.id(217)
        let leaseID = fixture.id(218)
        let terminalReceiptID = fixture.id(219)
        let protectedFile = try ProtectedFileReference(
            id: fixture.id(220),
            rootID: fixture.id(221),
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: try SHA256Digest(bytes: Data(repeating: 0x55, count: 32)),
            byteCount: 512,
            revision: 1
        )

        func nextInventoryRevision(after revision: StoreRevision) -> UInt64 {
            let (value, overflow) = revision.value.addingReportingOverflow(1)
            XCTAssertFalse(overflow)
            return value
        }

        func draft(
            state: IdentityLifecycleState,
            transitionID: UUID,
            inventoryRevision: UInt64,
            destination: String? = nil,
            recipient: UUID? = nil,
            consent: UUID? = nil,
            lease: UUID? = nil,
            file: ProtectedFileReference? = nil,
            terminal: UUID? = nil
        ) -> IdentityLifecycleDraft {
            IdentityLifecycleDraft(
                operation: operation,
                kind: .protectedKeyCopy,
                state: state,
                subjectID: binding.identity.identityID.rawValue,
                identityID: binding.identity.identityID,
                identityRevision: binding.identity.revision.rawValue,
                inventoryRevision: inventoryRevision,
                scope: fixture.scope,
                generations: fixture.generations,
                keyReference: binding.keyReference,
                protectedFile: file,
                purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
                format: ExportProtection.Format.pkcs12Identity.rawValue,
                destination: destination,
                recipientID: recipient,
                consentRequestID: consent,
                leaseID: lease,
                terminalReceiptID: terminal,
                transitionID: transitionID
            )
        }

        let transitions: [(IdentityLifecycleState, UUID, String?, UUID?, UUID?, UUID?, ProtectedFileReference?, UUID?)] = [
            (.admitted, fixture.id(222), nil, nil, nil, nil, nil, nil),
            (.resourceOwned, fixture.id(223), nil, nil, nil, nil, protectedFile, nil),
            (.destinationAdmitted, fixture.id(224), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, nil, nil, protectedFile, nil),
            (.consentConsumed, fixture.id(225), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, consentRequestID, nil, protectedFile, nil),
            (.leaseBound, fixture.id(226), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, consentRequestID, leaseID, protectedFile, nil),
            (.leaseClaimed, fixture.id(227), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, consentRequestID, leaseID, protectedFile, nil),
            (.handoffAuthorized, fixture.id(228), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, consentRequestID, leaseID, protectedFile, nil),
            (.terminalConfirmed, fixture.id(229), ExportProtection.Destination.documentPicker.rawValue,
             recipientID, consentRequestID, leaseID, protectedFile, terminalReceiptID)
        ]

        var currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        // A transfer retains the inventory revision admitted at its start across lifecycle writes.
        let admittedInventoryRevision = nextInventoryRevision(after: currentRevision)
        var priorRecordRevision: UInt64?
        var finalDraft: IdentityLifecycleDraft?
        var finalBatchID: UUID?
        var finalExpectedStoreRevision: StoreRevision?
        var finalExpectedRecordRevision: UInt64?
        var finalReceipt: IdentityLifecycleCommitReceipt?
        for (index, item) in transitions.enumerated() {
            let itemDraft = draft(
                state: item.0,
                transitionID: item.1,
                inventoryRevision: admittedInventoryRevision,
                destination: item.2,
                recipient: item.3,
                consent: item.4,
                lease: item.5,
                file: item.6,
                terminal: item.7
            )
            let batchID = fixture.id(UInt8(230 + index))
            finalExpectedStoreRevision = currentRevision
            finalExpectedRecordRevision = priorRecordRevision
            let receipt = try await repository.persistLifecycleTransition(
                itemDraft,
                batchID: batchID,
                expectedStoreRevision: currentRevision,
                expectedRecordRevision: priorRecordRevision,
                deadline: fixture.deadline
            )
            XCTAssertEqual(receipt.disposition, .committed)
            XCTAssertEqual(receipt.record.state, item.0)
            currentRevision = receipt.currentStoreRevision
            priorRecordRevision = receipt.recordRevision
            finalDraft = itemDraft
            finalBatchID = batchID
            finalReceipt = receipt
        }

        let committed = try XCTUnwrap(finalReceipt)
        let originalExpected = try XCTUnwrap(finalExpectedStoreRevision)
        let originalRecordRevision = try XCTUnwrap(finalExpectedRecordRevision)
        let exactDraft = try XCTUnwrap(finalDraft)
        let exactBatchID = try XCTUnwrap(finalBatchID)
        XCTAssertEqual(committed.record.kind, .protectedKeyCopy)
        XCTAssertEqual(committed.record.format, ExportProtection.Format.pkcs12Identity.rawValue)
        XCTAssertEqual(committed.record.identityRevision, binding.identity.revision.rawValue)
        XCTAssertEqual(committed.record.keyReference, binding.keyReference)
        XCTAssertEqual(committed.record.destination, ExportProtection.Destination.documentPicker.rawValue)
        XCTAssertEqual(committed.record.recipientID, recipientID)
        XCTAssertEqual(committed.record.consentRequestID, consentRequestID)
        XCTAssertEqual(committed.record.leaseID, leaseID)
        XCTAssertEqual(committed.record.protectedFile, protectedFile)
        XCTAssertEqual(committed.record.terminalReceiptID, terminalReceiptID)

        let unrelated = try fixture.binding(
            revision: 1,
            keyID: fixture.id(240),
            keyReferenceID: fixture.id(241),
            identityID: IdentityID(rawValue: fixture.id(242))
        )
        let unrelatedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            unrelated,
            batchID: fixture.id(243),
            operation: fixture.operation(244),
            expectedStoreRevision: unrelatedRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let afterUnrelatedWrite = try await store.revision(for: fixture.scope, generations: fixture.generations)

        let conflictingDraft = IdentityLifecycleDraft(
            operation: exactDraft.operation,
            kind: exactDraft.kind,
            state: exactDraft.state,
            subjectID: exactDraft.subjectID,
            identityID: exactDraft.identityID,
            identityRevision: exactDraft.identityRevision,
            inventoryRevision: exactDraft.inventoryRevision,
            scope: exactDraft.scope,
            generations: exactDraft.generations,
            keyReference: exactDraft.keyReference,
            protectedFile: exactDraft.protectedFile,
            purpose: exactDraft.purpose,
            format: exactDraft.format,
            destination: exactDraft.destination,
            recipientID: fixture.id(245),
            consentRequestID: exactDraft.consentRequestID,
            leaseID: exactDraft.leaseID,
            terminalReceiptID: exactDraft.terminalReceiptID,
            transitionID: exactDraft.transitionID
        )
        do {
            _ = try await repository.persistLifecycleTransition(
                conflictingDraft,
                batchID: exactBatchID,
                expectedStoreRevision: originalExpected,
                expectedRecordRevision: originalRecordRevision,
                deadline: fixture.deadline
            )
            XCTFail("A conflicting request cannot inherit the original lifecycle receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        do {
            _ = try await repository.persistLifecycleTransition(
                exactDraft,
                batchID: exactBatchID,
                expectedStoreRevision: afterUnrelatedWrite,
                expectedRecordRevision: originalRecordRevision,
                deadline: fixture.deadline
            )
            XCTFail("A reused transition ID with a different expected store revision is not an exact retry.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        async let retryA = repository.persistLifecycleTransition(
            exactDraft,
            batchID: exactBatchID,
            expectedStoreRevision: originalExpected,
            expectedRecordRevision: originalRecordRevision,
            deadline: fixture.deadline
        )
        async let retryB = repository.persistLifecycleTransition(
            exactDraft,
            batchID: exactBatchID,
            expectedStoreRevision: originalExpected,
            expectedRecordRevision: originalRecordRevision,
            deadline: fixture.deadline
        )
        let concurrentRetries = try await (retryA, retryB)
        XCTAssertEqual(concurrentRetries.0.disposition, .reconciled)
        XCTAssertEqual(concurrentRetries.1.disposition, .reconciled)
        XCTAssertEqual(concurrentRetries.0.record, committed.record)
        XCTAssertEqual(concurrentRetries.1.record, committed.record)
        let revisionAfterRetries = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionAfterRetries, afterUnrelatedWrite)
        try await store.close()

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let restored = try await reopenedRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        let restoredReceipt = try XCTUnwrap(restored)
        XCTAssertEqual(restoredReceipt.record, committed.record)
        XCTAssertEqual(restoredReceipt.originalCommitRevision, committed.originalCommitRevision)
        XCTAssertEqual(restoredReceipt.currentStoreRevision, afterUnrelatedWrite)
        let restartedRetry = try await reopenedRepository.persistLifecycleTransition(
            exactDraft,
            batchID: exactBatchID,
            expectedStoreRevision: originalExpected,
            expectedRecordRevision: originalRecordRevision,
            deadline: fixture.deadline
        )
        XCTAssertEqual(restartedRetry.disposition, .reconciled)
        XCTAssertEqual(restartedRetry.record, committed.record)

        let installationRevision = try await reopened.recoveryStoreRevision(schema: fixture.schema)
        let recovery = try await reopened.recoveryBindingSnapshot(
            schema: fixture.schema, expectedRevision: installationRevision
        )
        XCTAssertTrue(recovery.exactMappedIdentities.contains(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(binding.keyReference))))
        XCTAssertTrue(recovery.exactMappedIdentities.contains(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(protectedFile))))
        try await reopened.close()
    }

    func testUnknownLifecycleCommitOutcomeReconcilesOnlyExactPersistedTransition() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            binding,
            batchID: fixture.id(248),
            operation: fixture.operation(249),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let expected = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let operation = fixture.operation(252)
        let (inventoryRevision, overflow) = expected.value.addingReportingOverflow(1)
        XCTAssertFalse(overflow)
        let draft = IdentityLifecycleDraft(
            operation: operation,
            kind: .protectedKeyCopy,
            state: .admitted,
            subjectID: binding.identity.identityID.rawValue,
            identityID: binding.identity.identityID,
            identityRevision: binding.identity.revision.rawValue,
            inventoryRevision: inventoryRevision,
            scope: fixture.scope,
            generations: fixture.generations,
            keyReference: binding.keyReference,
            protectedFile: nil,
            purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: nil,
            transitionID: fixture.id(255)
        )
        let batchID = fixture.id(253)
        await store.armFaultForTesting(.unknownAfterSave)
        let result = try await repository.persistLifecycleTransition(
            draft,
            batchID: batchID,
            expectedStoreRevision: expected,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        XCTAssertEqual(result.disposition, .reconciled)
        XCTAssertEqual(result.record.operation, operation)
        let committedRevision = result.originalCommitRevision
        try await store.close()

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let current = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(current, committedRevision)
        let restored = try await reopenedRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(try XCTUnwrap(restored).record, result.record)
        let exact = try await reopenedRepository.persistLifecycleTransition(
            draft,
            batchID: batchID,
            expectedStoreRevision: expected,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        XCTAssertEqual(exact.disposition, .reconciled)
        let revisionAfterExactRetry = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionAfterExactRetry, current)
        try await reopened.close()
    }

    func testLifecycleRecordsRequireNewWriterProtocolAndUpgradePreservesIdentityBinding() async throws {
        let fixture = try IdentityStoreFixture()
        let legacySchema = try StoreSchema(id: fixture.schema.id, version: 6, minimumReadableVersion: 1)
        let legacyStore = fixture.makeStore()
        _ = try await legacyStore.open(legacySchema)
        let legacyRepository = IdentitiesRepository(store: legacyStore, schema: legacySchema)
        let binding = try fixture.binding(revision: 1)
        let initial = try await legacyStore.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await legacyRepository.save(
            binding,
            batchID: fixture.id(115),
            operation: fixture.operation(116),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let legacyRevision = try await legacyStore.revision(for: fixture.scope, generations: fixture.generations)
        let operation = fixture.operation(117)
        let lifecycle = IdentityLifecycleDraft(
            operation: operation,
            kind: .protectedKeyCopy,
            state: .admitted,
            subjectID: binding.identity.identityID.rawValue,
            identityID: binding.identity.identityID,
            identityRevision: binding.identity.revision.rawValue,
            inventoryRevision: legacyRevision.value + 1,
            scope: fixture.scope,
            generations: fixture.generations,
            keyReference: binding.keyReference,
            protectedFile: nil,
            purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: nil,
            transitionID: fixture.id(118)
        )
        do {
            _ = try await legacyRepository.persistLifecycleTransition(
                lifecycle,
                batchID: fixture.id(119),
                expectedStoreRevision: legacyRevision,
                expectedRecordRevision: nil,
                deadline: fixture.deadline
            )
            XCTFail("A V6 writer cannot create the new M06 lifecycle record type.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        do {
            _ = try await legacyRepository.lifecycle(
                operation: operation, scope: fixture.scope, generations: fixture.generations
            )
            XCTFail("The V6 repository cannot claim it understands the V7 lifecycle record type.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .unavailable)
        }
        let revisionAfterRejection = try await legacyStore.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRejection, legacyRevision)
        try await legacyStore.close()

        let currentStore = fixture.makeStore()
        let upgradedReadiness = try await currentStore.open(fixture.schema)
        guard case .ready = upgradedReadiness else {
            return XCTFail("The V6-to-V7 writer-protocol upgrade must open without losing existing identity bindings: \(upgradedReadiness)")
        }
        let currentRepository = IdentitiesRepository(store: currentStore, schema: fixture.schema)
        let restoredBinding = try await currentRepository.read(
            identityID: binding.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations
        )
        XCTAssertEqual(restoredBinding?.report.identityID, binding.identity.identityID)
        XCTAssertEqual(restoredBinding?.report.signingKey, binding.identity.signingKey)
        XCTAssertEqual(restoredBinding?.report.revision, binding.identity.revision)
        XCTAssertEqual(restoredBinding?.report.scope, binding.identity.scope)
        XCTAssertEqual(restoredBinding?.keyBindingState, .exactReferenceRecorded)
        let migratedInventoryRevision = try await currentStore.recoveryStoreRevision(schema: fixture.schema)
        let migratedSnapshot = try await currentStore.identityRecoveryInventorySnapshot(
            scope: fixture.scope,
            expectedRevision: migratedInventoryRevision,
            schema: fixture.schema
        )
        XCTAssertNil(migratedSnapshot.issue)
        XCTAssertEqual(migratedSnapshot.entries.first?.keyReference, binding.keyReference)
        let currentRevision = try await currentStore.revision(for: fixture.scope, generations: fixture.generations)
        let currentLifecycle = IdentityLifecycleDraft(
            operation: lifecycle.operation,
            kind: lifecycle.kind,
            state: lifecycle.state,
            subjectID: lifecycle.subjectID,
            identityID: lifecycle.identityID,
            identityRevision: lifecycle.identityRevision,
            inventoryRevision: currentRevision.value + 1,
            scope: lifecycle.scope,
            generations: lifecycle.generations,
            keyReference: lifecycle.keyReference,
            protectedFile: lifecycle.protectedFile,
            purpose: lifecycle.purpose,
            format: lifecycle.format,
            destination: lifecycle.destination,
            recipientID: lifecycle.recipientID,
            consentRequestID: lifecycle.consentRequestID,
            leaseID: lifecycle.leaseID,
            terminalReceiptID: lifecycle.terminalReceiptID,
            transitionID: lifecycle.transitionID
        )
        let committed = try await currentRepository.persistLifecycleTransition(
            currentLifecycle,
            batchID: fixture.id(119),
            expectedStoreRevision: currentRevision,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        XCTAssertEqual(committed.record.state, .admitted)
        try await currentStore.close()

        for version in [UInt32(6), UInt32(7)] {
            let oldWriter = fixture.makeStore()
            let oldSchema = try StoreSchema(id: fixture.schema.id, version: version, minimumReadableVersion: 1)
            let readiness = try await oldWriter.open(oldSchema)
            XCTAssertEqual(readiness, .unsupportedSchema(actualVersion: fixture.schema.version),
                           "Writers predating the staging protocol must refuse the upgraded store.")
        }
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let restoredLifecycle = try await reopenedRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(restoredLifecycle?.record, committed.record)
        try await reopened.close()
    }

    func testConcurrentInitialExactLifecycleAttemptsPersistOneTransition() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let firstRepository = IdentitiesRepository(store: store, schema: fixture.schema)
        let secondRepository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await firstRepository.save(
            binding,
            batchID: fixture.id(120),
            operation: fixture.operation(121),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let expected = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let operation = fixture.operation(122)
        let draft = IdentityLifecycleDraft(
            operation: operation,
            kind: .protectedKeyCopy,
            state: .admitted,
            subjectID: binding.identity.identityID.rawValue,
            identityID: binding.identity.identityID,
            identityRevision: binding.identity.revision.rawValue,
            inventoryRevision: expected.value + 1,
            scope: fixture.scope,
            generations: fixture.generations,
            keyReference: binding.keyReference,
            protectedFile: nil,
            purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: nil,
            transitionID: fixture.id(123)
        )
        async let first = firstRepository.persistLifecycleTransition(
            draft,
            batchID: fixture.id(124),
            expectedStoreRevision: expected,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        async let second = secondRepository.persistLifecycleTransition(
            draft,
            batchID: fixture.id(124),
            expectedStoreRevision: expected,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        let receipts = try await (first, second)
        XCTAssertEqual(receipts.0.record, receipts.1.record)
        XCTAssertEqual(receipts.0.recordRevision, 1)
        XCTAssertEqual(receipts.1.recordRevision, 1)
        let durable = try await firstRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(durable?.record, receipts.0.record)
        let revisionAfterRacingAttempts = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRacingAttempts, try expected.successor())
        try await store.close()
    }

    func testTombstoneReceiptCannotApproveHoldForDifferentOperation() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            binding,
            batchID: fixture.id(140),
            operation: fixture.operation(141),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let savedValue = try await repository.read(
            identityID: binding.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations
        )
        let saved = try XCTUnwrap(savedValue)
        let retirementOperation = fixture.operation(144)
        _ = try await repository.tombstone(
            identityID: binding.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations,
            expectedStoreRevision: ownerRevision,
            expectedRecordRevision: saved.recordRevision,
            batchID: fixture.id(142),
            operation: retirementOperation,
            deadline: fixture.deadline,
            observedAt: Date(timeIntervalSince1970: 1_800_000_400)
        )

        let partition = try RecoveryPartition(family: .signingKeys, scope: fixture.scope, storage: .vault)
        let namespace = try ScopedVault.recoveryNamespaceDigest(
            for: .signingKeyFingerprint(binding.identity.signingKey.publicKeyFingerprint)
        )
        let resource = try RecoveryResource(partition: partition, reference: .vault(binding.keyReference, namespaceDigest: namespace))
        let installationRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let request = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: resource,
            subject: .operation(fixture.operation(145)),
            expectedStoreRevision: installationRevision,
            resolutionAttemptID: fixture.id(143)
        )

        do {
            _ = try await repository.authorizeHoldResolution(request)
            XCTFail("A durable lifecycle receipt for another operation must not authorize hold release.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await store.close()
    }

    func testLegacyMetadataIsPreservedButNeverAttestedOrTreatedAsAvailable() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let legacyReport = try fixture.report(revision: 4)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let plan = try OwnerMutationPlan(
            id: fixture.id(30), owner: .identities, operation: fixture.operation(31),
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.identity(legacyReport))]
        )
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: initial)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let value = try await repository.read(
            identityID: legacyReport.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(value?.keyBindingState, .legacyReferenceUnavailable)
        XCTAssertEqual(value?.report.lifecycleStatus, .unknown)
        XCTAssertEqual(value?.report.keyAvailability, .unknown)
        XCTAssertEqual(value?.report.keyCorrespondence, .unknown)

        let page = try await repository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(page.entries.map(\.identityID), [legacyReport.identityID])
        guard case .incomplete(.unsupported) = page.end else {
            return XCTFail("Legacy metadata without an exact key binding must keep coverage incomplete.")
        }
        let inspected = try await repository.inspect(page.entries[0])
        XCTAssertEqual(inspected.keyAvailability, .unknown)
        let installationRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let view = try ResourceRecoveryView(
            id: fixture.id(32), revision: installationRevision, deadline: fixture.deadline
        )
        let partition = try RecoveryPartition(family: .signingKeys, scope: fixture.scope, storage: .vault)
        let ownerQuery = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let recoveryPage = try await repository.inventory(RecoveryInventoryRequest(query: ownerQuery))
        XCTAssertTrue(recoveryPage.entries.isEmpty)
        guard case .incomplete(.unknownOwner) = recoveryPage.end else {
            return XCTFail("Legacy identity rows must remain incomplete in owner recovery inventory.")
        }
        try await store.close()
    }

    func testUnsupportedIdentityFileTransferCoverageRemainsIncompleteAndCannotAuthorizeRelease() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            binding,
            batchID: fixture.id(97),
            operation: fixture.operation(98),
            expectedStoreRevision: ownerRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let inventoryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let rootID = fixture.id(91)
        let partition = try RecoveryPartition(
            family: .identityFiles,
            scope: fixture.scope,
            storage: .files(rootID: rootID)
        )
        let view = try ResourceRecoveryView(
            id: fixture.id(92), revision: inventoryRevision, deadline: fixture.deadline
        )
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let page = try await repository.inventory(RecoveryInventoryRequest(query: query))
        XCTAssertTrue(page.entries.isEmpty)
        guard case .incomplete(.unsupportedFamily) = page.end else {
            return XCTFail("Identity file and encrypted-transfer coverage must remain explicitly incomplete until M06 binds an owner lifecycle record.")
        }

        let operation = fixture.operation(93)
        let file = try ProtectedFileReference(
            id: fixture.id(94),
            rootID: rootID,
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: SHA256Digest(bytes: Data(repeating: 0x45, count: 32)),
            byteCount: 1,
            revision: 1
        )
        let firstLifecycleRevision = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        let admitted = IdentityLifecycleDraft(
            operation: operation,
            kind: .protectedKeyCopy,
            state: .admitted,
            subjectID: binding.identity.identityID.rawValue,
            identityID: binding.identity.identityID,
            identityRevision: binding.identity.revision.rawValue,
            inventoryRevision: firstLifecycleRevision.value + 1,
            scope: fixture.scope,
            generations: fixture.generations,
            keyReference: binding.keyReference,
            protectedFile: nil,
            purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: nil,
            transitionID: fixture.id(97)
        )
        let admittedReceipt = try await repository.persistLifecycleTransition(
            admitted,
            batchID: fixture.id(98),
            expectedStoreRevision: firstLifecycleRevision,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        let ownedRevision = admittedReceipt.currentStoreRevision
        let resourceOwned = IdentityLifecycleDraft(
            operation: operation,
            kind: .protectedKeyCopy,
            state: .resourceOwned,
            subjectID: binding.identity.identityID.rawValue,
            identityID: binding.identity.identityID,
            identityRevision: binding.identity.revision.rawValue,
            inventoryRevision: admitted.inventoryRevision,
            scope: fixture.scope,
            generations: fixture.generations,
            keyReference: binding.keyReference,
            protectedFile: file,
            purpose: IdentityLifecycleKind.protectedKeyCopy.rawValue,
            format: ExportProtection.Format.pkcs12Identity.rawValue,
            destination: nil,
            recipientID: nil,
            consentRequestID: nil,
            leaseID: nil,
            terminalReceiptID: nil,
            transitionID: fixture.id(99)
        )
        _ = try await repository.persistLifecycleTransition(
            resourceOwned,
            batchID: fixture.id(100),
            expectedStoreRevision: ownedRevision,
            expectedRecordRevision: admittedReceipt.recordRevision,
            deadline: fixture.deadline
        )
        let currentInventoryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let currentView = try ResourceRecoveryView(
            id: fixture.id(101), revision: currentInventoryRevision, deadline: fixture.deadline
        )
        let currentQuery = try RecoveryInventoryQuery(view: currentView, target: .owner(partition))
        let currentPage = try await repository.inventory(RecoveryInventoryRequest(query: currentQuery))
        XCTAssertEqual(currentPage.entries.map(\.resource.reference), [.file(file)])
        guard case .incomplete(.unsupportedFamily) = currentPage.end else {
            return XCTFail("Exact M06 file references are reportable but cannot attest complete historical file coverage.")
        }

        let resource = try RecoveryResource(partition: partition, reference: .file(file))
        let resolution = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: resource,
            subject: .operation(operation),
            expectedStoreRevision: currentInventoryRevision,
            resolutionAttemptID: fixture.id(95)
        )
        do {
            _ = try await repository.authorizeHoldResolution(resolution)
            XCTFail("A caller-supplied encrypted-transfer file reference cannot establish M06 owner authority or release its hold.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        try await store.close()
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let reopenedRevision = try await reopened.recoveryStoreRevision(schema: fixture.schema)
        let reopenedView = try ResourceRecoveryView(
            id: fixture.id(96), revision: reopenedRevision, deadline: fixture.deadline
        )
        let reopenedQuery = try RecoveryInventoryQuery(view: reopenedView, target: .owner(partition))
        let reopenedPage = try await reopenedRepository.inventory(RecoveryInventoryRequest(query: reopenedQuery))
        XCTAssertEqual(reopenedPage.entries.map(\.resource.reference), [.file(file)])
        guard case .incomplete(.unsupportedFamily) = reopenedPage.end else {
            return XCTFail("Restart must not turn unsupported identity-file coverage into a complete empty inventory.")
        }
        try await reopened.close()
    }

    func testEncryptedCandidateTransferUnknownOutcomeRestoresExactFileAndStaysProtective() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let operation = fixture.operation(131)
        let fileRoot = fixture.id(132)
        let protectedFile = try ProtectedFileReference(
            id: fixture.id(133),
            rootID: fileRoot,
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: SHA256Digest(bytes: Data(repeating: 0x6A, count: 32)),
            byteCount: 4096,
            revision: 1
        )

        func draft(
            _ state: IdentityLifecycleState,
            transitionID: UUID,
            protectedFile: ProtectedFileReference?,
            terminalReceiptID: UUID? = nil
        ) -> IdentityLifecycleDraft {
            IdentityLifecycleDraft(
                operation: operation,
                kind: .encryptedCandidateTransfer,
                state: state,
                subjectID: binding.keyReference.id,
                identityID: nil,
                identityRevision: nil,
                inventoryRevision: nil,
                scope: fixture.scope,
                generations: fixture.generations,
                keyReference: binding.keyReference,
                protectedFile: protectedFile,
                purpose: ProtectedValuePurpose.accountTransfer.rawValue,
                format: ExportProtection.Format.accountTransfer.rawValue,
                destination: nil,
                recipientID: nil,
                consentRequestID: nil,
                leaseID: nil,
                terminalReceiptID: terminalReceiptID,
                transitionID: transitionID
            )
        }

        var revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let admitted = try await repository.persistLifecycleTransition(
            draft(.admitted, transitionID: fixture.id(134), protectedFile: nil),
            batchID: fixture.id(135),
            expectedStoreRevision: revision,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        revision = admitted.currentStoreRevision
        let resourceOwned = try await repository.persistLifecycleTransition(
            draft(.resourceOwned, transitionID: fixture.id(136), protectedFile: protectedFile),
            batchID: fixture.id(137),
            expectedStoreRevision: revision,
            expectedRecordRevision: admitted.recordRevision,
            deadline: fixture.deadline
        )
        revision = resourceOwned.currentStoreRevision
        let uncertainReceiptID = fixture.id(138)
        let unknown = try await repository.persistLifecycleTransition(
            draft(
                .outcomeUnknown,
                transitionID: fixture.id(139),
                protectedFile: protectedFile,
                terminalReceiptID: uncertainReceiptID
            ),
            batchID: fixture.id(140),
            expectedStoreRevision: revision,
            expectedRecordRevision: resourceOwned.recordRevision,
            deadline: fixture.deadline
        )
        XCTAssertEqual(unknown.record.state, .outcomeUnknown)
        XCTAssertEqual(unknown.record.kind, .encryptedCandidateTransfer)
        XCTAssertEqual(unknown.record.purpose, ProtectedValuePurpose.accountTransfer.rawValue)
        XCTAssertEqual(unknown.record.format, ExportProtection.Format.accountTransfer.rawValue)
        XCTAssertEqual(unknown.record.keyReference, binding.keyReference)
        XCTAssertEqual(unknown.record.protectedFile, protectedFile)
        XCTAssertEqual(unknown.record.terminalReceiptID, uncertainReceiptID)

        let initialRecoveryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let partition = try RecoveryPartition(
            family: .identityFiles,
            scope: fixture.scope,
            storage: .files(rootID: fileRoot)
        )
        let firstView = try ResourceRecoveryView(
            id: fixture.id(141), revision: initialRecoveryRevision, deadline: fixture.deadline
        )
        let firstQuery = try RecoveryInventoryQuery(view: firstView, target: .owner(partition))
        let firstPage = try await repository.inventory(RecoveryInventoryRequest(query: firstQuery))
        XCTAssertEqual(firstPage.entries.map(\.resource.reference), [.file(protectedFile)])
        guard case .incomplete(.unsupportedFamily) = firstPage.end else {
            return XCTFail("An encrypted candidate transfer must not claim complete historical file coverage.")
        }

        try await store.close()
        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let restored = try await reopenedRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        let restoredReceipt = try XCTUnwrap(restored)
        XCTAssertEqual(restoredReceipt.record, unknown.record)
        XCTAssertEqual(restoredReceipt.record.committedStoreRevision, unknown.originalCommitRevision.value)

        let reopenedRecoveryRevision = try await reopened.recoveryStoreRevision(schema: fixture.schema)
        let reopenedView = try ResourceRecoveryView(
            id: fixture.id(142), revision: reopenedRecoveryRevision, deadline: fixture.deadline
        )
        let reopenedQuery = try RecoveryInventoryQuery(view: reopenedView, target: .owner(partition))
        let reopenedPage = try await reopenedRepository.inventory(RecoveryInventoryRequest(query: reopenedQuery))
        XCTAssertEqual(reopenedPage.entries.map(\.resource.reference), [.file(protectedFile)])
        guard case .incomplete(.unsupportedFamily) = reopenedPage.end else {
            return XCTFail("Restart cannot convert unknown candidate-transfer history into release authority.")
        }

        let resource = try RecoveryResource(partition: partition, reference: .file(protectedFile))
        let resolution = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: resource,
            subject: .operation(operation),
            expectedStoreRevision: reopenedRecoveryRevision,
            resolutionAttemptID: fixture.id(143)
        )
        do {
            _ = try await reopenedRepository.authorizeHoldResolution(resolution)
            XCTFail("An unknown encrypted candidate transfer cannot release its protected file hold.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await reopened.close()

        let refusalStore = fixture.makeStore()
        _ = try await refusalStore.open(fixture.schema)
        let refusalRepository = IdentitiesRepository(store: refusalStore, schema: fixture.schema)
        let refusalExpectedRevision = try await refusalStore.revision(
            for: fixture.scope, generations: fixture.generations
        )
        do {
            _ = try await refusalRepository.persistLifecycleTransition(
                draft(
                    .refused,
                    transitionID: fixture.id(144),
                    protectedFile: protectedFile,
                    terminalReceiptID: uncertainReceiptID
                ),
                batchID: fixture.id(145),
                expectedStoreRevision: refusalExpectedRevision,
                expectedRecordRevision: restoredReceipt.recordRevision,
                deadline: fixture.deadline
            )
            XCTFail("The receipt for an unknown outcome cannot also prove a negative reconciliation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let revisionAfterRejectedRefusal = try await refusalStore.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRejectedRefusal, refusalExpectedRevision)
        let stillUnknown = try await refusalRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(stillUnknown, restoredReceipt)

        let negativeResolutionReceiptID = fixture.id(148)
        let refused = try await refusalRepository.persistLifecycleTransition(
            draft(
                .refused,
                transitionID: fixture.id(144),
                protectedFile: protectedFile,
                terminalReceiptID: negativeResolutionReceiptID
            ),
            batchID: fixture.id(145),
            expectedStoreRevision: revisionAfterRejectedRefusal,
            expectedRecordRevision: restoredReceipt.recordRevision,
            deadline: fixture.deadline
        )
        XCTAssertEqual(refused.record.state, .refused)
        XCTAssertEqual(refused.record.terminalReceiptID, negativeResolutionReceiptID)
        XCTAssertNotEqual(refused.record.terminalReceiptID, unknown.record.terminalReceiptID)
        try await refusalStore.close()

        let finalStore = fixture.makeStore()
        _ = try await finalStore.open(fixture.schema)
        let finalRepository = IdentitiesRepository(store: finalStore, schema: fixture.schema)
        let restoredRefusalValue = try await finalRepository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        let restoredRefusal = try XCTUnwrap(restoredRefusalValue)
        XCTAssertEqual(restoredRefusal.record, refused.record)
        XCTAssertEqual(restoredRefusal.record.terminalReceiptID, negativeResolutionReceiptID)
        XCTAssertEqual(restoredRefusal.record.committedStoreRevision, refused.originalCommitRevision.value)
        let finalRecoveryRevision = try await finalStore.recoveryStoreRevision(schema: fixture.schema)
        let finalView = try ResourceRecoveryView(
            id: fixture.id(146), revision: finalRecoveryRevision, deadline: fixture.deadline
        )
        let finalQuery = try RecoveryInventoryQuery(view: finalView, target: .owner(partition))
        let finalPage = try await finalRepository.inventory(RecoveryInventoryRequest(query: finalQuery))
        XCTAssertEqual(finalPage.entries.map(\.resource.reference), [.file(protectedFile)])
        guard case .incomplete(.unsupportedFamily) = finalPage.end else {
            return XCTFail("A persisted refusal cannot manufacture complete historical file coverage.")
        }
        let finalResolution = try RecoveryHoldResolutionRequest(
            owner: .identities,
            resource: resource,
            subject: .operation(operation),
            expectedStoreRevision: finalRecoveryRevision,
            resolutionAttemptID: fixture.id(147)
        )
        do {
            _ = try await finalRepository.authorizeHoldResolution(finalResolution)
            XCTFail("A refusal cannot release an identity-file hold without complete authoritative coverage.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        try await finalStore.close()
    }

    func testPartialOutcomeRequiresDistinctNegativeReconciliationReceipt() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let operation = fixture.operation(151)
        let fileRoot = fixture.id(152)
        let protectedFile = try ProtectedFileReference(
            id: fixture.id(153),
            rootID: fileRoot,
            owner: .identities,
            operation: operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: SHA256Digest(bytes: Data(repeating: 0x7B, count: 32)),
            byteCount: 2048,
            revision: 1
        )

        func draft(
            _ state: IdentityLifecycleState,
            transitionID: UUID,
            protectedFile: ProtectedFileReference?,
            terminalReceiptID: UUID? = nil
        ) -> IdentityLifecycleDraft {
            IdentityLifecycleDraft(
                operation: operation,
                kind: .encryptedCandidateTransfer,
                state: state,
                subjectID: binding.keyReference.id,
                identityID: nil,
                identityRevision: nil,
                inventoryRevision: nil,
                scope: fixture.scope,
                generations: fixture.generations,
                keyReference: binding.keyReference,
                protectedFile: protectedFile,
                purpose: ProtectedValuePurpose.accountTransfer.rawValue,
                format: ExportProtection.Format.accountTransfer.rawValue,
                destination: nil,
                recipientID: nil,
                consentRequestID: nil,
                leaseID: nil,
                terminalReceiptID: terminalReceiptID,
                transitionID: transitionID
            )
        }

        var revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let admitted = try await repository.persistLifecycleTransition(
            draft(.admitted, transitionID: fixture.id(154), protectedFile: nil),
            batchID: fixture.id(155),
            expectedStoreRevision: revision,
            expectedRecordRevision: nil,
            deadline: fixture.deadline
        )
        revision = admitted.currentStoreRevision
        let owned = try await repository.persistLifecycleTransition(
            draft(.resourceOwned, transitionID: fixture.id(156), protectedFile: protectedFile),
            batchID: fixture.id(157),
            expectedStoreRevision: revision,
            expectedRecordRevision: admitted.recordRevision,
            deadline: fixture.deadline
        )
        let uncertainReceiptID = fixture.id(158)
        let partial = try await repository.persistLifecycleTransition(
            draft(
                .outcomePartial,
                transitionID: fixture.id(159),
                protectedFile: protectedFile,
                terminalReceiptID: uncertainReceiptID
            ),
            batchID: fixture.id(160),
            expectedStoreRevision: owned.currentStoreRevision,
            expectedRecordRevision: owned.recordRevision,
            deadline: fixture.deadline
        )

        do {
            _ = try await repository.persistLifecycleTransition(
                draft(
                    .refused,
                    transitionID: fixture.id(161),
                    protectedFile: protectedFile,
                    terminalReceiptID: uncertainReceiptID
                ),
                batchID: fixture.id(162),
                expectedStoreRevision: partial.currentStoreRevision,
                expectedRecordRevision: partial.recordRevision,
                deadline: fixture.deadline
            )
            XCTFail("A partial-effect receipt cannot prove a negative reconciliation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let unchangedRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(unchangedRevision, partial.currentStoreRevision)
        let unchangedLifecycle = try await repository.lifecycle(
            operation: operation, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(unchangedLifecycle?.record, partial.record)

        let negativeResolutionReceiptID = fixture.id(163)
        let refused = try await repository.persistLifecycleTransition(
            draft(
                .refused,
                transitionID: fixture.id(161),
                protectedFile: protectedFile,
                terminalReceiptID: negativeResolutionReceiptID
            ),
            batchID: fixture.id(162),
            expectedStoreRevision: unchangedRevision,
            expectedRecordRevision: partial.recordRevision,
            deadline: fixture.deadline
        )
        XCTAssertEqual(refused.record.state, .refused)
        XCTAssertEqual(refused.record.terminalReceiptID, negativeResolutionReceiptID)
        XCTAssertNotEqual(refused.record.terminalReceiptID, partial.record.terminalReceiptID)
        try await store.close()
    }

    func testSaveRejectsIdentityRebindingAndTombstoneResurrection() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let original = try fixture.binding(revision: 1)
        _ = try await repository.save(
            original,
            batchID: fixture.id(101),
            operation: fixture.operation(102),
            expectedStoreRevision: initialRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )

        let revisionBeforeRebind = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await repository.save(
                fixture.binding(revision: 2, keyID: fixture.id(103), keyReferenceID: fixture.id(104)),
                batchID: fixture.id(105),
                operation: fixture.operation(106),
                expectedStoreRevision: revisionBeforeRebind,
                expectedIdentityRevision: original.identity.revision,
                deadline: fixture.deadline
            )
            XCTFail("An existing identity ID cannot be rebound to a different signing key or vault reference.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let unchanged = try await repository.read(
            identityID: original.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(unchanged?.recordRevision, 1)
        XCTAssertEqual(unchanged?.report.signingKey, original.identity.signingKey)
        let revisionAfterRebindRejection = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRebindRejection, revisionBeforeRebind)

        do {
            _ = try await repository.save(
                fixture.binding(revision: 2, lifecycleStatus: .deleted),
                batchID: fixture.id(131),
                operation: fixture.operation(132),
                expectedStoreRevision: revisionBeforeRebind,
                expectedIdentityRevision: original.identity.revision,
                deadline: fixture.deadline
            )
            XCTFail("The tombstone transition must use the dedicated M06 lifecycle operation.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let revisionAfterDirectTombstoneRejection = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterDirectTombstoneRejection, revisionBeforeRebind)

        let beforeTombstone = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let current = try XCTUnwrap(unchanged)
        _ = try await repository.tombstone(
            identityID: original.identity.identityID,
            scope: fixture.scope,
            generations: fixture.generations,
            expectedStoreRevision: beforeTombstone,
            expectedRecordRevision: current.recordRevision,
            batchID: fixture.id(107),
            operation: fixture.operation(108),
            deadline: fixture.deadline,
            observedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let revisionAfterTombstone = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await repository.save(
                fixture.binding(revision: 3),
                batchID: fixture.id(109),
                operation: fixture.operation(110),
                expectedStoreRevision: revisionAfterTombstone,
                expectedIdentityRevision: IdentityRevision(rawValue: 2),
                deadline: fixture.deadline
            )
            XCTFail("A tombstoned identity cannot be resurrected through the general save path.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let persistedTombstone = try await repository.read(
            identityID: original.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(persistedTombstone?.report.lifecycleStatus, .deleted)
        let revisionAfterResurrectionRejection = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterResurrectionRejection, revisionAfterTombstone)
        try await store.close()
    }

    func testSaveRejectsLifecycleTransitionsWithoutDedicatedOwnerEvidence() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)

        let cases: [(UInt8, IdentityLifecycleStatus, IdentityLifecycleStatus)] = [
            (141, .active, .revoked),
            (142, .revoked, .active),
            (143, .expired, .active),
            (144, .retainedLocalOnly, .active)
        ]

        for (offset, originalStatus, proposedStatus) in cases {
            let identityID = IdentityID(rawValue: fixture.id(offset))
            let original = try fixture.binding(
                revision: 1,
                identityID: identityID,
                lifecycleStatus: originalStatus
            )
            let beforeCreate = try await store.revision(for: fixture.scope, generations: fixture.generations)
            _ = try await repository.save(
                original,
                batchID: fixture.id(offset + 10),
                operation: fixture.operation(offset + 20),
                expectedStoreRevision: beforeCreate,
                expectedIdentityRevision: nil,
                deadline: fixture.deadline
            )

            let beforeTransition = try await store.revision(for: fixture.scope, generations: fixture.generations)
            do {
                _ = try await repository.save(
                    fixture.binding(
                        revision: 2,
                        identityID: identityID,
                        lifecycleStatus: proposedStatus
                    ),
                    batchID: fixture.id(offset + 30),
                    operation: fixture.operation(offset + 40),
                    expectedStoreRevision: beforeTransition,
                    expectedIdentityRevision: original.identity.revision,
                    deadline: fixture.deadline
                )
                XCTFail("Generic save cannot authorize lifecycle changes without dedicated owner evidence.")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .userRejected)
            }

            let retainedValue = try await repository.read(
                identityID: identityID,
                scope: fixture.scope,
                generations: fixture.generations
            )
            let retained = try XCTUnwrap(retainedValue)
            let expectedPublicStatus: IdentityLifecycleStatus =
                originalStatus == .active || originalStatus == .retainedLocalOnly
                ? .unknown
                : originalStatus
            XCTAssertEqual(retained.report.lifecycleStatus, expectedPublicStatus)
            XCTAssertEqual(retained.report.revision, original.identity.revision)
            let afterRejectedTransition = try await store.revision(
                for: fixture.scope, generations: fixture.generations
            )
            XCTAssertEqual(afterRejectedTransition, beforeTransition)
        }

        try await store.close()
    }

    func testRemoveRequiresExactPersistedTombstone() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let active = try fixture.binding(revision: 1)
        _ = try await repository.save(
            active,
            batchID: fixture.id(111),
            operation: fixture.operation(112),
            expectedStoreRevision: initial,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let activeRead = try await repository.read(
            identityID: active.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        let activeRecord = try XCTUnwrap(activeRead)
        let activeStoreRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await repository.remove(
                identityID: active.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: activeStoreRevision,
                expectedRecordRevision: activeRecord.recordRevision,
                expectedIdentityRevision: activeRecord.report.revision,
                batchID: fixture.id(113),
                operation: fixture.operation(114),
                deadline: fixture.deadline
            )
            XCTFail("An active signing identity cannot be physically removed before its durable tombstone.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let afterRejectedActiveRemoval = try await repository.read(
            identityID: active.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(afterRejectedActiveRemoval?.report.lifecycleStatus, .unknown)
        let revisionAfterRejectedActiveRemoval = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRejectedActiveRemoval, activeStoreRevision)

        let legacyID = IdentityID(rawValue: fixture.id(115))
        let revisionBeforeLegacy = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let legacyPlan = try OwnerMutationPlan(
            id: fixture.id(116), owner: .identities, operation: fixture.operation(117),
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.identity(try fixture.report(revision: 1, identityID: legacyID)))]
        )
        _ = try await store.commit(.ownerChanges(legacyPlan), expectedRevision: revisionBeforeLegacy)
        let legacyRead = try await repository.read(
            identityID: legacyID, scope: fixture.scope, generations: fixture.generations
        )
        let legacy = try XCTUnwrap(legacyRead)
        let revisionBeforeLegacyRemoval = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await repository.remove(
                identityID: legacyID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: revisionBeforeLegacyRemoval,
                expectedRecordRevision: legacy.recordRevision,
                expectedIdentityRevision: legacy.report.revision,
                batchID: fixture.id(118),
                operation: fixture.operation(119),
                deadline: fixture.deadline
            )
            XCTFail("Legacy metadata without an exact key binding or terminal owner state is retained.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let legacyAfterRejectedRemoval = try await repository.read(
            identityID: legacyID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertNotNil(legacyAfterRejectedRemoval)
        let revisionAfterRejectedLegacyRemoval = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRejectedLegacyRemoval, revisionBeforeLegacyRemoval)
        try await store.close()
    }

    func testConcurrentIdentityWritesUseOneScopedCASWinner() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let expected = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let first = try fixture.binding(revision: 1, identityID: IdentityID(rawValue: fixture.id(120)))
        let second = try fixture.binding(revision: 1, identityID: IdentityID(rawValue: fixture.id(121)))

        async let firstFailure = identitySaveFailure(
            repository,
            binding: first,
            batch: fixture.id(122),
            operation: fixture.operation(123),
            expected: expected,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        async let secondFailure = identitySaveFailure(
            repository,
            binding: second,
            batch: fixture.id(124),
            operation: fixture.operation(125),
            expected: expected,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )
        let failures = await [firstFailure, secondFailure]
        XCTAssertEqual(failures.filter { $0 == nil }.count, 1)
        XCTAssertEqual(failures.filter { $0 == .staleGeneration }.count, 1)
        let page = try await repository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        XCTAssertEqual(page.entries.count, 1)
        let revisionAfterConcurrentWrites = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterConcurrentWrites, try expected.successor())
        try await store.close()
    }

    func testIncompleteIdentityInventoryRejectsUnrepresentableScannedCount() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let legacyID = IdentityID(rawValue: fixture.id(126))
        let current = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let plan = try OwnerMutationPlan(
            id: fixture.id(127), owner: .identities, operation: fixture.operation(128),
            scope: fixture.scope, generations: fixture.generations, deadline: fixture.deadline,
            mutations: [.upsert(.identity(try fixture.report(revision: 1, identityID: legacyID)))]
        )
        _ = try await store.commit(.ownerChanges(plan), expectedRevision: current)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let inventoryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        let partition = try RecoveryPartition(family: .signingKeys, scope: fixture.scope, storage: .vault)
        let view = try ResourceRecoveryView(id: fixture.id(129), revision: inventoryRevision, deadline: fixture.deadline)
        let query = try RecoveryInventoryQuery(view: view, target: .owner(partition))
        let cursor = try RecoveryInventoryCursor(
            id: fixture.id(130), query: query, scannedCount: UInt64.max, inventoryRevision: inventoryRevision.value
        )
        let request = try RecoveryInventoryRequest(query: query, after: cursor)
        do {
            _ = try await repository.inventory(request)
            XCTFail("A UInt64.max cursor must be rejected before conversion to Int on incomplete coverage.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
        try await store.close()
    }

    func testCreateUpdateTombstoneAndDeleteUseScopedCAS() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let first = try fixture.binding(revision: 1)
        _ = try await repository.save(
            first, batchID: fixture.id(40), operation: fixture.operation(41),
            expectedStoreRevision: initial, expectedIdentityRevision: nil, deadline: fixture.deadline
        )

        let secondRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let second = try fixture.binding(revision: 2)
        _ = try await repository.save(
            second, batchID: fixture.id(44), operation: fixture.operation(45),
            expectedStoreRevision: secondRevision, expectedIdentityRevision: first.identity.revision,
            deadline: fixture.deadline
        )
        let updatedValue = try await repository.read(
            identityID: second.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        let updated = try XCTUnwrap(updatedValue)
        XCTAssertEqual(updated.report.revision, second.identity.revision)

        let beforeTombstone = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let tombstoneReceipt = try await repository.tombstone(
            identityID: second.identity.identityID, scope: fixture.scope, generations: fixture.generations,
            expectedStoreRevision: beforeTombstone, expectedRecordRevision: updated.recordRevision,
            batchID: fixture.id(46), operation: fixture.operation(47), deadline: fixture.deadline,
            observedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        XCTAssertEqual(tombstoneReceipt.disposition, .committed)
        let tombstonedValue = try await repository.read(
            identityID: second.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        let tombstoned = try XCTUnwrap(tombstonedValue)
        XCTAssertEqual(tombstoned.report.lifecycleStatus, .deleted)
        XCTAssertEqual(tombstoned.keyBindingState, .exactReferenceRecorded)

        let beforeRepeatedTombstone = try await store.revision(for: fixture.scope, generations: fixture.generations)
        do {
            _ = try await repository.tombstone(
                identityID: second.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: beforeRepeatedTombstone,
                expectedRecordRevision: tombstoned.recordRevision,
                batchID: fixture.id(133),
                operation: fixture.operation(134),
                deadline: fixture.deadline,
                observedAt: Date(timeIntervalSince1970: 1_800_000_200)
            )
            XCTFail("A durable tombstone is terminal and cannot be advanced by repeating the deletion request.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }
        let revisionAfterRepeatedTombstone = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(revisionAfterRepeatedTombstone, beforeRepeatedTombstone)

        let beforeDelete = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.remove(
            identityID: second.identity.identityID, scope: fixture.scope, generations: fixture.generations,
            expectedStoreRevision: beforeDelete, expectedRecordRevision: tombstoned.recordRevision,
            expectedIdentityRevision: tombstoned.report.revision, batchID: fixture.id(48),
            operation: fixture.operation(49), deadline: fixture.deadline
        )
        let afterRemoval = try await repository.read(
            identityID: second.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertNil(afterRemoval)
        try await store.close()
    }

    func testWrongScopeStaleRevisionAndDiagnosticsFailClosed() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let report = try fixture.report(revision: 1)
        let unrelatedScope = try Scope(installationID: fixture.installationID, accountID: AccountID(rawValue: fixture.id(51)))
        let wrongReference = SecretRef(
            id: fixture.id(52), owner: .identities, purpose: .signingKey,
            scope: unrelatedScope, generations: fixture.generations, protectionClass: .signingKey
        )
        XCTAssertThrowsError(try IdentityKeyBindingRecord(identity: report, keyReference: wrongReference))

        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let binding = try fixture.binding(revision: 1)
        _ = try await repository.save(
            binding, batchID: fixture.id(53), operation: fixture.operation(54),
            expectedStoreRevision: initial, expectedIdentityRevision: nil, deadline: fixture.deadline
        )
        do {
            _ = try await repository.save(
                try fixture.binding(revision: 2, keyID: fixture.id(55), keyReferenceID: fixture.id(56)),
                batchID: fixture.id(57), operation: fixture.operation(58),
                expectedStoreRevision: initial, expectedIdentityRevision: binding.identity.revision,
                deadline: fixture.deadline
            )
            XCTFail("A stale scope revision must not update an identity.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
            XCTAssertFalse(String(describing: failure).contains(fixture.privateSentinel))
            XCTAssertFalse(String(reflecting: failure).contains(fixture.privateSentinel))
        }
        XCTAssertFalse(String(describing: binding).contains(fixture.privateSentinel))
        XCTAssertFalse(String(reflecting: binding).contains(fixture.privateSentinel))
        try await store.close()
    }

    func testPreCancelledReadTombstoneAndRemoveStopBeforeOwnerStoreAccess() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let revision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        try await store.close()
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)

        let readCode = await preCancelledFailure {
            _ = try await repository.read(
                identityID: binding.identity.identityID, scope: fixture.scope, generations: fixture.generations
            )
        }
        XCTAssertEqual(readCode, .cancelled)

        let tombstoneCode = await preCancelledFailure {
            _ = try await repository.tombstone(
                identityID: binding.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: revision,
                expectedRecordRevision: 1,
                batchID: fixture.id(70),
                operation: fixture.operation(71),
                deadline: fixture.deadline,
                observedAt: Date(timeIntervalSince1970: 1_800_000_300)
            )
        }
        XCTAssertEqual(tombstoneCode, .cancelled)

        let removeCode = await preCancelledFailure {
            _ = try await repository.remove(
                identityID: binding.identity.identityID,
                scope: fixture.scope,
                generations: fixture.generations,
                expectedStoreRevision: revision,
                expectedRecordRevision: 1,
                expectedIdentityRevision: binding.identity.revision,
                batchID: fixture.id(72),
                operation: fixture.operation(73),
                deadline: fixture.deadline
            )
        }
        XCTAssertEqual(removeCode, .cancelled)

        let reopened = fixture.makeStore()
        _ = try await reopened.open(fixture.schema)
        let reopenedRevision = try await reopened.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(reopenedRevision, revision)
        try await reopened.close()
    }

    func testIdentityReadDoesNotReleaseReservationOrAdmitConflictingKeyBinding() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let binding = try fixture.binding(revision: 1)
        let ownerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            binding,
            batchID: fixture.id(80),
            operation: fixture.operation(81),
            expectedStoreRevision: ownerRevision,
            expectedIdentityRevision: nil,
            deadline: fixture.deadline
        )

        // A recovery reservation cannot overlap a resource already referenced by an owner
        // record. Reserve a separate, unbound key so this fixture exercises the valid
        // reservation boundary rather than creating an impossible owner/reservation state.
        let reservedBinding = try fixture.binding(
            revision: 1,
            keyReferenceID: fixture.id(87),
            identityID: IdentityID(rawValue: fixture.id(88))
        )
        let physicalIdentity = try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(reservedBinding.keyReference))
        let recoveryRevision = try await store.recoveryStoreRevision(schema: fixture.schema)
        _ = try await store.reserveRecoveryResource(
            physicalIdentity,
            id: fixture.id(82),
            operation: fixture.operation(83),
            expectedStoreRevision: recoveryRevision,
            recoverySessionID: fixture.id(84),
            schema: fixture.schema
        )

        let currentOwnerRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let read = try await repository.read(
            identityID: binding.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(read?.keyBindingState, .exactReferenceRecorded)
        let recoveryRevisionAfterRead = try await store.recoveryStoreRevision(schema: fixture.schema)
        XCTAssertEqual(recoveryRevisionAfterRead.value, recoveryRevision.value + 1)

        do {
            _ = try await repository.save(
                reservedBinding,
                batchID: fixture.id(85),
                operation: fixture.operation(86),
                expectedStoreRevision: currentOwnerRevision,
                expectedIdentityRevision: nil,
                deadline: fixture.deadline
            )
            XCTFail("Reading owner metadata must not release an active physical reservation or admit its key binding.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .userRejected)
        }

        let afterRejectedWrite = try await repository.read(
            identityID: binding.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(afterRejectedWrite?.recordRevision, 1)
        let ownerRevisionAfterRejectedRemoval = try await store.revision(
            for: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(ownerRevisionAfterRejectedRemoval, currentOwnerRevision)
        try await store.close()
    }

    func testSameCertificateMetadataInDifferentAccountScopesRemainsIsolated() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let first = try fixture.binding(revision: 1, identityID: IdentityID(rawValue: fixture.id(90)))
        let secondAccount = AccountID(rawValue: fixture.id(91))
        let secondScope = try Scope(installationID: fixture.installationID, accountID: secondAccount)
        let secondGenerations = ContextGenerations(account: AccountGeneration(rawValue: 9))
        let second = try fixture.binding(
            revision: 1,
            keyReferenceID: fixture.id(93),
            identityID: IdentityID(rawValue: fixture.id(92)),
            fingerprintIdentityID: first.identity.identityID,
            accountID: secondAccount,
            scope: secondScope,
            generations: secondGenerations
        )

        let firstRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        _ = try await repository.save(
            first, batchID: fixture.id(94), operation: fixture.operation(95),
            expectedStoreRevision: firstRevision, expectedIdentityRevision: nil, deadline: fixture.deadline
        )
        let secondRevision = try await store.revision(for: secondScope, generations: secondGenerations)
        _ = try await repository.save(
            second, batchID: fixture.id(96), operation: fixture.operation(97),
            expectedStoreRevision: secondRevision, expectedIdentityRevision: nil, deadline: fixture.deadline
        )

        let firstRead = try await repository.read(
            identityID: first.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        let secondRead = try await repository.read(
            identityID: second.identity.identityID, scope: secondScope, generations: secondGenerations
        )
        XCTAssertEqual(firstRead?.report.certificate.certificateID, secondRead?.report.certificate.certificateID)
        XCTAssertEqual(firstRead?.report.certificate.subject, secondRead?.report.certificate.subject)
        XCTAssertEqual(firstRead?.report.scope, fixture.scope)
        XCTAssertEqual(secondRead?.report.scope, secondScope)

        let firstPage = try await repository.enumerate(
            IdentityInventoryRequest(scope: fixture.scope, generations: fixture.generations)
        )
        let secondPage = try await repository.enumerate(
            IdentityInventoryRequest(scope: secondScope, generations: secondGenerations)
        )
        XCTAssertEqual(firstPage.entries.map(\.identityID), [first.identity.identityID])
        XCTAssertEqual(secondPage.entries.map(\.identityID), [second.identity.identityID])
        try await store.close()
    }

    func testChangedAccountGenerationRejectsIdentityWriteWithoutChangingLastGoodState() async throws {
        let fixture = try IdentityStoreFixture()
        let store = fixture.makeStore()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let initialRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let accepted = try fixture.binding(revision: 1)
        _ = try await repository.save(
            accepted, batchID: fixture.id(100), operation: fixture.operation(101),
            expectedStoreRevision: initialRevision, expectedIdentityRevision: nil, deadline: fixture.deadline
        )
        let currentRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let changedGeneration = ContextGenerations(account: AccountGeneration(rawValue: 4))
        let rejected = try fixture.binding(revision: 2, generations: changedGeneration)

        do {
            _ = try await repository.save(
                rejected, batchID: fixture.id(102), operation: fixture.operation(103),
                expectedStoreRevision: currentRevision, expectedIdentityRevision: accepted.identity.revision,
                deadline: fixture.deadline
            )
            XCTFail("A generation transition must reject writes authorized by an older frozen revision.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }

        let restored = try await repository.read(
            identityID: accepted.identity.identityID, scope: fixture.scope, generations: fixture.generations
        )
        XCTAssertEqual(restored?.report.revision, accepted.identity.revision)
        let revisionAfterRejectedWrite = try await store.revision(for: fixture.scope, generations: fixture.generations)
        XCTAssertEqual(revisionAfterRejectedWrite, currentRevision)
        try await store.close()
    }
}

private struct IdentityStoreFixture {
    let rootURL: URL
    let installationID: InstallationID
    let accountID: AccountID
    let scope: Scope
    let generations: ContextGenerations
    let schema: StoreSchema
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 50_000))
    let clock = IdentityTestClock()
    let privateSentinel = "PRIVATE-IDENTITY-OWNER-SENTINEL"

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTIDN0001-\(UUID().uuidString)", isDirectory: true)
        installationID = InstallationID(rawValue: Self.id(1))
        accountID = AccountID(rawValue: Self.id(2))
        scope = try Scope(installationID: installationID, accountID: accountID)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 3))
        schema = try StoreSchema(
            id: StoreSchemaID(rawValue: Self.id(4)),
            version: PrivateStore.configurationWriterSchemaVersion,
            minimumReadableVersion: 1
        )
    }

    func makeStore() -> PrivateStore {
        PrivateStore(
            rootURL: rootURL,
            installationID: installationID,
            clock: clock,
            writerAuthorized: true
        )
    }

    func report(
        revision: UInt64,
        identityID: IdentityID = IdentityID(rawValue: Self.id(10)),
        keyID: UUID = Self.id(11),
        fingerprintIdentityID: IdentityID? = nil,
        accountID: AccountID? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        lifecycleStatus: IdentityLifecycleStatus = .active
    ) throws -> IdentityReport {
        let accountID = accountID ?? self.accountID
        let scope = scope ?? self.scope
        let generations = generations ?? self.generations
        // Distinct identities in one scope need distinct fingerprints. Explicitly reuse a
        // seed only when a test is exercising the same certificate across scopes.
        var seed = (fingerprintIdentityID ?? identityID).rawValue.uuid
        let seedBytes = withUnsafeBytes(of: &seed) { Data($0) }
        let digest = try SHA256Digest(bytes: seedBytes + seedBytes)
        let certificateID = CertificateID(digest: digest)
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: keyID),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest),
            accountTeam: nil
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: key.publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=Fixture"),
            issuer: nil,
            teamClaim: nil,
            remoteCertificateID: nil,
            validity: CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            ),
            issuerTrust: .unknown,
            revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        return try IdentityReport(
            identityID: identityID,
            signingKey: key,
            keyOwner: .account(accountID),
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: revision),
            lifecycleStatus: lifecycleStatus,
            keyAvailability: lifecycleStatus == .deleted ? .unknown : .available,
            keyCorrespondence: lifecycleStatus == .deleted ? .unknown : .verified,
            certificate: certificate,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func binding(
        revision: UInt64,
        keyID: UUID = Self.id(11),
        keyReferenceID: UUID = Self.id(12),
        identityID: IdentityID = IdentityID(rawValue: Self.id(10)),
        fingerprintIdentityID: IdentityID? = nil,
        accountID: AccountID? = nil,
        scope: Scope? = nil,
        generations: ContextGenerations? = nil,
        lifecycleStatus: IdentityLifecycleStatus = .active
    ) throws -> IdentityKeyBindingRecord {
        try IdentityKeyBindingRecord(
            identity: report(
                revision: revision,
                identityID: identityID,
                keyID: keyID,
                fingerprintIdentityID: fingerprintIdentityID,
                accountID: accountID,
                scope: scope,
                generations: generations,
                lifecycleStatus: lifecycleStatus
            ),
            keyReference: SecretRef(
                id: keyReferenceID, owner: .identities, purpose: .signingKey,
                scope: scope ?? self.scope,
                generations: generations ?? self.generations,
                protectionClass: .signingKey
            )
        )
    }

    func operation(_ value: UInt8) -> OperationIdentity {
        OperationIdentity(operationID: OperationID(rawValue: id(value)), attemptID: AttemptID(rawValue: id(value &+ 1)), requestID: RequestID(rawValue: id(value &+ 2)))
    }

    func id(_ value: UInt8) -> UUID { Self.id(value) }

    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0xA1, 0xB2, 0xC3, 0xD4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }
}

private struct IdentityTestClock: MonotonicClock {
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: 100) }
}

private func preCancelledFailure(
    _ operation: @escaping @Sendable () async throws -> Void
) async -> FailureCode? {
    await Task<FailureCode?, Never> {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            try await operation()
            return nil
        } catch let failure as Failure {
            return failure.code
        } catch {
            return nil
        }
    }.value
}

private func identitySaveFailure(
    _ repository: IdentitiesRepository,
    binding: IdentityKeyBindingRecord,
    batch: UUID,
    operation: OperationIdentity,
    expected: StoreRevision,
    expectedIdentityRevision: IdentityRevision?,
    deadline: MonotonicDeadline
) async -> FailureCode? {
    do {
        _ = try await repository.save(
            binding,
            batchID: batch,
            operation: operation,
            expectedStoreRevision: expected,
            expectedIdentityRevision: expectedIdentityRevision,
            deadline: deadline
        )
        return nil
    } catch let failure as Failure {
        return failure.code
    } catch {
        return .unavailable
    }
}
