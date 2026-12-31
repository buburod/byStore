import CryptoKit
import Foundation
import XCTest

final class BSTDEV0037Tests: XCTestCase {
    private struct Target: Decodable {
        let rustTarget: String
        let minimumDeploymentTarget: String
        let archiveSHA256: String
        let generatedHeaderSHA256: String
        let publicSymbolsSHA256: String
        let objectMetadataSHA256: String
        let objectProvenanceSHA256: String
        let packagesSHA256: String
        let querySymbols: [String]
        let objectCount: Int
    }

    private struct Manifest: Decodable {
        let task: String
        let sourceRevision: String
        let sourcePatchManifestSHA256: String
        let cargoLockSHA256: String
        let componentInventorySHA256: String
        let targets: [String: Target]
    }

    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static let build = repository.appendingPathComponent("Dependencies/IDevice/Build")

    private func digest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func qualificationInput(_ key: String) throws -> URL {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BYSTORE_IDEVICE_QUALIFICATION_REQUIRED"] == "1",
                          "Run the native qualification with an isolated rebuilt IDevice bundle.")
        let value = try XCTUnwrap(ProcessInfo.processInfo.environment[key])
        XCTAssertTrue(value.hasPrefix("/"))
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    private func manifest() throws -> Manifest {
        try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: Self.build
            .appendingPathComponent("QualifiedArtifactManifest.json")))
    }

    func testManifestBindsCurrentReviewedInputsAndBothQueryABIContracts() throws {
        let record = try manifest()
        XCTAssertEqual(record.task, "BST-DEV-0037")
        XCTAssertEqual(record.sourceRevision, "3e55c8486b2057e40c1f74aaaa1155c82341cf76")
        XCTAssertEqual(record.sourcePatchManifestSHA256,
                       try digest(Self.build.appendingPathComponent("SourcePatchManifest.json")))
        XCTAssertEqual(record.cargoLockSHA256,
                       try digest(Self.build.deletingLastPathComponent().appendingPathComponent("Cargo.lock")))
        XCTAssertEqual(Set(record.targets.keys), ["ios-device", "ios-simulator-arm64"])
        XCTAssertEqual(record.targets["ios-device"]?.rustTarget, "aarch64-apple-ios")
        XCTAssertEqual(record.targets["ios-simulator-arm64"]?.rustTarget, "aarch64-apple-ios-sim")
        XCTAssertEqual(Set(record.targets.values.map(\.generatedHeaderSHA256)).count, 1)
        let expected = ["idevice_query_installed_apps", "idevice_query_profiles", "idevice_readback_count",
                        "idevice_readback_item", "idevice_readback_error_code", "idevice_readback_free",
                        "idevice_error_free"]
        for target in record.targets.values {
            XCTAssertEqual(target.minimumDeploymentTarget, "15.0")
            XCTAssertEqual(Set(target.querySymbols), Set(expected))
            XCTAssertGreaterThan(target.objectCount, 0)
        }
    }

    func testRebuiltSlicesMatchTheManifestAndVerifiedInventories() throws {
        let record = try manifest()
        let root = try qualificationInput("IDevice_OUTPUT_ROOT")
        let report = try qualificationInput("IDevice_QUALIFIED_REPORT")
        XCTAssertEqual(try digest(Self.build.appendingPathComponent("QualifiedArtifactManifest.json")),
                       try digest(report.appendingPathComponent("QualifiedArtifactManifest.json")))
        XCTAssertEqual(record.componentInventorySHA256,
                       try digest(report.appendingPathComponent("component-inventory.json")))
        for (name, target) in record.targets {
            let artifacts = root.appendingPathComponent("artifacts/\(name)")
            for (file, expected) in [("libidevice_ffi.a", target.archiveSHA256),
                                     ("idevice.h", target.generatedHeaderSHA256),
                                     ("PublicSymbols.txt", target.publicSymbolsSHA256),
                                     ("MemberMetadata.tsv", target.objectMetadataSHA256)] {
                XCTAssertEqual(try digest(artifacts.appendingPathComponent(file)), expected, "\(name)/\(file)")
            }
            for (file, expected) in [("objects.json", target.objectProvenanceSHA256),
                                     ("packages.json", target.packagesSHA256)] {
                XCTAssertEqual(try digest(report.appendingPathComponent("\(name)/\(file)")), expected)
            }
        }
    }

    func testExactLinkedSimulatorSliceRejectsMalformedQueriesAndReleasesMatchingAllocations() throws {
        #if os(macOS)
        let bundle = try qualificationInput("IDevice_QUALIFIED_REPORT")
        let executable = bundle.appendingPathComponent("ios-simulator-arm64/query-abi-simulator")
        let device = try XCTUnwrap(ProcessInfo.processInfo.environment["IDevice_SIMULATOR_DEVICE_ID"])
        XCTAssertNotNil(UUID(uuidString: device))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "spawn", device, executable.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let report = String(decoding: output, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, report)
        XCTAssertTrue(report.contains("PASS: exact archive query rejection, opaque result and allocator ABI"), report)
        #else
        throw XCTSkip("The host launches this standalone probe on the authorized Simulator.")
        #endif
    }
}
