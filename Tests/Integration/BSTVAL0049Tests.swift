#if os(macOS)
import Foundation
import XCTest

final class BSTVAL0049Tests: XCTestCase {
    func testShellPlansTheAppAndItsWidgetWithoutEnablingTheHelperOrSigning() throws {
        try withRecipe { recipe, scratch in
            let output = scratch.appendingPathComponent("product")
            let reply = try recipe.run(arguments(output, "--dry-run"))
            XCTAssertEqual(reply.status, 0)
            XCTAssertEqual(reply.value["status"] as? String, "planned")
            XCTAssertEqual(reply.value["targets"] as? [String], ["ByStore", "ByStoreWidgets"])
            XCTAssertEqual(reply.value["external_signing"] as? String, "required")
            XCTAssertEqual(reply.value["physical_device"] as? String, "not_run")
            let commands = try XCTUnwrap(reply.value["commands"] as? [[String]])
            XCTAssertEqual(commands.count, 1)
            let command = try XCTUnwrap(commands.first)
            XCTAssertTrue(command.contains("ByStoreLocal"))
            XCTAssertTrue(command.contains("CODE_SIGNING_ALLOWED=NO"))
            XCTAssertTrue(command.contains("-onlyUsePackageVersionsFromResolvedFile"))
            XCTAssertFalse(command.contains("-allowProvisioningUpdates"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testOverridesAndUnknownFlagsDoNotEchoPrivateInput() throws {
        try withRecipe { recipe, scratch in
            let output = scratch.appendingPathComponent("product")
            let sentinel = "synthetic-private-override"
            let overridden = try recipe.run(arguments(output, "--dry-run"), environment: [
                "XCODE_XCCONFIG_FILE": scratch.appendingPathComponent(sentinel).path
            ])
            let unsupported = try recipe.run(arguments(output, "--allowProvisioningUpdates", sentinel))
            XCTAssertEqual(overridden.value["code"] as? String, "external_build_override")
            XCTAssertEqual(unsupported.value["code"] as? String, "invalid_arguments")
            for result in [overridden, unsupported] {
                XCTAssertEqual(result.status, 1)
                XCTAssertFalse(result.raw.contains(sentinel))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testQARequiresExternalApprovalAndRejectsRepositoryFiles() throws {
        try withRecipe { recipe, scratch in
            let output = scratch.appendingPathComponent("product")
            let args = ["--mode", "qa", "--configuration", "Release", "--products", "app",
                        "--output", output.path, "--dry-run"]
            let missing = try recipe.run(args)
            XCTAssertEqual(missing.value["code"] as? String, "qa_approval_required")
            let tracked = recipe.repository.appendingPathComponent("LICENSE")
            let internalFile = try recipe.run(args + ["--qa-approval", tracked.path, "--qa-approval-sha256",
                                                     String(repeating: "a", count: 64)])
            XCTAssertEqual(internalFile.value["code"] as? String, "external_qa_approval_required")
            XCTAssertFalse(internalFile.raw.contains(tracked.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
    }

    func testExistingOutputIsNeverOverwritten() throws {
        try withRecipe { recipe, scratch in
            let output = scratch.appendingPathComponent("existing")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let receipt = output.appendingPathComponent("original")
            let contents = Data("existing immutable content".utf8)
            try contents.write(to: receipt)
            let result = try recipe.run(arguments(output))
            XCTAssertEqual(result.value["code"] as? String, "output_exists")
            XCTAssertEqual(try Data(contentsOf: receipt), contents)
        }
    }

    private func arguments(_ destination: URL, _ extra: String...) -> [String] {
        ["--mode", "unsigned", "--configuration", "Release", "--products", "app", "--output", destination.path] + extra
    }

    private func withRecipe(_ test: (Recipe, URL) throws -> Void) throws {
        let environment = ProcessInfo.processInfo.environment
        let python = try XCTUnwrap(environment["BYSTORE_PYTHON"])
        let source = try XCTUnwrap(environment["BYSTORE_RECIPE_TEST_REPO"])
        let parent = try XCTUnwrap(environment["BYSTORE_RECIPE_TEST_TMP"])
        let scratch = URL(fileURLWithPath: parent).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        try test(Recipe(repository: URL(fileURLWithPath: source), python: python), scratch)
    }

    private struct Recipe {
        let repository: URL
        let python: String

        func run(_ arguments: [String], environment additions: [String: String] = [:]) throws
            -> (status: Int32, value: [String: Any], raw: String) {
            let process = Process()
            process.executableURL = repository.appendingPathComponent("scripts/build-release-candidate.sh")
            process.currentDirectoryURL = repository
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "XCODE_XCCONFIG_FILE")
            environment["BYSTORE_PYTHON"] = python
            process.environment = environment.merging(additions, uniquingKeysWith: { _, right in right })
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let value = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (process.terminationStatus, value, String(decoding: data, as: UTF8.self))
        }
    }
}
#endif
