import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

final class BSTIDN0015Tests: XCTestCase {
    func testJournalPinsExactPrivateKeyAndOriginalArtifact() throws {
        let fixture = try ContinuityFixture()
        let flow = EmbeddedIdentityConvention(imports: RecoveryImportOwner(), clock: ContinuityClock())
        let resources = try flow.retainForSelfUpdate(plan: fixture.plan, operation: fixture.operation,
            signing: fixture.signing, key: fixture.key, original: fixture.artifact, payload: fixture.payload)
        XCTAssertEqual(resources.operationResources, .replace([fixture.key, fixture.payload]))
        XCTAssertEqual(resources.eventResources, .notApplicable)
        XCTAssertFalse(String(reflecting: resources).contains(fixture.signing.keyReference.id.uuidString))
        XCTAssertFalse(String(describing: resources).contains(fixture.signing.keyReference.id.uuidString))
    }

    func testReplacedArtifactWrongAttemptAndExpiredLeaseCannotBind() throws {
        let fixture = try ContinuityFixture()
        let foreign = try fixture.payloadReplacingDigest()
        let flow = EmbeddedIdentityConvention(imports: RecoveryImportOwner(), clock: ContinuityClock())
        let differentAttempt = OperationIdentity(operationID: fixture.operation.operationID,
            attemptID: .init(UUID()), requestID: fixture.operation.requestID)
        for (operation, payload) in [(fixture.operation, foreign), (differentAttempt, fixture.payload)] {
            XCTAssertThrowsError(try flow.retainForSelfUpdate(plan: fixture.plan, operation: operation,
                signing: fixture.signing, key: fixture.key, original: fixture.artifact, payload: payload)) {
                XCTAssertEqual(($0 as? Failure)?.code, .staleGeneration)
            }
        }
        let expired = EmbeddedIdentityConvention(imports: RecoveryImportOwner(), clock: ContinuityClock(instant: 900))
        XCTAssertThrowsError(try expired.retainForSelfUpdate(plan: fixture.plan, operation: fixture.operation,
            signing: fixture.signing, key: fixture.key, original: fixture.artifact, payload: fixture.payload)) {
            XCTAssertEqual(($0 as? Failure)?.code, .deadlineExceeded)
        }
    }

    func testCancelledPreparationCreatesNoJournalMetadata() async throws {
        let fixture = try ContinuityFixture()
        let flow = EmbeddedIdentityConvention(imports: RecoveryImportOwner(), clock: ContinuityClock())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try flow.retainForSelfUpdate(plan: fixture.plan, operation: fixture.operation,
                signing: fixture.signing, key: fixture.key, original: fixture.artifact, payload: fixture.payload)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled preparation produced a journal binding")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
            XCTAssertEqual(failure.operationID, fixture.operation.operationID)
        }
    }

    func testOnlyExplicitPasswordProtectedInputReachesTheOwner() async throws {
        let fixture = try ContinuityFixture()
        let owner = RecoveryImportOwner()
        let flow = EmbeddedIdentityConvention(imports: owner, clock: ContinuityClock())
        await assertRejected(flow.reimport(try fixture.input(password: false), interaction: .foreground), .userRejected)
        await assertRejected(flow.reimport(try fixture.input(), interaction: .backgroundReadOnly), .userRejected)
        let reads = await owner.reads
        let writes = await owner.commits
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(writes, 0)
    }

    func testActualClassificationRefusesEachUnprotectedLegacyRisk() async throws {
        let input = try ContinuityFixture().input()
        let risks: [IdentityImportRisk] = [.missingMacData, .plaintextKeyBag, .emptyPassword]
        for risk in risks {
            let owner = RecoveryImportOwner(risks: [risk])
            let flow = EmbeddedIdentityConvention(imports: owner, clock: ContinuityClock())
            let result = await flow.reimport(input, interaction: .foreground)
            assertRejected(result, .userRejected)
            let reads = await owner.reads
            let writes = await owner.commits
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(writes, 0)
            XCTAssertFalse(String(reflecting: result).contains(input.material.id.uuidString))
            XCTAssertFalse(String(describing: result).contains("private-continuity-team"))
        }
    }

    func testConfirmedProtectedImportCommitsOnlyOnceUnderM06() async throws {
        let input = try ContinuityFixture().input()
        let owner = RecoveryImportOwner()
        let flow = EmbeddedIdentityConvention(imports: owner, clock: ContinuityClock())
        let result = await flow.reimport(input, interaction: .foreground)
        XCTAssertEqual(result, .imported(.init(RecoveryImportOwner.candidateID)))
        let reads = await owner.reads
        let writes = await owner.commits
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
    }

    func testReimportPreservesFailuresAndDoesNotAutomateRecovery() async throws {
        let input = try ContinuityFixture().input()
        for (injected, expected) in [(FailureCode.persistenceFailure, FailureCode.persistenceFailure),
                                     (.userRejected, .userRejected), (.unknownOutcome, .unknownOutcome)] {
            let owner = RecoveryImportOwner(commitFailure: injected)
            let flow = EmbeddedIdentityConvention(imports: owner, clock: ContinuityClock())
            let result = await flow.reimport(input, interaction: .foreground)
            if expected == .unknownOutcome {
                guard case .reconciliationRequired(let failure) = result else { return XCTFail("Expected reconciliation") }
                XCTAssertEqual(failure.code, expected)
                XCTAssertEqual(failure.operationID, input.operation.operationID)
                XCTAssertEqual(failure.attemptID, input.operation.attemptID)
            } else {
                assertRejected(result, expected)
            }
            let writes = await owner.commits
            XCTAssertEqual(writes, 1)
        }
    }

    private func assertRejected(_ outcome: P12IdentityImportOutcome, _ expected: FailureCode) {
        guard case .rejected(let failure) = outcome else { return XCTFail("Expected typed rejection") }
        XCTAssertEqual(failure.code, expected)
    }
}

