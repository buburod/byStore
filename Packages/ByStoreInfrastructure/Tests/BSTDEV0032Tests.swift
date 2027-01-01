import Foundation
import XCTest

final class BSTDEV0032Tests: XCTestCase {
    func testSelectedIDevicePeerTrustAndCompletionTests() throws {
        #if os(macOS)
        let root = repositoryRoot
        let manifest = root.appendingPathComponent("Dependencies/IDevice/idevice/Cargo.toml")
        let result = try runProcess(
            executable: "/usr/bin/env",
            arguments: [
                "cargo", "test", "--locked", "--offline", "--manifest-path", manifest.path,
                "--features", "pair,misagent,installation_proxy", "--lib", "--quiet"
            ],
            currentDirectory: root
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("test result: ok."), result.output)
        XCTAssertTrue(result.output.contains("42 passed"), result.output)
        #else
        throw XCTSkip("Selected IDevice Rust tests run on the macOS host.")
        #endif
    }

    func testOpenSSLStartSessionFailureCleanupRegression() throws {
        #if os(macOS)
        let root = repositoryRoot
        let manifest = root.appendingPathComponent("Dependencies/IDevice/idevice/Cargo.toml")
        let result = try runProcess(
            executable: "/usr/bin/env",
            arguments: [
                "cargo", "test", "--locked", "--offline", "--manifest-path", manifest.path,
                "--no-default-features", "--features", "openssl,pair,misagent,installation_proxy",
                "--lib"
            ],
            currentDirectory: root
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("failed_start_session_does_not_retain_a_stale_session_id_or_stream"), result.output)
        XCTAssertTrue(result.output.contains("36 passed"), result.output)
        #else
        throw XCTSkip("OpenSSL StartSession regression tests run on the macOS host.")
        #endif
    }

    func testSelectedIDevicePatchMatchesItsRecordedDigest() throws {
        #if os(macOS)
        let root = repositoryRoot
        let manifestURL = root.appendingPathComponent("Dependencies/IDevice/Build/SourcePatchManifest.json")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let upstream = try XCTUnwrap(manifest["upstream"] as? [String: Any])
        XCTAssertEqual(upstream["revision"] as? String, "3e55c8486b2057e40c1f74aaaa1155c82341cf76")
        let patches = try XCTUnwrap(manifest["sourcePatches"] as? [[String: Any]])
        XCTAssertEqual(patches.compactMap { $0["id"] as? String }, ["BST-DEV-0032", "BST-DEV-0004", "BST-DEV-0005", "BST-VAL-0017"])
        for patch in patches {
            let relativePath = try XCTUnwrap(patch["path"] as? String)
            let expectedDigest = try XCTUnwrap(patch["sha256"] as? String)
            let patchURL = root.appendingPathComponent(relativePath)
            let result = try runProcess(
                executable: "/usr/bin/shasum",
                arguments: ["-a", "256", patchURL.path],
                currentDirectory: root
            )
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertEqual(result.output.split(whereSeparator: \.isWhitespace).first.map(String.init), expectedDigest)
        }
        #else
        throw XCTSkip("Selected IDevice patch provenance checks run on the macOS host.")
        #endif
    }

    func testSelectedIDeviceSourceOverlayAndBuiltArtifactsVerify() throws {
        #if os(macOS)
        let root = repositoryRoot
        let verifier = root.appendingPathComponent("Dependencies/IDevice/Build/VerifyBaseline.sh")
        let result = try runProcess(
            executable: "/bin/bash",
            arguments: ["-c", #"umask 077; exec /bin/bash "$1""#, "verify-native-fixture", verifier.path],
            currentDirectory: root
        )
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("PASS"), result.output)
        #else
        throw XCTSkip("Selected IDevice source-overlay verification runs on the macOS host.")
        #endif
    }

