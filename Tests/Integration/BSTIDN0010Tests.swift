import ByStoreDomain
import ByStoreWorkflows
import Foundation
import XCTest

/// Deterministic workflow boundary tests. Cryptographic and durable admission tests run in the
/// host-only infrastructure suite using the existing synthetic PKCS#12 fixtures.
final class BSTIDN0010Tests: XCTestCase {
    func testConfirmedImportReturnsExactOwnerIdentity() async throws {
        let input = try makeInput()
        let port = P12WorkflowTestPort(mode: .success)
        let result = await P12IdentityImport(identities: port, clock: P12WorkflowClock()).run(input, interaction: .foreground)
        guard case .imported(let identity) = result else { return XCTFail("Expected confirmed import") }
        let calls = await port.calls
        XCTAssertEqual(identity.rawValue, P12WorkflowTestPort.candidateID)
        XCTAssertEqual(calls, ["stage", "commit"])
        XCTAssertFalse(String(reflecting: result).contains(input.material.id.uuidString))
    }

    func testTypedRejectionsAndUnknownOutcomesNeverRetry() async throws {
        for code in [FailureCode.invalidInput, .integrityFailure, .duplicateIdentity, .conflictingIdentity,
                     .userRejected, .staleGeneration, .deadlineExceeded, .persistenceFailure, .partialEffect, .unknownOutcome] {
            let input = try makeInput()
            let port = P12WorkflowTestPort(mode: .commitFailure(code))
            let result = await P12IdentityImport(identities: port, clock: P12WorkflowClock()).run(input, interaction: .foreground)
            switch result {
            case .rejected(let failure):
                XCTAssertNotEqual(code, .partialEffect)
                XCTAssertNotEqual(code, .unknownOutcome)
                XCTAssertEqual(failure.code, code)
            case .reconciliationRequired(let failure):
                XCTAssertTrue(code == .partialEffect || code == .unknownOutcome)
                XCTAssertEqual(failure.code, .unknownOutcome)
                XCTAssertEqual(failure.retry, .afterReconciliation)
            case .imported: XCTFail("A rejected or uncertain operation cannot succeed")
            }
            let calls = await port.calls
            XCTAssertEqual(calls, ["stage", "commit"])
            XCTAssertFalse(String(reflecting: result).contains(input.material.id.uuidString))
        }
    }

    func testCancelledExpiredAndMismatchedCandidatesDoNotCommit() async throws {
        let input = try makeInput()
        let expired = P12IdentityImport(identities: P12WorkflowTestPort(mode: .success), clock: P12WorkflowClock(now: 1_000))
        guard case .rejected(let expiry) = await expired.run(input, interaction: .foreground) else {
            return XCTFail("Expected expiry")
        }
        XCTAssertEqual(expiry.code, .deadlineExceeded)

        for mode in [P12WorkflowTestPort.Mode.cancelAfterStage, .mismatched] {
            let port = P12WorkflowTestPort(mode: mode)
            let task = Task { await P12IdentityImport(identities: port, clock: P12WorkflowClock()).run(input, interaction: .foreground) }
            guard case .rejected(let failure) = await task.value else { return XCTFail("Expected rejection") }
            XCTAssertEqual(failure.code, mode == .cancelAfterStage ? .cancelled : .staleGeneration)
            let calls = await port.calls
            XCTAssertEqual(calls, ["stage"])
        }
    }

    func testCancellationAfterConfirmedCommitDoesNotEraseSuccess() async throws {
        let port = P12WorkflowTestPort(mode: .cancelAfterCommit)
        let input = try makeInput()
        let task = Task { await P12IdentityImport(identities: port, clock: P12WorkflowClock()).run(input, interaction: .foreground) }
        guard case .imported(let identity) = await task.value else { return XCTFail("Commit remains confirmed") }
        XCTAssertEqual(identity.rawValue, P12WorkflowTestPort.candidateID)
    }

    func testUnexpectedPostSubmissionFailureRequiresReconciliation() async throws {
        let port = P12WorkflowTestPort(mode: .unexpectedFailure)
        guard case .reconciliationRequired(let failure) = await P12IdentityImport(
            identities: port, clock: P12WorkflowClock()
        ).run(try makeInput(), interaction: .foreground) else { return XCTFail("Expected reconciliation") }
        XCTAssertEqual(failure.code, .unknownOutcome)
        XCTAssertEqual(failure.effectCertainty, .unknown)
    }

