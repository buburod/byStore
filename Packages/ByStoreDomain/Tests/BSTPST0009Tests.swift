import Foundation
import XCTest
@_spi(PrivateStore) @testable import ByStoreDomain

final class BSTPST0009Tests: XCTestCase {
    func testSchemaRevisionAndReadinessKeepUnavailableStatesExplicit() throws {
        let fixture = try Fixture()
        let schema = try fixture.schema(version: 2, minimumReadable: 1)
        XCTAssertTrue(schema.canRead(version: 1))
        XCTAssertTrue(schema.canRead(version: 2))
        XCTAssertFalse(schema.canRead(version: 3))
        XCTAssertThrowsError(try fixture.schema(version: 0, minimumReadable: 1))
        XCTAssertThrowsError(try fixture.schema(version: 2, minimumReadable: 3))
        let maximumSchema = try fixture.schema(version: .max, minimumReadable: .max)
        XCTAssertTrue(maximumSchema.canRead(version: .max))

        let revision = try fixture.revision(schema: schema, value: 0)
        XCTAssertEqual(try revision.successor().value, 1)
        XCTAssertNoThrow(try revision.validate(schema: schema, scope: fixture.scope, generations: fixture.generations))
        XCTAssertThrowsError(try revision.validate(schema: schema, scope: fixture.otherScope, generations: fixture.generations)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let maximumRevision = try fixture.revision(schema: schema, value: .max)
        XCTAssertThrowsError(try maximumRevision.successor()) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        XCTAssertThrowsError(try AccountGeneration(rawValue: .max).successor()) {
            XCTAssertEqual($0 as? GenerationError, .exhausted)
        }

        let states: [StoreReadiness] = [
            .ready(revision),
            .locked(fixture.failure(.unavailable)),
            .unavailable(fixture.failure(.unavailable)),
            .corrupt(fixture.failure(.integrityFailure)),
            .unsupportedSchema(actualVersion: 99),
            .migrationRequired(actualVersion: 1)
        ]
        XCTAssertEqual(states[0].revision, revision)
        XCTAssertTrue(states.dropFirst().allSatisfy { $0.revision == nil })
        XCTAssertFalse(String(describing: states[0]).contains(fixture.installationID.rawValue.uuidString))
        requireSendable(StoreSchema.self)
        requireSendable(StoreRevision.self)
        requireSendable(StoreReadiness.self)
    }

    func testOwnerMutationBatchIsAllowlistedBoundedScopedAndRevisionBound() throws {
        let fixture = try Fixture()
        let artifact = try fixture.artifact()
        let plan = try fixture.mutationPlan(owner: .artifacts, mutations: [.upsert(.artifact(artifact))])
        let batch = OwnerMutationBatch.ownerChanges(plan)
        let revision = try fixture.revision(value: 4)
        XCTAssertNoThrow(try batch.validate(expectedRevision: revision, at: fixture.now))
        XCTAssertThrowsError(try batch.validate(expectedRevision: fixture.revision(scope: fixture.otherScope), at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try batch.validate(expectedRevision: revision, at: fixture.expiry)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        XCTAssertThrowsError(try fixture.mutationPlan(owner: .accounts, mutations: [.upsert(.artifact(artifact))])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.mutationPlan(owner: .artifacts, mutations: [])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try fixture.mutationPlan(owner: .artifacts, mutations: [
            .upsert(.artifact(artifact)), .upsert(.artifact(artifact))
        ])) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }

        let committed = try CommitReceipt(
            batch: batch,
            expectedRevision: revision,
            resultingRevision: revision.successor(),
            disposition: .committed
        )
        XCTAssertEqual(committed.certainty, .confirmed)
        XCTAssertThrowsError(try CommitReceipt(
            batch: batch,
            expectedRevision: revision,
            resultingRevision: revision,
            disposition: .committed
        ))

        let unknown = try CommitReceipt(
            batch: batch,
            expectedRevision: revision,
            resultingRevision: nil,
            disposition: .unknown(fixture.failure(.unknownOutcome, certainty: .unknown, operation: fixture.operation))
        )
        XCTAssertEqual(unknown.certainty, .unknown)
        XCTAssertNil(unknown.resultingRevision)
        XCTAssertThrowsError(try CommitReceipt(
            batch: batch,
            expectedRevision: revision,
            resultingRevision: nil,
            disposition: .unknown(fixture.failure(
                .unknownOutcome,
                certainty: .unknown,
                operation: fixture.operation,
                attemptID: AttemptID(rawValue: fixture.uuid(49))
            ))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        XCTAssertFalse(String(describing: plan).contains(artifact.storageReferenceID.uuidString))
        XCTAssertFalse(isCodable(OwnerMutationBatch.self))
        requireSendable(OwnerMutationBatch.self)
    }

    func testCancelledMutationValidationReturnsTypedFailure() async throws {
        let fixture = try Fixture()
        let plan = try fixture.mutationPlan(owner: .artifacts, mutations: [.upsert(.artifact(fixture.artifact()))])
        let gate = TestCancellationGate()
        let task = Task.detached {
            await gate.suspend()
            try plan.validate(expectedRevision: fixture.revision(), at: fixture.now)
        }

        await gate.waitForSuspension()
        task.cancel()
        await gate.resume()

        do {
            try await task.value
            XCTFail("cancelled mutation validation must fail before storage")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.effectCertainty, .cancelled)
            XCTAssertEqual(failure.operationID, fixture.operation.operationID)
        }
    }

    func testVaultScopeEnforcesOwnerPurposeGenerationAndInclusiveExpiry() throws {
        let fixture = try Fixture()
        let input = fixture.secretInput(owner: .accounts, purpose: .accountCredential)
        let command = VaultCommand.store(input, protectionClass: .accountCredential)
        let authorization = try fixture.vaultScope(
            owner: .accounts,
            actions: [.store],
            purposes: [.accountCredential]
        )
        XCTAssertNoThrow(try command.validate(authorization: authorization, at: fixture.now))

        let reference = fixture.secretReference(owner: .accounts, purpose: .accountCredential, protectionClass: .accountCredential)
        let receipt = try VaultReceipt(command: command, owner: .accounts, outcome: .stored(reference))
        XCTAssertEqual(receipt.storedReference, reference)
        XCTAssertEqual(receipt.certainty, .confirmed)
        XCTAssertFalse(String(describing: receipt).contains(reference.id.uuidString))
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .removed(reference)))
        let wrongPurposeReference = SecretRef(
            id: fixture.uuid(41),
            owner: .accounts,
            purpose: .providerState,
            scope: fixture.scope,
            generations: fixture.generations,
            protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .stored(wrongPurposeReference))) {
            XCTAssertFalse(String(describing: $0).contains(wrongPurposeReference.id.uuidString))
        }
        let wrongOwnerReference = SecretRef(
            id: fixture.uuid(42), owner: .pairing, purpose: .accountCredential,
            scope: fixture.scope, generations: fixture.generations, protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .stored(wrongOwnerReference)))
        let wrongScopeReference = SecretRef(
            id: fixture.uuid(43), owner: .accounts, purpose: .accountCredential,
            scope: fixture.otherScope, generations: fixture.generations, protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .stored(wrongScopeReference)))
        let wrongGenerationReference = SecretRef(
            id: fixture.uuid(44), owner: .accounts, purpose: .accountCredential,
            scope: fixture.scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 999)),
            protectionClass: .accountCredential
        )
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .stored(wrongGenerationReference)))
        let wrongAttemptFailure = fixture.failure(
            .partialEffect,
            certainty: .partial,
            operation: fixture.operation,
            attemptID: AttemptID(rawValue: fixture.uuid(45))
        )
        XCTAssertThrowsError(try VaultReceipt(command: command, owner: .accounts, outcome: .partial(wrongAttemptFailure)))
        XCTAssertFalse(isCodable(VaultCommand.self))
        XCTAssertFalse(isCodable(VaultReceipt.self))

        let wrongOwner = try fixture.vaultScope(owner: .pairing, actions: [.store], purposes: [.accountCredential])
        XCTAssertThrowsError(try command.validate(authorization: wrongOwner, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let wrongPurpose = try fixture.vaultScope(owner: .accounts, actions: [.store], purposes: [.providerState])
        XCTAssertThrowsError(try command.validate(authorization: wrongPurpose, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let wrongGeneration = try fixture.vaultScope(
            owner: .accounts,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 9)),
            actions: [.store],
            purposes: [.accountCredential]
        )
        XCTAssertThrowsError(try command.validate(authorization: wrongGeneration, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try command.validate(authorization: authorization, at: authorization.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let expiredLease = try VaultBorrowLease(
            id: fixture.uuid(33),
            reference: reference,
            borrower: .accounts,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 90)),
            issuedAt: MonotonicInstant(uptimeNanoseconds: 50)
        )
        let releaseAuthorization = try fixture.vaultScope(
            owner: .accounts,
            actions: [.release],
            purposes: [.accountCredential]
        )
        let releaseCommand = VaultCommand.release(expiredLease)
        XCTAssertNoThrow(try releaseCommand.validate(authorization: releaseAuthorization, at: fixture.now))
        XCTAssertNoThrow(try VaultReceipt(command: releaseCommand, owner: .accounts, outcome: .released(reference)))

        let transferInput = try ProtectedTransferInput(input: SecretInput(
            id: fixture.uuid(34),
            issuer: .appPresentation,
            intendedConsumer: .accountTransfer,
            purpose: .accountTransfer,
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline
        ))
        let transferCommand = VaultCommand.consumeTransferInput(transferInput)
        let transferAuthorization = try fixture.vaultScope(
            owner: .accountTransfer,
            actions: [.consumeTransferInput],
            purposes: [.accountTransfer]
        )
        XCTAssertNoThrow(try transferCommand.validate(authorization: transferAuthorization, at: fixture.now))
        XCTAssertNoThrow(try VaultReceipt(command: transferCommand, owner: .accountTransfer, outcome: .transferInputConsumed))

        let badOutcome = try? VaultReceipt(
            command: command,
            owner: .accounts,
            outcome: .unknown(fixture.failure(.unknownOutcome, certainty: .confirmed))
        )
        XCTAssertNil(badOutcome)
        XCTAssertFalse(input.debugDescription.contains(input.id.uuidString))
        requireSendable(VaultScope.self)
        requireSendable(VaultBorrowLease.self)
    }

    func testProtectedFileCommandsEnforceRootActionRevisionAndLeaseBounds() throws {
        let fixture = try Fixture()
        let fileScope = try fixture.fileScope(actions: [.write, .read, .rename, .delete])
        let stage = try ProtectedFileStage(
            id: fixture.uuid(30),
            source: .artifact(try fixture.artifact()),
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: fixture.digest("a"),
            byteCount: 16,
            deadline: fixture.deadline
        )
        XCTAssertThrowsError(try ProtectedFileStage(
            id: fixture.uuid(35),
            source: .artifact(try fixture.artifact()),
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: fixture.digest("b"),
            byteCount: 16,
            deadline: fixture.deadline
        ))
        let stageCommand = ProtectedFileCommand.stage(stage)
        XCTAssertNoThrow(try stageCommand.validate(authorization: fileScope, at: fixture.now))
        let file = try fixture.file(rootID: fileScope.rootID, revision: 1)
        let stagedReceipt = try FileReceipt(
            command: stageCommand,
            authorization: fileScope,
            outcome: .staged(file),
            at: fixture.now
        )
        XCTAssertEqual(stagedReceipt.certainty, .confirmed)
        let wrongAttemptFailure = fixture.failure(
            .partialEffect,
            certainty: .partial,
            operation: fixture.operation,
            attemptID: AttemptID(rawValue: fixture.uuid(46))
        )
        XCTAssertThrowsError(try FileReceipt(
            command: stageCommand,
            authorization: fileScope,
            outcome: .partial(wrongAttemptFailure),
            at: fixture.now
        ))
        let wrongReturnedOperation = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: fixture.uuid(51)),
            requestID: fixture.operation.requestID
        )
        let invalidReturnedReferences = [
            try ProtectedFileReference(
                id: fixture.uuid(52), rootID: fileScope.rootID, owner: .identities,
                operation: fixture.operation, scope: fixture.scope, generations: fixture.generations,
                digest: stage.digest, byteCount: stage.byteCount, revision: 1
            ),
            try ProtectedFileReference(
                id: fixture.uuid(53), rootID: fileScope.rootID, owner: .backup,
                operation: fixture.operation, scope: fixture.otherScope, generations: fixture.generations,
                digest: stage.digest, byteCount: stage.byteCount, revision: 1
            ),
            try ProtectedFileReference(
                id: fixture.uuid(54), rootID: fileScope.rootID, owner: .backup,
                operation: fixture.operation, scope: fixture.scope,
                generations: ContextGenerations(account: AccountGeneration(rawValue: 999)),
                digest: stage.digest, byteCount: stage.byteCount, revision: 1
            ),
            try ProtectedFileReference(
                id: fixture.uuid(55), rootID: fileScope.rootID, owner: .backup,
                operation: wrongReturnedOperation, scope: fixture.scope, generations: fixture.generations,
                digest: stage.digest, byteCount: stage.byteCount, revision: 1
            )
        ]
        for invalidReference in invalidReturnedReferences {
            XCTAssertThrowsError(try FileReceipt(
                command: stageCommand,
                authorization: fileScope,
                outcome: .staged(invalidReference),
                at: fixture.now
            ))
        }
        XCTAssertFalse(String(describing: stagedReceipt).contains(file.id.uuidString))
        XCTAssertFalse(isCodable(ProtectedFileCommand.self))
        XCTAssertFalse(isCodable(FileReceipt.self))

        let promote = ProtectedFileCommand.promote(file, expectedRevision: 1)
        XCTAssertNoThrow(try promote.validate(authorization: fileScope, at: fixture.now))
        let promotedFile = try fixture.file(rootID: fileScope.rootID, revision: 2)
        let promotionReceipt = try FileReceipt(
            command: promote,
            authorization: fileScope,
            outcome: .promoted(promotedFile),
            at: fixture.now
        )
        XCTAssertEqual(promotionReceipt.promotedReference, promotedFile)
        XCTAssertThrowsError(try FileReceipt(
            command: promote,
            authorization: fileScope,
            outcome: .promoted(file),
            at: fixture.now
        ))
        let maximumRevisionFile = try fixture.file(rootID: fileScope.rootID, revision: .max)
        XCTAssertThrowsError(try FileReceipt(
            command: .promote(maximumRevisionFile, expectedRevision: .max),
            authorization: fileScope,
            outcome: .promoted(maximumRevisionFile),
            at: fixture.now
        ))
        XCTAssertThrowsError(try ProtectedFileCommand.promote(file, expectedRevision: 2).validate(authorization: fileScope, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let wrongRoot = try fixture.fileScope(rootID: fixture.uuid(31), actions: [.read])
        XCTAssertThrowsError(try ProtectedFileCommand.read(file, leaseDeadline: fixture.deadline).validate(authorization: wrongRoot, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }
        let readOnly = try fixture.fileScope(actions: [.read])
        XCTAssertThrowsError(try stageCommand.validate(authorization: readOnly, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
        XCTAssertThrowsError(try stageCommand.validate(authorization: fileScope, at: fileScope.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let readDeadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 150))
        let readCommand = ProtectedFileCommand.read(file, leaseDeadline: readDeadline)
        let tooLongLease = try ProtectedFileReadLease(
            id: fixture.uuid(32),
            file: file,
            deadline: fixture.deadline,
            issuedAt: fixture.now
        )
        XCTAssertThrowsError(try FileReceipt(
            command: readCommand,
            authorization: fileScope,
            outcome: .readLease(tooLongLease),
            at: fixture.now
        ))
        let substitutedFile = try ProtectedFileReference(
            id: fixture.uuid(36),
            rootID: file.rootID,
            owner: file.owner,
            operation: file.operation,
            scope: file.scope,
            generations: file.generations,
            digest: file.digest,
            byteCount: file.byteCount,
            revision: file.revision
        )
        let substitutedLease = try ProtectedFileReadLease(
            id: fixture.uuid(37),
            file: substitutedFile,
            deadline: readDeadline,
            issuedAt: fixture.now
        )
        XCTAssertThrowsError(try FileReceipt(
            command: readCommand,
            authorization: fileScope,
            outcome: .readLease(substitutedLease),
            at: fixture.now
        ))
        requireSendable(ProtectedFileReference.self)
        requireSendable(ProtectedFileReadLease.self)
    }

    func testJournalUsesReducerCommittedEventsAndKeepsUnknownOutcomeUnknown() throws {
        let fixture = try Fixture()
        let plan = try fixture.operationPlan(kind: .backup)
        let initial = try OperationSnapshot(plan: plan, attemptID: fixture.operation.attemptID)
        let command = JournalCommand.admit(plan: plan, initialSnapshot: initial)
        XCTAssertNoThrow(try command.validate(owner: .backups, at: fixture.now))
        XCTAssertThrowsError(try command.validate(owner: .artifacts, at: fixture.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .userRejected)
        }

        let cancellation = OperationEvent(
            operationID: initial.operationID,
            attemptID: initial.attemptID,
            expectedRevision: initial.revision,
            payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart)
        )
        let committed = try OperationReducer().reduce(initial, cancellation)
        let transition = JournalCommand.transition(before: initial, event: cancellation, committedSnapshot: committed)
        XCTAssertNoThrow(try transition.validate(owner: .backups, at: fixture.now))
        XCTAssertThrowsError(try JournalCommand.transition(
            before: initial,
            event: cancellation,
            committedSnapshot: initial
        ).validate(owner: .backups, at: fixture.now))

        let envelope = try CommittedOperationEvent(before: initial, event: cancellation, committedSnapshot: committed)
        XCTAssertEqual(envelope.owner, .backups)
        XCTAssertEqual(envelope.operationID, initial.operationID)
        let unknown = try JournalReceipt(
            command: transition,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .unknown(fixture.failure(.unknownOutcome, certainty: .unknown, operation: fixture.operation))
        )
        XCTAssertEqual(unknown.certainty, .unknown)
        XCTAssertEqual(fixture.failure(.unknownOutcome, certainty: .unknown, operation: fixture.operation).retry, .afterReconciliation)
        XCTAssertEqual(fixture.failure(.unknownOutcome, certainty: .unknown, operation: fixture.operation).recoveryAction, .reconcileEffect)
        XCTAssertFalse(String(describing: unknown).contains(fixture.operation.operationID.rawValue.uuidString))
        let mismatchedAttemptOperation = OperationIdentity(
            operationID: fixture.operation.operationID,
            attemptID: AttemptID(rawValue: fixture.uuid(50)),
            requestID: fixture.operation.requestID
        )
        XCTAssertThrowsError(try JournalReceipt(
            command: transition,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .unknown(fixture.failure(
                .unknownOutcome,
                certainty: .unknown,
                operation: mismatchedAttemptOperation
            ))
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        let otherAttempt = AttemptID(rawValue: fixture.uuid(39))
        let otherInitial = try OperationSnapshot(plan: plan, attemptID: otherAttempt)
        let otherEvent = OperationEvent(
            operationID: otherInitial.operationID,
            attemptID: otherAttempt,
            expectedRevision: otherInitial.revision,
            payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart)
        )
        let otherCommitted = try OperationReducer().reduce(otherInitial, otherEvent)
        let otherEnvelope = try CommittedOperationEvent(before: otherInitial, event: otherEvent, committedSnapshot: otherCommitted)
        XCTAssertThrowsError(try JournalReceipt(
            command: transition,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .transitioned(otherEnvelope)
        ))
        let sameInstallationWrongAccount = try Scope(
            installationID: fixture.installationID,
            accountID: AccountID(rawValue: fixture.uuid(38))
        )
        XCTAssertThrowsError(try JournalReceipt(
            command: transition,
            owner: .backups,
            revision: fixture.revision(scope: sameInstallationWrongAccount),
            outcome: .transitioned(envelope)
        ))
        XCTAssertFalse(isCodable(JournalCommand.self))
        requireSendable(JournalCommand.self)
        requireSendable(JournalReceipt.self)

        let bearerProof = Data(repeating: 0xA5, count: 32)
        let capability = try ParentLockCapability(proof: bearerProof)
        XCTAssertEqual(capability.description, "ParentLockCapability(<redacted>)")
        XCTAssertEqual(capability.debugDescription, capability.description)
        XCTAssertFalse(capability.description.contains("A5"))
        XCTAssertFalse(isCodable(ParentLockCapability.self))
        requireSendable(ParentLockCapability.self)
        XCTAssertThrowsError(try ParentLockCapability(proof: Data(repeating: 0xA5, count: 31)))
    }

    func testJournalDuplicateRequiresExactAdmissionPlanAndMatchingStoreRevisionContext() throws {
        let fixture = try Fixture()
        let plan = try fixture.operationPlan(kind: .backup)
        let initial = try OperationSnapshot(plan: plan, attemptID: fixture.operation.attemptID)
        let command = JournalCommand.admit(plan: plan, initialSnapshot: initial)

        let duplicate = try JournalReceipt(
            command: command,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(initial)
        )
        XCTAssertEqual(duplicate.certainty, .confirmed)

        let retriedInitial = try OperationSnapshot(
            plan: plan,
            attemptID: AttemptID(rawValue: fixture.uuid(57))
        )
        let retryAdmission = JournalCommand.admit(plan: plan, initialSnapshot: retriedInitial)
        let duplicateAfterAttemptChange = try JournalReceipt(
            command: retryAdmission,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(initial)
        )
        XCTAssertEqual(duplicateAfterAttemptChange.certainty, .confirmed)

        XCTAssertThrowsError(try JournalReceipt(
            command: command,
            owner: .artifacts,
            revision: fixture.revision(),
            outcome: .duplicate(initial)
        ))

        let baseRevision = try fixture.revision()
        let wrongGenerationRevision = try StoreRevision(
            schemaID: baseRevision.schemaID,
            schemaVersion: baseRevision.schemaVersion,
            scope: plan.context.scope,
            generations: ContextGenerations(account: AccountGeneration(rawValue: 99)),
            value: baseRevision.value
        )
        XCTAssertThrowsError(try JournalReceipt(
            command: command,
            owner: .backups,
            revision: wrongGenerationRevision,
            outcome: .duplicate(initial)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let incompatiblePlan = try OperationPlan(
            kind: plan.kind,
            context: plan.context,
            requestID: RequestID(rawValue: fixture.uuid(47)),
            version: plan.version,
            deadline: plan.deadline
        )
        let incompatibleSnapshot = try OperationSnapshot(
            plan: incompatiblePlan,
            attemptID: fixture.operation.attemptID
        )
        XCTAssertThrowsError(try JournalReceipt(
            command: command,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(incompatibleSnapshot)
        ))

        XCTAssertThrowsError(try JournalReceipt(
            command: command,
            owner: .backups,
            revision: fixture.revision(scope: fixture.otherScope),
            outcome: .duplicate(initial)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let cancellation = OperationEvent(
            operationID: initial.operationID,
            attemptID: initial.attemptID,
            expectedRevision: initial.revision,
            payload: .transition(to: .cancelled, evidence: .cancelledBeforeStart)
        )
        let committed = try OperationReducer().reduce(initial, cancellation)
        let transition = JournalCommand.transition(before: initial, event: cancellation, committedSnapshot: committed)
        XCTAssertThrowsError(try JournalReceipt(
            command: transition,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(committed)
        ))

        let duplicateAfterTerminalCommit = try JournalReceipt(
            command: command,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(committed)
        )
        XCTAssertEqual(duplicateAfterTerminalCommit.certainty, .confirmed)

        let reducer = OperationReducer()
        let queued = try reducer.reduce(initial, OperationEvent(
            operationID: initial.operationID,
            attemptID: initial.attemptID,
            expectedRevision: initial.revision,
            payload: .transition(
                to: .queued,
                evidence: .planAdmitted(OperationPlanAdmissionEvidence(
                    requestID: plan.requestID,
                    version: plan.version,
                    disposition: .accepted,
                    at: fixture.now
                ))
            )
        ))
        let running = try reducer.reduce(queued, OperationEvent(
            operationID: queued.operationID,
            attemptID: queued.attemptID,
            expectedRevision: queued.revision,
            payload: .transition(
                to: .running,
                evidence: .readiness(OperationReadinessEvidence(
                    dependencies: .satisfied,
                    conflictLock: .satisfied,
                    preconditions: .satisfied,
                    currentGenerations: queued.generations,
                    at: fixture.now
                ))
            )
        ))
        let effectIntent = OperationEffectIntent(
            operationID: running.operationID,
            effectID: EffectID(rawValue: fixture.uuid(58)),
            attemptID: running.attemptID,
            planVersion: plan.version,
            kind: .backupTransfer,
            scope: running.scope,
            generations: running.generations,
            subjectIDs: [],
            deadline: plan.deadline,
            requiresObservation: true
        )
        let intended = try reducer.reduce(running, OperationEvent(
            operationID: running.operationID,
            attemptID: running.attemptID,
            expectedRevision: running.revision,
            payload: .effectIntended(effectIntent, at: fixture.now)
        ))
        let submitted = try reducer.reduce(intended, OperationEvent(
            operationID: intended.operationID,
            attemptID: intended.attemptID,
            expectedRevision: intended.revision,
            payload: .effectSubmitted(
                effectID: effectIntent.effectID,
                attemptID: intended.attemptID,
                at: fixture.now
            )
        ))
        let duplicateWithUnknownEffect = try JournalReceipt(
            command: command,
            owner: .backups,
            revision: fixture.revision(),
            outcome: .duplicate(submitted)
        )
        guard case .duplicate(let existingSnapshot) = duplicateWithUnknownEffect.outcome else {
            return XCTFail("Exact duplicate admission must return the existing operation snapshot.")
        }
        XCTAssertEqual(duplicateWithUnknownEffect.certainty, .confirmed, "The receipt confirms admission deduplication only.")
        XCTAssertEqual(existingSnapshot.effectCertainty, .unknown)
        XCTAssertTrue(existingSnapshot.hasUnresolvedEffects)
    }

    func testMigrationRequiresCompatibleEvidenceAndPreservesLastGoodRevisionOnFailure() throws {
        let fixture = try Fixture()
        let source = try fixture.schema(version: 1, minimumReadable: 1)
        let destination = try fixture.schema(version: 2, minimumReadable: 1, id: source.id)
        let revision = try fixture.revision(schema: source, value: 8)
        let prerequisites: Set<MigrationPrerequisite> = [.sourceIntegrity, .destinationCompatibility, .mappingValidation, .lastGoodRecovery]
        let plan = try MigrationPlan(
            id: fixture.uuid(40),
            source: source,
            destination: destination,
            expectedRevision: revision,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            requiredPrerequisites: prerequisites
        )
        XCTAssertNoThrow(try plan.validate(at: fixture.now))
        XCTAssertThrowsError(try plan.validate(at: fixture.deadline.instant)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let evidence = try MigrationEvidence(
            verifiedPrerequisites: prerequisites,
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        let nextRevision = try StoreRevision(
            schemaID: destination.id,
            schemaVersion: destination.version,
            scope: fixture.scope,
            generations: fixture.generations,
            value: 9
        )
        let completed = try MigrationReceipt(plan: plan, outcome: .completed(nextRevision, evidence))
        XCTAssertEqual(completed.certainty, .confirmed)
        XCTAssertThrowsError(try MigrationReceipt(plan: plan, outcome: .completed(nextRevision, try MigrationEvidence(
            verifiedPrerequisites: [.sourceIntegrity],
            evidence: RedactedEvidence(level: .independentlyObserved)
        ))))

        let interrupted = try MigrationReceipt(
            plan: plan,
            outcome: .interrupted(fixture.failure(.partialEffect, certainty: .partial), lastGoodRevision: revision)
        )
        XCTAssertEqual(interrupted.sourceRevision, revision)
        XCTAssertEqual(interrupted.certainty, .partial)
        XCTAssertThrowsError(try MigrationReceipt(
            plan: plan,
            outcome: .interrupted(fixture.failure(.persistenceFailure), lastGoodRevision: revision)
        ))
        let unknown = try MigrationReceipt(
            plan: plan,
            outcome: .unknown(fixture.failure(.unknownOutcome, certainty: .unknown), lastGoodRevision: revision)
        )
        XCTAssertEqual(unknown.certainty, .unknown)
        requireSendable(MigrationPlan.self)
        requireSendable(MigrationReceipt.self)
    }

    func testMigrationVersionBoundaryRejectsNonAdvancingMaximumSchema() throws {
        let fixture = try Fixture()
        let maximumSchema = try fixture.schema(version: .max, minimumReadable: 1)
        let revision = try fixture.revision(schema: maximumSchema)
        let nonAdvancingDestination = try fixture.schema(
            version: .max,
            minimumReadable: .max,
            id: maximumSchema.id
        )

        XCTAssertThrowsError(try MigrationPlan(
            id: fixture.uuid(48),
            source: maximumSchema,
            destination: nonAdvancingDestination,
            expectedRevision: revision,
            scope: fixture.scope,
            generations: fixture.generations,
            deadline: fixture.deadline,
            requiredPrerequisites: [.sourceIntegrity]
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .invalidInput)
        }
    }

    func testTransferPromotionRequiresMatchingOwnerApprovalsAndCommittedProtectedReceipts() throws {
        let transfer = TransferFixture()
        let promotion = try transfer.promotion()
        XCTAssertNoThrow(try promotion.validate(at: transfer.now))
        XCTAssertFalse(String(describing: promotion).contains(transfer.accountEmail))
        XCTAssertFalse(isCodable(TransferPromotion.self))

        func makePromotion(using provider: OwnerApprovedProviderBatch) throws -> TransferPromotion {
            try TransferPromotion(
                operation: transfer.operation,
                destinationScope: transfer.scope,
                destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
                protectedInput: transfer.protectedInput,
                account: transfer.accountBatch,
                provider: provider,
                identity: transfer.identityBatch,
                requiredVaultReceipts: transfer.vaultReceipts
            )
        }

        let provider = try transfer.providerBatch
        let expiredProviderCandidate = try AnisetteTransferCandidate(
            id: provider.candidateID,
            revision: provider.candidateRevision,
            operation: provider.operation,
            source: provider.source,
            destinationScope: provider.destinationScope,
            expectedDestinationRevision: provider.expectedDestinationRevision,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 200))
        )
        let expiredProviderApproval = try OwnerApprovedProviderBatch(
            id: provider.id,
            approvalID: provider.approvalID,
            candidate: expiredProviderCandidate,
            destinationState: provider.destinationState,
            stagedAt: transfer.now
        )
        XCTAssertThrowsError(try makePromotion(using: expiredProviderApproval).validate(
            at: MonotonicInstant(uptimeNanoseconds: 200)
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }

        let futureStagedApproval = try OwnerApprovedProviderBatch(
            id: provider.id,
            approvalID: provider.approvalID,
            candidate: AnisetteTransferCandidate(
                id: provider.candidateID,
                revision: provider.candidateRevision,
                operation: provider.operation,
                source: provider.source,
                destinationScope: provider.destinationScope,
                expectedDestinationRevision: provider.expectedDestinationRevision,
                deadline: transfer.deadline
            ),
            destinationState: provider.destinationState,
            stagedAt: MonotonicInstant(uptimeNanoseconds: 200)
        )
        XCTAssertThrowsError(try makePromotion(using: futureStagedApproval).validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        XCTAssertThrowsError(try TransferPromotion(
            operation: transfer.otherOperation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: transfer.accountBatch,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: transfer.vaultReceipts
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        XCTAssertThrowsError(try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: ContextGenerations(account: AccountGeneration(rawValue: 999), session: transfer.generations.session, team: transfer.generations.team),
            expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: transfer.accountBatch,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: transfer.vaultReceipts
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }
        let missingReceipt = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: transfer.accountBatch,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: Array(transfer.vaultReceipts.dropLast())
        )
        XCTAssertThrowsError(try missingReceipt.validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }

        let account = try transfer.accountBatch
        let mismatchedAccountApproval = try OwnerApprovedAccountBatch(
            id: account.id,
            candidateID: account.candidateID,
            candidateRevision: account.candidateRevision,
            operation: transfer.otherOperation,
            scope: account.scope,
            account: account.account,
            memberships: account.memberships,
            expectedAccountRevision: account.expectedAccountRevision,
            stagedMaterial: account.stagedMaterial,
            deadline: account.deadline
        )
        XCTAssertThrowsError(try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: mismatchedAccountApproval,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: transfer.vaultReceipts
        )) {
            XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
        }

        let stagedReference = account.stagedMaterial
        let substitutedReference = SecretRef(
            id: transfer.uuid(122),
            owner: stagedReference.owner,
            purpose: stagedReference.purpose,
            scope: stagedReference.scope,
            generations: stagedReference.generations,
            protectionClass: stagedReference.protectionClass
        )
        let substitutedInput = SecretInput(
            id: substitutedReference.id,
            issuer: .appPresentation,
            intendedConsumer: substitutedReference.owner,
            purpose: substitutedReference.purpose,
            operation: transfer.operation,
            scope: substitutedReference.scope,
            generations: substitutedReference.generations,
            deadline: transfer.deadline
        )
        let substitutedReceipt = try VaultReceipt(
            command: .store(substitutedInput, protectionClass: substitutedReference.protectionClass),
            owner: substitutedReference.owner,
            outcome: .stored(substitutedReference)
        )
        let substitutedPromotion = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: account,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: [substitutedReceipt, transfer.vaultReceipts[1]]
        )
        XCTAssertThrowsError(try substitutedPromotion.validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
            XCTAssertFalse(String(describing: $0).contains(transfer.accountEmail))
        }

        let unknownFailure = Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .unknownOutcome,
                phase: .committing,
                retry: .afterReconciliation,
                effectCertainty: .unknown,
                recoveryAction: .reconcileEffect
            ),
            operationID: transfer.operation.operationID,
            attemptID: transfer.operation.attemptID
        )
        let unknownReceipt = try VaultReceipt(
            command: .store(
                SecretInput(
                    id: stagedReference.id,
                    issuer: .appPresentation,
                    intendedConsumer: stagedReference.owner,
                    purpose: stagedReference.purpose,
                    operation: transfer.operation,
                    scope: stagedReference.scope,
                    generations: stagedReference.generations,
                    deadline: transfer.deadline
                ),
                protectionClass: stagedReference.protectionClass
            ),
            owner: stagedReference.owner,
            outcome: .unknown(unknownFailure)
        )
        let fileRoot = transfer.uuid(123)
        let fileScope = try FileScope(
            rootID: fileRoot,
            owner: .accountTransfer,
            operation: transfer.operation,
            scope: transfer.scope,
            generations: transfer.generations,
            allowedActions: [.rename],
            deadline: transfer.deadline
        )
        let stagedFile = try ProtectedFileReference(
            id: transfer.uuid(124),
            rootID: fileRoot,
            owner: .accountTransfer,
            operation: transfer.operation,
            scope: transfer.scope,
            generations: transfer.generations,
            digest: transfer.digest("a"),
            byteCount: 16,
            revision: 1
        )
        let promotedFile = try ProtectedFileReference(
            id: stagedFile.id,
            rootID: stagedFile.rootID,
            owner: stagedFile.owner,
            operation: stagedFile.operation,
            scope: stagedFile.scope,
            generations: stagedFile.generations,
            digest: stagedFile.digest,
            byteCount: stagedFile.byteCount,
            revision: 2
        )
        func fileReference(
            id: UInt8,
            operation: OperationIdentity,
            scope: Scope,
            generations: ContextGenerations
        ) throws -> ProtectedFileReference {
            try ProtectedFileReference(
                id: transfer.uuid(id),
                rootID: fileRoot,
                owner: .accountTransfer,
                operation: operation,
                scope: scope,
                generations: generations,
                digest: transfer.digest("a"),
                byteCount: 16,
                revision: 1
            )
        }
        let mismatchedFileReferences = [
            try fileReference(
                id: 126,
                operation: transfer.operation,
                scope: Scope(installationID: transfer.installationID, accountID: AccountID(rawValue: transfer.uuid(127))),
                generations: transfer.generations
            ),
            try fileReference(
                id: 128,
                operation: transfer.operation,
                scope: transfer.scope,
                generations: ContextGenerations(
                    account: AccountGeneration(rawValue: 999),
                    session: transfer.generations.session,
                    team: transfer.generations.team
                )
            ),
            try fileReference(id: 129, operation: transfer.otherOperation, scope: transfer.scope, generations: transfer.generations)
        ]
        for reference in mismatchedFileReferences {
            XCTAssertThrowsError(try TransferPromotion(
                operation: transfer.operation,
                destinationScope: transfer.scope,
                destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
                protectedInput: transfer.protectedInput,
                account: account,
                provider: transfer.providerBatch,
                identity: transfer.identityBatch,
                requiredVaultReceipts: transfer.vaultReceipts,
                requiredFileReferences: [reference]
            )) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }
        let filePromotionCommand = ProtectedFileCommand.promote(stagedFile, expectedRevision: 1)
        let confirmedFileReceipt = try FileReceipt(
            command: filePromotionCommand,
            authorization: fileScope,
            outcome: .promoted(promotedFile),
            at: transfer.now
        )
        let confirmedFilePromotion = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: account,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: transfer.vaultReceipts,
            requiredFileReferences: [promotedFile],
            requiredFileReceipts: [confirmedFileReceipt]
        )
        XCTAssertNoThrow(try confirmedFilePromotion.validate(at: transfer.now))
        let unknownFileReceipt = try FileReceipt(
            command: filePromotionCommand,
            authorization: fileScope,
            outcome: .unknown(unknownFailure),
            at: transfer.now
        )
        let unconfirmedFilePromotion = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: account,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: transfer.vaultReceipts,
            requiredFileReferences: [promotedFile],
            requiredFileReceipts: [unknownFileReceipt]
        )
        XCTAssertThrowsError(try unconfirmedFilePromotion.validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        let unconfirmedPromotion = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: account,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: [unknownReceipt, transfer.vaultReceipts[1]]
        )
        XCTAssertThrowsError(try unconfirmedPromotion.validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        let extraUnknownReceiptPromotion = try TransferPromotion(
            operation: transfer.operation,
            destinationScope: transfer.scope,
            destinationGenerations: transfer.generations,
                expectedStoreRevision: try transfer.expectedStoreRevision,
            protectedInput: transfer.protectedInput,
            account: account,
            provider: transfer.providerBatch,
            identity: transfer.identityBatch,
            requiredVaultReceipts: [transfer.vaultReceipts[0], transfer.vaultReceipts[1], unknownReceipt]
        )
        XCTAssertThrowsError(try extraUnknownReceiptPromotion.validate(at: transfer.now)) {
            XCTAssertEqual(($0 as? Failure)?.code, .invariantViolation)
        }
        requireSendable(OwnerApprovedAccountBatch.self)
        requireSendable(OwnerApprovedProviderBatch.self)
        requireSendable(OwnerApprovedIdentityBatch.self)
    }

    func testExternalFakeImplementsAndExercisesAllSixPortOperations() async throws {
        let fixture = try Fixture()
        let schema = try fixture.schema()
        let revision = try fixture.revision(schema: schema)
        let port: any PersistenceSecurityPort = SyntheticPersistencePort(schema: schema, revision: revision, now: fixture.now)

        let opened = try await port.open(schema)
        XCTAssertEqual(opened.revision, revision)
        let plan = try fixture.mutationPlan(owner: .artifacts, mutations: [.upsert(.artifact(try fixture.artifact()))])
        let batch = OwnerMutationBatch.ownerChanges(plan)
        let committed = try await port.commit(batch, expectedRevision: revision)
        XCTAssertEqual(committed.resultingRevision, try revision.successor())

        let input = fixture.secretInput(owner: .accounts, purpose: .accountCredential)
        let vaultScope = try fixture.vaultScope(owner: .accounts, actions: [.store], purposes: [.accountCredential])
        let vaultReceipt = try await port.vault(.store(input, protectionClass: .accountCredential), authorization: vaultScope)
        XCTAssertEqual(vaultReceipt.certainty, .confirmed)

        let fileScope = try fixture.fileScope(actions: [.write])
        let stage = try ProtectedFileStage(
            id: fixture.uuid(70),
            source: .artifact(try fixture.artifact()),
            operation: fixture.operation,
            scope: fixture.scope,
            generations: fixture.generations,
            digest: fixture.digest("a"),
            byteCount: 16,
            deadline: fixture.deadline
        )
        let fileReceipt = try await port.files(.stage(stage), authorization: fileScope)
        XCTAssertEqual(fileReceipt.certainty, .confirmed)

        let read = JournalCommand.read(
            fixture.operation.operationID,
            scope: fixture.scope,
            generations: fixture.generations,
            after: EventSequence(rawValue: 0)
        )
        do {
            _ = try await port.journal(read, owner: .backups)
            XCTFail("An unknown operation read must fail without a nil-snapshot receipt.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .invalidInput)
            XCTAssertNil(failure.operationID)
            XCTAssertNil(failure.scope)
        }

        let migration = try fixture.migrationPlan(schema: schema, revision: revision)
        let migrationReceipt = try await port.migrate(migration)
        XCTAssertEqual(migrationReceipt.certainty, .confirmed)
        requireSendable(PersistenceSecurityPort.self)
    }
}

private struct Fixture {
    let installationID = InstallationID(rawValue: Self.deterministicUUID(1))
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Self.deterministicUUID(2)),
        attemptID: AttemptID(rawValue: Self.deterministicUUID(3)),
        requestID: RequestID(rawValue: Self.deterministicUUID(4))
    )
    let accountID = AccountID(rawValue: Self.deterministicUUID(5))
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 300))
    let expiry = MonotonicInstant(uptimeNanoseconds: 300)
    let scope: Scope
    let otherScope: Scope
    let generations = ContextGenerations()

    init() throws {
        scope = try Scope(installationID: installationID, accountID: accountID)
        otherScope = try Scope(
            installationID: InstallationID(rawValue: Self.deterministicUUID(6)),
            accountID: accountID
        )
    }

    static func deterministicUUID(_ value: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
    }

    func uuid(_ value: UInt8) -> UUID { Self.deterministicUUID(value) }

    func schema(version: UInt32 = 1, minimumReadable: UInt32 = 1, id: StoreSchemaID? = nil) throws -> StoreSchema {
        try StoreSchema(id: id ?? StoreSchemaID(rawValue: uuid(10)), version: version, minimumReadableVersion: minimumReadable)
    }

    func revision(schema: StoreSchema? = nil, scope: Scope? = nil, value: UInt64 = 0) throws -> StoreRevision {
        let schema = try schema ?? self.schema()
        return try StoreRevision(
            schemaID: schema.id,
            schemaVersion: schema.version,
            scope: scope ?? self.scope,
            generations: generations,
            value: value
        )
    }

    func digest(_ character: String) -> SHA256Digest {
        try! SHA256Digest(hex: String(repeating: character, count: 64))
    }

    func artifact() throws -> ArtifactRef {
        try ArtifactRef(
            id: ArtifactID(digest: ArtifactContentDigest(digest: digest("a")), kind: ArtifactKindID(rawValue: "synthetic")),
            byteCount: 16,
            storageReferenceID: uuid(11)
        )
    }

    func mutationPlan(owner: StoreOwner, mutations: [OwnerStoreMutation]) throws -> OwnerMutationPlan {
        try OwnerMutationPlan(
            id: uuid(12),
            owner: owner,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline,
            mutations: mutations
        )
    }

    func vaultScope(
        owner: ProtectedValueOwner,
        generations: ContextGenerations? = nil,
        actions: Set<VaultAction>,
        purposes: Set<ProtectedValuePurpose>
    ) throws -> VaultScope {
        try VaultScope(
            owner: owner,
            operation: operation,
            scope: scope,
            generations: generations ?? self.generations,
            allowedActions: actions,
            allowedPurposes: purposes,
            deadline: deadline
        )
    }

    func secretInput(owner: ProtectedValueOwner, purpose: ProtectedValuePurpose) -> SecretInput {
        SecretInput(
            id: uuid(13),
            issuer: .appPresentation,
            intendedConsumer: owner,
            purpose: purpose,
            operation: operation,
            scope: scope,
            generations: generations,
            deadline: deadline
        )
    }

    func secretReference(
        owner: ProtectedValueOwner,
        purpose: ProtectedValuePurpose,
        protectionClass: SecretProtectionClass
    ) -> SecretRef {
        SecretRef(
            id: uuid(14),
            owner: owner,
            purpose: purpose,
            scope: scope,
            generations: generations,
            protectionClass: protectionClass
        )
    }

    func fileScope(rootID: UUID? = nil, actions: Set<FileAction>) throws -> FileScope {
        try FileScope(
            rootID: rootID ?? uuid(15),
            owner: .backup,
            operation: operation,
            scope: scope,
            generations: generations,
            allowedActions: actions,
            deadline: deadline
        )
    }

    func file(rootID: UUID, revision: UInt64) throws -> ProtectedFileReference {
        try ProtectedFileReference(
            id: uuid(16),
            rootID: rootID,
            owner: .backup,
            operation: operation,
            scope: scope,
            generations: generations,
            digest: digest("a"),
            byteCount: 16,
            revision: revision
        )
    }

    func failure(
        _ code: FailureCode,
        certainty: EffectCertainty = .unavailable,
        operation: OperationIdentity? = nil,
        attemptID: AttemptID? = nil
    ) -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: code,
                phase: .committing,
                retry: code == .unknownOutcome ? .afterReconciliation : .never,
                effectCertainty: certainty,
                recoveryAction: code == .unknownOutcome ? .reconcileEffect : .none
            ),
            operationID: operation?.operationID,
            attemptID: attemptID ?? operation?.attemptID
        )
    }

    func operationPlan(kind: OperationKind) throws -> OperationPlan {
        let context = try FrozenContext(
            operationID: operation.operationID,
            scope: scope,
            configurationRevision: ConfigurationRevision(rawValue: 1),
            generations: generations,
            deadline: OperationDeadline(instant: Date(timeIntervalSince1970: 1_700_000_300)),
            interactionPolicy: .foreground
        )
        return try OperationPlan(
            kind: kind,
            context: context,
            requestID: operation.requestID!,
            version: OperationPlanVersion(revision: 1, digest: digest("d")),
            deadline: deadline
        )
    }

    func migrationPlan(schema: StoreSchema, revision: StoreRevision) throws -> MigrationPlan {
        let destination = try StoreSchema(id: schema.id, version: schema.version + 1, minimumReadableVersion: schema.version)
        return try MigrationPlan(
            id: uuid(17),
            source: schema,
            destination: destination,
            expectedRevision: revision,
            scope: scope,
            generations: generations,
            deadline: deadline,
            requiredPrerequisites: [.sourceIntegrity, .destinationCompatibility, .mappingValidation, .lastGoodRecovery]
        )
    }
}