private struct ContinuityClock: MonotonicClock {
    var instant: UInt64 = 20
    func now() -> MonotonicInstant { .init(uptimeNanoseconds: instant) }
}

private struct ContinuityFixture: Sendable {
    let ownerScope: Scope
    let ownerGenerations = ContextGenerations(account: .init(rawValue: 1), team: .init(rawValue: 1))
    let operation = OperationIdentity(operationID: .init(UUID()), attemptID: .init(UUID()), requestID: .init(UUID()))
    let plan: OperationPlan
    let signing: SigningLease
    let key: RecoveryResource
    let artifact: ArtifactLease
    let payload: RecoveryResource
    let deadline = MonotonicDeadline(instant: .init(uptimeNanoseconds: 900))

    init() throws {
        let account = AccountID(UUID())
        let team = AppleTeamID("private-continuity-team")
        let installation = InstallationID(UUID())
        ownerScope = try Scope(installationID: installation, accountID: account, teamID: team)
        let scope = try Scope(installationID: installation, accountID: account, teamID: team, deviceID: .init(UUID()))
        let generations = ContextGenerations(account: ownerGenerations.account, team: ownerGenerations.team,
                                             device: .init(rawValue: 1))
        let context = try FrozenContext(operationID: operation.operationID, scope: scope,
            configurationRevision: .init(rawValue: 1), generations: generations,
            deadline: .init(instant: Date(timeIntervalSince1970: 2_000_000_000)), interactionPolicy: .foreground)
        let digest = try SHA256Digest(bytes: Data(repeating: 8, count: 32))
        plan = try OperationPlan(kind: .selfUpdate, context: context, requestID: XCTUnwrap(operation.requestID),
            version: .init(revision: 1, digest: digest), deadline: deadline)
        let reference = SecretRef(id: UUID(), owner: .identities, purpose: .signingKey, scope: ownerScope,
            generations: ownerGenerations, protectionClass: .signingKey)
        let owner = AccountTeamKey(accountID: account, appleTeamID: team)
        let selection = try IdentitySelection(identityID: .init(UUID()), signingKey: .init(
            certificateID: .init(digest: digest), keyID: .init(UUID()), publicKeyFingerprint: .init(digest: digest),
            accountTeam: owner), keyOwner: .team(owner), keyGenerations: ownerGenerations,
            policy: .init(use: .localSigning, requiresTrustedIssuer: false,
                          requiresPositiveRevocationEvidence: false, maximumRevocationEvidenceAgeSeconds: nil))
        signing = try SigningLease(selection: selection, keyReference: reference, operation: operation,
            context: context, deadline: deadline, issuedAt: ContinuityClock().now())
        key = try RecoveryResource(partition: .init(family: .signingKeys, scope: ownerScope, storage: .vault),
                                   reference: .vault(reference, namespaceDigest: digest))
        let file = try ProtectedFileReference(id: UUID(), rootID: UUID(), owner: .artifacts, operation: operation,
            scope: scope, generations: generations, digest: digest, byteCount: 123, revision: 1)
        artifact = try ArtifactLease(id: UUID(), artifact: .init(id: .init(digest: .init(digest: digest), kind: .init("ipa")),
            byteCount: file.byteCount, storageReferenceID: file.id), operation: operation, scope: scope,
            generations: generations, deadline: deadline, issuedAt: ContinuityClock().now())
        payload = try RecoveryResource(partition: .init(family: .artifactFiles,
            scope: scope, storage: .files(rootID: file.rootID)), reference: .file(file))
    }

