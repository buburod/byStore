import Foundation
import XCTest
#if os(iOS)
import MachO
#endif

final class BSTVAL0004Tests: XCTestCase {
    private var checkout: URL {
        if let root = ProcessInfo.processInfo.environment["BYSTORE_IPA_TEST_REPO"] {
            return URL(fileURLWithPath: root)
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func resource(_ name: String) throws -> String {
        #if os(iOS)
        let url = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent(name)
        #else
        let url = checkout.appendingPathComponent(name == "LICENSE.txt"
            ? "Packages/ByStoreInfrastructure/Vendor/OpenSSL/LICENSE.txt" : name)
        #endif
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testNoticesKeepTheSelectedStaticOpenSSLRevisionSeparate() throws {
        let notices = try resource("THIRD_PARTY_NOTICES.md")
        let row = try XCTUnwrap(notices.split(separator: "\n").first { $0.contains("OpenSSL 3.5.10") })
        XCTAssertTrue(row.contains("938b2b47eb2a7c2d12fd0f23aa14b560249883ca"))
        XCTAssertTrue(row.contains("static \u{60}libcrypto\u{60}"))
        XCTAssertFalse(row.contains("3.6.2000"))
        XCTAssertFalse(row.contains("3.6.2"))
        XCTAssertTrue(row.contains("DG distribution"))
    }

    func testNoticeResourcesPreserveBothLicenseTexts() throws {
        let apache = try resource("LICENSE.txt")
        XCTAssertTrue(apache.contains("Apache License"))
        XCTAssertTrue(apache.contains("Version 2.0, January 2004"))
        XCTAssertTrue(apache.contains("Grant of Patent License"))
        XCTAssertTrue(apache.contains("END OF TERMS AND CONDITIONS"))
        XCTAssertTrue(try resource("LICENSE").contains("GNU AFFERO GENERAL PUBLIC LICENSE"))
    }

    func testNoUtilityOrOptionalFrameworkInTheSelectedProduct() throws {
        #if os(iOS)
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: []))
        let items = enumerator.compactMap { ($0 as? URL)?.lastPathComponent }
        XCTAssertFalse(items.isEmpty)
        let excluded = ["iproxy", "inetcat", "idevicesetlocation", "plistutil", "libimobiledevice.a",
                        "libplist.a", "libusbmuxd.a", "OpenSSL.framework", "RemotePairingKit.framework"]
        XCTAssertTrue(Set(excluded).isDisjoint(with: items))
        #else
        let project = try String(contentsOf: checkout.appendingPathComponent("ByStore.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(project.contains("BSTVAL0004Tests.swift in Sources"))
        for candidate in ["libimobiledevice.a", "OpenSSL.framework", "iproxy", "inetcat", "plistutil"] {
            XCTAssertFalse(project.contains(candidate + " in Frameworks"))
            XCTAssertFalse(project.contains(candidate + " in Resources"))
        }
        #endif
    }

    func testActualRuntimeScopeAndRecipientEvidenceAreDistinct() throws {
        #if os(iOS)
        // Inspect the running host, including any transitively loaded framework.
        let images = (0..<_dyld_image_count()).compactMap { _dyld_get_image_name($0).map { String(cString: $0) } }
        XCTAssertTrue(images.contains { $0.hasSuffix("/ByStore.app/ByStore") })
        for image in images where image.contains("/ByStore.app/") {
            XCTAssertFalse(["/OpenSSL.framework/", "/libimobiledevice.", "/libssl.", "/libusbmuxd.",
                            "/RemotePairingKit.framework/"].contains { image.contains($0) })
        }
        #else
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = [ProcessInfo.processInfo.environment["BYSTORE_PYTHON"] ?? "python3", "scripts/lgpl.py"]
        task.currentDirectoryURL = checkout
        let output = Pipe()
        task.standardOutput = output
        try task.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(report["distribution"] as? String, "pending")
        XCTAssertEqual(report["release_authorized"] as? Bool, false)
        let trial = try XCTUnwrap(report["recipient"] as? [String: Any])
        XCTAssertEqual(trial["same_client_object"] as? Bool, true)
        XCTAssertNotEqual(try XCTUnwrap(trial["original_archive"] as? String),
                          try XCTUnwrap(trial["replacement_archive"] as? String))
        XCTAssertEqual(trial["observations"] as? [String], ["replacement invoked", "libcnary LGPL-2.1-or-later (see COPYING)"])
        let units = try XCTUnwrap(report["units"] as? [String: [String: String]])
        XCTAssertEqual(units["library"]?["src/afc.c"], "LGPL-2.1-or-later")
        XCTAssertEqual(units["excluded_tools"]?["tools/idevicesetlocation.c"], "GPL-2.0-or-later")
        XCTAssertEqual(units["excluded_tools"]?["Dependencies/libusbmuxd/tools/iproxy.c"], "GPL-2.0-or-later")
        XCTAssertNil(units["library"]?["tools/idevicesetlocation.c"])
        XCTAssertTrue(try XCTUnwrap(report["BIN-005"] as? String).contains("3.6.2"))
        XCTAssertTrue(try XCTUnwrap(report["BIN-009"] as? String).contains("No substitution"))
        #endif
    }
}
