import CryptoKit
import XCTest
import ByStoreDomain
@testable import ByStoreInfrastructure

final class BSTIDN0009Tests: XCTestCase {
    func testAppleSecurityEvaluatorKeepsMalformedCertificateMaterialUnknown() async throws {
        let scope = try Scope(installationID: InstallationID(rawValue: UUID()))
        let generations = ContextGenerations()
        let identity = try IdentityReference(
            identityID: IdentityID(rawValue: UUID()),
            scope: scope,
            generations: generations,
            inventoryRevision: IdentityInventoryRevision(rawValue: 1),
            identityRevision: IdentityRevision(rawValue: 1)
        )
        let leaf = Data([0x30, 0x01, 0x41])
        let issuer = Data([0x30, 0x01, 0x42])
        let certificateID = CertificateID(
            digest: try SHA256Digest(bytes: Data(SHA256.hash(data: leaf)))
        )
        let material = try IdentityCertificateMaterialRead(
            identity: identity,
            certificateID: certificateID,
            leafDER: leaf,
            issuerDER: issuer
        )
        let operation = OperationIdentity(
            operationID: OperationID(rawValue: UUID()),
            attemptID: AttemptID(rawValue: UUID()),
            requestID: RequestID(rawValue: UUID())
        )
        let request = try CertificateStatusEvaluationRequest(
            material: material,
            operation: operation,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max)),
            requestedAt: Date()
        )

        let result = try await OCSPClient().evaluateCertificateStatus(request)

        XCTAssertEqual(result.identity, identity)
        XCTAssertEqual(result.certificateID, certificateID)
        XCTAssertEqual(result.status, .unknown)
        XCTAssertNil(result.evidenceLevel)
        XCTAssertNil(result.observedAt)
        XCTAssertNil(result.platformValidUntil)
    }
}