    private func makeInput() throws -> ProtectedIdentityInput {
        let scope = try Scope(installationID: InstallationID(rawValue: UUID(uuidString: "90000000-0000-0000-0000-000000000002")!), accountID: AccountID(rawValue: UUID(uuidString: "90000000-0000-0000-0000-000000000003")!),
                              teamID: AppleTeamID(rawValue: "ABCDE12345"))
        let generations = ContextGenerations(account: AccountGeneration(rawValue: 1), team: TeamGeneration(rawValue: 1))
        let operation = OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: AttemptID(rawValue: UUID()))
        let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1_000))
        let material = SecretInput(id: UUID(), issuer: .appPresentation, intendedConsumer: .identities,
            purpose: .signingKey, operation: operation, scope: scope, generations: generations, deadline: deadline)
        return try ProtectedIdentityInput(operation: operation, scope: scope, generations: generations, material: material,
            format: .pkcs12, maximumByteCount: 1024, deadline: deadline)
    }
}

private struct P12WorkflowClock: MonotonicClock {
    var instant: UInt64 = 100
    func now() -> MonotonicInstant { MonotonicInstant(uptimeNanoseconds: instant) }
    init(now: UInt64 = 100) { self.instant = now }
}

private actor P12WorkflowTestPort: IdentityImportPort {
    enum Mode: Equatable, Sendable {
        case success, cancelAfterStage, mismatched, cancelAfterCommit, unexpectedFailure
        case commitFailure(FailureCode)
    }
    static let candidateID = UUID(uuidString: "90000000-0000-0000-0000-000000000001")!
    private let mode: Mode
    private(set) var calls: [String] = []
    init(mode: Mode) { self.mode = mode }

    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        calls.append("stage")
        let digest = try SHA256Digest(bytes: Data(repeating: 1, count: 32))
        let team = AccountTeamKey(accountID: try XCTUnwrap(input.scope.accountID), appleTeamID: try XCTUnwrap(input.scope.teamID))
        let signingKey = SigningIdentityKey(certificateID: CertificateID(digest: digest), keyID: KeyID(Self.candidateID),
            publicKeyFingerprint: PublicKeyFingerprint(digest: digest), accountTeam: team)
        let key = SecretRef(id: Self.candidateID, owner: .identities, purpose: .signingKey,
            scope: input.scope, generations: input.generations, protectionClass: .signingKey)
        let cert = SecretRef(id: UUID(), owner: .identities, purpose: .identityCertificateMaterial,
            scope: input.scope, generations: input.generations, protectionClass: .identityCertificateMaterial)
        let operation = mode == .mismatched
            ? OperationIdentity(operationID: OperationID(rawValue: UUID()), attemptID: input.operation.attemptID)
            : input.operation
        let candidate = try IdentityCandidate(id: Self.candidateID, revision: IdentityCandidateRevision(rawValue: 1),
            operation: operation, scope: input.scope, generations: input.generations, signingKey: signingKey,
            stagedKey: key, stagedCertificateMaterial: cert, importEvidence: IdentityImportEvidence(inputDigest: digest, risks: []),
            validity: CertificateValidity(notBefore: Date(timeIntervalSince1970: 1), notAfter: Date(timeIntervalSince1970: 2)),
            origin: .imported, deadline: input.deadline)
        if mode == .cancelAfterStage { withUnsafeCurrentTask { $0?.cancel() } }
        return candidate
    }

    func commitPKCS12Candidate(_ candidate: IdentityCandidate, interaction: InteractionPolicy) async throws -> IdentityID {
        calls.append("commit")
        if case .commitFailure(let code) = mode {
            let certainty: EffectCertainty = code == .partialEffect ? .partial : (code == .unknownOutcome ? .unknown : .unavailable)
            throw Failure(classification: FailureClassification(domain: .security, code: code, phase: .committing,
                retry: .never, effectCertainty: certainty, recoveryAction: .none), scope: candidate.scope)
        }
        if mode == .unexpectedFailure { throw CocoaError(.fileWriteUnknown) }
        if mode == .cancelAfterCommit { withUnsafeCurrentTask { $0?.cancel() } }
        return IdentityID(candidate.id)
    }
}
