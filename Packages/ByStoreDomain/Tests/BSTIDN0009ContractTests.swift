import Foundation
import XCTest
@testable import ByStoreDomain

final class BSTIDN0009ContractTests: XCTestCase {
    func testCertificateMaterialBundleRoundTripsWithBoundedVersionedFraming() throws {
        let fixture = try StatusDomainFixture()
        let chain = [Data([0x30, 0x02, 0x11, 0x12]), Data([0x30, 0x02, 0x21, 0x22])]
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID,
            leafDER: Data([0x30, 0x03, 0x01, 0x02, 0x03]),
            issuerDER: Data([0x30, 0x03, 0x04, 0x05, 0x06]),
            chainDER: chain
        )

        let restored = try IdentityCertificateMaterialBundle(encoded: bundle.encodedForVault())
        XCTAssertEqual(restored, bundle)
        XCTAssertTrue(restored.description.contains("<redacted>"))
        XCTAssertFalse(restored.debugDescription.contains("private-certificate-der-sentinel"))
    }

    func testCertificateMaterialBundleAcceptsExactEncodedLimitAndRejectsOneByteOver() throws {
        let fixture = try StatusDomainFixture()
        let exactLeafLength = IdentityCertificateMaterialBundle.maximumEncodedBytes - 53
        let exact = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID,
            leafDER: Data(repeating: 0x30, count: exactLeafLength),
            issuerDER: Data([0x30])
        )
        XCTAssertEqual(exact.encodedForVault().count, IdentityCertificateMaterialBundle.maximumEncodedBytes)

        XCTAssertThrowsError(try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID,
            leafDER: Data(repeating: 0x30, count: exactLeafLength + 1),
            issuerDER: Data([0x30])
        ))
    }

    func testCertificateMaterialBundleReopensLegacyV1WithoutIntermediates() throws {
        let fixture = try StatusDomainFixture()
        let leaf = Data([0x30, 0x01, 0x01])
        let issuer = Data([0x30, 0x01, 0x02])
        var legacy = Data([0x42, 0x53, 0x54, 0x43, 0x45, 0x52, 0x54, 0x01])
        append(UInt32(leaf.count), to: &legacy)
        append(UInt32(issuer.count), to: &legacy)
        legacy.append(fixture.certificateID.digest.bytes)
        legacy.append(leaf)
        legacy.append(issuer)

        let restored = try IdentityCertificateMaterialBundle(encoded: legacy)
        XCTAssertEqual(restored.certificateID, fixture.certificateID)
        XCTAssertEqual(restored.leafDER, leaf)
        XCTAssertEqual(restored.issuerDER, issuer)
        XCTAssertTrue(restored.chainDER.isEmpty)
        XCTAssertEqual(try IdentityCertificateMaterialBundle(encoded: restored.encodedForVault()), restored)
    }

    func testCertificateMaterialBundleRejectsTruncationAndLengthTampering() throws {
        let fixture = try StatusDomainFixture()
        let bundle = try IdentityCertificateMaterialBundle(
            certificateID: fixture.certificateID,
            leafDER: Data([0x30, 0x01]),
            issuerDER: Data([0x30, 0x02])
        )
        let encoded = bundle.encodedForVault()
        XCTAssertThrowsError(try IdentityCertificateMaterialBundle(encoded: Data(encoded.dropLast())))

        var tampered = encoded
        tampered[11] = tampered[11] &+ 1
        XCTAssertThrowsError(try IdentityCertificateMaterialBundle(encoded: tampered))
    }

    func testStatusEvidenceRequiresAuthenticatedFreshnessForPositiveResults() throws {
        let fixture = try StatusDomainFixture()
        let observedAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertThrowsError(try CertificateStatusEvidence(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            status: .good,
            evidenceLevel: .claim,
            observedAt: observedAt,
            platformValidUntil: observedAt.addingTimeInterval(60),
            nextAction: nil
        ))
        XCTAssertThrowsError(try CertificateStatusEvidence(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            status: .good,
            evidenceLevel: .cryptographicallyVerified,
            observedAt: observedAt,
            platformValidUntil: nil,
            nextAction: nil
        ))
        XCTAssertThrowsError(try CertificateStatusEvidence(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            status: .unknown,
            evidenceLevel: .cryptographicallyVerified,
            observedAt: observedAt,
            platformValidUntil: nil,
            nextAction: .inspectIdentity
        ))
        XCTAssertThrowsError(try CertificateStatusEvidence(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            status: .revoked,
            evidenceLevel: .cryptographicallyVerified,
            observedAt: observedAt,
            platformValidUntil: nil,
            nextAction: .replaceCertificate
        ), "A local observation time cannot establish authenticated revocation freshness.")
    }

    func testStatusValuesAreRedactedAndUnavailableCarriesRecoveryAction() throws {
        let fixture = try StatusDomainFixture()
        let unavailable = try CertificateStatusEvidence(
            identity: fixture.identity,
            certificateID: fixture.certificateID,
            status: .unavailable,
            evidenceLevel: nil,
            observedAt: nil,
            platformValidUntil: nil,
            nextAction: .retryWhenAvailable
        )

        XCTAssertEqual(unavailable.nextAction, .retryWhenAvailable)
        XCTAssertFalse(unavailable.description.contains("private-certificate-der-sentinel"))
        XCTAssertFalse(unavailable.debugDescription.contains(fixture.identity.identityID.rawValue.uuidString))
        requireSendable(CertificateStatusEvidence.self)
        requireSendable(CertificateStatusEvaluationRequest.self)
        requireSendable(CertificateStatusEvaluationPort.self)
    }

    private func append(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }
}

private struct StatusDomainFixture {
    let identity: IdentityReference
    let certificateID: CertificateID

    init() throws {
        let scope = try Scope(installationID: InstallationID(rawValue: Self.uuid(1)))
        certificateID = CertificateID(digest: try SHA256Digest(bytes: Data(repeating: 0x77, count: 32)))
        identity = try IdentityReference(
            identityID: IdentityID(rawValue: Self.uuid(2)),
            scope: scope,
            generations: ContextGenerations(),
            inventoryRevision: IdentityInventoryRevision(rawValue: 1),
            identityRevision: IdentityRevision(rawValue: 1)
        )
    }

    private static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (byte, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }
}

private func requireSendable<T: Sendable>(_: T.Type) {}
