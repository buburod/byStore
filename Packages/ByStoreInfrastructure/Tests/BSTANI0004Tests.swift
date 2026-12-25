import CryptoKit
import Foundation
import XCTest

final class BSTANI0004Tests: XCTestCase {
    #if os(macOS)
    func testBoundedEngineExecutesTheApprovedHostFixture() throws {
        let fixture = try Fixture.load()
        let process = Process()
        let report = Pipe()
        process.executableURL = fixture.executable
        process.standardOutput = report
        try process.run()
        let diagnostics = report.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let text = try XCTUnwrap(String(data: diagnostics, encoding: .utf8))
        XCTAssertTrue(text.contains("ABI v1 total=32 failed=0"))
        for assertion in [
            "1024 differential native arithmetic comparisons", "aggregate memory exact limit", "RX write", "write crosses region end", "read crosses region end",
            "discard visible prefix after later guest fault", "fresh attempt after guest fault",
            "bound callback preserves return and copies full guest span", "incorrect callback call site",
            "callback rejects partial source span", "finite instruction budget", "expired deadline",
            "live deadline stops an endless guest", "unapproved guest exception is terminal",
            "wrong generation", "independent concurrent contexts", "revocation and drain",
        ] {
            XCTAssertTrue(text.contains("PASS " + assertion), assertion)
        }
    }

    func testReadbackBindsTheThreeSeparateArtifactTargets() throws {
        let fixture = try Fixture.load()
        XCTAssertEqual(fixture.document.abi, 1)
        XCTAssertEqual(Set(fixture.document.targets.keys), ["macosx", "iphoneos", "iphonesimulator"])
        let mac = try XCTUnwrap(fixture.document.targets["macosx"])
        let device = try XCTUnwrap(fixture.document.targets["iphoneos"])
        let simulator = try XCTUnwrap(fixture.document.targets["iphonesimulator"])
        XCTAssertEqual(mac.target, .init(platform: "MACOS", minimum: "14.0"))
        XCTAssertEqual(device.target, .init(platform: "IOS", minimum: "15.0"))
        XCTAssertEqual(simulator.target, .init(platform: "IOSSIMULATOR", minimum: "15.0"))
        for target in [mac, device, simulator] {
            XCTAssertNotNil(target.sha256["libbystore_m04_engine.a"])
            XCTAssertNotNil(target.sha256["engine-tests"])
            XCTAssertFalse(target.archiveMembers.contains { name in
                ["unicorn", "libCoreADI", "libstoreservicescore", "rsemu_lift"].contains { name.contains($0) }
            })
        }
    }

    private struct Fixture {
        struct TargetInfo: Decodable, Equatable {
            let platform: String
            let minimum: String
        }

        struct TargetReceipt: Decodable {
            let target: TargetInfo
            let archiveMembers: [String]
            let sha256: [String: String]
        }

        struct BuildReceipt: Decodable {
            let abi: Int
            let targets: [String: TargetReceipt]
        }

        let document: BuildReceipt
        let executable: URL

        static func load() throws -> Self {
            guard let directory = ProcessInfo.processInfo.environment["BYSTORE_M04_ENGINE_BUILD"] else {
                throw XCTSkip("Set BYSTORE_M04_ENGINE_BUILD to the verified standalone engine build.")
            }
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            let executable = root.appendingPathComponent("macosx/engine-tests")
            let receipt = root.appendingPathComponent("EngineBuild.json")
            let document = try JSONDecoder().decode(BuildReceipt.self, from: Data(contentsOf: receipt))
            let values = try executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, (1...(16 * 1024 * 1024)).contains(size) else {
                throw FixtureError.probeShape
            }
            let expected = try XCTUnwrap(document.targets["macosx"]?.sha256["engine-tests"])
            let bytes = try Data(contentsOf: executable, options: [.mappedIfSafe])
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard hash == expected else { throw FixtureError.probeDigest }
            return Self(document: document, executable: executable)
        }
    }

    private enum FixtureError: Error {
        case probeDigest, probeShape
    }
    #endif
}
