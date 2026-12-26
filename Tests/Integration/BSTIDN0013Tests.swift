@_spi(PrivateStore) import ByStoreDomain
@testable import ByStoreInfrastructure
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTIDN0013Tests: XCTestCase {
    func testExactM06CommitAndReopenPreserveTheHistoricalKeyBinding() async throws {
        let fixture = try SigningPersistenceFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store()
        _ = try await store.open(fixture.schema)
        let repository = IdentitiesRepository(store: store, schema: fixture.schema)
        let persistence = fixture.persistence(repository)
        let initial = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let first = try fixture.write(revision: 1, store: initial)
        let result = await persistence.persist(first)
        guard case .committed(let reference) = result else { return XCTFail("Expected the M06 CAS receipt") }
        XCTAssertEqual(reference.inventoryRevision.rawValue, initial.value + 2)
        XCTAssertEqual(reference.identityRevision.rawValue, 1)
        XCTAssertEqual(reference.identityID, first.binding.identity.identityID)
        let oldOperation = first.operation
        let attempted = try fixture.write(revision: 2, prior: 1, store: initial, operationNumber: 40)
        let staleWrite = await persistence.persist(attempted)
        assertRefused(staleWrite, .staleGeneration)
        let unchanged = try await repository.inspect(reference)
        XCTAssertEqual(unchanged.revision, first.binding.identity.revision)
        let liveRevision = try await store.revision(for: fixture.scope, generations: fixture.generations)
        let update = try fixture.write(revision: 2, prior: 1, store: liveRevision, operationNumber: 43)
        let updated = await persistence.persist(update)
        guard case .committed(let currentReference) = updated else { return XCTFail("Expected the metadata update") }
        XCTAssertEqual(currentReference.identityID, reference.identityID)
        XCTAssertEqual(currentReference.identityRevision.rawValue, 2)
        XCTAssertEqual(update.binding.keyReference, first.binding.keyReference)
        try await store.close()

        let reopened = fixture.store()
        _ = try await reopened.open(fixture.schema)
        let reopenedRepository = IdentitiesRepository(store: reopened, schema: fixture.schema)
        let reader = fixture.persistence(reopenedRepository)
        let retained = try await reader.readRetained(currentReference, scope: fixture.scope, historicalGenerations: fixture.generations,
                                                     operation: oldOperation, deadline: fixture.deadline)
        XCTAssertEqual(retained.metadata.revision.rawValue, 2)
        XCTAssertEqual(retained.metadata.signingKey, first.binding.identity.signingKey)
        XCTAssertEqual(retained.metadata.lifecycleStatus, .unknown)
        XCTAssertEqual(retained.metadata.keyAvailability, .unknown)
        XCTAssertEqual(retained.metadata.keyCorrespondence, .unknown)
        let policy = try IdentityPolicy(use: .localSigning, requiresTrustedIssuer: false,
                                        requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil)
        XCTAssertThrowsError(try policy.validate(retained.metadata, at: fixture.wall))
        let recoveryRevision = try await reopened.recoveryStoreRevision(schema: fixture.schema)
        let recovery = try await reopened.recoveryBindingSnapshot(schema: fixture.schema, expectedRevision: recoveryRevision)
        XCTAssertTrue(recovery.exactMappedIdentities.contains(try XCTUnwrap(RecoveryPhysicalResourceIdentity.from(first.binding.keyReference))))
        XCTAssertFalse(String(reflecting: retained).contains("private-persistence-identity"))
        try await reopened.close()
    }

    func testForeignAccountAndDifferentHistoricalGenerationNeverReachOwnerLookup() async throws {
        let fixture = try SigningPersistenceFixture()
        let store = try fixture.scopeRevision()
        let write = try fixture.write(revision: 1, store: store)
        let reference = try fixture.reference(for: write)
        let counter = SigningPersistenceCounter()
        let flow = SigningIdentityPersistence(saveBinding: { _, _, _, _, _, _ in throw URLError(.badServerResponse) },
            inspect: { _ in
                await counter.increment()
                return write.binding.identity
            }, clock: fixture.clock)
        let foreign = try Scope(installationID: fixture.scope.installationID, accountID: AccountID(persistenceID(18)))
        for (scope, generations) in [(foreign, fixture.generations), (fixture.scope, ContextGenerations(account: .init(rawValue: 4)))] {
            do {
                _ = try await flow.readRetained(reference, scope: scope, historicalGenerations: generations,
                                                operation: write.operation, deadline: write.deadline)
                XCTFail("Expected stale owner partition")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, .staleGeneration)
            }
        }
        let reads = await counter.value
        XCTAssertEqual(reads, 0)
    }

    func testReadErrorsAreRedactedAndCachedSigningEligibilityIsRejected() async throws {
        let fixture = try SigningPersistenceFixture()
        let write = try fixture.write(revision: 1, store: fixture.scopeRevision())
        let reference = try fixture.reference(for: write)
        for disclose in [false, true] {
            let flow = SigningIdentityPersistence(saveBinding: { _, _, _, _, _, _ in throw URLError(.badServerResponse) },
                inspect: { _ in
                    guard disclose else {
                        throw NSError(domain: "private-persistence-sentinel", code: 36,
                                      userInfo: [NSLocalizedDescriptionKey: "private-persistence-sentinel"])
                    }
                    return write.binding.identity
                }, clock: fixture.clock)
            do {
                _ = try await flow.readRetained(reference, scope: fixture.scope, historicalGenerations: fixture.generations,
                                                operation: write.operation, deadline: write.deadline)
                XCTFail("Expected refusal of the unsafe observation")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, disclose ? .integrityFailure : .persistenceFailure)
                XCTAssertEqual(failure.operationID, write.operation.operationID)
                XCTAssertFalse(String(describing: failure).contains("private-persistence-sentinel"))
                XCTAssertFalse(String(reflecting: failure).contains("private-persistence-identity"))
            }
        }
    }

    func testConfirmedWriteSurvivesLateCancellationAndUnknownWriteRetainsExactAttempt() async throws {
        let fixture = try SigningPersistenceFixture()
        let write = try fixture.write(revision: 1, store: fixture.scopeRevision())
        for unknown in [false, true] {
            let calls = SigningPersistenceCounter()
            let flow = SigningIdentityPersistence(saveBinding: { binding, batch, operation, expected, _, deadline in
                await calls.increment()
                let result = try fixture.receipt(binding: binding, batch: batch, operation: operation, expected: expected,
                                                 deadline: deadline, unknown: unknown)
                if !unknown { withUnsafeCurrentTask { $0?.cancel() } }
                return result
            }, inspect: { _ in throw URLError(.badServerResponse) }, clock: fixture.clock)
            let result = await Task { await flow.persist(write) }.value
            if unknown {
                guard case .reconciliationRequired(let attempt, let failure) = result else {
                    return XCTFail("Expected an unresolved publication")
                }
                XCTAssertEqual(attempt.batchID, write.batchID)
                XCTAssertEqual(attempt.operation, write.operation)
                XCTAssertEqual(attempt.expectedStoreRevision, write.expectedStoreRevision)
                XCTAssertEqual(attempt.plannedIdentity, try fixture.reference(for: write))
                XCTAssertEqual(failure.code, .unknownOutcome)
                XCTAssertEqual(failure.recoveryAction, .reconcileEffect)
                XCTAssertFalse(String(reflecting: result).contains(write.batchID.uuidString))
            } else {
                XCTAssertEqual(result, .committed(try fixture.reference(for: write)))
            }
            let count = await calls.value
            XCTAssertEqual(count, 1)
        }
    }

    func testDefiniteWriteFailureAndExpiredOrStaleCandidatesDoNotPublish() async throws {
        let fixture = try SigningPersistenceFixture()
        let current = try fixture.scopeRevision()
        let calls = SigningPersistenceCounter()
        let write = try fixture.write(revision: 1, store: current)
        let flow = SigningIdentityPersistence(saveBinding: { _, _, _, _, _, _ in
            await calls.increment()
            throw fixture.failure(code: .persistenceFailure, operation: write.operation, certainty: .unavailable)
        }, inspect: { _ in throw URLError(.badServerResponse) }, clock: fixture.clock)
        assertRefused(await flow.persist(write), .persistenceFailure)
        let wrongRevision = try fixture.write(revision: 3, prior: 1, store: current)
        assertRefused(await flow.persist(wrongRevision), .staleGeneration)
        let expired = try fixture.write(revision: 1, store: current, deadline: .init(instant: fixture.clock.now()))
        assertRefused(await flow.persist(expired), .deadlineExceeded)
        let overflowing = try fixture.write(revision: 1, store: fixture.scopeRevision(value: UInt64.max - 1))
        assertRefused(await flow.persist(overflowing), .invalidInput)
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }

    func testCommitForAnotherBatchCannotConfirmTheOriginalWrite() async throws {
        let fixture = try SigningPersistenceFixture()
        let write = try fixture.write(revision: 1, store: fixture.scopeRevision())
        let flow = SigningIdentityPersistence(saveBinding: { binding, _, operation, expected, _, deadline in
            try fixture.receipt(binding: binding, batch: persistenceID(99), operation: operation, expected: expected,
                                deadline: deadline, unknown: false)
        }, inspect: { _ in throw URLError(.badServerResponse) }, clock: fixture.clock)
        let result = await flow.persist(write)
        guard case .reconciliationRequired(let attempt, let failure) = result else {
            return XCTFail("Expected attribution to the unresolved original batch")
        }
        XCTAssertEqual(attempt.batchID, write.batchID)
        XCTAssertEqual(attempt.plannedIdentity, try fixture.reference(for: write))
        XCTAssertEqual(failure.code, .unknownOutcome)
    }

    func testRetainedSelectionNeedsTheExactCurrentM06Revalidation() async throws {
        let fixture = try SigningPersistenceFixture()
        let write = try fixture.write(revision: 1, store: fixture.scopeRevision())
        let reference = try fixture.reference(for: write)
        let metadata = try fixture.report(revision: 1, available: false)
        let flow = SigningIdentityPersistence(saveBinding: { _, _, _, _, _, _ in throw URLError(.badServerResponse) },
            inspect: { _ in metadata }, clock: fixture.clock)
        let retained = try await flow.readRetained(reference, scope: fixture.scope, historicalGenerations: fixture.generations,
                                                   operation: write.operation, deadline: write.deadline)

        let currentGenerations = ContextGenerations(account: .init(rawValue: 4), session: .init(rawValue: 4))
        let owner = try AccountTeamScope(scope: fixture.scope, generations: currentGenerations)
        let context = try FrozenContext(operationID: write.operation.operationID, scope: fixture.scope,
            configurationRevision: .init(rawValue: 1), generations: currentGenerations,
            deadline: .init(instant: fixture.wall.addingTimeInterval(60)), interactionPolicy: .foreground)
        let policy = try IdentityPolicy(use: .localSigning, requiresTrustedIssuer: false,
                                        requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil)
        let calls = SigningPersistenceCounter()
        let reuse = CertificateReuse(clock: fixture.clock, wallNow: { fixture.wall }, readAuthority: { _ in
            await calls.increment()
            throw fixture.failure(code: .unavailable, operation: write.operation, certainty: .unavailable)
        }, inspectProtectedMaterial: { _, _ in throw URLError(.badServerResponse) },
           confirmCurrent: { _, _ in throw URLError(.badServerResponse) })
        let wrongKey = SigningIdentityKey(certificateID: metadata.signingKey.certificateID, keyID: KeyID(persistenceID(89)),
            publicKeyFingerprint: metadata.signingKey.publicKeyFingerprint, accountTeam: nil)
        for (key, expected) in [(wrongKey, FailureCode.staleGeneration), (metadata.signingKey, .unavailable)] {
            let request = CertificateReuse.Request(retained: reference, signingKey: key, owner: owner, operation: write.operation,
                                                    context: context, policy: policy, deadline: write.deadline)
            do {
                _ = try await flow.revalidate(retained, using: request, owner: reuse)
                XCTFail("History alone cannot issue a signing lease")
            } catch let failure as Failure {
                XCTAssertEqual(failure.code, expected)
            }
        }
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }

    private func assertRefused(_ result: SigningIdentityPersistence.WriteResult, _ expected: FailureCode,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .refused(let failure) = result else { return XCTFail("Expected refusal", file: file, line: line) }
        XCTAssertEqual(failure.code, expected, file: file, line: line)
    }
}