private struct TransferFixture {
    let installationID = InstallationID(rawValue: Fixture.deterministicUUID(101))
    let accountID = AccountID(rawValue: Fixture.deterministicUUID(102))
    let teamID = AppleTeamID(rawValue: "TEAM-SYNTHETIC")
    let operation = OperationIdentity(
        operationID: OperationID(rawValue: Fixture.deterministicUUID(103)),
        attemptID: AttemptID(rawValue: Fixture.deterministicUUID(104)),
        requestID: RequestID(rawValue: Fixture.deterministicUUID(105))
    )
    let otherOperation = OperationIdentity(
        operationID: OperationID(rawValue: Fixture.deterministicUUID(103)),
        attemptID: AttemptID(rawValue: Fixture.deterministicUUID(106)),
        requestID: RequestID(rawValue: Fixture.deterministicUUID(105))
    )
    let generations = ContextGenerations(
        account: AccountGeneration(rawValue: 7),
        team: TeamGeneration(rawValue: 9)
    )
    let accountApprovalGenerations = ContextGenerations(
        account: AccountGeneration(rawValue: 7),
        session: SessionGeneration(rawValue: 8),
        team: TeamGeneration(rawValue: 9)
    )
    let now = MonotonicInstant(uptimeNanoseconds: 100)
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 900))
    let accountEmail = "synthetic@example.invalid"

    var expectedStoreRevision: StoreRevision {
        get throws {
            try StoreRevision(
                schemaID: StoreSchemaID(rawValue: uuid(126)),
                schemaVersion: 1,
                scope: scope,
                generations: generations,
                value: 0
            )
        }
    }

    var scope: Scope { get throws { try Scope(installationID: installationID, accountID: accountID, teamID: teamID) } }
    var accountTeam: AccountTeamKey { AccountTeamKey(accountID: accountID, appleTeamID: teamID) }

    var providerDestinationScope: ProviderScope {
        ProviderScope(
            installationID: installationID,
            owner: .account(accountID),
            revision: ProviderRevision(
                providerID: ProviderID(rawValue: "synthetic-provider"),
                configurationRevision: ProviderConfigurationRevision(rawValue: 2),
                generation: ProviderGeneration(rawValue: 2)
            )
        )
    }

    var providerDestinationReference: SecretRef {
        get throws {
            SecretRef(
                id: uuid(124),
                owner: .anisette,
                purpose: .providerState,
                scope: try providerDestinationScope.protectedStorageScope(),
                generations: generations,
                protectionClass: .providerState
            )
        }
    }

    var destinationProviderState: ProviderStateSnapshot {
        get throws {
            try ProviderStateSnapshot(
                stateID: ProviderStateID(rawValue: uuid(123)),
                scope: providerDestinationScope,
                revision: ProviderStateRevision(rawValue: 1),
                provisioningStatus: .ready,
                adiIdentifierReference: nil,
                adiBlobReference: providerDestinationReference,
                libraryManifestDigest: nil,
                protectedGenerations: generations
            )
        }
    }

    func uuid(_ value: UInt8) -> UUID { Fixture.deterministicUUID(value) }

    func digest(_ character: String) -> SHA256Digest {
        try! SHA256Digest(hex: String(repeating: character, count: 64))
    }

    func secret(_ id: UInt8, owner: ProtectedValueOwner, purpose: ProtectedValuePurpose, protection: SecretProtectionClass) throws -> SecretRef {
        SecretRef(id: uuid(id), owner: owner, purpose: purpose, scope: try scope, generations: generations, protectionClass: protection)
    }

    var accountBatch: OwnerApprovedAccountBatch {
        get throws {
            let scoped = try AccountTeamScope(scope: scope, generations: accountApprovalGenerations)
            let staged = try SecretRef(
                id: uuid(107),
                owner: .accountTransfer,
                purpose: .accountTransfer,
                scope: scope,
                generations: accountApprovalGenerations,
                protectionClass: .transferMaterial
            )
            let candidate = AccountTransferCandidate(
                id: AccountTransferCandidateID(rawValue: uuid(108)),
                operation: operation,
                scope: scoped,
                revision: TransferCandidateRevision(rawValue: 1),
                emailLocator: try AccountEmailLocator(rawValue: accountEmail),
                claimedIdentity: nil,
                stagedMaterial: staged,
                deadline: deadline
            )
            let account = try AccountRecord(
                reference: AccountReference(
                    accountID: accountID,
                    revision: AccountRecordRevision(rawValue: 1),
                    generation: generations.account!
                ),
                installationID: installationID,
                emailLocator: try AccountEmailLocator(rawValue: accountEmail),
                displayName: "Synthetic account",
                verifiedIdentity: nil,
                status: .unverified,
                selectedMembership: nil,
                credentialReference: nil
            )
            return try OwnerApprovedAccountBatch(
                id: uuid(109),
                candidateID: candidate.id,
                candidateRevision: candidate.revision,
                operation: operation,
                scope: scoped,
                account: account,
                memberships: [],
                expectedAccountRevision: nil,
                stagedMaterial: staged,
                deadline: deadline
            )
        }
    }

    var providerBatch: OwnerApprovedProviderBatch {
        get throws {
            let sourceScope = ProviderScope(
                installationID: installationID,
                owner: .loginAttempt(operation.attemptID),
                revision: ProviderRevision(
                    providerID: ProviderID(rawValue: "synthetic-provider"),
                    configurationRevision: ProviderConfigurationRevision(rawValue: 1),
                    generation: ProviderGeneration(rawValue: 1)
                )
            )
            let destination = providerDestinationScope
            let sourceScopeValue = try sourceScope.protectedStorageScope()
            let sourceRef = SecretRef(
                id: uuid(110),
                owner: .anisette,
                purpose: .providerState,
                scope: sourceScopeValue,
                generations: ContextGenerations(),
                protectionClass: .providerState
            )
            let source = try ProviderStateSnapshot(
                stateID: ProviderStateID(rawValue: uuid(111)),
                scope: sourceScope,
                revision: ProviderStateRevision(rawValue: 1),
                provisioningStatus: .ready,
                adiIdentifierReference: nil,
                adiBlobReference: sourceRef,
                libraryManifestDigest: nil,
                protectedGenerations: ContextGenerations()
            )
            let candidate = try AnisetteTransferCandidate(
                id: uuid(112),
                revision: ProviderTransferCandidateRevision(rawValue: 1),
                operation: operation,
                source: source,
                destinationScope: destination,
                expectedDestinationRevision: nil,
                deadline: deadline
            )
            return try OwnerApprovedProviderBatch(
                id: uuid(113),
                approvalID: DecisionID(rawValue: uuid(114)),
                candidate: candidate,
                destinationState: destinationProviderState,
                stagedAt: now
            )
        }
    }

    var identityBatch: OwnerApprovedIdentityBatch {
        get throws {
            // M06 approval is bound to the live account session shared with M03. The exact
            // destination report uses durable generations and drops only that session value.
            let identityGenerations = accountApprovalGenerations
            let signingKey = SigningIdentityKey(
                certificateID: CertificateID(digest: digest("e")),
                keyID: KeyID(rawValue: uuid(115)),
                publicKeyFingerprint: PublicKeyFingerprint(digest: digest("f")),
                accountTeam: accountTeam
            )
            let stagedKey = try SecretRef(
                id: uuid(116),
                owner: .identities,
                purpose: .signingKey,
                scope: scope,
                generations: identityGenerations,
                protectionClass: .signingKey
            )
            let candidate = try IdentityCandidate(
                id: uuid(117),
                revision: IdentityCandidateRevision(rawValue: 1),
                operation: operation,
                scope: try scope,
                generations: identityGenerations,
                signingKey: signingKey,
                stagedKey: stagedKey,
                importEvidence: IdentityImportEvidence(inputDigest: digest("a"), risks: []),
                validity: CertificateValidity(
                    notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                    notAfter: Date(timeIntervalSince1970: 1_800_000_000)
                ),
                origin: .imported,
                deadline: deadline
            )
            let authorization = ImportAuthorization(
                authorizationID: uuid(118),
                decisionID: DecisionID(rawValue: uuid(119)),
                operation: operation,
                candidateID: candidate.id,
                candidateRevision: candidate.revision,
                scope: try scope,
                generations: identityGenerations,
                keyOwner: .team(accountTeam),
                explicitApproval: true,
                expectedIdentityRevision: try IdentityRevision(rawValue: 1),
                deadline: deadline
            )
            let validity = try CertificateValidity(
                notBefore: Date(timeIntervalSince1970: 1_700_000_000),
                notAfter: Date(timeIntervalSince1970: 1_900_000_000)
            )
            let report = try IdentityReport(
                identityID: IdentityID(rawValue: uuid(125)),
                signingKey: signingKey,
                keyOwner: .team(accountTeam),
                scope: scope,
                generations: generations,
                revision: try IdentityRevision(rawValue: 2),
                lifecycleStatus: .active,
                keyAvailability: .available,
                keyCorrespondence: .verified,
                certificate: try CertificateMetadata(
                    certificateID: signingKey.certificateID,
                    publicKeyFingerprint: signingKey.publicKeyFingerprint,
                    subject: nil,
                    issuer: nil,
                    teamClaim: accountTeam,
                    remoteCertificateID: nil,
                    validity: validity,
                    issuerTrust: .trusted,
                    revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
                ),
                profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
                observedAt: Date(timeIntervalSince1970: 1_750_000_000)
            )
            return try OwnerApprovedIdentityBatch(
                id: uuid(120),
                candidate: candidate,
                authorization: authorization,
                at: now,
                destinationReport: report
            )
        }
    }

    var protectedInput: ProtectedTransferInput {
        get throws {
            try ProtectedTransferInput(input: SecretInput(
                id: uuid(121),
                issuer: .appPresentation,
                intendedConsumer: .accountTransfer,
                purpose: .accountTransfer,
                operation: operation,
                scope: scope,
                generations: accountApprovalGenerations,
                deadline: deadline
            ))
        }
    }

    var vaultReceipts: [VaultReceipt] {
        get throws {
            let batches = [
                try accountBatch.stagedMaterial,
                try identityBatch.stagedKey,
                try providerDestinationReference
            ]
            return try batches.map { reference in
                let input = SecretInput(
                    id: reference.id,
                    issuer: .appPresentation,
                    intendedConsumer: reference.owner,
                    purpose: reference.purpose,
                    operation: operation,
                    scope: reference.scope,
                    generations: reference.generations,
                    deadline: deadline
                )
                let command = VaultCommand.store(input, protectionClass: reference.protectionClass)
                return try VaultReceipt(command: command, owner: reference.owner, outcome: .stored(reference))
            }
        }
    }

    func promotion() throws -> TransferPromotion {
        try TransferPromotion(
            operation: operation,
            destinationScope: scope,
            destinationGenerations: generations,
            expectedStoreRevision: expectedStoreRevision,
            protectedInput: protectedInput,
            account: accountBatch,
            provider: providerBatch,
            identity: identityBatch,
            requiredVaultReceipts: vaultReceipts
        )
    }
}

