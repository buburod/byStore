import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreWorkflows

final class BSTIDN0009WorkflowTests: XCTestCase {
    func testFreshAuthenticatedStatusIsRevisionBoundAndCappedByIdentityPolicyAge() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(
            status: .good,
            observedAt: fixture.now.addingTimeInterval(-30),
            validUntil: fixture.now.addingTimeInterval(300)
        )
        let identityPort = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let statusPort = StatusEvaluationFake(evidence: evidence)
        let result = try await fixture.service(identities: identityPort, evaluator: statusPort).inspect(fixture.request())

        XCTAssertEqual(result.expiration.result, .valid)
        XCTAssertEqual(result.revocation.status, .good)
        XCTAssertEqual(result.revocation.evidenceLevel, .cryptographicallyVerified)
        XCTAssertEqual(result.evidenceFreshUntil, fixture.now.addingTimeInterval(30))
        XCTAssertEqual(result.expiration.identityRevision, fixture.reference.identityRevision)
        let inspectionCount = await identityPort.inspectCount()
        let materialReadCount = await identityPort.materialReadCount()
        let evaluationCount = await statusPort.callCount()
        XCTAssertEqual(inspectionCount, 2)
        XCTAssertEqual(materialReadCount, 1)
        XCTAssertEqual(evaluationCount, 1)
        XCTAssertEqual(fixture.report.certificate.revocation.status, .unknown, "Status observations are not persisted into M06 identity state.")
        XCTAssertFalse(result.debugDescription.contains("private-status-sentinel"))
    }

    func testStalePositiveEvidenceIsDowngradedToUnknownInsteadOfTrusted() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(
            status: .good,
            observedAt: fixture.now.addingTimeInterval(-61),
            validUntil: fixture.now.addingTimeInterval(300)
        )
        let identityPort = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let result = try await fixture.service(
            identities: identityPort,
            evaluator: StatusEvaluationFake(evidence: evidence)
        ).inspect(fixture.request(maximumAge: 60))

        XCTAssertEqual(result.revocation.status, .unknown)
        XCTAssertEqual(result.revocation.evidenceLevel, nil)
        XCTAssertEqual(result.revocation.nextAction, .retryWhenAvailable)
        XCTAssertNil(result.evidenceFreshUntil)
    }

    func testFreshObservationCannotMakeUndatedRevocationEvidenceAuthoritative() async throws {
        let fixture = try StatusFixture()
        XCTAssertThrowsError(try fixture.evidence(
            status: .revoked,
            observedAt: fixture.now,
            validUntil: nil
        ), "Revocation evidence without platform validity must not enter the workflow as fresh.")
    }

    func testPlatformUnavailableIsNotRevokedAndReturnsPermittedRetryAction() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(
            status: .unavailable,
            nextAction: .retryWhenAvailable
        )
        let identityPort = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let result = try await fixture.service(
            identities: identityPort,
            evaluator: StatusEvaluationFake(evidence: evidence)
        ).inspect(fixture.request())

        XCTAssertEqual(result.revocation.status, .unavailable)
        XCTAssertNotEqual(result.revocation.status, .revoked)
        XCTAssertEqual(result.revocation.nextAction, .retryWhenAvailable)
        XCTAssertNil(result.evidenceFreshUntil)
    }

    func testUntrustedOrMalformedEvidenceRemainsUnknown() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(status: .unknown, nextAction: .inspectIdentity)
        let identityPort = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let result = try await fixture.service(
            identities: identityPort,
            evaluator: StatusEvaluationFake(evidence: evidence)
        ).inspect(fixture.request())

        XCTAssertEqual(result.revocation.status, .unknown)
        XCTAssertEqual(result.revocation.nextAction, .inspectIdentity)
        XCTAssertNil(result.evidenceFreshUntil)
    }

    func testIdentityRevisionIsRecheckedAfterStatusEvaluation() async throws {
        let fixture = try StatusFixture()
        let nextReport = try fixture.makeReport(revision: 2)
        let evidence = try fixture.evidence(
            status: .good,
            observedAt: fixture.now,
            validUntil: fixture.now.addingTimeInterval(300)
        )
        let identityPort = StatusIdentityFake(reports: [fixture.report, nextReport], material: fixture.material)
        do {
            _ = try await fixture.service(
                identities: identityPort,
                evaluator: StatusEvaluationFake(evidence: evidence)
            ).inspect(fixture.request())
            XCTFail("The status must not be returned for a replaced identity revision")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .staleGeneration)
        }
    }

    func testCancellationBeforeReadDoesNotCallOwnerOrStatusEvaluator() async throws {
        let fixture = try StatusFixture()
        let identityPort = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let statusPort = StatusEvaluationFake(evidence: try fixture.evidence(status: .unknown, nextAction: .inspectIdentity))
        let service = fixture.service(identities: identityPort, evaluator: statusPort)
        let code = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await service.inspect(fixture.request())
                return nil as FailureCode?
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil as FailureCode?
            }
        }.value

        XCTAssertEqual(code, .cancelled)
        let inspectionCount = await identityPort.inspectCount()
        let materialReadCount = await identityPort.materialReadCount()
        let evaluationCount = await statusPort.callCount()
        XCTAssertEqual(inspectionCount, 0)
        XCTAssertEqual(materialReadCount, 0)
        XCTAssertEqual(evaluationCount, 0)
    }

    func testCancellationAtFinalPublicationBoundaryPreventsStatusDelivery() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(
            status: .good,
            observedAt: fixture.now,
            validUntil: fixture.now.addingTimeInterval(300)
        )
        let identities = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let evaluator = StatusEvaluationFake(evidence: evidence)
        let clock = StatusBoundaryClock(cancelAtCall: 6)
        let service = fixture.service(identities: identities, evaluator: evaluator, monotonicNow: { clock.now() })

        do {
            _ = try await service.inspect(fixture.request())
            XCTFail("Cancellation at the final publication boundary must prevent delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let evaluationCount = await evaluator.callCount()
        let inspectionCount = await identities.inspectCount()
        XCTAssertEqual(evaluationCount, 1)
        XCTAssertEqual(inspectionCount, 2)
    }

    func testDeadlineAtFinalPublicationBoundaryPreventsStatusDelivery() async throws {
        let fixture = try StatusFixture()
        let evidence = try fixture.evidence(
            status: .good,
            observedAt: fixture.now,
            validUntil: fixture.now.addingTimeInterval(300)
        )
        let identities = StatusIdentityFake(reports: [fixture.report], material: fixture.material)
        let evaluator = StatusEvaluationFake(evidence: evidence)
        let clock = StatusBoundaryClock(expireAtCall: 6, deadlineValue: fixture.deadline.instant.uptimeNanoseconds)
        let service = fixture.service(identities: identities, evaluator: evaluator, monotonicNow: { clock.now() })

        do {
            _ = try await service.inspect(fixture.request())
            XCTFail("An expired deadline at the final publication boundary must prevent delivery.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        let evaluationCount = await evaluator.callCount()
        let inspectionCount = await identities.inspectCount()
        XCTAssertEqual(evaluationCount, 1)
        XCTAssertEqual(inspectionCount, 2)
    }

    func testExpiredCertificateBranchChecksCancellationImmediatelyBeforePublication() async throws {
        let fixture = try StatusFixture()
        let expired = try fixture.makeReport(validity: CertificateValidity(
            notBefore: fixture.now.addingTimeInterval(-300),
            notAfter: fixture.now
        ))
        let identities = StatusIdentityFake(reports: [expired], material: fixture.material)
        let evaluator = StatusEvaluationFake(evidence: try fixture.evidence(status: .unknown, nextAction: .inspectIdentity))
        let clock = StatusBoundaryClock(cancelAtCall: 3)
        let service = fixture.service(identities: identities, evaluator: evaluator, monotonicNow: { clock.now() })

        do {
            _ = try await service.inspect(fixture.request())
            XCTFail("The early temporal result must also check cancellation before publication.")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .cancelled)
        }
        let inspectionCount = await identities.inspectCount()
        let materialReadCount = await identities.materialReadCount()
        let evaluationCount = await evaluator.callCount()
        XCTAssertEqual(inspectionCount, 1)
        XCTAssertEqual(materialReadCount, 0)
        XCTAssertEqual(evaluationCount, 0)
    }

    func testExpiredCertificateDoesNotReadMaterialOrDispatchStatusEvaluation() async throws {
        let fixture = try StatusFixture()
        let expired = try fixture.makeReport(validity: try CertificateValidity(
            notBefore: fixture.now.addingTimeInterval(-300),
            notAfter: fixture.now
        ))
        let identityPort = StatusIdentityFake(reports: [expired], material: fixture.material)
        let statusPort = StatusEvaluationFake(evidence: try fixture.evidence(status: .unknown, nextAction: .inspectIdentity))
        let result = try await fixture.service(identities: identityPort, evaluator: statusPort).inspect(fixture.request())

        XCTAssertEqual(result.expiration.result, .expired)
        XCTAssertEqual(result.revocation.status, .unknown)
        XCTAssertEqual(result.revocation.nextAction, .replaceCertificate)
        let inspectionCount = await identityPort.inspectCount()
        let materialReadCount = await identityPort.materialReadCount()
        let evaluationCount = await statusPort.callCount()
        XCTAssertEqual(inspectionCount, 1)
        XCTAssertEqual(materialReadCount, 0)
        XCTAssertEqual(evaluationCount, 0)
    }
}

private struct StatusFixture {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let scope: Scope
    let generations: ContextGenerations
    let identityID: IdentityID
    let report: IdentityReport
    let reference: IdentityReference
    let material: IdentityCertificateMaterialRead
    let operation: OperationIdentity
    let deadline = MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 10_000))

    init() throws {
        let installation = InstallationID(rawValue: Self.uuid(1))
        let account = AccountID(rawValue: Self.uuid(2))
        let teamID = AppleTeamID(rawValue: "TEAM-IDN-0009")
        let team = AccountTeamKey(accountID: account, appleTeamID: teamID)
        scope = try Scope(installationID: installation, accountID: account, teamID: teamID)
        generations = ContextGenerations(account: AccountGeneration(rawValue: 3), team: TeamGeneration(rawValue: 5))
        identityID = IdentityID(rawValue: Self.uuid(6))
        operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(7)),
            attemptID: AttemptID(rawValue: Self.uuid(8))
        )
        let certificateID = CertificateID(digest: try SHA256Digest(bytes: Data(repeating: 0x11, count: 32)))
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: Self.uuid(9)),
            publicKeyFingerprint: PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x22, count: 32))),
            accountTeam: team
        )
        report = try Self.makeReport(
            identityID: identityID,
            key: key,
            team: team,
            scope: scope,
            generations: generations,
            now: now
        )
        reference = try IdentityReference(
            identityID: identityID,
            scope: scope,
            generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 1),
            identityRevision: report.revision
        )
        material = try IdentityCertificateMaterialRead(
            identity: reference,
            certificateID: certificateID,
            leafDER: Data([0x30, 0x01, 0x01]),
            issuerDER: Data([0x30, 0x01, 0x02])
        )
    }

    func makeReport(revision: UInt64 = 1, validity: CertificateValidity? = nil) throws -> IdentityReport {
        guard let accountID = scope.accountID, let teamID = scope.teamID else {
            throw Failure(classification: FailureClassification(
                domain: .security,
                code: .invalidInput,
                phase: .validating,
                retry: .never,
                effectCertainty: .unavailable,
                recoveryAction: .none
            ))
        }
        let team = AccountTeamKey(accountID: accountID, appleTeamID: teamID)
        let key = report.signingKey
        return try Self.makeReport(
            identityID: identityID,
            key: key,
            team: team,
            scope: scope,
            generations: generations,
            now: now,
            revision: revision,
            validity: validity
        )
    }

    func request(maximumAge: UInt64 = 60) throws -> CertificateStatusRequest {
        CertificateStatusRequest(
            identity: reference,
            operation: operation,
            deadline: deadline,
            policy: try IdentityPolicy(
                use: .localSigning,
                requiresTrustedIssuer: true,
                requiresPositiveRevocationEvidence: true,
                maximumRevocationEvidenceAgeSeconds: maximumAge
            )
        )
    }

    func service(
        identities: any IdentitiesPort,
        evaluator: any CertificateStatusEvaluationPort,
        monotonicNow: @escaping @Sendable () -> MonotonicInstant = { MonotonicInstant(uptimeNanoseconds: 100) }
    ) -> CertificateExpirationStatusService {
        CertificateExpirationStatusService(
            identities: identities,
            evaluator: evaluator,
            monotonicNow: monotonicNow,
            wallNow: { now }
        )
    }

    func evidence(
        status: CertificateRevocationStatus,
        observedAt: Date? = nil,
        validUntil: Date? = nil,
        nextAction: CertificateStatusNextAction? = nil
    ) throws -> CertificateStatusEvidence {
        let isPositive = status == .good || status == .revoked
        return try CertificateStatusEvidence(
            identity: reference,
            certificateID: report.certificate.certificateID,
            status: status,
            evidenceLevel: isPositive ? .cryptographicallyVerified : nil,
            observedAt: isPositive ? (observedAt ?? now) : nil,
            platformValidUntil: validUntil,
            nextAction: status == .revoked ? .replaceCertificate : nextAction
        )
    }

    private static func makeReport(
        identityID: IdentityID,
        key: SigningIdentityKey,
        team: AccountTeamKey,
        scope: Scope,
        generations: ContextGenerations,
        now: Date,
        revision: UInt64 = 1,
        validity: CertificateValidity? = nil
    ) throws -> IdentityReport {
        let certificate = try CertificateMetadata(
            certificateID: key.certificateID,
            publicKeyFingerprint: key.publicKeyFingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=private-status-sentinel"),
            issuer: try CertificateDistinguishedName(rawValue: "CN=issuer-sentinel"),
            teamClaim: team,
            remoteCertificateID: AppleResourceID(rawValue: "idn-0009-certificate"),
            validity: validity ?? CertificateValidity(
                notBefore: now.addingTimeInterval(-60),
                notAfter: now.addingTimeInterval(600)
            ),
            issuerTrust: .unknown,
            revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        return try IdentityReport(
            identityID: identityID,
            signingKey: key,
            keyOwner: .team(team),
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: revision),
            lifecycleStatus: .active,
            keyAvailability: .available,
            keyCorrespondence: .verified,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: now.addingTimeInterval(-60)
        )
    }

    private static func uuid(_ suffix: UInt8) -> UUID {
        UUID(uuid: (suffix, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix))
    }
}

