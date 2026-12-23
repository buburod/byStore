#if os(macOS)
import Foundation
import XCTest

/// The review tool runs on the build host. The fixtures need neither an iOS test runner nor a device.
final class BSTVAL0048Tests: XCTestCase {
    func testUnsignedInspectionKeepsEvidenceBoundToTheSameBytes() throws {
        try withFixture("valid") { fixture, arguments in
            let candidate = URL(fileURLWithPath: arguments[1])
            let initial = try Data(contentsOf: candidate)
            let first = try fixture.runInspector(arguments)
            let repeated = try fixture.runInspector(arguments)
            let result = try XCTUnwrap(try JSONSerialization.jsonObject(with: first.stdout) as? [String: Any])
            XCTAssertEqual(first.exitCode, 0)
            XCTAssertTrue(first.stderr.isEmpty)
            XCTAssertEqual(repeated.exitCode, 0)
            XCTAssertEqual(repeated.stdout, first.stdout)
            XCTAssertEqual(result["status"] as? String, "verified_inspection")
            XCTAssertEqual(result["artifact_digest_kind"] as? String, "file_sha256")
            XCTAssertEqual((result["bundles"] as? [String: Any])?.count, 3)
            XCTAssertEqual((result["code"] as? [String: Any])?.count, 3)
            XCTAssertEqual((result["receipts"] as? [String: Any])?.count, 3)
            XCTAssertEqual((result["signature"] as? [String: Any])?["mode"] as? String, "unsigned")
            XCTAssertEqual(result["provisioning_authority"] as? String, "not_assessed")
            XCTAssertEqual(result["physical_install"] as? String, "not_run")
            XCTAssertEqual(result["physical_update"] as? String, "not_run")
            XCTAssertEqual(try Data(contentsOf: candidate), initial)
        }
    }

    func testPackagingRefusalsAreStructuredAndReadOnly() throws {
        for (name, code) in [
            ("duplicate", "duplicate_path"),
            ("unsafe", "unsafe_path"),
            ("missing", "file_inventory_mismatch"),
            ("identity", "bundle_inventory_mismatch"),
            ("protected", "protected_material"),
        ] {
            try withFixture(name) { fixture, arguments in
                let candidate = URL(fileURLWithPath: arguments[1])
                let initial = try Data(contentsOf: candidate)
                let result = try fixture.runInspector(arguments)
                XCTAssertEqual(result.exitCode, 1, name)
                XCTAssertEqual(try diagnostic(result), ["status": "rejected", "code": code], name)
                XCTAssertEqual(try Data(contentsOf: candidate), initial, name)
                let contents = try FileManager.default.contentsOfDirectory(atPath: arguments[7])
                XCTAssertTrue(contents.isEmpty, name)
            }
        }
    }

    func testUnsupportedLayoutReturnsDistinctOutcome() throws {
        try withFixture("layout") { fixture, arguments in
            let result = try fixture.runInspector(arguments)
            XCTAssertEqual(result.exitCode, 2)
            XCTAssertEqual(try diagnostic(result), ["status": "unsupported", "code": "archive_layout_unsupported"])
        }
    }

    func testUnsignedCandidateCannotSatisfyAppleSignedExpectation() throws {
        try withFixture("apple") { fixture, arguments in
            let result = try fixture.runInspector(arguments)
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertEqual(try diagnostic(result), ["status": "rejected", "code": "signature_mode_mismatch"])
        }
    }

    func testInvalidArgumentsDoNotEchoPrivateInput() throws {
        try withFixture("valid") { fixture, _ in
            let sentinel = "PrivateFixtureArgumentSentinel"
            let result = try fixture.runInspector(["--" + sentinel])
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertEqual(try diagnostic(result), ["status": "rejected", "code": "invalid_arguments"])
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains(sentinel))
            XCTAssertTrue(result.stderr.isEmpty)
        }
    }

    private func diagnostic(_ result: Fixture.Result) throws -> [String: String] {
        XCTAssertTrue(result.stderr.isEmpty)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: result.stdout) as? [String: String])
    }

    private func withFixture(_ name: String, _ body: (Fixture, [String]) throws -> Void) throws {
        let environment = ProcessInfo.processInfo.environment
        let repository = try XCTUnwrap(environment["BYSTORE_IPA_TEST_REPO"])
        let python = try XCTUnwrap(environment["BYSTORE_PYTHON"])
        let temporary = try XCTUnwrap(environment["BYSTORE_IPA_TEST_TMP"])
        let local = URL(fileURLWithPath: temporary).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: local) }
        let fixture = Fixture(repository: URL(fileURLWithPath: repository), directory: local,
                              python: URL(fileURLWithPath: python))
        let prepare = try fixture.run("scripts/tests/test_verify_ipa.py", [
            "create-fixture", local.appendingPathComponent("case").path, name,
        ])
        XCTAssertEqual(prepare.exitCode, 0)
        XCTAssertTrue(prepare.stderr.isEmpty)
        let arguments = try XCTUnwrap(try JSONSerialization.jsonObject(with: prepare.stdout) as? [String])
        XCTAssertEqual(arguments.count, 8)
        try body(fixture, arguments)
    }

    private struct Fixture {
        struct Result {
            let exitCode: Int32
            let stdout: Data
            let stderr: Data
        }

        let repository: URL
        let directory: URL
        let python: URL

        func runInspector(_ arguments: [String]) throws -> Result {
            try run("scripts/verify_ipa.py", arguments)
        }

        func run(_ script: String, _ arguments: [String]) throws -> Result {
            let output = directory.appendingPathComponent("output")
            let errors = directory.appendingPathComponent("errors")
            try Data().write(to: output)
            try Data().write(to: errors)
            let stdout = try FileHandle(forWritingTo: output)
            defer { try? stdout.close() }
            let stderr = try FileHandle(forWritingTo: errors)
            defer { try? stderr.close() }
            let process = Process()
            process.executableURL = python
            process.arguments = ["-B", repository.appendingPathComponent(script).path] + arguments
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            process.waitUntilExit()
            return try Result(exitCode: process.terminationStatus, stdout: Data(contentsOf: output),
                              stderr: Data(contentsOf: errors))
        }
    }
}
#endif
