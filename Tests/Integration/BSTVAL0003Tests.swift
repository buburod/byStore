import Foundation
import XCTest
#if os(iOS)
import MachO
#endif

final class BSTVAL0003Tests: XCTestCase {
    #if os(macOS)
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    private func report(replacing key: String? = nil, with value: String = "") throws
        -> (status: Int32, output: Data, error: String)
    {
        let options = [
            ("idevice", "BYSTORE_RUST_CLOSURE_IDEVICE"),
            ("emproxy", "BYSTORE_RUST_CLOSURE_EMPROXY"),
            ("graph", "BYSTORE_RUST_CLOSURE_GRAPH"),
            ("registry", "BYSTORE_RUST_CLOSURE_REGISTRY")
        ]
        let checkout = try XCTUnwrap(environment["BYSTORE_RUST_CLOSURE_REPO"])
        let task = Process()
        task.executableURL = URL(fileURLWithPath: try XCTUnwrap(environment["BYSTORE_PYTHON"]))
        task.currentDirectoryURL = URL(fileURLWithPath: checkout, isDirectory: true)
        task.arguments = ["scripts/rustclosure.py"] + (try options.flatMap { name, variable in
            ["--" + name, key == name ? value : try XCTUnwrap(environment[variable])]
        })
        let output = Pipe()
        let errors = Pipe()
        task.standardOutput = output
        task.standardError = errors
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return (task.terminationStatus, data, String(decoding: diagnostic, as: UTF8.self))
    }

