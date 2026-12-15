import CryptoKit
import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreInfrastructure

final class BSTIDN0009OCSPTests: XCTestCase {
    func testEvaluationCompletionGateIgnoresLatePlatformCallbacksAfterCancellation() async throws {
        let gate = OCSPEvaluationCompletionGate()
        let callback = IDN0009CompletionCallbackBox()
        let started = expectation(description: "Platform evaluation admission")
        let task = Task {
            await gate.wait(
                until: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max))
            ) { completion in
                callback.set(completion)
                started.fulfill()
            }
        }

        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        let result = await task.value
        XCTAssertNil(result, "Cancellation must detach the caller before a late platform callback.")
        callback.complete(.good(validUntil: Date(timeIntervalSince1970: 2_000_000_000)))
        callback.complete(.revoked(validUntil: nil))
    }

    func testAuthenticatedPositiveAssessmentIsBoundToExactM06Material() async throws {
        let fixture = try OCSPFixture()
        let client = OCSPClient(testEvaluator: { _, date in
            .good(validUntil: date.addingTimeInterval(600))
        })

        let evidence = try await client.evaluateCertificateStatus(fixture.request)
        XCTAssertEqual(evidence.identity, fixture.identity)
        XCTAssertEqual(evidence.certificateID, fixture.certificateID)
        XCTAssertEqual(evidence.status, .good)
        XCTAssertEqual(evidence.evidenceLevel, .cryptographicallyVerified)
        XCTAssertEqual(evidence.observedAt, fixture.now)
        XCTAssertEqual(evidence.platformValidUntil, fixture.now.addingTimeInterval(600))
        XCTAssertNil(evidence.nextAction)
        XCTAssertFalse(evidence.description.contains("private-ocsp-sentinel"))
    }

    func testUnattributedRevokedAssessmentIsDowngradedToUnknownAndUnavailableStaysDistinct() async throws {
        let fixture = try OCSPFixture()
        let revoked = try await OCSPClient(testEvaluator: { _, _ in .revoked(validUntil: nil) })
            .evaluateCertificateStatus(fixture.request)
        XCTAssertEqual(revoked.status, .unknown)
        XCTAssertEqual(revoked.nextAction, .inspectIdentity)
        XCTAssertNotEqual(revoked.status, .good)

        let unavailable = try await OCSPClient(testEvaluator: { _, _ in .unavailable })
            .evaluateCertificateStatus(fixture.request)
        XCTAssertEqual(unavailable.status, .unavailable)
        XCTAssertEqual(unavailable.nextAction, .retryWhenAvailable)
        XCTAssertNotEqual(unavailable.status, .revoked)
    }

    func testUnknownUntrustedResultDoesNotBecomePositiveStatus() async throws {
        let fixture = try OCSPFixture()
        let evidence = try await OCSPClient(testEvaluator: { _, _ in .unknown })
            .evaluateCertificateStatus(fixture.request)

        XCTAssertEqual(evidence.status, .unknown)
        XCTAssertNil(evidence.evidenceLevel)
        XCTAssertNil(evidence.observedAt)
        XCTAssertEqual(evidence.nextAction, .inspectIdentity)
        XCTAssertNotEqual(evidence.status, .good)
    }

    func testProductionSecurityPathFailsClosedOnMalformedOrDigestMismatchedMaterial() async throws {
        let fixture = try OCSPFixture(leaf: Data([0x30, 0x01, 0x01]))
        let evidence = try await OCSPClient().evaluateCertificateStatus(fixture.request)

        XCTAssertEqual(evidence.status, .unknown)
        XCTAssertEqual(evidence.nextAction, .inspectIdentity)
        XCTAssertNil(evidence.evidenceLevel)
        XCTAssertFalse(evidence.debugDescription.contains("private-ocsp-sentinel"))
    }

    func testAppleSecurityAuthenticatesPositiveOfflineOCSPForExactLeafAndIssuer() async throws {
        let leaf = try IDN0009PlatformFixture.data(named: "leaf", extension: "der")
        let issuer = try IDN0009PlatformFixture.data(named: "issuer", extension: "der")
        let response = try IDN0009PlatformFixture.data(named: "leaf-good", extension: "ocsp")
        let fixture = try OCSPFixture(
            leaf: leaf,
            issuer: issuer,
            now: Date(timeIntervalSince1970: 1_798_761_600)
        )

        let result = await OCSPSecurityEvaluation.evaluateFixture(
            fixture.material,
            at: fixture.now,
            deadline: fixture.request.deadline,
            anchorDER: issuer,
            ocspResponse: response
        )
        guard case .good(let validUntil) = result else {
            return XCTFail("Apple Security must accept only the fixture's positive, signed OCSP response and exact chain.")
        }
        XCTAssertGreaterThan(validUntil, fixture.now)
    }

    func testAppleSecurityDoesNotAcceptGenericTrustWithoutPositiveOCSP() async throws {
        let leaf = try IDN0009PlatformFixture.data(named: "leaf", extension: "der")
        let issuer = try IDN0009PlatformFixture.data(named: "issuer", extension: "der")
        let fixture = try OCSPFixture(
            leaf: leaf,
            issuer: issuer,
            now: Date(timeIntervalSince1970: 1_798_761_600)
        )

        let result = await OCSPSecurityEvaluation.evaluateFixture(
            fixture.material,
            at: fixture.now,
            deadline: fixture.request.deadline,
            anchorDER: issuer,
            ocspResponse: nil
        )
        XCTAssertFalse(result.isGood)
        XCTAssertFalse(result.isLeafRevoked)
    }

    func testAppleSecurityNeverAttributesChainRevocationToLeafAndRejectsIssuerMismatch() async throws {
        let leaf = try IDN0009PlatformFixture.data(named: "leaf", extension: "der")
        let issuer = try IDN0009PlatformFixture.data(named: "issuer", extension: "der")
        let wrongIssuer = try IDN0009PlatformFixture.data(named: "wrong-issuer", extension: "der")
        let revokedResponse = try IDN0009PlatformFixture.data(named: "leaf-revoked", extension: "ocsp")
        let fixture = try OCSPFixture(
            leaf: leaf,
            issuer: issuer,
            now: Date(timeIntervalSince1970: 1_798_761_600)
        )

        let revoked = await OCSPSecurityEvaluation.evaluateFixture(
            fixture.material,
            at: fixture.now,
            deadline: fixture.request.deadline,
            anchorDER: issuer,
            ocspResponse: revokedResponse
        )
        XCTAssertFalse(revoked.isLeafRevoked, "Apple's chain error does not identify a certificate-specific revocation subject.")

        let substitutedMaterial = try IdentityCertificateMaterialRead(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            leafDER: leaf,
            issuerDER: wrongIssuer
        )
        let mismatch = await OCSPSecurityEvaluation.evaluateFixture(
            substitutedMaterial,
            at: fixture.now,
            deadline: fixture.request.deadline,
            anchorDER: issuer,
            ocspResponse: try IDN0009PlatformFixture.data(named: "leaf-good", extension: "ocsp")
        )
        XCTAssertFalse(mismatch.isGood, "The evaluated issuer must byte-match the M06-bound expected issuer.")
    }

    func testCancelledOrExpiredEvaluationStopsBeforeSecurityEvaluation() async throws {
        let fixture = try OCSPFixture()
        let counter = OCSPCallCounter()
        let client = OCSPClient(testEvaluator: { _, _ in
            counter.increment()
            return .unknown
        })

        let cancellationCode = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await client.evaluateCertificateStatus(fixture.request)
                return nil as FailureCode?
            } catch let failure as Failure {
                return failure.code
            } catch {
                return nil as FailureCode?
            }
        }.value
        XCTAssertEqual(cancellationCode, .cancelled)
        XCTAssertEqual(counter.value, 0)

        let expiredRequest = try CertificateStatusEvaluationRequest(
            material: fixture.material,
            operation: fixture.operation,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: 1)),
            requestedAt: fixture.now
        )
        do {
            _ = try await client.evaluateCertificateStatus(expiredRequest)
            XCTFail("An expired evaluation must stop before Security work")
        } catch let failure as Failure {
            XCTAssertEqual(failure.code, .deadlineExceeded)
        }
        XCTAssertEqual(counter.value, 0)
    }
}