private final class StatusBoundaryClock: @unchecked Sendable {
    private let lock = NSLock()
    private let cancelAtCall: Int?
    private let expireAtCall: Int?
    private let deadlineValue: UInt64
    private var callCount = 0

    init(cancelAtCall: Int? = nil, expireAtCall: Int? = nil, deadlineValue: UInt64 = 10_000) {
        self.cancelAtCall = cancelAtCall
        self.expireAtCall = expireAtCall
        self.deadlineValue = deadlineValue
    }

    func now() -> MonotonicInstant {
        lock.lock()
        callCount += 1
        let current = callCount
        lock.unlock()
        if current == cancelAtCall {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return MonotonicInstant(uptimeNanoseconds: current == expireAtCall ? deadlineValue : 100)
    }
}

private actor StatusIdentityFake: IdentitiesPort {
    private var reports: [IdentityReport]
    private let material: IdentityCertificateMaterialRead
    private var inspections = 0
    private var reads = 0

    init(reports: [IdentityReport], material: IdentityCertificateMaterialRead) {
        self.reports = reports
        self.material = material
    }

    func inspect(_ reference: IdentityReference) async throws -> IdentityReport {
        let index = min(inspections, reports.count - 1)
        inspections += 1
        return reports[index]
    }

    func inspect(_ id: IdentityID, policy: IdentityPolicy) async throws -> IdentityReport {
        throw unavailable(scope: reports[0].scope)
    }

    func readCertificateMaterial(_ request: IdentityCertificateMaterialRequest) async throws -> IdentityCertificateMaterialRead {
        reads += 1
        return material
    }

    func acquire(_ request: IdentityAcquisition, session: SessionLease) async throws -> IdentityID {
        throw unavailable(scope: request.scope.scope)
    }

    func resolve(_ selection: IdentitySelection, context: FrozenContext) async throws -> SigningLease {
        throw unavailable(scope: context.scope)
    }

    func revoke(_ id: IdentityID, session: SessionLease, effect: EffectIntent) async throws -> IdentityReceipt {
        throw unavailable(scope: session.scope.scope)
    }

    func importCandidate(_ input: ProtectedIdentityInput) async throws -> IdentityCandidate {
        throw unavailable(scope: input.scope)
    }

    func stageTransfer(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> OwnerApprovedIdentityBatch {
        throw unavailable(scope: candidate.scope)
    }

    func commit(_ candidate: IdentityCandidate, authorization: ImportAuthorization) async throws -> IdentityID {
        throw unavailable(scope: candidate.scope)
    }

    func inspectCount() -> Int { inspections }
    func materialReadCount() -> Int { reads }

    private func unavailable(scope: Scope?) -> Failure {
        Failure(classification: FailureClassification(
            domain: .application,
            code: .unavailable,
            phase: .observing,
            retry: .safeRead,
            effectCertainty: .unavailable,
            recoveryAction: .retrySafeRead
        ), scope: scope)
    }
}

private actor StatusEvaluationFake: CertificateStatusEvaluationPort {
    private let evidence: CertificateStatusEvidence
    private var calls = 0

    init(evidence: CertificateStatusEvidence) { self.evidence = evidence }

    func evaluateCertificateStatus(_ request: CertificateStatusEvaluationRequest) async throws -> CertificateStatusEvidence {
        calls += 1
        return evidence
    }

    func callCount() -> Int { calls }
}