    private func checkedReport() throws -> [String: Any] {
        let result = try report()
        XCTAssertEqual(result.status, 0, result.error)
        XCTAssertTrue(result.error.isEmpty)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.output) as? [String: Any])
    }
    #endif

    func testExactCandidateDispositionsAndLicenseEvidence() throws {
        #if os(macOS)
        let result = try checkedReport()
        XCTAssertEqual(result["counts"] as? [String: Int], ["total": 609, "main": 401, "auxiliaryOnly": 208])
        let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
        XCTAssertEqual(candidates.count, 609)
        XCTAssertEqual(Set(candidates.compactMap { $0["id"] as? String }).count, 609)
        XCTAssertEqual(Set(candidates.compactMap { $0["disposition"] as? String }), ["selected", "build-only", "excluded"])
        let ring = try XCTUnwrap(candidates.first { $0["id"] as? String == "CRATE-367" })
        XCTAssertEqual(ring["declaredLicense"] as? String, "Apache-2.0 AND ISC")
        let olderRing = try XCTUnwrap(candidates.first { $0["id"] as? String == "CRATE-368" })
        XCTAssertEqual(olderRing["disposition"] as? String, "excluded")
        XCTAssertEqual(olderRing["group"] as? String, "auxiliary-only")
        let components = try XCTUnwrap(result["exactComponents"] as? [String: Any])
        let crates = try XCTUnwrap(components["crates"] as? [String: [String: Any]])
        let aws = try XCTUnwrap(crates["aws-lc-sys v0.39.0"])
        XCTAssertTrue((aws["license"] as? String)?.contains("AND") == true)
        XCTAssertNotNil((aws["noticeSHA256"] as? [String: String])?["aws-lc/third_party/fiat/LICENSE"])
        XCTAssertEqual(crates["webpki-roots v1.0.6"]?["license"] as? String, "CDLA-Permissive-2.0")
        XCTAssertEqual(crates["cbindgen v0.29.2"]?["license"] as? String, "MPL-2.0")
        XCTAssertNotNil((components["rustLicenseSHA256"] as? [String: String])?["licenses/Unicode-3.0.txt"])
        #else
        let entries = try XCTUnwrap(FileManager.default.enumerator(
            at: Bundle.main.bundleURL, includingPropertiesForKeys: nil
        ))
        let names = Set(entries.compactMap { ($0 as? URL)?.lastPathComponent })
        XCTAssertFalse(names.isEmpty)
        XCTAssertTrue(names.isDisjoint(with: ["libem_proxy.dylib", "libem_proxy.a", "libboringtun.a", "RustClosure.json"]))
        #endif
    }

    func testExactTargetFeaturesAndControlledOptionalFixture() throws {
        #if os(macOS)
        let result = try checkedReport()
        let targets = try XCTUnwrap(result["selectedTargets"] as? [String: [String: Any]])
        XCTAssertEqual(Set(targets.keys), ["ios-device", "ios-simulator-arm64"])
        for target in targets.values {
            XCTAssertEqual(target["minimumOS"] as? String, "15.0")
            XCTAssertTrue((target["features"] as? [String])?.contains("aws-lc") == true)
            XCTAssertTrue((target["disabledFeatures"] as? [String])?.contains("ring") == true)
            let members = try XCTUnwrap(target["members"] as? [String: [String: Any]])
            XCTAssertEqual(members.count, 708)
            XCTAssertTrue(members.values.contains {
                $0["linked"] as? Bool == true && ($0["producer"] as? String)?.hasPrefix("aws-lc-sys/") == true
            })
            XCTAssertTrue((target["requiredQuerySymbols"] as? [String])?.contains("_idevice_error_free") == true)
        }
        let optional = try XCTUnwrap(result["optionalEMProxy"] as? [String: Any])
        XCTAssertEqual(optional["selectedIOSAppLinkage"] as? Bool, false)
        XCTAssertEqual(Set(optional["symbols"] as? [String] ?? []),
                       ["_bst_fixture_tunnel_new", "_bst_fixture_tunnel_step", "_bst_fixture_tunnel_free"])
        let packages = try XCTUnwrap(optional["packages"] as? [String: [String: Any]])
        let boringTun = try XCTUnwrap(packages["boringtun v0.7.1"])
        XCTAssertEqual(boringTun["disposition"] as? String, "selected")
        let notices = try XCTUnwrap(boringTun["notices"] as? [String: String])
        XCTAssertNotNil(notices["upstream@051c9d47dc9c5cb36e461b7d36dcd673820dc98b/LICENSE.md"])
        XCTAssertEqual(packages["cbindgen v0.20.0"]?["disposition"] as? String, "excluded")
        #else
        let images = (0..<_dyld_image_count()).compactMap {
            _dyld_get_image_name($0).map { String(cString: $0) }
        }
        XCTAssertTrue(images.contains { $0.hasSuffix("/ByStore.app/ByStore") })
        XCTAssertFalse(images.contains { $0.contains("/ByStore.app/") && $0.lowercased().contains("em_proxy") })
        #endif
    }

    func testUnavailableOrStaleEvidenceDoesNotEmitPartialResults() throws {
        #if os(macOS)
        let parent = URL(fileURLWithPath: try XCTUnwrap(environment["BYSTORE_RUST_CLOSURE_NEGATIVE_ROOT"]),
                         isDirectory: true)
        let sentinel = "private-closure-candidate"
        let root = parent.appendingPathComponent(sentinel, isDirectory: true)
        let missing = try report(replacing: "idevice", with: root.path)
        XCTAssertEqual(missing.status, 2)
        XCTAssertTrue(missing.output.isEmpty)
        XCTAssertEqual(missing.error, "rustclosure: malformed-or-unavailable-evidence\n")
        let native = root.appendingPathComponent("native-report", isDirectory: true)
        try FileManager.default.createDirectory(at: native, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(sentinel.utf8).write(to: native.appendingPathComponent("QualifiedArtifactManifest.json"))
        let stale = try report(replacing: "idevice", with: root.path)
        XCTAssertEqual(stale.status, 2)
        XCTAssertTrue(stale.output.isEmpty)
        XCTAssertEqual(stale.error, "rustclosure: stale-native-manifest\n")
        XCTAssertFalse(stale.error.contains(sentinel))
        #else
        XCTAssertNil(Bundle.main.url(forResource: "QualifiedArtifactManifest", withExtension: "json"))
        XCTAssertNil(Bundle.main.url(forResource: "component-inventory", withExtension: "json"))
        #endif
    }

    func testRepeatableInspectionKeepsDistributionGatesOpen() throws {
        #if os(macOS)
        let first = try report()
        let second = try report()
        XCTAssertEqual(first.status, 0, first.error)
        XCTAssertEqual(second.status, 0, second.error)
        XCTAssertEqual(first.output, second.output)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: first.output) as? [String: Any])
        XCTAssertEqual(result["releaseAuthorized"] as? Bool, false)
        XCTAssertEqual(result["pendingDistributionGates"] as? [String],
                       ["DG-001", "DG-002", "DG-003", "DG-004", "DG-005", "DG-009", "DG-010"])
        XCTAssertEqual(result["unresolvedIDeviceNotices"] as? [String],
                       ["ns-keyed-archive v0.1.5", "plist-macro v0.1.6", "plist_ffi v0.1.6"])
        #else
        XCTAssertFalse(Bundle.main.bundleURL.pathExtension.isEmpty)
        XCTAssertNil(Bundle.main.url(forResource: "release-authority", withExtension: "json"))
        #endif
    }
}