    func testBuildRejectsIsolatedPatchIntegrityFailures() throws {
        #if os(macOS)
        let root = repositoryRoot
        let buildScript = root.appendingPathComponent("Dependencies/IDevice/Build/BuildIDevice.sh")
        let manifestURL = root.appendingPathComponent("Dependencies/IDevice/Build/SourcePatchManifest.json")
        let patchURL = root.appendingPathComponent("Dependencies/IDevice/Build/Patches/BST-DEV-0032.patch")
        let originalManifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
        )
        let originalPatchData = try Data(contentsOf: patchURL)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0032-integrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        func runFixture(_ input: [String: Any], name: String) throws -> (status: Int32, output: String) {
            let fixtureManifest = scratch.appendingPathComponent("\(name).json")
            let data = try JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])
            try data.write(to: fixtureManifest)
            let outputRoot = scratch.appendingPathComponent("\(name)-output", isDirectory: true)
            return try runProcess(
                executable: "/bin/bash",
                arguments: [buildScript.path],
                currentDirectory: root,
                environment: [
                    "IDevice_SOURCE_PATCH_MANIFEST": fixtureManifest.path,
                    "IDevice_OUTPUT_ROOT": outputRoot.path
                ]
            )
        }

        var wrongRevision = originalManifest
        var wrongRevisionUpstream = try XCTUnwrap(wrongRevision["upstream"] as? [String: Any])
        wrongRevisionUpstream["revision"] = "0000000000000000000000000000000000000000"
        wrongRevision["upstream"] = wrongRevisionUpstream
        let revisionResult = try runFixture(wrongRevision, name: "wrong-revision")
        XCTAssertNotEqual(revisionResult.status, 0)
        XCTAssertTrue(revisionResult.output.contains("source revision"), revisionResult.output)

        var wrongHash = originalManifest
        var wrongHashPatches = try XCTUnwrap(wrongHash["sourcePatches"] as? [[String: Any]])
        wrongHashPatches[0]["sha256"] = String(repeating: "0", count: 64)
        wrongHash["sourcePatches"] = wrongHashPatches
        let hashResult = try runFixture(wrongHash, name: "wrong-hash")
        XCTAssertNotEqual(hashResult.status, 0)
        XCTAssertTrue(hashResult.output.contains("source patch digest mismatch"), hashResult.output)

        let tamperedPatchURL = scratch.appendingPathComponent("tampered.patch")
        var tamperedPatch = originalPatchData
        tamperedPatch[tamperedPatch.index(before: tamperedPatch.endIndex)] ^= 0x01
        try tamperedPatch.write(to: tamperedPatchURL)
        var tampered = originalManifest
        var tamperedPatches = try XCTUnwrap(tampered["sourcePatches"] as? [[String: Any]])
        tamperedPatches[0]["path"] = tamperedPatchURL.path
        tampered["sourcePatches"] = tamperedPatches
        let tamperedResult = try runFixture(tampered, name: "tampered-patch")
        XCTAssertNotEqual(tamperedResult.status, 0)
        XCTAssertTrue(tamperedResult.output.contains("source patch digest mismatch"), tamperedResult.output)

        var missing = originalManifest
        var missingPatches = try XCTUnwrap(missing["sourcePatches"] as? [[String: Any]])
        missingPatches[0]["path"] = scratch.appendingPathComponent("missing.patch").path
        missing["sourcePatches"] = missingPatches
        let missingResult = try runFixture(missing, name: "missing-patch")
        XCTAssertNotEqual(missingResult.status, 0)

        var invalidPatchText = String(decoding: originalPatchData, as: UTF8.self)
        guard invalidPatchText.contains("-        let legacy = lockdown") else {
            XCTFail("Expected deleted source line was not present in the recorded patch")
            return
        }
        invalidPatchText = invalidPatchText.replacingOccurrences(
            of: "-        let legacy = lockdown",
            with: "-        let deliberately_nonexistent_source_line = lockdown"
        )
        let invalidPatchURL = scratch.appendingPathComponent("unapplicable.patch")
        try Data(invalidPatchText.utf8).write(to: invalidPatchURL)
        let invalidPatchHash = try runProcess(
            executable: "/usr/bin/shasum",
            arguments: ["-a", "256", invalidPatchURL.path],
            currentDirectory: root
        )
        var unapplicable = originalManifest
        var unapplicablePatches = try XCTUnwrap(unapplicable["sourcePatches"] as? [[String: Any]])
        unapplicablePatches[0]["path"] = invalidPatchURL.path
        unapplicablePatches[0]["sha256"] = invalidPatchHash.output
            .split(whereSeparator: \.isWhitespace).first.map(String.init)
        unapplicable["sourcePatches"] = unapplicablePatches
        let applyResult = try runFixture(unapplicable, name: "unapplicable-patch")
        XCTAssertNotEqual(applyResult.status, 0)
        XCTAssertTrue(applyResult.output.contains("unable to apply BST-DEV-0032"), applyResult.output)
        #else
        throw XCTSkip("Selected IDevice patch integrity checks run on the macOS host.")
        #endif
    }

    func testVerifierRejectsChangedSourceAndInvalidArtifactMetadata() throws {
        #if os(macOS)
        let root = repositoryRoot
        let sourceBuildRoot = ProcessInfo.processInfo.environment["IDevice_OUTPUT_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? root.appendingPathComponent("build/bst-dev-0032")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("BSTDEV0032-verifier-\(UUID().uuidString)", isDirectory: true)
        let fixtureRoot = scratch.appendingPathComponent("repository", isDirectory: true)
        let fixtureOutput = scratch.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixtureOutput, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let sourceDependencies = root.appendingPathComponent("Dependencies/IDevice")
        let fixtureDependencies = fixtureRoot.appendingPathComponent("Dependencies/IDevice")
        try FileManager.default.createDirectory(
            at: fixtureDependencies.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let copySource = try runProcess(
            executable: "/usr/bin/rsync",
            arguments: ["-a", "--exclude=/target/", sourceDependencies.path + "/", fixtureDependencies.path + "/"],
            currentDirectory: root
        )
        XCTAssertEqual(copySource.status, 0, copySource.output)

        let fixtureScripts = fixtureRoot.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureScripts, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: root.appendingPathComponent("scripts/tools.py"),
            to: fixtureScripts.appendingPathComponent("tools.py")
        )

        let reference = root.appendingPathComponent("ref/sources/idevice")
        let fixtureReference = fixtureRoot.appendingPathComponent("ref/sources/idevice")
        try FileManager.default.createDirectory(
            at: fixtureReference.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: fixtureReference, withDestinationURL: reference)

        for target in ["ios-device", "ios-simulator-arm64"] {
            let sourceTarget = sourceBuildRoot.appendingPathComponent(target)
            let outputTarget = fixtureOutput.appendingPathComponent(target)
            try FileManager.default.createDirectory(at: outputTarget, withIntermediateDirectories: true)
            let sourceCopy = try runProcess(
                executable: "/usr/bin/rsync",
                arguments: ["-a", sourceTarget.appendingPathComponent("source").path + "/", outputTarget.appendingPathComponent("source").path + "/"],
                currentDirectory: root
            )
            XCTAssertEqual(sourceCopy.status, 0, sourceCopy.output)
            let receiptURL = sourceBuildRoot.appendingPathComponent("artifacts/\(target)/BuildReceipt.json")
            let receipt = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any]
            )
            let dependencyInfoRelative = try XCTUnwrap(receipt["cargoDependencyInfoRelativePath"] as? String)
            let dependencySource = sourceBuildRoot.appendingPathComponent(dependencyInfoRelative)
            let dependencyDestination = fixtureOutput.appendingPathComponent(dependencyInfoRelative)
            try FileManager.default.createDirectory(
                at: dependencyDestination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: dependencySource, to: dependencyDestination)
            try FileManager.default.createDirectory(
                at: fixtureOutput.appendingPathComponent("\(target)/cargo"),
                withIntermediateDirectories: true
            )

            let artifactSource = sourceBuildRoot.appendingPathComponent("artifacts/\(target)")
            let artifactDestination = fixtureOutput.appendingPathComponent("artifacts/\(target)")
            try FileManager.default.createDirectory(
                at: artifactDestination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: artifactSource, to: artifactDestination)
        }

        let verifier = fixtureDependencies.appendingPathComponent("Build/VerifyBaseline.sh")
        func verify() throws -> (status: Int32, output: String) {
            try runProcess(
                executable: "/bin/bash",
                arguments: [verifier.path],
                currentDirectory: fixtureRoot,
                environment: ["IDevice_OUTPUT_ROOT": fixtureOutput.path]
            )
        }
        func expectFailure(_ name: String, containing fragment: String? = nil) throws {
            let result = try verify()
            XCTAssertNotEqual(result.status, 0, name)
            if let fragment {
                XCTAssertTrue(result.output.contains(fragment), "\(name): \(result.output)")
            }
        }

        let baseline = try verify()
        XCTAssertEqual(baseline.status, 0, baseline.output)

        let stagedSource = fixtureDependencies.appendingPathComponent("idevice/src/services/lockdown.rs")
        let stagedOriginal = try Data(contentsOf: stagedSource)
        var modifiedStaged = stagedOriginal
        modifiedStaged.append(Data("\n// modified fixture\n".utf8))
        try modifiedStaged.write(to: stagedSource)
        try expectFailure("modified staged source", containing: "staged source differs")
        try stagedOriginal.write(to: stagedSource)

        let stagedAttributes = try FileManager.default.attributesOfItem(atPath: stagedSource.path)
        let stagedMode = try XCTUnwrap(stagedAttributes[.posixPermissions] as? NSNumber)
        try FileManager.default.setAttributes([.posixPermissions: stagedMode.intValue ^ 0o100], ofItemAtPath: stagedSource.path)
        try expectFailure("changed staged source permissions", containing: "staged source differs")
        try FileManager.default.setAttributes([.posixPermissions: stagedMode], ofItemAtPath: stagedSource.path)

        let compiledSource = fixtureOutput.appendingPathComponent("ios-device/source/idevice/src/services/lockdown.rs")
        let compiledOriginal = try Data(contentsOf: compiledSource)
        var modifiedCompiled = compiledOriginal
        modifiedCompiled.append(Data("\n// changed compiled-source fixture\n".utf8))
        try modifiedCompiled.write(to: compiledSource)
        try expectFailure("modified compiled source", containing: "compiled source tree has changed")
        try compiledOriginal.write(to: compiledSource)

        let missingStagedSource = fixtureDependencies.appendingPathComponent("idevice/src/provider.rs")
        let savedStagedSource = scratch.appendingPathComponent("missing-staged-provider.rs")
        try FileManager.default.moveItem(at: missingStagedSource, to: savedStagedSource)
        try expectFailure("missing staged source", containing: "staged source differs")
        try FileManager.default.moveItem(at: savedStagedSource, to: missingStagedSource)

        let deviceArchive = fixtureOutput.appendingPathComponent("artifacts/ios-device/libidevice_ffi.a")
        let archiveOriginal = try Data(contentsOf: deviceArchive)
        try FileManager.default.removeItem(at: deviceArchive)
        try expectFailure("missing archive", containing: "missing required build output")
        try archiveOriginal.write(to: deviceArchive)

        try Data([0x42]).write(to: deviceArchive)
        try expectFailure("stale archive", containing: "archive hash or size differs")
        try archiveOriginal.write(to: deviceArchive)

        let probeSource = scratch.appendingPathComponent("archive-probe.c")
        try Data("int bst_integrity_probe(void) { return 0; }\n".utf8).write(to: probeSource)
        let deviceReceipt = fixtureOutput.appendingPathComponent("artifacts/ios-device/BuildReceipt.json")
        let receiptOriginal = try Data(contentsOf: deviceReceipt)
        func substituteArchive(target: String, sdk: String, expectedError: String, label: String) throws {
            let sdkResult = try runProcess(
                executable: "/usr/bin/xcrun",
                arguments: ["--sdk", sdk, "--show-sdk-path"],
                currentDirectory: root
            )
            XCTAssertEqual(sdkResult.status, 0, sdkResult.output)
            let object = scratch.appendingPathComponent("\(label).o")
            let archive = scratch.appendingPathComponent("\(label).a")
            let compile = try runProcess(
                executable: "/usr/bin/xcrun",
                arguments: ["clang", "-target", target, "-isysroot", sdkResult.output.trimmingCharacters(in: .whitespacesAndNewlines), "-c", probeSource.path, "-o", object.path],
                currentDirectory: root
            )
            XCTAssertEqual(compile.status, 0, compile.output)
            let makeArchive = try runProcess(
                executable: "/usr/bin/libtool",
                arguments: ["-static", "-o", archive.path, object.path],
                currentDirectory: root
            )
            XCTAssertEqual(makeArchive.status, 0, makeArchive.output)
            try FileManager.default.removeItem(at: deviceArchive)
            try FileManager.default.copyItem(at: archive, to: deviceArchive)

            var receipt = try XCTUnwrap(
                JSONSerialization.jsonObject(with: receiptOriginal) as? [String: Any]
            )
            var artifact = try XCTUnwrap(receipt["artifact"] as? [String: Any])
            let archiveHash = try runProcess(
                executable: "/usr/bin/shasum",
                arguments: ["-a", "256", deviceArchive.path],
                currentDirectory: root
            )
            artifact["sha256"] = archiveHash.output
                .split(whereSeparator: \.isWhitespace).first.map(String.init)
            artifact["bytes"] = NSNumber(
                value: try XCTUnwrap(deviceArchive.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            )
            receipt["artifact"] = artifact
            try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]).write(to: deviceReceipt)
            try expectFailure(label, containing: expectedError)
            try archiveOriginal.write(to: deviceArchive)
            try receiptOriginal.write(to: deviceReceipt)
        }

        try substituteArchive(
            target: "x86_64-apple-ios15.0-simulator",
            sdk: "iphonesimulator",
            expectedError: "not arm64",
            label: "wrong architecture"
        )
        try substituteArchive(
            target: "arm64-apple-ios15.0-simulator",
            sdk: "iphonesimulator",
            expectedError: "member platform mismatch",
            label: "wrong platform"
        )
        try substituteArchive(
            target: "arm64-apple-ios17.0",
            sdk: "iphoneos",
            expectedError: "exceeds iOS 15 deployment floor",
            label: "wrong minimum OS"
        )
        #else
        throw XCTSkip("IDevice archive verification fixtures require the macOS toolchain.")
        #endif
    }

    private var repositoryRoot: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root
    }

    #if os(macOS)
    private func runProcess(
        executable: String,
        arguments: [String],
        currentDirectory: URL,
        environment: [String: String] = [:]
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
    #endif
}