private final class IDN0009CompletionCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (OCSPTrustAssessment) -> Void)?

    func set(_ callback: @escaping @Sendable (OCSPTrustAssessment) -> Void) {
        lock.lock()
        self.callback = callback
        lock.unlock()
    }

    func complete(_ value: OCSPTrustAssessment) {
        lock.lock()
        let callback = self.callback
        lock.unlock()
        callback?(value)
    }
}

private struct OCSPFixture {
    let now: Date
    let identity: IdentityReference
    let certificateID: CertificateID
    let material: IdentityCertificateMaterialRead
    let operation: OperationIdentity
    let request: CertificateStatusEvaluationRequest

    init(
        leaf: Data = Data([0x30, 0x03, 0x01, 0x02, 0x03]),
        issuer: Data = Data([0x30, 0x03, 0x04, 0x05, 0x06]),
        now: Date = Date(timeIntervalSince1970: 1_700_000_000),
        certificateDigestOverride: Data? = nil
    ) throws {
        self.now = now
        let scope = try Scope(installationID: InstallationID(rawValue: Self.uuid(1)))
        let generation = ContextGenerations()
        operation = OperationIdentity(
            operationID: OperationID(rawValue: Self.uuid(2)),
            attemptID: AttemptID(rawValue: Self.uuid(3))
        )
        identity = try IdentityReference(
            identityID: IdentityID(rawValue: Self.uuid(4)),
            scope: scope,
            generations: generation,
            inventoryRevision: IdentityInventoryRevision(rawValue: 1),
            identityRevision: IdentityRevision(rawValue: 1)
        )
        let digestBytes = certificateDigestOverride ?? Data(SHA256.hash(data: leaf))
        certificateID = CertificateID(digest: try SHA256Digest(bytes: digestBytes))
        material = try IdentityCertificateMaterialRead(
            identity: identity,
            certificateID: certificateID,
            leafDER: leaf,
            issuerDER: issuer
        )
        request = try CertificateStatusEvaluationRequest(
            material: material,
            operation: operation,
            deadline: MonotonicDeadline(instant: MonotonicInstant(uptimeNanoseconds: UInt64.max)),
            requestedAt: now
        )
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private enum IDN0009PlatformFixture {
    static func data(named name: String, extension fileExtension: String) throws -> Data {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: fileExtension,
            subdirectory: "BSTIDN0009"
        ) else {
            throw NSError(domain: "BSTIDN0009 fixture missing", code: 1)
        }
        return try Data(contentsOf: url)
    }
}

private extension OCSPTrustAssessment {
    var isGood: Bool {
        if case .good = self { return true }
        return false
    }

    var isLeafRevoked: Bool {
        if case .revoked = self { return true }
        return false
    }
}

private final class OCSPCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}