private struct SigningPersistenceClock: MonotonicClock {
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: 10) }
}

private actor SigningPersistenceCounter {
    private(set) var value = 0

    func increment() { value += 1 }
}

private func persistenceID(_ ordinal: UInt8) -> UUID {
    UUID(uuid: (0x16, 0x13, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, ordinal))
}

private struct SigningPersistenceFixture: Sendable {
    let root: URL
    let scope: Scope
    let schema: StoreSchema
    let generations = ContextGenerations(account: .init(rawValue: 3))
    let wall = Date(timeIntervalSince1970: 1_800_000_000)
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 100))
    let clock = SigningPersistenceClock()

    init() throws {
        let parent = ProcessInfo.processInfo.environment["BYSTORE_IDN0013_TEST_TMP"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        root = parent.appendingPathComponent("BSTIDN0013-\(UUID().uuidString)", isDirectory: true)
        scope = try Scope(installationID: InstallationID(persistenceID(1)), accountID: AccountID(persistenceID(2)))
        schema = try StoreSchema(id: StoreSchemaID(rawValue: persistenceID(3)), version: PrivateStore.configurationWriterSchemaVersion,
                                 minimumReadableVersion: 1)
    }

    func store() -> PrivateStore {
        PrivateStore(rootURL: root, installationID: scope.installationID, clock: clock, writerAuthorized: true)
    }

    func persistence(_ repository: IdentitiesRepository) -> SigningIdentityPersistence {
        SigningIdentityPersistence(saveBinding: { binding, batch, operation, revision, prior, deadline in
            try await repository.save(binding, batchID: batch, operation: operation, expectedStoreRevision: revision,
                                      expectedIdentityRevision: prior, deadline: deadline)
        }, inspect: { try await repository.inspect($0) }, clock: clock)
    }

    func report(revision: UInt64, available: Bool = true) throws -> IdentityReport {
        let fingerprint = try ByStoreDomain.SHA256Digest(bytes: Data(repeating: 91, count: 32))
        let certificateID = CertificateID(digest: fingerprint)
        let key = SigningIdentityKey(certificateID: certificateID, keyID: KeyID(persistenceID(4)),
                                     publicKeyFingerprint: PublicKeyFingerprint(digest: fingerprint), accountTeam: nil)
        let metadata = try CertificateMetadata(
            certificateID: certificateID, publicKeyFingerprint: key.publicKeyFingerprint,
            subject: CertificateDistinguishedName(rawValue: "CN=private-persistence-identity"), issuer: nil,
            teamClaim: nil, remoteCertificateID: nil,
            validity: CertificateValidity(notBefore: wall.addingTimeInterval(-120), notAfter: wall.addingTimeInterval(120)),
            issuerTrust: .unknown, revocation: CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil))
        return try IdentityReport(identityID: IdentityID(persistenceID(5)), signingKey: key, keyOwner: .account(AccountID(persistenceID(2))),
            scope: scope, generations: generations, revision: IdentityRevision(rawValue: revision),
            lifecycleStatus: available ? .retainedLocalOnly : .unknown, keyAvailability: available ? .available : .unknown,
            keyCorrespondence: available ? .verified : .unknown, certificate: metadata,
            profileMembership: IdentityProfileMembership(status: .none, profileIDs: []), observedAt: wall)
    }

    func scopeRevision(value: UInt64 = 0) throws -> StoreRevision {
        try StoreRevision(schemaID: schema.id, schemaVersion: schema.version, scope: scope, generations: generations, value: value)
    }

    func write(revision: UInt64, prior: UInt64? = nil, store: StoreRevision, operationNumber: UInt8 = 30,
               deadline: MonotonicDeadline? = nil) throws -> SigningIdentityPersistence.Write {
        let key = SecretRef(id: persistenceID(6), owner: .identities, purpose: .signingKey, scope: scope, generations: generations,
                            protectionClass: .signingKey)
        let binding = try IdentityKeyBindingRecord(identity: report(revision: revision), keyReference: key)
        let operation = OperationIdentity(operationID: .init(persistenceID(operationNumber)),
            attemptID: .init(persistenceID(operationNumber + 1)), requestID: .init(persistenceID(operationNumber + 2)))
        return try SigningIdentityPersistence.Write(binding: binding, batchID: persistenceID(operationNumber + 3),
            operation: operation, expectedStoreRevision: store,
            expectedIdentityRevision: prior.map { try IdentityRevision(rawValue: $0) }, deadline: deadline ?? self.deadline)
    }

    func reference(for write: SigningIdentityPersistence.Write) throws -> IdentityReference {
        try IdentityReference(identityID: write.binding.identity.identityID, scope: scope, generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: write.expectedStoreRevision.value + 2),
            identityRevision: write.binding.identity.revision)
    }

    func receipt(binding: IdentityKeyBindingRecord, batch: UUID, operation: OperationIdentity, expected: StoreRevision,
                 deadline: MonotonicDeadline, unknown: Bool) throws -> CommitReceipt {
        let plan = try OwnerMutationPlan(id: batch, owner: .identities, operation: operation, scope: scope, generations: generations,
                                          deadline: deadline, mutations: [.upsert(.identityKeyBinding(binding))])
        return try CommitReceipt(batch: .ownerChanges(plan), expectedRevision: expected,
            resultingRevision: unknown ? nil : expected.successor(),
            disposition: unknown ? .unknown(failure(code: .unknownOutcome, operation: operation, certainty: .unknown)) : .committed)
    }

    func failure(code: FailureCode, operation: OperationIdentity, certainty: EffectCertainty) -> Failure {
        Failure(classification: .init(domain: .persistence, code: code, phase: .committing,
            retry: certainty == .unknown ? .afterReconciliation : .never, effectCertainty: certainty,
            recoveryAction: certainty == .unknown ? .reconcileEffect : .none),
            operationID: operation.operationID, attemptID: operation.attemptID, scope: scope)
    }
}