    func payloadReplacingDigest() throws -> RecoveryResource {
        guard case .file(let file) = payload.reference else { throw CocoaError(.fileReadCorruptFile) }
        let other = try ProtectedFileReference(id: file.id, rootID: file.rootID, owner: file.owner, operation: file.operation,
            scope: file.scope, generations: file.generations, digest: .init(bytes: Data(repeating: 3, count: 32)),
            byteCount: file.byteCount, revision: file.revision + 1)
        return try RecoveryResource(partition: payload.key.partition, reference: .file(other))
    }

    func input(password: Bool = true) throws -> ProtectedIdentityInput {
        let material = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .signingKey, operation: operation, scope: ownerScope, generations: ownerGenerations, deadline: deadline)
        let passphrase = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .identityImportPassword, operation: operation, scope: ownerScope, generations: ownerGenerations, deadline: deadline)
        return try ProtectedIdentityInput(operation: operation, scope: ownerScope, generations: ownerGenerations,
            material: material, password: password ? passphrase : nil, format: .pkcs12, maximumByteCount: 8_192, deadline: deadline)
    }
}

private actor RecoveryImportOwner: IdentityImportPort {
    static let candidateID = UUID(uuidString: "2151d742-d157-4aea-ba69-4cf094582643")!
    private(set) var reads = 0
    private(set) var commits = 0
    let risks: Set<IdentityImportRisk>
    let commitFailure: FailureCode?

    init(risks: Set<IdentityImportRisk> = [], commitFailure: FailureCode? = nil) {
        self.risks = risks
        self.commitFailure = commitFailure
    }

    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        reads += 1
        let digest = try SHA256Digest(bytes: Data(repeating: 9, count: 32))
        let team = AccountTeamKey(accountID: try XCTUnwrap(input.scope.accountID), appleTeamID: try XCTUnwrap(input.scope.teamID))
        let key = SecretRef(id: Self.candidateID, owner: .identities, purpose: .signingKey,
            scope: input.scope, generations: input.generations, protectionClass: .signingKey)
        let certificate = SecretRef(id: UUID(), owner: .identities, purpose: .identityCertificateMaterial,
            scope: input.scope, generations: input.generations, protectionClass: .identityCertificateMaterial)
        return try IdentityCandidate(id: Self.candidateID, revision: .init(rawValue: 1), operation: input.operation,
            scope: input.scope, generations: input.generations, signingKey: .init(certificateID: .init(digest: digest),
                keyID: .init(Self.candidateID), publicKeyFingerprint: .init(digest: digest), accountTeam: team),
            stagedKey: key, stagedCertificateMaterial: certificate,
            importEvidence: .init(inputDigest: digest, risks: risks),
            validity: .init(notBefore: Date(timeIntervalSince1970: 1), notAfter: Date(timeIntervalSince1970: 2)),
            origin: .imported, deadline: input.deadline)
    }

    func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID {
        commits += 1
        XCTAssertEqual(interaction, .foreground)
        if let commitFailure {
            throw Failure(classification: .init(domain: .persistence, code: commitFailure, phase: .committing,
                retry: .never, effectCertainty: commitFailure == .unknownOutcome ? .unknown : .unavailable, recoveryAction: .none),
                operationID: candidate.operation.operationID, attemptID: candidate.operation.attemptID, scope: candidate.scope)
        }
        return .init(candidate.id)
    }
}
