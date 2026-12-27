import Foundation
import XCTest
import ByStoreSigningPrimitives

final class BSTART0004Tests: XCTestCase {
    // Measured on a separately compiled, ad hoc signed synthetic fixture with Xcode 27.3.
    private let expectedDER = "70818e020101b08188301d0c186f72672e6578616d706c652e666978747572652e626f6f6c0101ff30270c196f72672e6578616d706c652e666978747572652e6974656d73300a0c036f6e650c0374776f30200c1a6f72672e6578616d706c652e666978747572652e6e756d6265720202ff7f301c0c176f72672e6578616d706c652e666978747572652e6f6666010100"
    // The full output of Apple csreq for the exact identifier, anchor and leaf OU equality.
    private let expectedRequirement = "fade0c0100000074000000010000000300000014fade0c000000006000000001000000060000000600000002000000136f72672e6578616d706c652e66697874757265000000000f0000000b000000000000000a7375626a6563742e4f550000000000010000000a544553545445414d30310000"

    func testAppleDERIncludesCanonicalBooleansNestedListAndMinimalSignedInteger() throws {
        let request = fixture()
        let encoded = try XCTUnwrap(SigningEncodingPolicy.encode(requested: [request], approved: [request]).first)
        XCTAssertEqual(hex(encoded.derEntitlements), expectedDER)
        XCTAssertFalse(hex(encoded.derEntitlements).contains("6c010101"))
        let plist = try PropertyListSerialization.propertyList(from: encoded.xmlEntitlements, options: [], format: nil)
        let dictionary = try XCTUnwrap(plist as? [String: Any])
        XCTAssertEqual(dictionary["org.example.fixture.bool"] as? Bool, true)
        XCTAssertEqual(dictionary["org.example.fixture.off"] as? Bool, false)
        XCTAssertEqual(dictionary["org.example.fixture.number"] as? Int, -129)
        XCTAssertEqual(dictionary["org.example.fixture.items"] as? [String], ["one", "two"])
    }

    func testDesignatedRequirementMatchesIndependentCompiler() throws {
        let request = fixture()
        let result = try XCTUnwrap(SigningEncodingPolicy.encode(requested: [request], approved: [request]).first)
        XCTAssertEqual(hex(result.requirements), expectedRequirement)
        XCTAssertEqual(Array(result.requirements[12..<16]), [0, 0, 0, 3])
        var hostRequirement = result.requirements
        hostRequirement[15] = 1
        XCTAssertNotEqual(hex(hostRequirement), expectedRequirement)
        let ouEquality = try XCTUnwrap(result.requirements.range(of: Data([0, 0, 0, 1, 0, 0, 0, 10, 0x54, 0x45])))
        var existenceMatch = result.requirements
        existenceMatch[ouEquality.lowerBound + 3] = 0
        XCTAssertNotEqual(hex(existenceMatch), expectedRequirement)
    }

    func testCanonicalOrderAndExactApprovedRepresentation() throws {
        let approved = fixture()
        let resubmission = target(path: approved.path, id: approved.bundleIdentifier, entries: approved.entitlements.reversed())
        let ext = target(path: "Payload/Fixture.app/PlugIns/Z.appex", id: "org.example.fixture.extension",
                         entries: [SigningEntitlement(key: "get-task-allow", value: .boolean(false))])
        let first = try SigningEncodingPolicy.encode(requested: [ext, resubmission], approved: [approved, ext])
        let second = try SigningEncodingPolicy.encode(requested: [resubmission, ext], approved: [ext, approved])
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.path), [approved.path, ext.path])

        let original = target(entries: [.init(key: "example.text", value: .string("é"))])
        let alternate = target(entries: [.init(key: "example.text", value: .string("e\u{301}"))])
        let reference = try SigningEncodingPolicy.encode(requested: [original], approved: [original])
        XCTAssertEqual(try SigningEncodingPolicy.encode(requested: [alternate], approved: [original]), reference)
    }

    func testWrongTeamPathOrUnapprovedValueFailsClosed() throws {
        let approved = fixture()
        for request in [
            target(path: approved.path, id: approved.bundleIdentifier, team: "OTHERTEAM1", entries: approved.entitlements),
            target(path: "Payload/Other.app", id: approved.bundleIdentifier, entries: approved.entitlements),
            target(path: approved.path, id: "org.example.wrong", entries: approved.entitlements),
            target(entries: [.init(key: "org.example.fixture.bool", value: .integer(1))]),
            target(entries: approved.entitlements + [.init(key: "org.example.extra", value: .boolean(true))])
        ] {
            XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [request], approved: [approved])) {
                XCTAssertEqual($0 as? SigningEncodingError, .approvalMismatch)
                XCTAssertFalse(String(reflecting: $0).contains("OTHERTEAM1"))
                XCTAssertFalse(String(describing: $0).contains("org.example.extra"))
            }
        }
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [approved, approved], approved: [approved, approved])) {
            XCTAssertEqual($0 as? SigningEncodingError, .duplicateTarget)
        }
        let duplicated = target(entries: approved.entitlements + approved.entitlements)
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [duplicated], approved: [approved])) {
            XCTAssertEqual($0 as? SigningEncodingError, .duplicateEntitlement)
        }
    }

    func testBoundsCancellationAndRedaction() throws {
        let good = target(entries: (0..<128).map { .init(key: "org.example.\($0)", value: .boolean(false)) })
        let result = try XCTUnwrap(SigningEncodingPolicy.encode(requested: [good], approved: [good]).first)
        XCTAssertEqual(String(reflecting: result), "EncodedSigningTarget(<redacted>)")
        XCTAssertFalse(String(describing: good).contains("TESTTEAM01"))
        let overCount = target(entries: good.entitlements + [.init(key: "org.example.extra", value: .string("redacted"))])
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [overCount], approved: [overCount])) {
            XCTAssertEqual($0 as? SigningEncodingError, .exceedsBudget)
        }
        let overBytes = target(entries: (0..<16).map { .init(key: "org.example.\($0)", value: .string(String(repeating: "s", count: 4_096))) })
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [overBytes], approved: [overBytes])) {
            XCTAssertEqual($0 as? SigningEncodingError, .exceedsBudget)
        }
        let malformed = target(entries: [.init(key: "private.secret", value: .string("in\u{0}valid"))])
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [malformed], approved: [malformed])) {
            XCTAssertEqual($0 as? SigningEncodingError, .invalidValue)
            XCTAssertFalse(String(reflecting: $0).contains("private.secret"))
        }
        var checks = 0
        XCTAssertThrowsError(try SigningEncodingPolicy.encode(requested: [good], approved: [good]) {
            checks += 1
            if checks == 9 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks, 9)
    }

    private func fixture() -> SigningEncodingTarget {
        target(entries: [
            .init(key: "org.example.fixture.number", value: .integer(-129)),
            .init(key: "org.example.fixture.off", value: .boolean(false)),
            .init(key: "org.example.fixture.bool", value: .boolean(true)),
            .init(key: "org.example.fixture.items", value: .strings(["one", "two"]))
        ])
    }

    private func target(
        path: String = "Payload/Fixture.app", id: String = "org.example.fixture", team: String = "TESTTEAM01",
        entries: [SigningEntitlement]
    ) -> SigningEncodingTarget {
        .init(path: path, bundleIdentifier: id, teamIdentifier: team, entitlements: entries)
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}