private struct SyntheticPersistencePort: PersistenceSecurityPort {
    let schema: StoreSchema
    let revision: StoreRevision
    let now: MonotonicInstant

    func open(_ schema: StoreSchema) async throws -> StoreReadiness {
        guard schema == self.schema else { return .unsupportedSchema(actualVersion: schema.version) }
        return .ready(revision)
    }

    func commit(_ batch: OwnerMutationBatch, expectedRevision: StoreRevision) async throws -> CommitReceipt {
        try batch.validate(expectedRevision: expectedRevision, at: now)
        return try CommitReceipt(batch: batch, expectedRevision: expectedRevision, resultingRevision: expectedRevision.successor(), disposition: .committed)
    }

    func vault(_ command: VaultCommand, authorization: VaultScope) async throws -> VaultReceipt {
        try command.validate(authorization: authorization, at: now)
        guard case .store(let input, let protectionClass) = command else { throw inputFailure() }
        let reference = SecretRef(
            id: input.id,
            owner: input.intendedConsumer,
            purpose: input.purpose,
            scope: input.scope,
            generations: input.generations,
            protectionClass: protectionClass
        )
        return try VaultReceipt(command: command, owner: authorization.owner, outcome: .stored(reference))
    }

    func files(_ command: ProtectedFileCommand, authorization: FileScope) async throws -> FileReceipt {
        try command.validate(authorization: authorization, at: now)
        guard case .stage(let stage) = command else { throw inputFailure() }
        let file = try ProtectedFileReference(
            id: stage.id,
            rootID: authorization.rootID,
            owner: authorization.owner,
            operation: stage.operation,
            scope: stage.scope,
            generations: stage.generations,
            digest: stage.digest,
            byteCount: stage.byteCount,
            revision: 1
        )
        return try FileReceipt(command: command, authorization: authorization, outcome: .staged(file), at: now)
    }

