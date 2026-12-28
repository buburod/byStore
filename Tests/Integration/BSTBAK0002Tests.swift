@_spi(AccountTransfer) import ByStoreDomain
@_spi(AccountTransfer) import ByStoreWorkflows
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTBAK0002Tests: XCTestCase {
    func testIndependentSideStoreLegacyAndCurrentAliasesAuthenticate() throws {
        let context = try fixtureContext()
        let current = try open(Self.current, context: context)
        XCTAssertEqual(current.email.rawValue, "private-v2@example.invalid")
        XCTAssertEqual(current.applePassword, "synthetic Apple password")
        XCTAssertEqual(current.certificateData, Data([8, 1, 5]))
        XCTAssertEqual(current.certificatePassword, "synthetic P12 password")
        XCTAssertEqual(current.adiIdentifier, "private-adi-v2")
        XCTAssertEqual(current.adiBlob, "c3ludGhldGlj")
        let historical = try open(Self.historical, context: context)
        XCTAssertEqual(historical.email.rawValue, "private-v1@example.invalid")
        XCTAssertNil(historical.applePassword)
        XCTAssertEqual(historical.certificateData, Data([7, 0, 5]))
        XCTAssertNil(historical.certificatePassword)
        XCTAssertEqual(historical.adiIdentifier, "private-adi-v1")
        XCTAssertEqual(historical.adiBlob, current.adiBlob)
        let explicitEmpty = try open(Self.explicitEmptyCertificatePassword, context: context)
        XCTAssertEqual(explicitEmpty.certificatePassword, "")
        for printable in [String(describing: current), String(reflecting: current)] {
            XCTAssertFalse(printable.contains(current.email.rawValue))
            XCTAssertFalse(printable.contains("synthetic Apple password"))
            XCTAssertFalse(printable.contains("private-adi-v2"))
        }
    }

    func testLegacyWrongPasswordAndTamperingReturnRedactedIntegrityFailures() throws {
        let context = try fixtureContext()
        let input = try Self.container(Self.current)
        assertFailure(.integrityFailure) {
            _ = try BSTXCodec.openLegacyAccount(input, passwordUTF8: Data("incorrect file passphrase".utf8), context: context)
        }
        var changed = input
        changed[changed.index(before: changed.endIndex)] ^= 1
        assertFailure(.integrityFailure) {
            _ = try BSTXCodec.openLegacyAccount(changed, passwordUTF8: Self.password, context: context)
        }
    }

    func testLegacyConflictingAliasesDuplicateFieldsAndPlaintextAreRejected() throws {
        let context = try fixtureContext()
        for fixture in [Self.conflictingAlias, Self.duplicateField] {
            assertFailure(.invalidInput) { _ = try open(fixture, context: context) }
        }
        assertFailure(.invalidInput) {
            _ = try BSTXCodec.openLegacyAccount(Data(#"{"email":"private-v1@example.invalid"}"#.utf8),
                                                  passwordUTF8: Self.password, context: context)
        }
        assertFailure(.invalidInput) {
            _ = try BSTXCodec.openPayload(Self.container(Self.current), expectedKind: .account,
                                          passwordUTF8: Self.password, context: context)
        }
    }

    func testLegacyExpiredOrCancelledInputsFailBeforeOpening() async throws {
        let expired = try fixtureContext(deadline: 1)
        assertFailure(.deadlineExceeded) { _ = try open(Self.historical, context: expired) }
        let context = try fixtureContext()
        let input = try Self.container(Self.current)
        let cancelled = await Task { () -> Failure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try BSTXCodec.openLegacyAccount(input, passwordUTF8: Self.password, context: context)
                return nil
            } catch {
                return error as? Failure
            }
        }.value
        XCTAssertEqual(cancelled?.code, .cancelled)
        XCTAssertEqual(cancelled?.operationID, context.operation.operationID)
    }

    func testAccountOnlyBSTXKeepsExistingProviderAndIdentityAcrossReopen() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let predecessor = fixture.owner.coordinator(store)
        let prior = try await fixture.owner.stage(predecessor)
        _ = try await fixture.owner.resume(predecessor, prior.reference)
        let original = try await fixture.otherOwners(store)

        let workflow = try fixture.makeWorkflow(store, expectedAccountRevision: 1)
        let pending = try await workflow.stage(fixture.input, format: .bstxV1, decisions: Fixture.approve)
        XCTAssertEqual(pending.phase, .pending)
        let before = try await fixture.otherOwners(store)
        XCTAssertEqual(before, original)
        try await store.close()

        let reopened = try await fixture.open()
        let resumed = try fixture.makeWorkflow(reopened, expectedAccountRevision: 1)
        let separate = fixture.credential(issuer: .appPresentation)
        let published = try await resumed.publish(pending.reference, credential: separate,
            deadline: fixture.deadline, authenticationDecisions: Approver(), decisions: Fixture.approve)
        XCTAssertEqual(published.phase, .published)
        let after = try await fixture.otherOwners(reopened)
        let statistics = await fixture.trace.statistics
        let account = try await fixture.readAccount(reopened)
        XCTAssertEqual(after, original)
        XCTAssertEqual(account?.reference.revision.rawValue, 2)
        XCTAssertEqual(statistics.credentials, [separate])
        XCTAssertEqual(statistics.email, fixture.email)
        XCTAssertEqual(statistics.plannedSigningKeys, 0)
        XCTAssertEqual(fixture.keychain.secretReadCalls, 0)
        try await reopened.close()
    }

    func testIndependentlyEncryptedLegacyImportPublishesIncludedCredentialAndBothAssociations() async throws {
        let fixture = try Fixture(legacy: true)
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store)
        let pending = try await workflow.stage(fixture.input, format: .legacySideconf, decisions: Fixture.approve)
        try await fixture.owner.assertNoPublishedRecords(store)
        let published = try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
            authenticationDecisions: Approver(), decisions: Fixture.approve)
        let account = try await fixture.readAccount(store, teamScoped: true)
        let owners = try await fixture.otherOwners(store, teamScoped: true)
        let providerRevision = try await store.revision(for: fixture.input.scope, generations: fixture.input.generations)
        let teamRevision = try await store.revision(for: fixture.destination.scope, generations: fixture.destination.generations)
        let statistics = await fixture.trace.statistics
        XCTAssertEqual(published.phase, .published)
        XCTAssertEqual(account?.verifiedIdentity, fixture.owner.identity)
        XCTAssertEqual(account?.emailLocator, fixture.email)
        XCTAssertNotNil(owners[0])
        XCTAssertNotNil(owners[1])
        XCTAssertEqual(providerRevision.value, 1)
        XCTAssertEqual(teamRevision.value, 1)
        XCTAssertEqual(statistics.credentials, [fixture.credential(issuer: .accountTransfer)])
        XCTAssertEqual(statistics.email, fixture.email)
        XCTAssertEqual(statistics.plannedSigningKeys, 1)
        XCTAssertEqual(statistics.phases, ["stage"])
        XCTAssertEqual(fixture.keychain.secretReadCalls, 0)
        try await store.close()
    }

    func testFailedCertificateAfterDecryptLeavesExistingOwnerRowsAndDurablePendingHolds() async throws {
        let fixture = try Fixture(legacy: true)
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let predecessor = fixture.owner.coordinator(store)
        let prior = try await fixture.owner.stage(predecessor)
        _ = try await fixture.owner.resume(predecessor, prior.reference)
        let originalAccount = try await fixture.readAccount(store)
        let originalOthers = try await fixture.otherOwners(store)
        let workflow = try fixture.makeWorkflow(store, expectedAccountRevision: 1, rejectCertificate: true)
        let pending = try await workflow.stage(fixture.input, format: .legacySideconf, decisions: Fixture.approve)
        await assertAsyncFailure(.integrityFailure) {
            try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        let resultingAccount = try await fixture.readAccount(store)
        let resultingOthers = try await fixture.otherOwners(store)
        XCTAssertEqual(resultingAccount, originalAccount)
        XCTAssertEqual(resultingOthers, originalOthers)
        let rebound = try await workflow.reconcilePublication(pending.reference, deadline: fixture.deadline)
        let recovered = try XCTUnwrap(rebound)
        XCTAssertEqual(recovered.phase, .pending)
        XCTAssertGreaterThan(recovered.reference.revision, pending.reference.revision)
        try await store.close()

        let reopened = try await fixture.open()
        let durable = try await fixture.destinationHolds(reopened, reference: recovered.reference)
        XCTAssertEqual(durable.map(\.key.partition.family), [.anisetteState, .signingKeys])
        let afterRead = try await fixture.destinationHolds(reopened, reference: recovered.reference)
        XCTAssertEqual(afterRead, durable)
        let resumed = try fixture.makeWorkflow(reopened, expectedAccountRevision: 1)
        await assertAsyncFailure(.unavailable) {
            try await resumed.publish(recovered.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        let statistics = await fixture.trace.statistics
        XCTAssertEqual(statistics.phases, ["stage", "readback"])
        XCTAssertEqual(statistics.destinationStores, 0)
        let cancelled = try await resumed.cancel(recovered.reference, deadline: fixture.deadline)
        let released = try await fixture.destinationHolds(reopened, reference: cancelled.reference)
        let finalOwners = try await fixture.otherOwners(reopened)
        XCTAssertEqual(cancelled.phase, .cancelled)
        XCTAssertTrue(released.isEmpty)
        XCTAssertEqual(finalOwners, originalOthers)
        try await reopened.close()
    }

    func testStagingInterruptionRecoversOnlyFromExactProtectedWriteEvidence() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store, interruptStaging: true)
        await assertAsyncFailure(.unknownOutcome) {
            try await workflow.stage(fixture.input, format: .bstxV1, decisions: Fixture.approve)
        }
        let staged = try await store.accountImportRecord(input: fixture.input, schema: fixture.owner.schema)
        XCTAssertEqual(staged?.phase, .preparing)
        try await store.close()

        let reopened = try await fixture.open()
        let reader = try fixture.makeWorkflow(reopened, allowStageReadback: false)
        let unconfirmed = try await reader.reconcileStage(fixture.input, deadline: fixture.deadline)
        XCTAssertEqual(unconfirmed?.phase, .preparing)
        let recovered = try await fixture.makeWorkflow(reopened).reconcileStage(fixture.input, deadline: fixture.deadline)
        let pending = try XCTUnwrap(recovered)
        XCTAssertEqual(pending.phase, .pending)
        let stillPending = try await fixture.makeWorkflow(reopened).reconcileStage(fixture.input, deadline: fixture.deadline)
        let statistics = await fixture.trace.statistics
        XCTAssertEqual(stillPending, pending)
        XCTAssertEqual(statistics.escrowStores, 1)
        let account = try await fixture.readAccount(reopened)
        XCTAssertNil(account)
        try await reopened.close()
    }

    func testUnknownVisibilityCommitReconcilesOriginalTransferWithoutRepeatingOwnerWrites() async throws {
        let fixture = try Fixture(legacy: true)
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store, interruptPublication: true)
        let pending = try await workflow.stage(fixture.input, format: .legacySideconf, decisions: Fixture.approve)
        await assertAsyncFailure(.unknownOutcome) {
            try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        try await store.close()
        let reopened = try await fixture.open()
        let recovery = try fixture.makeWorkflow(reopened)
        let first = try await recovery.reconcilePublication(pending.reference, deadline: fixture.deadline)
        let second = try await recovery.reconcilePublication(pending.reference, deadline: fixture.deadline)
        let statistics = await fixture.trace.statistics
        let current = try await fixture.readAccount(reopened, teamScoped: true)
        XCTAssertEqual(first?.phase, .published)
        XCTAssertEqual(first, second)
        XCTAssertEqual(statistics.phases, ["stage"])
        XCTAssertEqual(statistics.destinationStores, 2)
        XCTAssertEqual(current?.reference.revision.rawValue, 1)
        try await reopened.close()
    }

    func testRejectedConsentAndStaleOrExpiredApprovalNeverPublish() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store)
        await assertAsyncFailure(.userRejected) {
            try await workflow.stage(fixture.input, format: .bstxV1) { prompt in
                Fixture.answer(prompt.request, choice: .reject)
            }
        }
        let absent = try await workflow.reconcileStage(fixture.input, deadline: fixture.deadline)
        XCTAssertNil(absent)
        let pending = try await workflow.stage(fixture.input, format: .bstxV1, decisions: Fixture.approve)
        let reversed = MonotonicDeadline(instant: fixture.owner.source.clock.now())
        await assertAsyncFailure(.deadlineExceeded) {
            try await workflow.publish(pending.reference, credential: nil, deadline: reversed,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        await assertAsyncFailure(.userRejected) {
            try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver()) { prompt in
                let request = prompt.request
                return DecisionAnswer(requestID: DecisionID(rawValue: UUID()), operationID: request.operationID,
                    attemptID: request.attemptID, generations: request.generations, choice: .approve)
            }
        }
        let cancelled = try await workflow.cancel(pending.reference, deadline: fixture.deadline)
        XCTAssertEqual(cancelled.phase, .cancelled)
        await assertAsyncFailure(.staleGeneration) {
            try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        let account = try await fixture.readAccount(store)
        XCTAssertNil(account)
        try await store.close()
    }

    func testClaimedDestinationReceiptsWithoutProtectedWritesRequireReconciliation() async throws {
        let fixture = try Fixture(legacy: true)
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store, omitDestinationWrites: true)
        let pending = try await workflow.stage(fixture.input, format: .legacySideconf, decisions: Fixture.approve)
        await assertAsyncFailure(.unavailable) {
            try await workflow.publish(pending.reference, credential: nil, deadline: fixture.deadline,
                authenticationDecisions: Approver(), decisions: Fixture.approve)
        }
        let journal = try await store.accountImportRecord(reference: pending.reference, schema: fixture.owner.schema)
        let retained = try XCTUnwrap(journal)
        XCTAssertEqual(retained.phase, .pending)
        let commits = try await store.configurationGenerationCheckpoint()
        XCTAssertEqual(commits.state.pending?.intent.mutationOperation, pending.reference.operation)
        await assertAsyncFailure(.unknownOutcome) {
            try await workflow.cancel(retained.reference, deadline: fixture.deadline)
        }
        let readback = try await workflow.reconcilePublication(retained.reference, deadline: fixture.deadline)
        XCTAssertEqual(readback?.phase, .pending)
        let cancelled = try await workflow.cancel(retained.reference, deadline: fixture.deadline)
        XCTAssertEqual(cancelled.phase, .cancelled)
        let account = try await fixture.readAccount(store, teamScoped: true)
        let owners = try await fixture.otherOwners(store, teamScoped: true)
        XCTAssertNil(account)
        XCTAssertTrue(owners.allSatisfy { $0 == nil })
        try await store.close()
    }

    func testPendingArtifactRefusesOrdinaryRemovalAfterReopening() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.owner.source.rootURL) }
        let store = try await fixture.open()
        let workflow = try fixture.makeWorkflow(store)
        let pending = try await workflow.stage(fixture.input, format: .bstxV1, decisions: Fixture.approve)
        let record = try await store.accountImportRecord(reference: pending.reference, schema: fixture.owner.schema)
        let file = try XCTUnwrap(record?.protectedArtifact)
        try await store.close()
        let reopened = try await fixture.open()
        let files = fixture.makeFileStore()
        let removal = try FileScope(rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.delete], deadline: fixture.deadline)
        await assertAsyncFailure(.userRejected) {
            try await files.files(.remove(file, expectedRevision: file.revision), authorization: removal)
        }
        let recovery = try fixture.makeWorkflow(reopened)
        let original = try await recovery.reconcileStage(fixture.input, deadline: fixture.deadline)
        XCTAssertEqual(original, pending)
        let receipt = try await recovery.cancel(pending.reference, deadline: fixture.deadline)
        XCTAssertEqual(receipt.phase, .cancelled)
        let authorization = try FileScope(rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, allowedActions: [.read], deadline: fixture.deadline)
        let stillPresent = try await files.files(.read(file, leaseDeadline: fixture.deadline), authorization: authorization)
        guard case .readLease = stillPresent.outcome else { return XCTFail("Cancellation must preserve the artifact for owner recovery") }
        try await reopened.close()
    }

    private func assertAsyncFailure<Value: Sendable>(
        _ code: FailureCode, file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Value
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected a typed transfer failure", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? Failure)?.code, code, "\(error)", file: file, line: line)
            for value in ["private-v2@example.invalid", "synthetic Apple password", "private-adi-v2"] {
                XCTAssertFalse(String(reflecting: error).contains(value), file: file, line: line)
            }
        }
    }

    private func fixtureContext(deadline: UInt64 = 10_000_000_000) throws -> BSTXCodec.Context {
        let scope = try Scope(installationID: .init(UUID()), accountID: .init(UUID()))
        let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
        return BSTXCodec.Context(operation: operation, scope: scope,
            deadline: .init(instant: .init(uptimeNanoseconds: deadline)), clock: AccountTransferClock())
    }

    private func open(_ input: String, context: BSTXCodec.Context) throws -> BSTXCodec.LegacyAccountPayload {
        try BSTXCodec.openLegacyAccount(Self.container(input), passwordUTF8: Self.password, context: context)
    }

    private static func container(_ value: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: value, options: .ignoreUnknownCharacters))
    }

    private func assertFailure(_ expected: FailureCode, file: StaticString = #filePath, line: UInt = #line,
                               _ work: () throws -> Void) {
        do {
            try work()
            XCTFail("Expected a typed transfer failure", file: file, line: line)
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, expected, file: file, line: line)
            for value in ["private-v1@example.invalid", "synthetic Apple password", "private-different-adi"] {
                XCTAssertFalse(String(describing: failure).contains(value), file: file, line: line)
                XCTAssertFalse(String(reflecting: failure).contains(value), file: file, line: line)
            }
        } catch {
            XCTFail("Expected typed transfer failure", file: file, line: line)
        }
    }

    private static let password = Data("synthetic transfer passphrase".utf8)

    private struct Approver: DecisionPort {
        func request(_ request: DecisionRequest, interaction: InteractionPolicy) async throws -> DecisionAnswer {
            Fixture.answer(request, choice: .approve)
        }
    }

    private struct Fixture: Sendable {
        let owner: BSTACC0001Tests.Fixture
        let destination: PST0001StoreFixture
        let input: ProtectedTransferInput
        let email: AccountEmailLocator
        let keychain = BackupFixtureKeychain()
        let trace = TransferTrace()
        let protectedSource: TransferInputFixture
        let rootID = UUID()
        let escrow: SecretInput
        let adi: SecretInput
        let keyID = UUID()
        let suppliedCredentialID = UUID()
        let includedCredentialID = UUID()
        let escrowNamespace: VaultNamespaceBinding
        let adiNamespace: VaultNamespaceBinding
        let signingNamespace: VaultNamespaceBinding

        var deadline: MonotonicDeadline { owner.source.deadline }

        init(legacy: Bool = false) throws {
            let owner = try BSTACC0001Tests.Fixture()
            self.owner = owner
            destination = legacy ? try PST0001StoreFixture(generations: ContextGenerations(
                account: owner.source.generations.account, team: .init(rawValue: 1)), teamID: .init("FREE-SYNTHETIC"))
                : owner.source
            let scope = owner.source.scope
            let generations = owner.source.generations
            let deadline = owner.source.deadline
            let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
            let input = try ProtectedTransferInput(input: SecretInput(id: UUID(), issuer: .appPresentation,
                intendedConsumer: .accountTransfer, purpose: .accountTransfer, operation: operation, scope: scope,
                generations: generations, deadline: deadline))
            self.input = input
            let email = legacy ? try AccountEmailLocator(rawValue: "private-v2@example.invalid") : owner.initial.account.account.emailLocator
            self.email = email
            let context = BSTXCodec.Context(operation: operation, scope: scope, deadline: deadline, clock: owner.source.clock)
            let bytes = legacy ? try BSTBAK0002Tests.container(BSTBAK0002Tests.current)
                : try BSTXCodec.seal(.account(.init(email: email, applePassword: nil, identity: nil, providerState: nil)),
                    passwordUTF8: BSTBAK0002Tests.password, context: context)
            escrow = SecretInput(id: UUID(), issuer: .accountTransfer, intendedConsumer: .accountTransfer,
                purpose: .accountTransfer, operation: operation, scope: scope, generations: generations, deadline: deadline)
            adi = SecretInput(id: UUID(), issuer: .anisette, intendedConsumer: .anisette, purpose: .providerState,
                operation: operation, scope: scope, generations: generations, deadline: deadline)
            escrowNamespace = .accountTransfer(owner.initial.account.candidateID)
            adiNamespace = .provider(owner.initialProvider.destinationScope.stateKey)
            signingNamespace = .signingKeyFingerprint(owner.initialIdentity.signingKey.publicKeyFingerprint)
            protectedSource = TransferInputFixture(input: input, bytes: bytes, password: BSTBAK0002Tests.password,
                namespaces: [escrow.id: escrowNamespace, adi.id: adiNamespace, keyID: signingNamespace])
        }

        func open() async throws -> PrivateStore {
            let store = owner.source.makeStore()
            guard case .ready = try await store.open(owner.schema) else { throw AccountRepositoryFailure.make(.unavailable) }
            return store
        }

        func makeWorkflow(
            _ store: PrivateStore, expectedAccountRevision: UInt64? = nil, rejectCertificate: Bool = false,
            interruptStaging: Bool = false, interruptPublication: Bool = false, allowStageReadback: Bool = true,
            omitDestinationWrites: Bool = false
        ) throws -> AccountTransferCoordinator {
            let clock = owner.source.clock
            let files = makeFileStore()
            let vault = try ScopedVault(keychain: keychain, clock: clock, inputAccess: protectedSource)
            let owners = AccountTransferOwners(
                inspect: { input, inspection in
                    let inspection = try XCTUnwrap(inspection)
                    let ref = try await vault.prepareAccountTransferReference(escrow, candidate: owner.initial.account.candidateID)
                    let candidate = AccountTransferCandidate(id: owner.initial.account.candidateID,
                        operation: input.operation, scope: owner.initial.account.scope,
                        revision: owner.initial.account.candidateRevision, emailLocator: inspection.email,
                        claimedIdentity: nil, stagedMaterial: ref, deadline: input.deadline)
                    return AccountImportPreparation(candidate: candidate, digest: inspection.digest,
                        provider: owner.initialProvider.destinationScope.revision, retainedUntil: Date().addingTimeInterval(600))
                }, stage: { _, _ in
                    let receipt = try await storeSecret(escrow, protection: .transferMaterial, using: vault)
                    await trace.recordEscrow(receipt)
                    if interruptStaging { throw AccountRepositoryFailure.make(.unknownOutcome, operation: input.operation) }
                    return receipt
                }, prepareCredential: { record, supplied in
                    supplied ?? (record.ownerContents.includesCredential ? credential(issuer: .accountTransfer) : nil)
                }, signingKeyReference: { _, _ in
                    await trace.plannedKey()
                    return try await vault.prepareDecodedIdentityReference(inputID: keyID, purpose: .signingKey,
                        namespace: signingNamespace, operation: input.operation, scope: destination.scope,
                        generations: destination.generations, deadline: deadline)
                }, planMaterial: { _, record, key in
                    var resources: [RecoveryResource] = []
                    if record.ownerContents.includesProviderState {
                        let ref = try await vault.prepareAccountTransferOwnerReference(adi, protectionClass: .providerState,
                                                                                       namespace: adiNamespace)
                        resources.append(try vaultResource(ref, family: .anisetteState, namespace: adiNamespace))
                    }
                    if let key { resources.append(try vaultResource(key, family: .signingKeys, namespace: signingNamespace)) }
                    return resources
                }, authenticate: { request, _ in
                    await trace.authenticate(request)
                    if destination.scope.teamID != nil {
                        let scope = try AccountTeamScope(scope: destination.scope, generations: ContextGenerations(
                            account: destination.generations.account, session: .init(rawValue: 9), team: destination.generations.team))
                        return PendingAccountAuthentication(requestID: request.id, candidate: request.candidate, scope: scope,
                            identity: owner.identity, provider: request.provider, memberships: [try owner.freeMembership()],
                            deadline: request.deadline)
                    }
                    return try owner.proof(request)
                }, approve: { proof, record, expected, _, phase in
                    await trace.beginApproval(phase)
                    if rejectCertificate { throw AccountRepositoryFailure.make(.integrityFailure, operation: record.operation) }
                    let adiRef = try await (record.ownerContents.includesProviderState
                        ? vault.prepareAccountTransferOwnerReference(adi, protectionClass: .providerState, namespace: adiNamespace) : nil)
                    let batch = try destination.transferPromotion(expectedStoreRevision: expected,
                        expectedAccountRevision: expectedAccountRevision.map(AccountRecordRevision.init(rawValue:)),
                        operation: record.operation, accountApprovalSessionGeneration: proof.scope.generations.session?.rawValue,
                        pendingImport: record.reference, memberships: proof.memberships, stagedMaterial: record.material,
                        stagedADI: adiRef, stagedSigningKey: record.stagedSigningKey,
                        email: try record.emailLocator.map(AccountEmailLocator.init(rawValue:)), providerGenerations: input.generations)
                    let receipts = omitDestinationWrites ? batch.requiredVaultReceipts
                        : try await destinationReceipts(record, vault: vault, phase: phase)
                    if interruptPublication { await store.armAccountImportPublicationFaultForTesting(.unknownAfterSave) }
                    return try TransferPromotion(operation: record.operation, destinationScope: expected.scope,
                        destinationGenerations: expected.generations, expectedStoreRevision: expected,
                        source: batch.source, account: batch.account,
                        provider: record.ownerContents.includesProviderState ? batch.provider : nil,
                        identity: record.ownerContents.includesSigningIdentity ? batch.identity : nil, requiredVaultReceipts: receipts)
                })
            let protection = AccountTransferProtection(rootID: rootID, files: files, vault: vault)
            let adapter = AccountTransferOwnerAdapter(pending: owner.coordinator(store), source: protectedSource,
                owners: owners, clock: clock, protection: protection, readback: { _ in
                    guard allowStageReadback else { return nil }
                    return await trace.escrowReceipt
                })
            return AccountTransferCoordinator(owner: adapter, clock: clock)
        }

        func makeFileStore() -> ProtectedFileStore {
            let root = owner.source.rootURL.resolvingSymlinksInPath().path
            let path = root.hasPrefix("/var/") ? "/private" + root : root
            return ProtectedFileStore(rootURL: URL(fileURLWithPath: path).appendingPathComponent("account-transfer-files"),
                installationID: owner.source.installationID, sourceAccess: protectedSource, clock: owner.source.clock)
        }

        private func destinationReceipts(
            _ record: AccountImportRecord, vault: ScopedVault, phase: AccountTransferOwners.MaterialPhase
        ) async throws -> [VaultReceipt] {
            let observedEscrow = await trace.escrowReceipt
            let escrowReceipt = try XCTUnwrap(observedEscrow)
            switch phase {
            case .legacy:
                throw AccountRepositoryFailure.make(.invariantViolation, operation: record.operation)
            case .readback:
                guard let receipts = await trace.priorDestinations else {
                    throw AccountRepositoryFailure.make(.unavailable, operation: record.operation)
                }
                return [escrowReceipt] + receipts
            case .stage:
                var receipts: [VaultReceipt] = []
                if record.ownerContents.includesProviderState {
                    receipts.append(try await storeSecret(adi, protection: .providerState, using: vault))
                }
                if record.ownerContents.includesSigningIdentity {
                    let key = SecretInput(id: keyID, issuer: .identities, intendedConsumer: .identities, purpose: .signingKey,
                        operation: input.operation, scope: destination.scope, generations: destination.generations, deadline: deadline)
                    receipts.append(try await storeSecret(key, protection: .signingKey, using: vault))
                }
                await trace.recordDestinations(receipts)
                return [escrowReceipt] + receipts
            }
        }

        private func storeSecret(_ input: SecretInput, protection: SecretProtectionClass, using vault: ScopedVault) async throws -> VaultReceipt {
            let scope = try VaultScope(owner: input.intendedConsumer, operation: input.operation, scope: input.scope,
                generations: input.generations, allowedActions: [.store], allowedPurposes: [input.purpose], deadline: input.deadline)
            return try await vault.vault(.store(input, protectionClass: protection), authorization: scope)
        }

        private func vaultResource(_ reference: SecretRef, family: RecoveryResourceFamily,
                                   namespace: VaultNamespaceBinding) throws -> RecoveryResource {
            let partition = try RecoveryPartition(family: family, scope: reference.scope, storage: .vault)
            return try RecoveryResource(partition: partition,
                reference: .vault(reference, namespaceDigest: ScopedVault.recoveryNamespaceDigest(for: namespace)))
        }

        func credential(issuer: ProtectedValueOwner) -> SecretInput {
            SecretInput(id: issuer == .appPresentation ? suppliedCredentialID : includedCredentialID,
                issuer: issuer, intendedConsumer: .accounts, purpose: .accountCredential,
                operation: input.operation, scope: input.scope, generations: input.generations, deadline: deadline)
        }

        func readAccount(_ store: PrivateStore, teamScoped: Bool = false) async throws -> AccountRecord? {
            let account = try XCTUnwrap(input.scope.accountID)
            let scope = teamScoped ? destination.scope : input.scope
            let generations = teamScoped ? destination.generations : input.generations
            if case .account(let value)? = try await store.read(owner: .accounts, key: .account(account),
                scope: scope, generations: generations) { return value }
            return nil
        }

        func otherOwners(_ store: PrivateStore, teamScoped: Bool = false) async throws -> [OwnerStoreRecord?] {
            let provider = try await store.read(owner: .anisette, key: .provider(owner.initialProvider.destinationState.stateID),
                scope: input.scope, generations: input.generations)
            let identity = try await store.read(owner: .identities, key: .identity(owner.initialIdentity.destinationReport.identityID),
                scope: teamScoped ? destination.scope : input.scope,
                generations: teamScoped ? destination.generations : input.generations)
            return [provider, identity]
        }

        func destinationHolds(_ store: PrivateStore, reference: PendingAccountImportReference) async throws -> [RecoveryResource] {
            let version = try await store.configurationGenerationCheckpoint().storeRevision.value
            var held: [RecoveryResource] = []
            for family in [RecoveryResourceFamily.anisetteState, .signingKeys] {
                let scope = family == .signingKeys ? destination.scope : input.scope
                let partition = try RecoveryPartition(family: family, scope: scope, storage: .vault)
                var after: String?
                for _ in 0..<32 {
                    let result = try await store.readNextJournalRecoveryRow(target: .journal(partition),
                        expectedStoreRevision: version, afterKey: after, schema: owner.schema)
                    for entry in result.entries {
                        if case .journal(.operationHold(let hold)) = entry, hold.operation == reference.operation {
                            held.append(hold.resource)
                            XCTAssertEqual(hold.committedRevision.rawValue, reference.revision)
                        }
                    }
                    if result.exhausted { break }
                    after = try XCTUnwrap(result.key)
                }
            }
            return held
        }

        static func approve(_ prompt: AccountImportDecision) -> DecisionAnswer {
            answer(prompt.request, choice: .approve)
        }

        static func answer(_ request: DecisionRequest, choice: DecisionChoice) -> DecisionAnswer {
            DecisionAnswer(requestID: request.id, operationID: request.operationID, attemptID: request.attemptID,
                generations: request.generations, choice: choice)
        }
    }

    private struct TransferInputFixture: ProtectedFileSourceAccess, ProtectedAccountTransferSourceAccess, VaultSecretInputAccess {
        let input: ProtectedTransferInput
        let bytes: Data
        let password: Data
        let namespaces: [UUID: VaultNamespaceBinding]

        func withProtectedAccountTransfer(
            _ candidate: ProtectedTransferInput, using body: (UnsafeRawBufferPointer, UnsafeRawBufferPointer) throws -> Void
        ) throws {
            guard candidate == input else { throw CocoaError(.fileReadNoSuchFile) }
            try bytes.withUnsafeBytes { bytes in try password.withUnsafeBytes { try body(bytes, $0) } }
        }

        func withProtectedFileSource(
            _ source: ProtectedFileSource, authorization: FileScope, using body: (UnsafeRawBufferPointer) throws -> Void
        ) throws {
            guard case .transfer(let candidate) = source, candidate == input,
                  authorization.scope == input.scope else { throw CocoaError(.fileReadNoSuchFile) }
            try bytes.withUnsafeBytes(body)
        }

        func withSecretInput(
            _ input: SecretInput, authorization: VaultScope, at now: MonotonicInstant,
            using body: (UnsafeRawBufferPointer, VaultInputBinding) throws -> Void
        ) throws {
            let namespace = try XCTUnwrap(namespaces[input.id])
            try Data("fixture owner material".utf8).withUnsafeBytes {
                try body($0, VaultInputBinding(issuer: input.issuer, namespace: namespace))
            }
        }
    }

    private actor TransferTrace {
        struct Statistics {
            var escrowStores = 0
            var destinationStores = 0
            var credentials: [SecretInput?] = []
            var email: AccountEmailLocator?
            var phases: [String] = []
            var plannedSigningKeys = 0
        }

        private(set) var statistics = Statistics()
        private(set) var escrowReceipt: VaultReceipt?
        private(set) var priorDestinations: [VaultReceipt]?

        func recordEscrow(_ receipt: VaultReceipt) { escrowReceipt = receipt; statistics.escrowStores += 1 }
        func recordDestinations(_ receipts: [VaultReceipt]) { priorDestinations = receipts; statistics.destinationStores += receipts.count }
        func plannedKey() { statistics.plannedSigningKeys += 1 }
        func authenticate(_ request: PendingAccountAuthenticationRequest) {
            statistics.credentials.append(request.credential)
            statistics.email = request.emailLocator
        }
        func beginApproval(_ phase: AccountTransferOwners.MaterialPhase) { statistics.phases.append(String(describing: phase)) }
    }

    // Generated independently using Node's standard crypto library.
    private static let explicitEmptyCertificatePassword = """
    NTU1NTU1NTU1NTU1NTU1NVVVVVVVVVVVVVVVVWR72Wzljn/QcH5c4qeEFZBF52m80RKlIP44jPf7RAsbYTGeyXoTQw
    W6+oFqf2/H+I+IGh8iB3e75fjhouBqYYpiw5X/V4z/Pk9bIX2QP4jRHWjDkOkI9uigR/RqY2kKdRn+YxhphK/q5GiL
    /DbNyxAPFLnYD+dcoVwcMoAuSDhGYk/ryrwZ+XQRMEDumlu0TUOdljTCgV7+Cu8mSe9uqslzRIxAZUmPKQbrGgur7E
    /9FrZmt0dD/tpG32eiHyL5XTHoxJhgNI29lni9kbneXmo6CeDCVIY2SB/T0cToEHYA2vMExvzkdgzZnzrhTKypb8oY
    GMmCgZlg3KqN3Q==
    """

    private static let current = """
    MTExMTExMTExMTExMTExMVFRUVFRUVFRUVFRUU04WIFiFmkXuQUzWy+/WF1HtScyxiAsKRHTOt+vrteQ66dFFCHf
    OFysw8GF2MJEzts2Mu33ariycxai2mvKmCoVC0gMwAMtK3fjdScOV1TtnNk/5yLxpT+I+HN3gFQ1pJAL6m1SbqtX
    Zm0Qf74grVqxWicHd0KsIqjnKiwYWPf2sImeJYZXaEwIfGVWcjdKBpuZ4XmDTj9PgKvi28wS9/61Ge+ohbu1jZE8
    RQtTR6IqIeuPNEwvdmLj4nLCVvl72kTgZQ/uR4jOs0H1oT+AHiWyZ3SMMRLmb4++Fjwy9AXG5tvpqJUKm6AZkxzW
    6peTsR+fopqdHL2iuImwcZrOAQwwVqznn+4RxNofljUNY4RU1zo=
    """

    private static let historical = """
    MjIyMjIyMjIyMjIyMjIyMlJSUlJSUlJSUlJSUs9cFYD2+REflUL4IKd1wzXQsVK8hzoxGGj2zDBFt4DgHDPPheO7
    bfRStUAN2MjSjK40RI7opO4ASJ/jNozcqNpmr7/dZ5/YuKDnWaqu+BABiw8/ttvlPuOm+KG5jhxxalBerbfpTWIQ
    84yXRm9UEFjqUaSAtYLtasMRbJAIT9Ya7Zo5nYMowMNzHwhIkMJ8ZTTPJm2XlIM=
    """

    private static let conflictingAlias = """
    MzMzMzMzMzMzMzMzMzMzM1NTU1NTU1NTU1NTUzvL+h6OkS2uzwh5AuXh3wuM5CjCVJjWB4K9nOnMIBQuubolUtoB
    SD8rZfhcakH06eHSFcgaXAHh3SSYE1rFqqhuvbKWw1D/RweyILkBwTanq/qrbxYh+LatN8DjenvMr4WzluXOSSAf
    Bnyt9DtjTmRKK0Eu9lClc/3yqQmVAmHGa6qdiSUQQm5qhq1Y/BkIfnRGI8R9XrHZpmRQe+9R9RxgZlrb9oDnsDec
    dj+NfC9CwS31bkrIrGeajbTUUNupAR38MN5a1xgNmYEwUGiJXR6BS5Ku4CcDY4lyS9/KoFgaZwXbiP5GbeVKVVzK
    Wb40Brpfg5oCmbHXCEa0gs5IP3FgnuWsd29a+ETMEU5+7YdTz4VOuuhW66aqc023g2WN6xB6K9QCzT/bvQIjUs41
    /svZDHpkoOXT
    """

    private static let duplicateField = """
    NDQ0NDQ0NDQ0NDQ0NDQ0NFRUVFRUVFRUVFRUVKgBX9KLlvXRt/rBY1Jv1+Tx3eiSIup6PDmkfr6PL5qhmJVB6GXX
    /X8lTGmFmCK/vGZ7tPX2OKB0HMg/H773zx3hu0G7vjskavbl+/pZVENSVyC9VEhR50xEEGZ291f/2FrctXBt/533
    sT4p+1J6nep5IXyDumWI3O7APbM5svQ+YWtUk6j/WmBCGx+ysTlm2u96EF8v+DY7pAEBe2HJcxHwIXAeUFkjXGTZ
    sNb//NiYo/Eoe9AgZTtouMlnFimPDD99
    """
}

private struct AccountTransferClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}
