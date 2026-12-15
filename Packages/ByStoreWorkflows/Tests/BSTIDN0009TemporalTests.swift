import ByStoreDomain
import Foundation
import XCTest
@testable import ByStoreWorkflows

final class BSTIDN0009TemporalTests: XCTestCase {
    func testValidityUsesHalfOpenCertificateIntervalAtExactBoundaries() throws {
        let fixture = try TemporalFixture()

        XCTAssertEqual(try fixture.status(at: fixture.notBefore.addingTimeInterval(-1)).result, .notYetValid)
        XCTAssertEqual(try fixture.status(at: fixture.notBefore).result, .valid)
        XCTAssertEqual(try fixture.status(at: fixture.notAfter.addingTimeInterval(-1)).result, .valid)
        XCTAssertEqual(try fixture.status(at: fixture.notAfter).result, .expired)
        XCTAssertEqual(try fixture.status(at: fixture.notAfter.addingTimeInterval(1)).result, .expired)
    }

    func testClockChangeReevaluatesTheSameImmutableIdentityRevision() throws {
        let fixture = try TemporalFixture()
        let beforeExpiry = try fixture.status(at: fixture.notAfter.addingTimeInterval(-1))
        let afterExpiry = try fixture.status(at: fixture.notAfter)

        XCTAssertEqual(beforeExpiry.identityID, afterExpiry.identityID)
        XCTAssertEqual(beforeExpiry.identityRevision, afterExpiry.identityRevision)
        XCTAssertEqual(beforeExpiry.certificateID, afterExpiry.certificateID)
        XCTAssertEqual(beforeExpiry.result, .valid)
        XCTAssertEqual(afterExpiry.result, .expired)
        XCTAssertEqual(beforeExpiry.validity, afterExpiry.validity)
    }

    func testMalformedClockFailsWithRedactedTypedFailure() throws {
        let fixture = try TemporalFixture()
        let sentinel = fixture.privateTeam.rawValue

        XCTAssertThrowsError(try fixture.status(at: Date(timeIntervalSince1970: .infinity))) { error in
            let failure = error as? Failure
            XCTAssertEqual(failure?.code, .invalidInput)
            XCTAssertFalse(String(describing: error).contains(sentinel))
            XCTAssertFalse(String(reflecting: error).contains(sentinel))
        }
    }

    func testTemporalStatusRepresentationsAreRedactedAndContainNoAuthorityDecision() throws {
        let fixture = try TemporalFixture()
        let status = try fixture.status(at: fixture.notBefore)

        XCTAssertEqual(status.result, .valid)
        XCTAssertFalse(String(describing: status).contains(fixture.privateTeam.rawValue))
        XCTAssertFalse(String(reflecting: status).contains(fixture.privateTeam.rawValue))
        XCTAssertFalse(String(describing: status).contains("good"))
        XCTAssertFalse(String(reflecting: status).contains("trusted"))
    }
}

private struct TemporalFixture {
    let privateTeam = AppleTeamID("PRIVATE-TEMPORAL-TEAM-SENTINEL")
    let notBefore = Date(timeIntervalSince1970: 1_800_000_000)
    let notAfter = Date(timeIntervalSince1970: 1_800_003_600)
    let report: IdentityReport

    init() throws {
        let installation = InstallationID(rawValue: temporalID(1))
        let account = AccountID(rawValue: temporalID(2))
        let teamKey = AccountTeamKey(accountID: account, appleTeamID: privateTeam)
        let scope = try Scope(installationID: installation, accountID: account, teamID: privateTeam)
        let generations = ContextGenerations(
            account: AccountGeneration(rawValue: 3),
            team: TeamGeneration(rawValue: 4)
        )
        let digest = try SHA256Digest(bytes: Data(repeating: 0x31, count: 32))
        let certificateID = CertificateID(digest: digest)
        let fingerprint = PublicKeyFingerprint(digest: try SHA256Digest(bytes: Data(repeating: 0x42, count: 32)))
        let key = SigningIdentityKey(
            certificateID: certificateID,
            keyID: KeyID(rawValue: temporalID(5)),
            publicKeyFingerprint: fingerprint,
            accountTeam: teamKey
        )
        let certificate = try CertificateMetadata(
            certificateID: certificateID,
            publicKeyFingerprint: fingerprint,
            subject: try CertificateDistinguishedName(rawValue: "CN=Temporal fixture"),
            issuer: try CertificateDistinguishedName(rawValue: "CN=Fixture issuer"),
            teamClaim: teamKey,
            remoteCertificateID: nil,
            validity: CertificateValidity(notBefore: notBefore, notAfter: notAfter),
            issuerTrust: .unknown,
            revocation: try CertificateRevocationEvidence(status: .unknown, evidenceLevel: nil, observedAt: nil)
        )
        report = try IdentityReport(
            identityID: IdentityID(rawValue: temporalID(6)),
            signingKey: key,
            keyOwner: .team(teamKey),
            scope: scope,
            generations: generations,
            revision: IdentityRevision(rawValue: 7),
            lifecycleStatus: .active,
            keyAvailability: .unknown,
            keyCorrespondence: .unknown,
            certificate: certificate,
            profileMembership: try IdentityProfileMembership(status: .none, profileIDs: []),
            observedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    func status(at date: Date) throws -> CertificateExpirationStatus {
        try CertificateExpirationStatus(report: report, at: date)
    }
}

private func temporalID(_ value: UInt8) -> UUID {
    UUID(uuid: (value, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, value))
}