    func journal(_ command: JournalCommand, owner: OperationOwner) async throws -> JournalReceipt {
        try command.validate(owner: owner, at: now)
        throw inputFailure()
    }

    func migrate(_ plan: MigrationPlan) async throws -> MigrationReceipt {
        try plan.validate(at: now)
        let newRevision = try StoreRevision(
            schemaID: plan.destination.id,
            schemaVersion: plan.destination.version,
            scope: plan.scope,
            generations: plan.generations,
            value: plan.expectedRevision.value + 1
        )
        let evidence = try MigrationEvidence(
            verifiedPrerequisites: plan.requiredPrerequisites,
            evidence: RedactedEvidence(level: .independentlyObserved)
        )
        return try MigrationReceipt(plan: plan, outcome: .completed(newRevision, evidence))
    }

    private func inputFailure() -> Failure {
        Failure(
            classification: FailureClassification(
                domain: .persistence,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            )
        )
    }
}

private func requireSendable<T: Sendable>(_ type: T.Type) {}

private func isCodable<T>(_ type: T.Type) -> Bool {
    type is any Codable.Type
}

private actor TestCancellationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var hasEntered = false

    func suspend() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            hasEntered = true
            enteredContinuation?.resume()
            enteredContinuation = nil
        }
    }

    func waitForSuspension() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
