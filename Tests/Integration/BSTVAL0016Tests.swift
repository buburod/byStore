import ByStoreDomain
@testable import ByStoreInfrastructure
import Foundation
import XCTest

final class BSTVAL0016Tests: XCTestCase {
    func testTruncatedSupportedContainersNeverProducePartialVerification() throws {
        let magics: [[UInt8]] = [
            [0xcf, 0xfa, 0xed, 0xfe], [0xfe, 0xed, 0xfa, 0xcf],
            [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf],
            [0xbe, 0xba, 0xfe, 0xca], [0xbf, 0xba, 0xfe, 0xca]
        ]
        for magic in magics {
            XCTAssertThrowsError(try SignedExecutable(Data(magic), check: {})) {
                guard case SignedOutputError.malformed = $0 else {
                    return XCTFail("Expected the checked reader to reject the short header.")
                }
            }
        }
    }
}

#if os(macOS)
extension BSTVAL0016Tests {
    func testResourceAndNestedExecutableRejectionPreservesTheGoodVerification() throws {
        let fixture = try SignedVerificationFixture(nested: true, versioned: true)
        defer { fixture.remove() }
        let good = try fixture.report()
        XCTAssertTrue(good.satisfiesPolicy)
        XCTAssertEqual(good.findings.first { $0.dimension == .externalTrust }?.status, .unavailable)
        XCTAssertEqual(good.findings.first { $0.dimension == .deviceAcceptance }?.status, .unavailable)
        for offset in fixture.resource.indices {
            var changed = fixture.resource
            changed[offset] ^= 1
            try fixture.write(changed, at: "Art.png")
            let rejected = try fixture.report()
            XCTAssertFalse(rejected.satisfiesPolicy)
            XCTAssertEqual(rejected.findings.first { $0.dimension == .resources }?.status, .failed)
        }
        try fixture.write(fixture.resource, at: "Art.png")

        let child = "Frameworks/Child.framework/Versions/A/Child"
        let original = try Data(contentsOf: fixture.url(child))
        var altered = original
        altered[1_024] ^= 1
        try fixture.write(altered, at: child)
        let rejected = try fixture.report()
        XCTAssertFalse(rejected.satisfiesPolicy)
        XCTAssertEqual(rejected.findings.first { $0.dimension == .codeDirectory }?.status, .failed)
        XCTAssertFalse(String(describing: rejected).contains("private-sentinel"))
        XCTAssertFalse(String(reflecting: rejected).contains("private-sentinel"))

        try fixture.write(original, at: child)
        let restored = try fixture.report()
        XCTAssertTrue(restored.satisfiesPolicy)
        XCTAssertEqual(restored.artifactID, good.artifactID)
        XCTAssertEqual(restored.manifestID, good.manifestID)
    }

    func testCancellationAndDeadlineStopAnInProgressVerificationWithoutPublishing() throws {
        let fixture = try SignedVerificationFixture(nested: true)
        defer { fixture.remove() }
        for code: FailureCode in [.cancelled, .deadlineExceeded] {
            var checkpoints = 0
            let expected = Failure(classification: .init(domain: .artifact, code: code, phase: .verified,
                retry: .never, effectCertainty: .unavailable, recoveryAction: .none))
            XCTAssertThrowsError(try fixture.report(check: {
                checkpoints += 1
                if checkpoints == 17 { throw expected }
            })) {
                XCTAssertEqual(($0 as? Failure)?.code, code)
                XCTAssertFalse(String(reflecting: $0).contains("private-sentinel"))
            }
            XCTAssertEqual(checkpoints, 17)
            XCTAssertTrue(try fixture.report().satisfiesPolicy)
        }
    }
}
#endif
